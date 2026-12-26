using System.Diagnostics;
using System.Net;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace CoreDeck.Agent.Modules.Media;

public sealed class MediaModuleRouter
{
    private readonly PhoneWebcamService _webcam;
    private readonly TouchInputService _touch;

    public MediaModuleRouter(PhoneWebcamService webcam, TouchInputService touch)
    {
        _webcam = webcam;
        _touch = touch;
    }

    public void MapEndpoints(WebApplication app)
    {
        // --- Phone Webcam (Authenticated API + WS Ingest) ---
        app.MapGet("/api/v1/media/webcam/status", () => Results.Ok(_webcam.GetStatus()));

        app.MapPost("/api/v1/media/webcam/launch-obs", () =>
        {
            if (!File.Exists(PhoneWebcamService.ObsExePath))
            {
                return Results.NotFound(new { ok = false, message = "OBS Studio tidak ditemukan." });
            }

            try
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = PhoneWebcamService.ObsExePath,
                    WorkingDirectory = Path.GetDirectoryName(PhoneWebcamService.ObsExePath)!,
                    UseShellExecute = true
                });
                return Results.Ok(new { ok = true, message = "OBS Studio dijalankan." });
            }
            catch (Exception ex)
            {
                return Results.Problem(ex.Message);
            }
        });

        app.Map("/ws/webcam/ingest", HandleWebcamIngestWsAsync);

        // --- Localhost-Only MJPEG & Viewer Bridge for OBS Browser/Media Source ---
        // Strictly verifies IPAddress.IsLoopback AND ephemeral per-stream token!
        app.MapGet("/local/v1/webcam/mjpeg", HandleLocalMjpegStreamAsync);
        app.MapGet("/local/v1/webcam/view", HandleLocalHtmlViewer);

        // --- 2nd Monitor + Touch (Authenticated API + Binary Stream WS) ---
        app.MapGet("/api/v1/media/displays", () =>
        {
            var displays = SecondScreenService.ListDisplays();
            return Results.Ok(new
            {
                displays,
                recommendedIndex = displays.Count > 1 ? 1 : 0,
                fullscreenGameRunning = SecondScreenService.IsFullscreenGameRunning()
            });
        });

        app.Map("/ws/display/stream", HandleDisplayStreamWsAsync);
    }

    private async Task HandleWebcamIngestWsAsync(HttpContext ctx)
    {
        if (!ctx.WebSockets.IsWebSocketRequest)
        {
            ctx.Response.StatusCode = StatusCodes.Status400BadRequest;
            return;
        }

        using var socket = await ctx.WebSockets.AcceptWebSocketAsync();
        var token = _webcam.BeginStreamSession();
        var status = _webcam.GetStatus();

        // Notify phone of the active localhost OBS bridge URL
        var helloBytes = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new
        {
            type = "webcam_ready",
            mjpegUrl = status.LocalMjpegUrl,
            viewerUrl = status.LocalViewerUrl,
            obsInstalled = status.ObsInstalled,
            obsVirtualCamInstalled = status.ObsVirtualCamInstalled
        }));
        await socket.SendAsync(helloBytes, WebSocketMessageType.Text, true, ctx.RequestAborted);

        var buffer = new byte[64 * 1024];
        using var frameMs = new MemoryStream(128 * 1024);

        try
        {
            while (socket.State == WebSocketState.Open && !ctx.RequestAborted.IsCancellationRequested)
            {
                frameMs.SetLength(0);
                WebSocketReceiveResult result;
                do
                {
                    result = await socket.ReceiveAsync(buffer, ctx.RequestAborted);
                    if (result.MessageType == WebSocketMessageType.Close) return;
                    if (frameMs.Length + result.Count > PhoneWebcamService.MaxIncomingFrameBytes)
                    {
                        await socket.CloseAsync(WebSocketCloseStatus.MessageTooBig, "Frame too big", CancellationToken.None);
                        return;
                    }
                    frameMs.Write(buffer, 0, result.Count);
                }
                while (!result.EndOfMessage);

                if (result.MessageType == WebSocketMessageType.Binary && frameMs.Length > 0)
                {
                    _webcam.PushFrame(frameMs.ToArray());
                }
            }
        }
        catch
        {
            // Expected on stream stop/disconnect.
        }
        finally
        {
            _webcam.EndStreamSession();
        }
    }

    private async Task HandleLocalMjpegStreamAsync(HttpContext ctx)
    {
        var remoteIp = ctx.Connection.RemoteIpAddress;
        if (remoteIp is null || !IPAddress.IsLoopback(remoteIp))
        {
            ctx.Response.StatusCode = StatusCodes.Status403Forbidden;
            return;
        }

        var token = ctx.Request.Query["token"].FirstOrDefault();
        if (!_webcam.ValidateLocalToken(token))
        {
            ctx.Response.StatusCode = StatusCodes.Status401Unauthorized;
            return;
        }

        ctx.Response.StatusCode = StatusCodes.Status200OK;
        ctx.Response.ContentType = "multipart/x-mixed-replace; boundary=coredeckframe";
        ctx.Response.Headers.CacheControl = "no-store, no-cache, must-revalidate";

        long lastSeq = 0;
        var ct = ctx.RequestAborted;

        while (!ct.IsCancellationRequested)
        {
            var (frame, seq) = await _webcam.WaitForNextFrameAsync(lastSeq, ct);
            if (frame is null) break;
            lastSeq = seq;

            var header = Encoding.ASCII.GetBytes(
                $"--coredeckframe\r\nContent-Type: image/jpeg\r\nContent-Length: {frame.Length}\r\n\r\n");
            await ctx.Response.Body.WriteAsync(header, ct);
            await ctx.Response.Body.WriteAsync(frame, ct);
            await ctx.Response.Body.WriteAsync("\r\n"u8.ToArray(), ct);
            await ctx.Response.Body.FlushAsync(ct);
        }
    }

    private IResult HandleLocalHtmlViewer(HttpContext ctx)
    {
        var remoteIp = ctx.Connection.RemoteIpAddress;
        if (remoteIp is null || !IPAddress.IsLoopback(remoteIp))
        {
            return Results.StatusCode(StatusCodes.Status403Forbidden);
        }

        var token = ctx.Request.Query["token"].FirstOrDefault();
        if (!_webcam.ValidateLocalToken(token))
        {
            return Results.Unauthorized();
        }

        var safeToken = Uri.EscapeDataString(token!);
        var html = $$"""
            <!doctype html>
            <html>
            <head>
              <meta charset="utf-8" />
              <title>CoreDeck Phone Webcam</title>
              <style>
                html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #000; overflow: hidden; }
                img { width: 100%; height: 100%; object-fit: cover; display: block; }
              </style>
            </head>
            <body>
              <img src="/local/v1/webcam/mjpeg?token={{safeToken}}" alt="CoreDeck Phone Webcam" />
            </body>
            </html>
            """;
        return Results.Content(html, "text/html");
    }

    private async Task HandleDisplayStreamWsAsync(HttpContext ctx)
    {
        if (!ctx.WebSockets.IsWebSocketRequest)
        {
            ctx.Response.StatusCode = StatusCodes.Status400BadRequest;
            return;
        }

        var displays = SecondScreenService.ListDisplays();
        int displayIndex = int.TryParse(ctx.Request.Query["display"].FirstOrDefault(), out var dIdx)
            ? dIdx
            : (displays.Count > 1 ? 1 : 0);
        int maxWidth = int.TryParse(ctx.Request.Query["maxWidth"].FirstOrDefault(), out var mw) ? mw : 1280;
        long quality = long.TryParse(ctx.Request.Query["quality"].FirstOrDefault(), out var q) ? q : 70L;
        int fps = int.TryParse(ctx.Request.Query["fps"].FirstOrDefault(), out var f) ? Math.Clamp(f, 5, 24) : 15;
        bool autoPauseOnGame = !string.Equals(ctx.Request.Query["autoPauseGame"].FirstOrDefault(), "false", StringComparison.OrdinalIgnoreCase);

        using var socket = await ctx.WebSockets.AcceptWebSocketAsync();
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ctx.RequestAborted);

        var frameChannel = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(1)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
            SingleWriter = true
        });

        var stateGate = new object();
        ulong lastHash = 0;

        // Capture loop (bounded DropOldest so slow links never lag or eat RAM)
        var captureTask = Task.Run(async () =>
        {
            bool wasPausedForGame = false;
            var frameIntervalMs = Math.Max(40, 1000 / fps);

            while (!linkedCts.Token.IsCancellationRequested && socket.State == WebSocketState.Open)
            {
                if (autoPauseOnGame && SecondScreenService.IsFullscreenGameRunning())
                {
                    if (!wasPausedForGame)
                    {
                        wasPausedForGame = true;
                        await SendTextSafeAsync(socket, JsonSerializer.Serialize(new
                        {
                            type = "display_paused",
                            reason = "fullscreen_game"
                        }), linkedCts.Token);
                    }

                    try { await Task.Delay(1500, linkedCts.Token); } catch { break; }
                    continue;
                }

                if (wasPausedForGame)
                {
                    wasPausedForGame = false;
                    await SendTextSafeAsync(socket, JsonSerializer.Serialize(new { type = "display_resumed" }), linkedCts.Token);
                }

                int currentDisplay;
                int currentWidth;
                long currentQuality;
                lock (stateGate)
                {
                    currentDisplay = displayIndex;
                    currentWidth = maxWidth;
                    currentQuality = quality;
                }

                try
                {
                    var jpeg = SecondScreenService.CaptureDisplayJpeg(currentDisplay, currentWidth, currentQuality, ref lastHash);
                    if (jpeg is not null)
                    {
                        frameChannel.Writer.TryWrite(jpeg);
                    }
                }
                catch
                {
                    // Transient desktop switch (e.g. UAC/Lock screen) ignored cleanly.
                }

                try { await Task.Delay(frameIntervalMs, linkedCts.Token); } catch { break; }
            }

            frameChannel.Writer.TryComplete();
        }, linkedCts.Token);

        // Sender loop (binary JPEG frames -> phone)
        var sendTask = Task.Run(async () =>
        {
            try
            {
                await foreach (var jpeg in frameChannel.Reader.ReadAllAsync(linkedCts.Token))
                {
                    if (socket.State != WebSocketState.Open) break;
                    await socket.SendAsync(jpeg, WebSocketMessageType.Binary, true, linkedCts.Token);
                }
            }
            catch
            {
                // Expected on disconnect.
            }
        }, linkedCts.Token);

        // Receiver loop (touch & display control commands <- phone)
        var recvTask = Task.Run(async () =>
        {
            var buf = new byte[4096];
            try
            {
                while (socket.State == WebSocketState.Open && !linkedCts.Token.IsCancellationRequested)
                {
                    var res = await socket.ReceiveAsync(buf, linkedCts.Token);
                    if (res.MessageType == WebSocketMessageType.Close) break;
                    if (res.MessageType != WebSocketMessageType.Text) continue;

                    var text = Encoding.UTF8.GetString(buf, 0, res.Count);
                    using var doc = JsonDocument.Parse(text);
                    var root = doc.RootElement;
                    if (!root.TryGetProperty("type", out var typeEl)) continue;

                    var type = typeEl.GetString();
                    if (type == "touch")
                    {
                        var action = root.TryGetProperty("action", out var actEl) ? actEl.GetString() ?? "tap" : "tap";
                        var x = root.TryGetProperty("x", out var xEl) ? xEl.GetDouble() : 0.5;
                        var y = root.TryGetProperty("y", out var yEl) ? yEl.GetDouble() : 0.5;
                        var dy = root.TryGetProperty("dy", out var dyEl) ? dyEl.GetInt32() : 0;

                        int curIdx;
                        lock (stateGate) curIdx = displayIndex;
                        _touch.InjectTouch(curIdx, action, x, y, dy);
                    }
                    else if (type == "select_display" && root.TryGetProperty("displayIndex", out var idxEl))
                    {
                        lock (stateGate)
                        {
                            displayIndex = idxEl.GetInt32();
                            lastHash = 0; // Force immediate keyframe on switch
                        }
                    }
                }
            }
            catch
            {
                // Expected on disconnect.
            }
        }, linkedCts.Token);

        await Task.WhenAny(sendTask, recvTask);
        linkedCts.Cancel();
        frameChannel.Writer.TryComplete();
        try { await Task.WhenAll(captureTask, sendTask, recvTask); } catch { }
    }

    private static async Task SendTextSafeAsync(WebSocket socket, string json, CancellationToken ct)
    {
        if (socket.State != WebSocketState.Open) return;
        try
        {
            await socket.SendAsync(Encoding.UTF8.GetBytes(json), WebSocketMessageType.Text, true, ct);
        }
        catch
        {
            // Ignore race on close.
        }
    }
}
