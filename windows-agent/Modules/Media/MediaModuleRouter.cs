using System.Diagnostics;
using System.Net;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using CoreDeck.Agent.Modules.Gamepad;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace CoreDeck.Agent.Modules.Media;

public sealed record AudioRoutingRequest(string? Mode);
public sealed record PhoneMicDeviceRequest(int DeviceNumber);
public sealed record PhoneMicLoopbackRequest(bool Enabled);
public sealed record DisplayModeRequest(string? Mode);
public sealed record GamepadModeRequest(string? Mode);

public sealed class MediaModuleRouter
{
    private readonly PhoneWebcamService _webcam;
    private readonly TouchInputService _touch;
    private readonly AudioStreamService _audioStream;
    private readonly PhoneMicService _phoneMic;
    private readonly LaptopCameraService _laptopCamera;
    private readonly GamepadHostService _gamepad;
    private readonly bool _ownsLaptopCamera;
    private readonly bool _ownsGamepad;
    private readonly object _displayAutoExtendGate = new();
    private int _activeDisplayStreamCount;
    private bool _autoExtendedByActiveStream;

    public LaptopCameraService LaptopCamera => _laptopCamera;
    public GamepadHostService Gamepad => _gamepad;

    /// <summary>
    /// Parses `autoHideCursor` query param on `/ws/display/stream` (defaults to true unless explicitly false/0).
    /// </summary>
    public static bool ParseAutoHideCursorQuery(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return true;
        var clean = raw.Trim().ToLowerInvariant();
        return clean is not ("false" or "0" or "off" or "no");
    }

    public MediaModuleRouter(
        PhoneWebcamService webcam,
        TouchInputService touch,
        AudioStreamService? audioStream = null,
        PhoneMicService? phoneMic = null,
        LaptopCameraService? laptopCamera = null,
        GamepadHostService? gamepad = null)
    {
        _webcam = webcam;
        _touch = touch;
        _audioStream = audioStream ?? new AudioStreamService();
        _phoneMic = phoneMic ?? new PhoneMicService();
        if (laptopCamera is null)
        {
            _laptopCamera = new LaptopCameraService();
            _ownsLaptopCamera = true;
        }
        else
        {
            _laptopCamera = laptopCamera;
            _ownsLaptopCamera = false;
        }
        if (gamepad is null)
        {
            _gamepad = new GamepadHostService();
            _ownsGamepad = true;
        }
        else
        {
            _gamepad = gamepad;
            _ownsGamepad = false;
        }
    }

    public void MapEndpoints(WebApplication app)
    {
        if (_ownsLaptopCamera)
        {
            app.Lifetime.ApplicationStopping.Register(() => _laptopCamera.Dispose());
        }
        if (_ownsGamepad)
        {
            app.Lifetime.ApplicationStopping.Register(() => _gamepad.Dispose());
        }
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

        app.MapPost("/api/v1/media/display-mode", (DisplayModeRequest req) =>
        {
            var (ok, mode, err) = SecondScreenService.SetDisplayProjectionMode(req.Mode);
            return ok
                ? Results.Ok(new { ok = true, mode })
                : Results.BadRequest(new { ok = false, mode, error = err });
        });

        app.Map("/ws/display/stream", HandleDisplayStreamWsAsync);

        // --- Dual-Mode Gamepad Host (ViGEm XInput + Zero-Driver Scancode WASD/120Hz Mouse) ---
        app.MapGet("/api/v1/gamepad/status", () => Results.Ok(_gamepad.GetStatus()));
        app.MapPost("/api/v1/gamepad/mode", (GamepadModeRequest req) => Results.Ok(_gamepad.SetMode(req.Mode)));

        // --- Gaming Companion Status (0% idle CPU, borderless/fullscreen game detection) ---
        app.MapGet("/api/v1/media/gaming-status", () => Results.Ok(GamingCompanionService.GetStatus()));

        // --- Live Laptop Camera Viewer + Photo / Record (0% idle CPU, camera OFF when idle) ---
        app.MapGet("/api/v1/media/pc-camera/status", () => Results.Ok(_laptopCamera.GetStatus()));

        app.MapPost("/api/v1/media/pc-camera/photo", async (CancellationToken ct) =>
            Results.Ok(await _laptopCamera.TakePhotoAsync(ct)));

        app.MapPost("/api/v1/media/pc-camera/record/start", async (CancellationToken ct) =>
            Results.Ok(await _laptopCamera.StartRecordingAsync(ct)));

        app.MapPost("/api/v1/media/pc-camera/record/stop", async () =>
            Results.Ok(await _laptopCamera.StopRecordingAsync()));

        app.Map("/ws/pc-camera/stream", HandlePcCameraStreamWsAsync);

        // --- 3-Mode Audio Routing (PC Only / HP Only / PC + HP) ---
        app.MapGet("/api/v1/media/audio-routing", () => Results.Ok(_audioStream.GetStatus()));

        app.MapPost("/api/v1/media/audio-routing", (AudioRoutingRequest req) =>
        {
            var mode = AudioStreamService.ParseMode(req.Mode);
            var status = _audioStream.SetMode(mode);
            return Results.Ok(status);
        });

        app.Map("/ws/audio", HandleAudioStreamWsAsync);

        // --- Phone-as-Mic (Android Mic -> PC Virtual Cable / Output, low-latency PCM16 16kHz) ---
        app.MapGet("/api/v1/media/mic/status", () => Results.Ok(_phoneMic.GetStatus()));

        app.MapGet("/api/v1/media/mic/diagnostic", () => Results.Ok(_phoneMic.GetLiveDiagnostic()));

        app.MapPost("/api/v1/media/mic/device", (PhoneMicDeviceRequest req) =>
            Results.Ok(_phoneMic.SelectDevice(req.DeviceNumber)));

        app.MapPost("/api/v1/media/mic/loopback", (PhoneMicLoopbackRequest req) =>
            Results.Ok(_phoneMic.SetLoopback(req.Enabled)));

        app.MapPost("/api/v1/media/mic/stop", () =>
        {
            _phoneMic.Stop();
            return Results.Ok(_phoneMic.GetStatus());
        });

        app.Map("/ws/mic/ingest", HandlePhoneMicIngestWsAsync);
    }

    private async Task HandlePcCameraStreamWsAsync(HttpContext ctx)
    {
        if (!ctx.WebSockets.IsWebSocketRequest)
        {
            ctx.Response.StatusCode = StatusCodes.Status400BadRequest;
            return;
        }

        using var socket = await ctx.WebSockets.AcceptWebSocketAsync();
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ctx.RequestAborted);
        var wsSendLock = new SemaphoreSlim(1, 1);

        var initial = _laptopCamera.GetStatus();
        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
        {
            type = "camera_ready",
            streaming = true,
            recording = initial.Recording,
            recordingSeconds = initial.RecordingSeconds,
            lastSavedFile = initial.LastSavedFile,
            cameraName = initial.CameraName,
            available = initial.Available
        }), linkedCts.Token);

        var sendTask = Task.Run(async () =>
        {
            try
            {
                await foreach (var jpeg in _laptopCamera.SubscribeFrames(linkedCts.Token))
                {
                    if (socket.State != WebSocketState.Open) break;
                    await wsSendLock.WaitAsync(linkedCts.Token);
                    try
                    {
                        if (socket.State != WebSocketState.Open) break;
                        await socket.SendAsync(jpeg, WebSocketMessageType.Binary, true, linkedCts.Token);
                    }
                    finally
                    {
                        wsSendLock.Release();
                    }
                }
            }
            catch (OperationCanceledException)
            {
                // Expected on disconnect.
            }
            catch (Exception ex)
            {
                await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                {
                    type = "camera_error",
                    error = ex.Message
                }), CancellationToken.None);
            }
        }, linkedCts.Token);

        var recvTask = Task.Run(async () =>
        {
            var buf = new byte[4096];
            try
            {
                while (socket.State == WebSocketState.Open && !linkedCts.Token.IsCancellationRequested)
                {
                    var res = await socket.ReceiveAsync(buf, linkedCts.Token);
                    if (res.MessageType == WebSocketMessageType.Close) break;
                    if (res.MessageType != WebSocketMessageType.Text || res.Count <= 0) continue;

                    using var doc = JsonDocument.Parse(buf.AsMemory(0, res.Count));
                    if (!doc.RootElement.TryGetProperty("type", out var tEl) || tEl.ValueKind != JsonValueKind.String)
                    {
                        continue;
                    }
                    var cmdType = (tEl.GetString() ?? string.Empty).Trim().ToLowerInvariant();
                    if (cmdType == "photo")
                    {
                        var photoRes = await _laptopCamera.TakePhotoAsync(linkedCts.Token);
                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                        {
                            type = "photo_result",
                            ok = photoRes.Ok,
                            fileName = photoRes.FileName,
                            path = photoRes.Path,
                            sizeBytes = photoRes.SizeBytes,
                            error = photoRes.Error
                        }), linkedCts.Token);
                    }
                    else if (cmdType == "record_start")
                    {
                        var recRes = await _laptopCamera.StartRecordingAsync(linkedCts.Token);
                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                        {
                            type = "record_state",
                            ok = recRes.Ok,
                            recording = recRes.Recording,
                            fileName = recRes.FileName,
                            path = recRes.Path,
                            durationSeconds = recRes.DurationSeconds,
                            error = recRes.Error
                        }), linkedCts.Token);
                    }
                    else if (cmdType == "record_stop")
                    {
                        var stopRes = await _laptopCamera.StopRecordingAsync();
                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                        {
                            type = "record_state",
                            ok = stopRes.Ok,
                            recording = stopRes.Recording,
                            fileName = stopRes.FileName,
                            path = stopRes.Path,
                            sizeBytes = stopRes.SizeBytes,
                            durationSeconds = stopRes.DurationSeconds,
                            error = stopRes.Error
                        }), linkedCts.Token);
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
        try { await Task.WhenAll(sendTask, recvTask); } catch { }
        wsSendLock.Dispose();

        if (socket.State == WebSocketState.Open)
        {
            try { await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "Camera stream closed", CancellationToken.None); }
            catch { }
        }
    }

    private async Task HandlePhoneMicIngestWsAsync(HttpContext ctx)
    {
        if (!ctx.WebSockets.IsWebSocketRequest)
        {
            ctx.Response.StatusCode = StatusCodes.Status400BadRequest;
            return;
        }

        var requestedSampleRate = int.TryParse(ctx.Request.Query["sampleRate"].FirstOrDefault(), out var sr)
            ? sr
            : PhoneMicService.TargetSampleRate;

        using var socket = await ctx.WebSockets.AcceptWebSocketAsync();
        var wsSendLock = new SemaphoreSlim(1, 1);
        var status = _phoneMic.Start(requestedSampleRate);
        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
        {
            type = "mic_ready",
            sampleRate = status.SampleRate,
            channels = status.Channels,
            deviceName = status.SelectedDeviceName,
            vbCableDetected = status.VbCableDetected,
            cableInputDetected = status.CableInputDetected,
            cableOutputDetected = status.CableOutputDetected,
            autoSwitchedDefaultMic = status.AutoSwitchedDefaultMic,
            activeDefaultCaptureDevice = status.ActiveDefaultCaptureDevice,
            previousDefaultCaptureDevice = status.PreviousDefaultCaptureDevice,
            statusMessage = status.StatusMessage,
            loopbackEnabled = status.LoopbackEnabled
        }), ctx.RequestAborted);

        var buf = new byte[16 * 1024];
        using var chunkMs = new MemoryStream(16 * 1024);
        try
        {
            while (socket.State == WebSocketState.Open && !ctx.RequestAborted.IsCancellationRequested)
            {
                chunkMs.SetLength(0);
                WebSocketReceiveResult res;
                do
                {
                    res = await socket.ReceiveAsync(buf, ctx.RequestAborted);
                    if (res.MessageType == WebSocketMessageType.Close) return;
                    if (chunkMs.Length + res.Count > 64 * 1024) break;
                    chunkMs.Write(buf, 0, res.Count);
                }
                while (!res.EndOfMessage);

                if (res.MessageType == WebSocketMessageType.Binary && chunkMs.Length > 0)
                {
                    _phoneMic.FeedPcm16(chunkMs.GetBuffer(), (int)chunkMs.Length);
                }
                else if (res.MessageType == WebSocketMessageType.Text && chunkMs.Length > 0)
                {
                    try
                    {
                        using var doc = JsonDocument.Parse(chunkMs.GetBuffer().AsMemory(0, (int)chunkMs.Length));
                        var root = doc.RootElement;
                        if (root.TryGetProperty("type", out var tEl) &&
                            string.Equals(tEl.GetString(), "set_loopback", StringComparison.OrdinalIgnoreCase) &&
                            root.TryGetProperty("enabled", out var enEl) &&
                            (enEl.ValueKind == JsonValueKind.True || enEl.ValueKind == JsonValueKind.False))
                        {
                            var updated = _phoneMic.SetLoopback(enEl.GetBoolean());
                            await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                            {
                                type = "loopback_updated",
                                loopbackEnabled = updated.LoopbackEnabled,
                                vbCableDetected = updated.VbCableDetected
                            }), ctx.RequestAborted);
                        }
                    }
                    catch { }
                }
            }
        }
        catch { }
        finally
        {
            _phoneMic.Stop();
            wsSendLock.Dispose();
        }
    }

    private async Task HandleAudioStreamWsAsync(HttpContext ctx)
    {
        if (!ctx.WebSockets.IsWebSocketRequest)
        {
            ctx.Response.StatusCode = StatusCodes.Status400BadRequest;
            return;
        }

        var modeParam = ctx.Request.Query["mode"].FirstOrDefault();
        var requestedMode = AudioStreamService.ParseMode(string.IsNullOrWhiteSpace(modeParam) ? "phone" : modeParam);
        var codecParam = ctx.Request.Query["codec"].FirstOrDefault();
        var bitrateParam = int.TryParse(ctx.Request.Query["bitrate"].FirstOrDefault(), out var brKbps) ? brKbps : 96;
        var transportParam = ctx.Request.Query["transport"].FirstOrDefault();

        using var socket = await ctx.WebSockets.AcceptWebSocketAsync();
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ctx.RequestAborted);
        var wsSendLock = new SemaphoreSlim(1, 1);

        var (subId, reader, status) = _audioStream.Subscribe(requestedMode, codecParam, bitrateParam, transportParam);

        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
        {
            type = "audio_config",
            mode = status.Mode,
            sampleRate = status.SampleRate,
            channels = status.Channels,
            encoding = status.Encoding,
            frameMs = status.FrameMs,
            bitrateKbps = status.BitrateKbps,
            streaming = status.Streaming
        }), linkedCts.Token);

        var sendTask = Task.Run(async () =>
        {
            try
            {
                await foreach (var pcmChunk in reader.ReadAllAsync(linkedCts.Token))
                {
                    if (socket.State != WebSocketState.Open) break;
                    await wsSendLock.WaitAsync(linkedCts.Token);
                    try
                    {
                        if (socket.State != WebSocketState.Open) break;
                        await socket.SendAsync(pcmChunk, WebSocketMessageType.Binary, true, linkedCts.Token);
                    }
                    finally
                    {
                        wsSendLock.Release();
                    }
                }
            }
            catch
            {
                // Expected on mode switch to PC Only or disconnect.
            }
        }, linkedCts.Token);

        var recvTask = Task.Run(async () =>
        {
            var buf = new byte[2048];
            try
            {
                while (socket.State == WebSocketState.Open && !linkedCts.Token.IsCancellationRequested)
                {
                    var res = await socket.ReceiveAsync(buf, linkedCts.Token);
                    if (res.MessageType == WebSocketMessageType.Close) break;
                    if (res.MessageType != WebSocketMessageType.Text || res.Count <= 0) continue;

                    using var doc = JsonDocument.Parse(buf.AsMemory(0, res.Count));
                    if (!doc.RootElement.TryGetProperty("type", out var typeEl)) continue;
                    if (string.Equals(typeEl.GetString(), "set_mode", StringComparison.OrdinalIgnoreCase))
                    {
                        var nextModeStr = doc.RootElement.TryGetProperty("mode", out var mEl) ? mEl.GetString() : "pc";
                        var nextMode = AudioStreamService.ParseMode(nextModeStr);
                        var updated = _audioStream.SetMode(nextMode);
                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                        {
                            type = "audio_mode",
                            mode = updated.Mode,
                            streaming = updated.Streaming
                        }), linkedCts.Token);
                        if (nextMode == AudioRoutingMode.PcOnly) break;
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
        _audioStream.Unsubscribe(subId);
        try { await Task.WhenAll(sendTask, recvTask); } catch { }
        wsSendLock.Dispose();

        if (socket.State == WebSocketState.Open)
        {
            try { await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "Audio stopped", CancellationToken.None); }
            catch { }
        }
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

        bool autoExtend = !string.Equals(ctx.Request.Query["autoExtend"].FirstOrDefault(), "false", StringComparison.OrdinalIgnoreCase);
        bool triggeredExtend = false;
        // Cancel any pending 15s reconnect grace timer so 4G/5G/Tailscale blips keep Monitor 2 alive!
        SecondScreenService.CancelPendingInternalRestore();
        var initialDisplays = SecondScreenService.ListDisplays();

        lock (_displayAutoExtendGate)
        {
            _activeDisplayStreamCount++;
            if (autoExtend && initialDisplays.Count <= 1 && !_autoExtendedByActiveStream)
            {
                var (ok, _, _) = SecondScreenService.SetDisplayProjectionMode("extend");
                if (ok)
                {
                    _autoExtendedByActiveStream = true;
                    triggeredExtend = true;
                }
            }
        }

        try
        {
            if (triggeredExtend)
            {
                try { await Task.Delay(450, ctx.RequestAborted); } catch { }
            }

            var displays = SecondScreenService.ListDisplays();
            int displayIndex = int.TryParse(ctx.Request.Query["display"].FirstOrDefault(), out var dIdx)
                ? dIdx
                : (displays.Count > 1 ? 1 : 0);
            int maxWidth = int.TryParse(ctx.Request.Query["maxWidth"].FirstOrDefault(), out var mw) ? mw : 1280;
            long quality = long.TryParse(ctx.Request.Query["quality"].FirstOrDefault(), out var q) ? q : 72L;
            int fps = int.TryParse(ctx.Request.Query["fps"].FirstOrDefault(), out var f) ? Math.Clamp(f, 5, 60) : 30;
            var requestedCodec = (ctx.Request.Query["codec"].FirstOrDefault() ?? "mjpeg").Trim().ToLowerInvariant();
            var requestedGpuMode = (ctx.Request.Query["gpuMode"].FirstOrDefault() ?? "eco").Trim().ToLowerInvariant();
            var transportMode = IntelQsvStreamRunner.NormalizeTransport(ctx.Request.Query["transport"].FirstOrDefault());
            bool isUsbTransport = transportMode == IntelQsvStreamRunner.TransportUsb;
            int bitrateKbps = int.TryParse(ctx.Request.Query["bitrate"].FirstOrDefault(), out var br)
                ? Math.Clamp(br, 1500, 20000)
                : IntelQsvStreamRunner.RecommendBitrateKbps(maxWidth, fps, transportMode);
            bool wantTurboNvenc = requestedGpuMode == "turbo";
            bool wantH264 = requestedCodec == "h264";
            bool preferQsvMjpeg = !wantH264 && (string.Equals(ctx.Request.Query["engine"].FirstOrDefault(), "qsv", StringComparison.OrdinalIgnoreCase) || fps >= 45);
            bool autoPauseOnGame = !string.Equals(ctx.Request.Query["autoPauseGame"].FirstOrDefault(), "false", StringComparison.OrdinalIgnoreCase);
            bool initialAutoHideCursor = ParseAutoHideCursorQuery(ctx.Request.Query["autoHideCursor"].FirstOrDefault());

            using var socket = await ctx.WebSockets.AcceptWebSocketAsync();
            using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ctx.RequestAborted);
            using var h264Queue = IntelQsvStreamRunner.LowLatencyH264FrameQueue.CreateForTransport(transportMode, fps);
            var perfTracker = new IntelQsvStreamRunner.StreamPerfTracker();
            var autoHideCursor = new MonitorAutoHideCursorController(enabled: initialAutoHideCursor);
            var wsSendLock = new SemaphoreSlim(1, 1);

            // Moonlight-style LAN UDP + XOR FEC transport for H.264 video only (never on USB/loopback).
            // WS TCP streams immediately from frame #1; switches seamlessly to UDP once phone sends "UDPH" punch.
            UdpVideoTransport? udpTransport = null;
            if (UdpVideoTransport.ShouldOfferUdpVideo(wantH264, isUsbTransport, ctx.Connection.RemoteIpAddress))
            {
                try
                {
                    udpTransport = new UdpVideoTransport();
                    var activeUdp = udpTransport;
                    perfTracker.SetVideoTransport(UdpVideoTransport.TransportWsTcp, null, "udp_handshake_pending");

                    activeUdp.ClientActivated += ep =>
                    {
                        _ = ep;
                        perfTracker.SetVideoTransport(UdpVideoTransport.TransportUdpFec, activeUdp.LocalPort, null);
                        IntelQsvStreamRunner.StreamPerfTracker.AppendTransportEventLog(
                            UdpVideoTransport.TransportUdpFec, activeUdp.LocalPort, null);
                        _ = SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                        {
                            type = "display_udp_active",
                            videoTransport = UdpVideoTransport.TransportUdpFec,
                            udpPort = activeUdp.LocalPort
                        }), linkedCts.Token);
                    };

                    activeUdp.FallbackTriggered += reason =>
                    {
                        perfTracker.SetVideoTransport(UdpVideoTransport.TransportWsTcp, null, reason);
                        IntelQsvStreamRunner.StreamPerfTracker.AppendTransportEventLog(
                            UdpVideoTransport.TransportWsTcp, null, reason);
                        _ = SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                        {
                            type = "display_udp_fallback",
                            videoTransport = UdpVideoTransport.TransportWsTcp,
                            reason
                        }), linkedCts.Token);
                    };

                    activeUdp.StartListening(linkedCts.Token);

                    // Atomically latch explicit udp_timeout fallback if client never completes UDPH punch within 2.5s.
                    // FallbackTriggered handles perfTracker update, transport log, and display_udp_fallback notification once.
                    _ = Task.Run(async () =>
                    {
                        try
                        {
                            await Task.Delay(2500, linkedCts.Token);
                            activeUdp.TryFallbackToTcpIfInactive(UdpVideoTransport.ReasonUdpTimeout);
                        }
                        catch { }
                    }, linkedCts.Token);

                    await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                    {
                        type = "display_udp_offer",
                        udpPort = activeUdp.LocalPort,
                        sessionToken = activeUdp.SessionToken,
                        mtuPayload = UdpVideoTransport.MaxShardPayload,
                        fec = "xor",
                        udpPing = true
                    }), linkedCts.Token);
                }
                catch
                {
                    try { udpTransport?.Dispose(); } catch { }
                    udpTransport = null;
                    perfTracker.SetVideoTransport(
                        UdpVideoTransport.TransportWsTcp, null, UdpVideoTransport.ReasonUdpBindFailed);
                    IntelQsvStreamRunner.StreamPerfTracker.AppendTransportEventLog(
                        UdpVideoTransport.TransportWsTcp, null, UdpVideoTransport.ReasonUdpBindFailed);
                    await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                    {
                        type = "display_udp_fallback",
                        videoTransport = UdpVideoTransport.TransportWsTcp,
                        reason = UdpVideoTransport.ReasonUdpBindFailed
                    }), linkedCts.Token);
                }
            }
            else
            {
                var notOfferedReason = UdpVideoTransport.ResolveUdpNotOfferedReason(
                    wantH264, isUsbTransport, ctx.Connection.RemoteIpAddress);
                perfTracker.SetVideoTransport(UdpVideoTransport.TransportWsTcp, null, notOfferedReason);
                IntelQsvStreamRunner.StreamPerfTracker.AppendTransportEventLog(
                    UdpVideoTransport.TransportWsTcp, null, notOfferedReason);
            }

        var mjpegChannel = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(1)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
            SingleWriter = false
        });

            var stateGate = new object();
            var displaySwitchCts = new CancellationTokenSource();
            ulong lastHash = 0;

            // Dedicated 4-byte dual-motor rumble feedback channel (non-blocking from ViGEm callback)
            var rumbleChannel = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(2)
            {
                FullMode = BoundedChannelFullMode.DropOldest,
                SingleReader = true,
                SingleWriter = false
            });
            void OnRumblePacket(byte[] packet)
            {
                if (packet.Length == GamepadState.RumblePacketLength)
                {
                    rumbleChannel.Writer.TryWrite(packet);
                }
            }
            _gamepad.EnsureConnectedIfXInput();
            _gamepad.RumblePacketReady += OnRumblePacket;

            var sendRumbleTask = Task.Run(async () =>
            {
                try
                {
                    await foreach (var rumble in rumbleChannel.Reader.ReadAllAsync(linkedCts.Token))
                    {
                        await wsSendLock.WaitAsync(linkedCts.Token);
                        try
                        {
                            if (socket.State != WebSocketState.Open) break;
                            await socket.SendAsync(rumble, WebSocketMessageType.Binary, true, linkedCts.Token);
                        }
                        finally
                        {
                            wsSendLock.Release();
                        }
                    }
                }
                catch { }
            }, linkedCts.Token);

        // Capture loop:
        //   - codec=h264 -> Intel UHD QuickSync h264_qsv (BT.709 Limited/TV Range, ddagrab -> gdigrab fallback)
        //   - codec=mjpeg -> Intel QSV mjpeg_qsv (60 FPS) or lightweight GDI + native cursor (30 FPS)
        var captureTask = Task.Run(async () =>
        {
            bool wasPausedForGame = false;
            bool ffmpegOk = IntelQsvStreamRunner.IsFfmpegAvailable();
            bool h264Allowed = wantH264 && ffmpegOk;
            bool qsvMjpegAllowed = preferQsvMjpeg && ffmpegOk;

            while (!linkedCts.Token.IsCancellationRequested && socket.State == WebSocketState.Open)
            {
                if (autoPauseOnGame && SecondScreenService.IsFullscreenGameRunning())
                {
                    if (!wasPausedForGame)
                    {
                        wasPausedForGame = true;
                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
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
                    await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new { type = "display_resumed" }), linkedCts.Token);
                }

                int currentDisplay;
                int currentWidth;
                int currentFps;
                int currentBitrate;
                long currentQuality;
                CancellationToken switchToken;
                lock (stateGate)
                {
                    currentDisplay = displayIndex;
                    currentWidth = maxWidth;
                    currentFps = fps;
                    currentBitrate = bitrateKbps;
                    currentQuality = quality;
                    switchToken = displaySwitchCts.Token;
                }

                var currentDisplays = SecondScreenService.ListDisplays();
                if (currentDisplays.Count == 0)
                {
                    try { await Task.Delay(500, linkedCts.Token); } catch { break; }
                    continue;
                }

                var safeIdx = Math.Clamp(currentDisplay, 0, currentDisplays.Count - 1);
                var targetDisplay = currentDisplays[safeIdx];
                var bounds = new System.Drawing.Rectangle(
                    targetDisplay.Left, targetDisplay.Top, targetDisplay.Width, targetDisplay.Height);

                var intelDiscovery = (h264Allowed || qsvMjpegAllowed)
                    ? IntelQsvStreamRunner.DiscoverIntelAdapter(bounds)
                    : new IntelQsvStreamRunner.IntelDxgiDiscovery(null, null);

                if (h264Allowed && (intelDiscovery.IntelAdapterIndex.HasValue || (wantTurboNvenc && intelDiscovery.HasNvidiaGpu)))
                {
                    var outW = Math.Min(targetDisplay.Width, Math.Clamp(currentWidth, 640, 1920));
                    if (outW % 2 != 0) outW--;
                    var outH = (int)Math.Round(targetDisplay.Height * ((double)outW / Math.Max(1, targetDisplay.Width)));
                    if (outH % 2 != 0) outH--;

                    var hasDdaOut = (intelDiscovery.IntelDdaOutputIndex ?? intelDiscovery.MatchedOutputIndex).HasValue;
                    var engineName = (wantTurboNvenc && intelDiscovery.HasNvidiaGpu && hasDdaOut)
                        ? "ddagrab_h264_nvenc"
                        : (hasDdaOut ? "ddagrab_h264_qsv" : "gdigrab_h264_qsv");
                    perfTracker.SetEngine(engineName);

                    var profile = IntelQsvStreamRunner.ResolveEncodingProfile(
                        currentFps, currentBitrate, transportMode, wantTurboNvenc, targetWidth: outW);
                    h264Queue.ResetForStreamTransition();

                    await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                    {
                        type = "display_info",
                        displayIndex = safeIdx,
                        width = targetDisplay.Width,
                        height = targetDisplay.Height,
                        streamWidth = outW,
                        streamHeight = outH,
                        fps = profile.Fps,
                        bitrateKbps = profile.BitrateKbps,
                        transport = transportMode,
                        gpuMode = wantTurboNvenc ? "turbo" : "eco",
                        codec = "h264",
                        colorRange = "tv",
                        colorStandard = "bt709",
                        engine = engineName
                    }), linkedCts.Token);

                    using var runCts = CancellationTokenSource.CreateLinkedTokenSource(linkedCts.Token, switchToken);
                    Task? gameWatcher = StartGameWatcherIfNeeded(autoPauseOnGame, runCts);

                    var (ok, _) = await IntelQsvStreamRunner.RunIntelQsvH264StreamAsync(
                        bounds,
                        currentWidth,
                        currentFps,
                        currentBitrate,
                        intelDiscovery,
                        h264Queue,
                        perfTracker,
                        runCts.Token,
                        turboNvenc: wantTurboNvenc,
                        transport: transportMode,
                        gamingActive: GamingCompanionService.IsGameActive());

                    runCts.Cancel();
                    if (gameWatcher is not null) { try { await gameWatcher; } catch { } }

                    if (linkedCts.Token.IsCancellationRequested) break;
                    if (switchToken.IsCancellationRequested) continue;
                    if (autoPauseOnGame && SecondScreenService.IsFullscreenGameRunning()) continue;

                    if (!ok)
                    {
                        // H.264 QSV unavailable -> safely fall back to JPEG stream
                        h264Allowed = false;
                    }
                    continue;
                }

                // Notify client of exact source monitor resolution & JPEG engine
                var jpegEngine = (qsvMjpegAllowed && intelDiscovery.IntelAdapterIndex.HasValue) ? "intel_qsv" : "gdi_cursor";
                perfTracker.SetEngine(jpegEngine);
                await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                {
                    type = "display_info",
                    displayIndex = safeIdx,
                    width = targetDisplay.Width,
                    height = targetDisplay.Height,
                    fps,
                    codec = "mjpeg",
                    engine = jpegEngine
                }), linkedCts.Token);

                if (qsvMjpegAllowed && intelDiscovery.IntelAdapterIndex.HasValue)
                {
                    using var runCts = CancellationTokenSource.CreateLinkedTokenSource(linkedCts.Token, switchToken);
                    Task? gameWatcher = StartGameWatcherIfNeeded(autoPauseOnGame, runCts);

                    var ok = await IntelQsvStreamRunner.RunIntelQsvStreamAsync(
                        bounds,
                        currentWidth,
                        (int)currentQuality,
                        fps,
                        intelDiscovery.IntelAdapterIndex.Value,
                        mjpegChannel.Writer,
                        runCts.Token);

                    runCts.Cancel();
                    if (gameWatcher is not null) { try { await gameWatcher; } catch { } }

                    if (linkedCts.Token.IsCancellationRequested) break;
                    if (switchToken.IsCancellationRequested) continue;
                    if (autoPauseOnGame && SecondScreenService.IsFullscreenGameRunning()) continue;

                    if (!ok)
                    {
                        qsvMjpegAllowed = false;
                    }
                    continue;
                }

                // Lightweight GDI + native cursor overlay loop
                var frameIntervalMs = Math.Max(16, 1000 / Math.Clamp(fps, 5, 60));
                while (!linkedCts.Token.IsCancellationRequested &&
                       !switchToken.IsCancellationRequested &&
                       socket.State == WebSocketState.Open)
                {
                    if (autoPauseOnGame && SecondScreenService.IsFullscreenGameRunning()) break;

                    try
                    {
                        var jpeg = SecondScreenService.CaptureDisplayJpeg(safeIdx, currentWidth, currentQuality, ref lastHash);
                        if (jpeg is not null)
                        {
                            mjpegChannel.Writer.TryWrite(jpeg);
                        }
                    }
                    catch
                    {
                        // Transient desktop switch ignored cleanly.
                    }

                    try { await Task.Delay(frameIntervalMs, linkedCts.Token); } catch { break; }
                }
            }

            h264Queue.Complete();
            mjpegChannel.Writer.TryComplete();
        }, linkedCts.Token);

        // Sender loop for H.264 Access Units (with drop-to-latest staleness guard & per-frame timing)
        var sendH264Task = Task.Run(async () =>
        {
            try
            {
                while (!linkedCts.Token.IsCancellationRequested && socket.State == WebSocketState.Open)
                {
                    var packet = await h264Queue.DequeueAsync(linkedCts.Token);
                    if (!packet.HasValue) break;

                    var nowTicks = Stopwatch.GetTimestamp();
                    var queueWaitMs = Stopwatch.GetElapsedTime(packet.Value.EnqueuedTicks, nowTicks).TotalMilliseconds;

                    // If a non-keyframe waited too long in queue, discard and resync cleanly on next IDR.
                    // Proportional LAN/USB threshold matches LowLatencyH264FrameQueue so 2.4 GHz micro-bursts
                    // absorb cleanly without triggering 30-75 frame GOP drop storms.
                    int activeFps;
                    lock (stateGate) activeFps = fps;
                    var maxAllowedQueueMs = IntelQsvStreamRunner.LowLatencyH264FrameQueue.ResolveSendStalenessDropMs(
                        transportMode, activeFps);
                    if (!packet.Value.IsKeyFrame && queueWaitMs > maxAllowedQueueMs)
                    {
                        var dropped = 1 + h264Queue.DropToNextKeyFrame();
                        perfTracker.RecordSent(queueWaitMs, 0, dropped);
                        continue;
                    }

                    var sendStart = Stopwatch.GetTimestamp();
                    bool sentViaUdp = false;
                    if (udpTransport is not null && udpTransport.IsActive)
                    {
                        sentViaUdp = await udpTransport.TrySendFrameAsync(
                            packet.Value.Data, packet.Value.IsKeyFrame, linkedCts.Token);
                    }

                    if (!sentViaUdp)
                    {
                        await wsSendLock.WaitAsync(linkedCts.Token);
                        try
                        {
                            if (socket.State != WebSocketState.Open) break;
                            await socket.SendAsync(packet.Value.Data, WebSocketMessageType.Binary, true, linkedCts.Token);
                        }
                        finally
                        {
                            wsSendLock.Release();
                        }
                    }

                    var sendMs = Stopwatch.GetElapsedTime(sendStart).TotalMilliseconds;
                    perfTracker.RecordSent(queueWaitMs, sendMs);

                    var perfSnap = perfTracker.TryFlushWindow(2.5);
                    if (perfSnap is not null)
                    {
                        IntelQsvStreamRunner.StreamPerfTracker.AppendPerfLog(perfSnap);
                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                        {
                            type = "stream_stats",
                            engine = perfSnap.Engine,
                            videoTransport = perfSnap.VideoTransport,
                            udpPort = perfSnap.UdpPort,
                            transportReason = perfSnap.TransportReason,
                            avgCaptureMs = perfSnap.AvgCaptureIntervalMs,
                            avgQueueMs = perfSnap.AvgQueueWaitMs,
                            avgSendMs = perfSnap.AvgSendMs,
                            avgFrameKb = perfSnap.AvgFrameKb,
                            sentFrames = perfSnap.SentFrames,
                            droppedFrames = perfSnap.DroppedFrames
                        }), linkedCts.Token);
                    }
                }
            }
            catch
            {
                // Expected on disconnect.
            }
        }, linkedCts.Token);

        // Sender loop for MJPEG fallback frames
        var sendMjpegTask = Task.Run(async () =>
        {
            try
            {
                await foreach (var jpeg in mjpegChannel.Reader.ReadAllAsync(linkedCts.Token))
                {
                    await wsSendLock.WaitAsync(linkedCts.Token);
                    try
                    {
                        if (socket.State != WebSocketState.Open) break;
                        await socket.SendAsync(jpeg, WebSocketMessageType.Binary, true, linkedCts.Token);
                    }
                    finally
                    {
                        wsSendLock.Release();
                    }
                }
            }
            catch
            {
                // Expected on disconnect.
            }
        }, linkedCts.Token);

        // Lightweight auto-hide cursor + gamepad watchdog task (strictly D3cold-safe,
        // automatically pauses cursor polling during Gaming Companion Mode!).
        var autoHideTask = Task.Run(async () =>
        {
            using var timer = new PeriodicTimer(TimeSpan.FromMilliseconds(500));
            try
            {
                while (await timer.WaitForNextTickAsync(linkedCts.Token))
                {
                    _gamepad.CheckWatchdog();
                    _gamepad.CheckDisconnectGrace();
                    if (!autoHideCursor.Enabled) continue;
                    if (GamingCompanionService.ShouldSuppressBackgroundPolling()) continue;
                    int curIdx;
                    lock (stateGate) curIdx = displayIndex;
                    var curDisplays = SecondScreenService.ListDisplays();
                    if (curDisplays.Count == 0) continue;
                    var safe = Math.Clamp(curIdx, 0, curDisplays.Count - 1);
                    var d = curDisplays[safe];
                    var rect = new System.Drawing.Rectangle(d.Left, d.Top, d.Width, d.Height);
                    autoHideCursor.Tick(rect);
                }
            }
            catch (OperationCanceledException) { }
            catch { }
        }, linkedCts.Token);

        // Receiver loop (touch & display control commands <- phone)
        var recvTask = Task.Run(async () =>
        {
            var buf = new byte[8192];
            using var msgMs = new MemoryStream(8192);
            CancellationTokenSource? tapCursorCheckCts = null;
            try
            {
                while (socket.State == WebSocketState.Open && !linkedCts.Token.IsCancellationRequested)
                {
                    msgMs.SetLength(0);
                    WebSocketReceiveResult res;
                    do
                    {
                        res = await socket.ReceiveAsync(buf, linkedCts.Token);
                        if (res.MessageType == WebSocketMessageType.Close) return;
                        if (msgMs.Length + res.Count > 64 * 1024) break;
                        msgMs.Write(buf, 0, res.Count);
                    }
                    while (!res.EndOfMessage);

                    if (res.MessageType == WebSocketMessageType.Binary && msgMs.Length > 0)
                    {
                        DispatchDisplayBinaryPacket(msgMs.GetBuffer(), (int)msgMs.Length);
                        continue;
                    }

                    if (res.MessageType != WebSocketMessageType.Text || msgMs.Length == 0) continue;

                    var text = Encoding.UTF8.GetString(msgMs.GetBuffer(), 0, (int)msgMs.Length);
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
                        var dx = root.TryGetProperty("dx", out var dxEl) ? dxEl.GetInt32() : 0;

                        int curIdx;
                        lock (stateGate) curIdx = displayIndex;
                        _touch.InjectTouch(curIdx, action, x, y, dy, dx);
                        autoHideCursor.RecordRemoteActivity();

                        // Event-driven text input detection ~100ms after tap/mouse-up:
                        // 1) Win32 GetCursorInfo (IDC_IBEAM), 2) Windows UI Automation (Edit/Document/ComboBox),
                        // 3) Win32 GetGUIThreadInfo caret fallback. Zero polling, zero hooks, zero GPU wake.
                        if (TextInputDetector.ShouldCheckAfterTouchAction(action))
                        {
                            try { tapCursorCheckCts?.Cancel(); tapCursorCheckCts?.Dispose(); } catch { }
                            tapCursorCheckCts = CancellationTokenSource.CreateLinkedTokenSource(linkedCts.Token);
                            var checkToken = tapCursorCheckCts.Token;

                            _ = Task.Run(async () =>
                            {
                                try
                                {
                                    var detection = await TextInputDetector.DetectTextInputAsync(checkToken);
                                    if (detection.IsTextInput && !checkToken.IsCancellationRequested)
                                    {
                                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                                        {
                                            type = "cursor_input",
                                            cursor = detection.Source == "ibeam" ? "ibeam" : "text_input",
                                            source = detection.Source,
                                            showKeyboard = true
                                        }), checkToken);
                                    }
                                }
                                catch
                                {
                                    // Expected on rapid follow-up taps or disconnect.
                                }
                            }, checkToken);
                        }
                    }
                    else if (type == "cursor")
                    {
                        var action = root.TryGetProperty("action", out var actEl) ? actEl.GetString() ?? "move" : "move";
                        var dx = root.TryGetProperty("dx", out var dxEl) ? dxEl.GetInt32() : 0;
                        var dy = root.TryGetProperty("dy", out var dyEl) ? dyEl.GetInt32() : 0;
                        _touch.InjectRelativeCursor(action, dx, dy);
                        autoHideCursor.RecordRemoteActivity();

                        if (TextInputDetector.ShouldCheckAfterTouchAction(action))
                        {
                            try { tapCursorCheckCts?.Cancel(); tapCursorCheckCts?.Dispose(); } catch { }
                            tapCursorCheckCts = CancellationTokenSource.CreateLinkedTokenSource(linkedCts.Token);
                            var checkToken = tapCursorCheckCts.Token;

                            _ = Task.Run(async () =>
                            {
                                try
                                {
                                    var detection = await TextInputDetector.DetectTextInputAsync(checkToken);
                                    if (detection.IsTextInput && !checkToken.IsCancellationRequested)
                                    {
                                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                                        {
                                            type = "cursor_input",
                                            cursor = detection.Source == "ibeam" ? "ibeam" : "text_input",
                                            source = detection.Source,
                                            showKeyboard = true
                                        }), checkToken);
                                    }
                                }
                                catch { }
                            }, checkToken);
                        }
                    }
                    else if (type == "select_display" && root.TryGetProperty("displayIndex", out var idxEl))
                    {
                        CancellationTokenSource oldCts;
                        lock (stateGate)
                        {
                            displayIndex = idxEl.GetInt32();
                            lastHash = 0; // Force immediate keyframe on switch
                            oldCts = displaySwitchCts;
                            displaySwitchCts = new CancellationTokenSource();
                        }
                        h264Queue.ResetForStreamTransition();
                        try { oldCts.Cancel(); oldCts.Dispose(); } catch { }
                    }
                    else if (type == "set_auto_hide_cursor" &&
                             root.TryGetProperty("enabled", out var ahEl) &&
                             (ahEl.ValueKind == JsonValueKind.True || ahEl.ValueKind == JsonValueKind.False))
                    {
                        var enabled = ahEl.GetBoolean();
                        autoHideCursor.SetEnabled(enabled);
                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                        {
                            type = "auto_hide_cursor_updated",
                            enabled
                        }), linkedCts.Token);
                    }
                    else if (type == "set_gamepad_mode" && root.TryGetProperty("mode", out var gpModeEl))
                    {
                        var gpStatus = _gamepad.SetMode(gpModeEl.GetString());
                        await SendTextSafeAsync(socket, wsSendLock, JsonSerializer.Serialize(new
                        {
                            type = "gamepad_status",
                            vigemInstalled = gpStatus.VigemInstalled,
                            activeMode = gpStatus.ActiveMode,
                            effectiveMode = gpStatus.EffectiveMode,
                            isElevated = gpStatus.IsElevated,
                            connected = gpStatus.Connected,
                            rumbleSupported = gpStatus.RumbleSupported
                        }), linkedCts.Token);
                    }
                    else if (type == "client_rtt" || type == "udp_rtt")
                    {
                        // Auto dynamic RTT step-down is permanently disabled:
                        // strictly lock resolution/FPS/bitrate to user's selection and never restart FFmpeg on ping spikes.
                    }
                    else if (type == "udp_fallback_tcp")
                    {
                        var reason = root.TryGetProperty("reason", out var reasonEl) && reasonEl.ValueKind == JsonValueKind.String
                            ? reasonEl.GetString()
                            : null;
                        udpTransport?.FallbackToTcp(string.IsNullOrWhiteSpace(reason)
                            ? UdpVideoTransport.ReasonUdpFallbackTcp
                            : reason);
                    }
                    else if (type == "request_idr")
                    {
                        // On-demand IDR / keyframe recovery requested by Android after a hard frame-drop:
                        // immediately purge stale P-frames so the very next IDR streams with zero queue delay.
                        var dropped = h264Queue.DropToNextKeyFrame();
                        if (dropped > 0)
                        {
                            perfTracker.RecordSent(0, 0, dropped);
                        }
                        lock (stateGate)
                        {
                            lastHash = 0; // Also force immediate MJPEG frame if in fallback mode
                        }
                    }
                }
            }
            catch
            {
                // Expected on disconnect.
            }
            finally
            {
                try { tapCursorCheckCts?.Cancel(); tapCursorCheckCts?.Dispose(); } catch { }
            }
        }, linkedCts.Token);

            await Task.WhenAny(sendH264Task, sendMjpegTask, recvTask);
            linkedCts.Cancel();
            _gamepad.RumblePacketReady -= OnRumblePacket;
            _gamepad.ScheduleDisconnectWithGrace();
            rumbleChannel.Writer.TryComplete();
            h264Queue.Complete();
            mjpegChannel.Writer.TryComplete();
            try { await Task.WhenAll(captureTask, sendH264Task, sendMjpegTask, sendRumbleTask, recvTask, autoHideTask); } catch { }
            try { udpTransport?.Dispose(); } catch { }
            try { displaySwitchCts.Dispose(); } catch { }
            wsSendLock.Dispose();
        }
        finally
        {
            bool lastStreamEnded = false;
            bool wasAutoExtended = false;
            lock (_displayAutoExtendGate)
            {
                _activeDisplayStreamCount = Math.Max(0, _activeDisplayStreamCount - 1);
                if (_activeDisplayStreamCount == 0)
                {
                    lastStreamEnded = true;
                    wasAutoExtended = _autoExtendedByActiveStream;
                    _autoExtendedByActiveStream = false;
                }
            }
            if (lastStreamEnded)
            {
                // 15s reconnect grace timer so 4G/5G/Tailscale signal blips don't close Monitor 2 immediately
                _ = SecondScreenService.ScheduleRestoreInternalWithGrace(wasAutoExtended);
            }
        }
    }

    private void DispatchDisplayBinaryPacket(byte[] buffer, int length)
    {
        var binSpan = buffer.AsSpan(0, length);
        if ((binSpan.Length == GamepadState.PacketLength && binSpan[0] == GamepadState.PacketMagic) ||
            (binSpan.Length == GamepadState.DirectInputPacketLength && binSpan[0] == GamepadState.DirectInputPacketMagic))
        {
            _gamepad.HandleBinaryPacket(binSpan);
        }
        else if (binSpan.Length == GamepadState.GyroMousePacketLength && binSpan[0] == GamepadState.GyroMousePacketMagic)
        {
            if (GamepadState.TryParseGyroMousePacket(binSpan, out var gdx, out var gdy))
            {
                _touch.InjectRelativeCursor("move", gdx, gdy);
            }
        }
    }

    private static Task? StartGameWatcherIfNeeded(bool autoPauseOnGame, CancellationTokenSource runCts)
    {
        if (!autoPauseOnGame) return null;
        return Task.Run(async () =>
        {
            while (!runCts.Token.IsCancellationRequested)
            {
                try { await Task.Delay(1500, runCts.Token); } catch { break; }
                if (SecondScreenService.IsFullscreenGameRunning())
                {
                    runCts.Cancel();
                    break;
                }
            }
        }, runCts.Token);
    }

    private static async Task SendTextSafeAsync(WebSocket socket, SemaphoreSlim sendLock, string json, CancellationToken ct)
    {
        if (socket.State != WebSocketState.Open) return;
        try
        {
            await sendLock.WaitAsync(ct);
            try
            {
                if (socket.State != WebSocketState.Open) return;
                await socket.SendAsync(Encoding.UTF8.GetBytes(json), WebSocketMessageType.Text, true, ct);
            }
            finally
            {
                sendLock.Release();
            }
        }
        catch
        {
            // Ignore race on close.
        }
    }
}
