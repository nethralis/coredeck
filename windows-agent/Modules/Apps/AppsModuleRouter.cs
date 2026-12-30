using System.Net;
using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Modules.Deck;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace CoreDeck.Agent.Modules.Apps;

public sealed record RefrytJumpRequest(int Index);
public sealed record RefrytControlRequest(string? Action, bool? Shuffle = null, string? Repeat = null);
public sealed record RefrytSeekRequest(double? PositionSec = null, double? DeltaSec = null);
public sealed record RefrytVolumeRequest(int? VolumePercent = null, bool? Mute = null, bool ToggleMute = false);
public sealed record RefrytPlayTrackRequest(string? VideoId = null, string? Title = null, string? Artist = null);
public sealed record TaskKillRequest(int Pid);
public sealed record ObsActionRequest(string? Action);
public sealed record BrowserCommandRequest(string? Command, JsonElement? Payload = null);
public sealed record BrowserSummarizeRequest(int? TabId = null);
public sealed record WhatsAppSendRequest(string? Text, bool Confirmed = false);

public sealed class AppsModuleRouter : IDisposable
{
    private readonly RefrytService _refryt;
    private readonly TaskManagerService _tasks;
    private readonly ObsControlService _obs;
    private readonly BrowserBridgeService _browser;
    private readonly InputService _input;
    private readonly NaraAssistantService _nara;

    public AppsModuleRouter(
        RefrytService refryt,
        TaskManagerService tasks,
        ObsControlService obs,
        BrowserBridgeService browser,
        InputService input,
        NaraAssistantService nara)
    {
        _refryt = refryt;
        _tasks = tasks;
        _obs = obs;
        _browser = browser;
        _input = input;
        _nara = nara;
    }

    public void AttachApiHost(LocalApiHost apiHost)
    {
        _refryt.AttachApiHost(apiHost);
    }

    public void StartWatchers()
    {
        _refryt.StartWatching();
    }

    public void MapEndpoints(WebApplication app)
    {
        // --- Refryt Music Companion (WinRT SMTC + WASAPI Per-App + FileSystemWatcher) ---
        app.MapGet("/api/v1/apps/refryt", async (CancellationToken ct) =>
            Results.Ok(await _refryt.GetSnapshotAsync(ct)));

        app.MapPost("/api/v1/apps/refryt/jump", async (RefrytJumpRequest req, CancellationToken ct) =>
        {
            var res = await _refryt.JumpToQueueIndexAsync(req.Index, ct);
            return Results.Ok(new { ok = res.Ok, message = res.Message, isRunning = res.IsRunning });
        });

        app.MapPost("/api/v1/apps/refryt/control", async (RefrytControlRequest req, CancellationToken ct) =>
        {
            var act = (req.Action ?? string.Empty).Trim().ToLowerInvariant();
            var res = await _refryt.ControlAsync(act, req.Shuffle, req.Repeat, ct);
            return Results.Ok(new
            {
                ok = res.Ok,
                action = act,
                message = res.Message,
                isRunning = res.IsRunning,
                volumePercent = res.VolumePercent,
                muted = res.Muted
            });
        });

        app.MapPost("/api/v1/apps/refryt/seek", async (RefrytSeekRequest req, CancellationToken ct) =>
        {
            var res = await _refryt.SeekAsync(req.PositionSec, req.DeltaSec, ct);
            return Results.Ok(new
            {
                ok = res.Ok,
                message = res.Message,
                positionSec = res.PositionSec,
                fallbackUsed = res.FallbackUsed,
                isRunning = res.IsRunning
            });
        });

        app.MapPost("/api/v1/apps/refryt/volume", async (RefrytVolumeRequest req, CancellationToken ct) =>
        {
            var res = await _refryt.SetVolumeAsync(req.VolumePercent, req.Mute, req.ToggleMute, ct);
            return Results.Ok(new
            {
                ok = res.Ok,
                message = res.Message,
                volumePercent = res.VolumePercent,
                muted = res.Muted,
                isRunning = res.IsRunning
            });
        });

        app.MapPost("/api/v1/apps/refryt/play-track", async (RefrytPlayTrackRequest req, CancellationToken ct) =>
        {
            var res = await _refryt.PlayTrackAsync(req.VideoId, req.Title, req.Artist, ct);
            return Results.Ok(new { ok = res.Ok, message = res.Message, isRunning = res.IsRunning });
        });

        app.MapPost("/api/v1/apps/refryt/launch", async (CancellationToken ct) =>
        {
            var res = await _refryt.LaunchAsync(ct);
            return Results.Ok(new { ok = res.Ok, message = res.Message, isRunning = res.IsRunning });
        });

        app.MapPost("/api/v1/apps/refryt/close", async (CancellationToken ct) =>
        {
            var res = await _refryt.CloseAsync(ct);
            return Results.Ok(new { ok = res.Ok, message = res.Message, isRunning = res.IsRunning });
        });

        // --- Safe Task Manager ---
        app.MapGet("/api/v1/apps/tasks", (string? q, int? max) =>
        {
            var list = _tasks.ListTopProcesses(max ?? 35, q);
            return Results.Ok(new
            {
                processes = list,
                notRespondingCount = list.Count(p => p.NotResponding)
            });
        });

        app.MapPost("/api/v1/apps/tasks/kill", (TaskKillRequest req) =>
        {
            var (ok, msg) = _tasks.ForceCloseProcess(req.Pid);
            return ok
                ? Results.Ok(new { ok = true, message = msg })
                : Results.BadRequest(new { ok = false, message = msg });
        });

        // --- OBS Studio Control ---
        app.MapGet("/api/v1/apps/obs/status", async (CancellationToken ct) =>
        {
            var st = await _obs.GetStatusAsync(ct);
            return Results.Ok(st);
        });

        app.MapPost("/api/v1/apps/obs/action", async (ObsActionRequest req, CancellationToken ct) =>
        {
            var (ok, msg) = await _obs.SendObsActionAsync(req.Action ?? string.Empty, ct);
            return ok
                ? Results.Ok(new { ok = true, message = msg })
                : Results.BadRequest(new { ok = false, message = msg });
        });

        // --- CoreDeck Browser Extension Bridge (Helium / Chrome + WhatsApp Web) ---
        app.MapGet("/api/v1/apps/browser/status", () => Results.Ok(_browser.GetStatus()));

        // HMAC-protected endpoint so the paired phone can display & copy the local extension token.
        app.MapGet("/api/v1/apps/browser/token", () => Results.Ok(new
        {
            token = _browser.EnsureAuthToken(),
            wsUrl = $"ws://127.0.0.1:{LocalApiHost.DefaultPort}/ws/browser-ext"
        }));

        app.MapGet("/api/v1/apps/browser/tabs", async (CancellationToken ct) =>
        {
            var (ok, data, err) = await _browser.SendCommandAsync("list_tabs", null, 5000, ct);
            if (!ok || data is null)
            {
                return Results.Ok(new { ok = false, connected = _browser.IsConnected, tabs = Array.Empty<object>(), error = err });
            }
            return Results.Ok(new
            {
                ok = true,
                connected = true,
                tabs = data.Value.TryGetProperty("tabs", out var tEl) ? tEl : default
            });
        });

        app.MapPost("/api/v1/apps/browser/command", async (BrowserCommandRequest req, CancellationToken ct) =>
        {
            var cmd = (req.Command ?? string.Empty).Trim().ToLowerInvariant();
            if (string.IsNullOrWhiteSpace(cmd) || cmd == "whatsapp_send")
            {
                return Results.BadRequest(new { ok = false, error = "Perintah tidak diizinkan lewat endpoint ini." });
            }

            var (ok, data, err) = await _browser.SendCommandAsync(cmd, req.Payload, 9000, ct);
            return Results.Ok(new
            {
                ok,
                data,
                error = err
            });
        });

        app.MapPost("/api/v1/apps/browser/reload-extension", async (CancellationToken ct) =>
        {
            var (ok, message, err) = await _browser.ReloadExtensionAsync(ct);
            return Results.Ok(new
            {
                ok,
                message,
                error = err
            });
        });

        app.MapPost("/api/v1/apps/browser/summarize", async (BrowserSummarizeRequest? req, CancellationToken ct) =>
        {
            var (ok, data, err) = await _browser.SendCommandAsync("extract_page", new { tabId = req?.TabId }, 7000, ct);
            if (!ok || data is null)
            {
                return Results.Ok(new { ok = false, summary = (string?)null, error = err ?? "Gagal mengambil teks halaman." });
            }

            var title = data.Value.TryGetProperty("title", out var tEl) ? tEl.GetString() ?? "" : "";
            var url = data.Value.TryGetProperty("url", out var uEl) ? uEl.GetString() ?? "" : "";
            var text = data.Value.TryGetProperty("text", out var txtEl) ? txtEl.GetString() ?? "" : "";
            if (string.IsNullOrWhiteSpace(text))
            {
                return Results.Ok(new { ok = false, title, url, summary = (string?)null, error = "Halaman ini tidak memiliki teks yang bisa dirangkum." });
            }

            var clipped = text.Length > 3500 ? text[..3500] : text;
            var aiRes = await _nara.ResolveIntentAsync(
                $"Ringkas isi halaman web berikut dalam 3-4 poin singkat Bahasa Indonesia (tanpa markdown rumit). Judul: {title}. Isi:\n{clipped}",
                "id-ID",
                null,
                ct);

            var summary = !string.IsNullOrWhiteSpace(aiRes.Reply)
                ? aiRes.Reply
                : BuildLocalFallbackSummary(title, clipped);

            return Results.Ok(new
            {
                ok = true,
                title,
                url,
                summary,
                provider = aiRes.Ok ? aiRes.Provider : "local_extract"
            });
        });

        app.MapGet("/api/v1/apps/browser/whatsapp/messages", async (CancellationToken ct) =>
        {
            var (ok, data, err) = await _browser.SendCommandAsync("whatsapp_read", null, 6000, ct);
            if (!ok || data is null)
            {
                return Results.Ok(new { ok = false, error = err ?? "Tab WhatsApp Web tidak ditemukan." });
            }
            return Results.Ok(new
            {
                ok = true,
                chatName = data.Value.TryGetProperty("chatName", out var cEl) ? cEl.GetString() : null,
                messages = data.Value.TryGetProperty("messages", out var mEl) ? mEl : default
            });
        });

        app.MapPost("/api/v1/apps/browser/whatsapp/send", async (WhatsAppSendRequest req, CancellationToken ct) =>
        {
            // Guardrail: NEVER send WhatsApp messages without explicit Confirmed == true from user!
            if (!req.Confirmed)
            {
                return Results.BadRequest(new { ok = false, error = "Konfirmasi Kirim wajib sebelum mengirim pesan WhatsApp." });
            }
            var msg = (req.Text ?? string.Empty).Trim();
            if (string.IsNullOrWhiteSpace(msg) || msg.Length > 1500)
            {
                return Results.BadRequest(new { ok = false, error = "Pesan kosong atau terlalu panjang." });
            }

            var (ok, data, err) = await _browser.SendCommandAsync("whatsapp_send", new { text = msg }, 6000, ct);
            return Results.Ok(new { ok, data, error = err });
        });

        // Loopback-only authenticated WebSocket for the local Manifest V3 Browser Extension
        app.Map("/ws/browser-ext", HandleBrowserExtWsAsync);
    }

    private async Task HandleBrowserExtWsAsync(HttpContext ctx)
    {
        var remoteIp = ctx.Connection.RemoteIpAddress;
        if (remoteIp is null || !IPAddress.IsLoopback(remoteIp))
        {
            ctx.Response.StatusCode = StatusCodes.Status403Forbidden;
            return;
        }

        if (!ctx.WebSockets.IsWebSocketRequest)
        {
            ctx.Response.StatusCode = StatusCodes.Status400BadRequest;
            return;
        }

        var token = ctx.Request.Query["token"].FirstOrDefault();
        if (!_browser.ValidateExtensionToken(token))
        {
            ctx.Response.StatusCode = StatusCodes.Status401Unauthorized;
            return;
        }

        var browserName = ctx.Request.Query["browser"].FirstOrDefault();
        using var socket = await ctx.WebSockets.AcceptWebSocketAsync();
        await _browser.HandleExtensionWebSocketAsync(socket, browserName, ctx.RequestAborted);
    }

    private static string BuildLocalFallbackSummary(string title, string text)
    {
        var lines = text
            .Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Where(l => l.Length >= 24)
            .Take(4)
            .ToList();
        if (lines.Count == 0)
        {
            return text.Length > 280 ? text[..280] + "..." : text;
        }
        var prefix = string.IsNullOrWhiteSpace(title) ? string.Empty : $"{title}\n";
        return prefix + string.Join("\n", lines.Select(l => "- " + (l.Length > 140 ? l[..140] + "..." : l)));
    }

    public void Dispose()
    {
        _refryt.Dispose();
    }
}
