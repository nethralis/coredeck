using System.Text.Json;
using CoreDeck.Agent.Core.Storage;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record PowerActionRequest(string? Action, int DelaySeconds = 0);
public sealed record MasterAudioRequest(int? VolumePercent, bool? Mute);
public sealed record MicAudioRequest(bool? Mute, bool Toggle = false);
public sealed record AppAudioRequest(int Pid, int? VolumePercent, bool? Mute);
public sealed record SwitchOutputRequest(string? DeviceId);
public sealed record CreateShortcutRequest(string? Label, string? Icon, string? ActionType, string? Payload);
public sealed record KeyComboRequest(List<string>? Keys);
public sealed record TypeTextRequest(string? Text);
public sealed record WindowActionRequest(long Hwnd, string? Action);
public sealed record CloseBatchRequest(List<long>? Hwnds);

public sealed class DeckModuleRouter : IDisposable
{
    private readonly PowerService _power;
    private readonly AudioMixerService _audio;
    private readonly InputService _input;
    private readonly WindowManagerService _windows;
    private readonly AppDbStore _dbStore;
    private readonly object _heldKeysGate = new();
    private readonly HashSet<string> _heldModifiers = new(StringComparer.OrdinalIgnoreCase);
    private System.Threading.Timer? _heldKeyWatchdog;

    public DeckModuleRouter(
        PowerService power,
        AudioMixerService audio,
        InputService input,
        WindowManagerService windows,
        AppDbStore dbStore)
    {
        _power = power;
        _audio = audio;
        _input = input;
        _windows = windows;
        _dbStore = dbStore;
    }

    public void MapEndpoints(WebApplication app)
    {
        // --- Remote Power ---
        app.MapGet("/api/v1/deck/power/status", () => Results.Ok(_power.GetStatus()));

        app.MapPost("/api/v1/deck/power/action", (PowerActionRequest req) =>
        {
            var res = _power.Execute(req.Action ?? string.Empty, req.DelaySeconds);
            return res.Success
                ? Results.Ok(res)
                : Results.BadRequest(res);
        });

        // --- Per-App Audio Mixer + Output Switcher + Mic ---
        app.MapGet("/api/v1/deck/audio", () => Results.Ok(_audio.GetSnapshot()));

        app.MapPost("/api/v1/deck/audio/master", (MasterAudioRequest req) =>
        {
            var ok = _audio.SetMaster(req.VolumePercent, req.Mute);
            return ok ? Results.Ok(new { ok = true }) : Results.Problem("Gagal mengatur volume master.");
        });

        app.MapPost("/api/v1/deck/audio/mic", (MicAudioRequest req) =>
        {
            var (ok, muted) = _audio.SetMicMute(req.Mute, req.Toggle);
            return ok ? Results.Ok(new { ok = true, micMuted = muted }) : Results.Problem("Mikrofon tidak ditemukan.");
        });

        app.MapPost("/api/v1/deck/audio/app", (AppAudioRequest req) =>
        {
            var ok = _audio.SetAppAudio(req.Pid, req.VolumePercent, req.Mute);
            return ok ? Results.Ok(new { ok = true }) : Results.NotFound(new { error = "audio_session_not_found" });
        });

        app.MapPost("/api/v1/deck/audio/output", async (SwitchOutputRequest req) =>
        {
            var (ok, msg) = await _audio.SwitchOutputAsync(req.DeviceId ?? string.Empty);
            return ok
                ? Results.Ok(new { ok = true, message = msg })
                : Results.BadRequest(new { ok = false, message = msg });
        });

        // --- Shortcut Pad + Remote Keyboard ---
        app.MapGet("/api/v1/deck/shortcuts", () => Results.Ok(new { shortcuts = _dbStore.ListShortcuts() }));

        app.MapPost("/api/v1/deck/shortcuts", (CreateShortcutRequest req) =>
        {
            var label = (req.Label ?? string.Empty).Trim();
            var actionType = (req.ActionType ?? "hotkey").Trim().ToLowerInvariant();
            var payload = (req.Payload ?? string.Empty).Trim();
            var icon = string.IsNullOrWhiteSpace(req.Icon) ? "bolt" : req.Icon.Trim();

            if (string.IsNullOrEmpty(label) || label.Length > 32)
            {
                return Results.BadRequest(new { error = "invalid_label" });
            }

            if (actionType is not ("hotkey" or "url"))
            {
                return Results.BadRequest(new { error = "invalid_action_type" });
            }

            if (actionType == "hotkey")
            {
                var keys = ParseHotkeyPayload(payload);
                if (keys.Count == 0 || !keys.All(k => InputService.TryResolveVirtualKey(k, out _)))
                {
                    return Results.BadRequest(new { error = "invalid_hotkey_payload" });
                }
                payload = JsonSerializer.Serialize(keys);
            }
            else if (actionType == "url")
            {
                if (!Uri.TryCreate(payload, UriKind.Absolute, out var uri) ||
                    (uri.Scheme != Uri.UriSchemeHttps && uri.Scheme != Uri.UriSchemeHttp))
                {
                    return Results.BadRequest(new { error = "invalid_url_payload" });
                }
            }

            var existing = _dbStore.ListShortcuts();
            var nextOrder = existing.Count > 0 ? existing.Max(s => s.SortOrder) + 1 : 1;
            var item = new DeckShortcutRecord(
                Guid.NewGuid().ToString("N")[..12],
                label,
                icon,
                actionType,
                payload,
                nextOrder);

            _dbStore.UpsertShortcut(item);
            return Results.Ok(item);
        });

        app.MapDelete("/api/v1/deck/shortcuts/{id}", (string id) =>
        {
            var removed = _dbStore.DeleteShortcut(id);
            return removed ? Results.Ok(new { ok = true }) : Results.NotFound(new { error = "shortcut_not_found" });
        });

        app.MapPost("/api/v1/deck/shortcuts/{id}/run", (string id) =>
        {
            var shortcut = _dbStore.GetShortcut(id);
            if (shortcut is null) return Results.NotFound(new { error = "shortcut_not_found" });

            var ok = shortcut.ActionType switch
            {
                "hotkey" => _input.SendKeyCombo(ParseHotkeyPayload(shortcut.Payload)),
                "url" => InputService.TryOpenSafeUrl(shortcut.Payload),
                _ => false
            };

            return ok
                ? Results.Ok(new { ok = true, id = shortcut.Id })
                : Results.BadRequest(new { ok = false, error = "shortcut_exec_failed" });
        });

        app.MapPost("/api/v1/deck/input/key", (KeyComboRequest req) =>
        {
            var ok = req.Keys is not null && _input.SendKeyCombo(req.Keys);
            return ok ? Results.Ok(new { ok = true }) : Results.BadRequest(new { error = "invalid_keys" });
        });

        app.MapPost("/api/v1/deck/input/text", (TypeTextRequest req) =>
        {
            if (string.IsNullOrEmpty(req.Text)) return Results.BadRequest(new { error = "empty_text" });
            _input.TypeText(req.Text);
            return Results.Ok(new { ok = true });
        });

        // --- Window Manager (Alt+Tab) ---
        app.MapGet("/api/v1/deck/windows", () => Results.Ok(new { windows = _windows.ListActiveWindows() }));

        app.MapPost("/api/v1/deck/windows/action", (WindowActionRequest req) =>
        {
            var action = (req.Action ?? string.Empty).Trim().ToLowerInvariant();
            return action switch
            {
                "focus" => Results.Ok(new { ok = _windows.FocusWindow(req.Hwnd) }),
                "minimize" => Results.Ok(new { ok = _windows.MinimizeWindow(req.Hwnd) }),
                "maximize" => Results.Ok(new { ok = _windows.ToggleMaximizeWindow(req.Hwnd) }),
                "close" => HandleSingleClose(req.Hwnd),
                _ => Results.BadRequest(new { error = "invalid_window_action" })
            };
        });

        app.MapPost("/api/v1/deck/windows/close-batch", (CloseBatchRequest req) =>
        {
            var hwnds = req.Hwnds ?? new List<long>();
            var res = _windows.CloseBatchPolitely(hwnds);
            return Results.Ok(res);
        });

        // --- Gaming Mode: Sunshine Game Stream Launcher & Stop ---
        app.MapPost("/api/v1/deck/gaming/sunshine", async (CancellationToken ct) =>
        {
            var res = await SunshineService.EnsureRunningAsync(ct);
            return Results.Ok(res);
        });

        app.MapPost("/api/v1/deck/gaming/sunshine/stop", async (CancellationToken ct) =>
        {
            var res = await SunshineService.StopAsync(ct);
            return Results.Ok(res);
        });
    }

    private IResult HandleSingleClose(long hwnd)
    {
        var (closed, wasProtected) = _windows.CloseWindowPolitely(hwnd);
        if (wasProtected)
        {
            return Results.Json(
                new { ok = false, error = "window_protected", message = "Window sistem/CoreDeck dilindungi whitelist." },
                statusCode: StatusCodes.Status403Forbidden);
        }
        return Results.Ok(new { ok = closed });
    }

    public void HandleWebSocketMessage(string clientId, JsonElement root)
    {
        if (!root.TryGetProperty("type", out var typeEl)) return;
        var type = typeEl.GetString();

        switch (type)
        {
            case "touchpad_move":
                var dx = root.TryGetProperty("dx", out var dxEl) ? dxEl.GetInt32() : 0;
                var dy = root.TryGetProperty("dy", out var dyEl) ? dyEl.GetInt32() : 0;
                _input.MoveCursor(dx, dy);
                break;

            case "touchpad_click":
                var button = root.TryGetProperty("button", out var btnEl) ? btnEl.GetString() ?? "left" : "left";
                var dbl = root.TryGetProperty("double", out var dblEl) && dblEl.GetBoolean();
                _input.MouseClick(button, dbl);
                break;

            case "touchpad_scroll":
                var sdy = root.TryGetProperty("dy", out var sdyEl) ? sdyEl.GetInt32() : 0;
                var sdx = root.TryGetProperty("dx", out var sdxEl) ? sdxEl.GetInt32() : 0;
                _input.MouseScroll(sdy, sdx);
                break;

            case "keyboard_text":
                if (root.TryGetProperty("text", out var txtEl))
                {
                    _input.TypeText(txtEl.GetString() ?? string.Empty);
                }
                break;

            case "keyboard_key":
                if (root.TryGetProperty("keys", out var keysEl) && keysEl.ValueKind == JsonValueKind.Array)
                {
                    var keys = keysEl.EnumerateArray()
                        .Select(e => e.GetString() ?? string.Empty)
                        .Where(s => !string.IsNullOrWhiteSpace(s))
                        .ToList();
                    _input.SendKeyCombo(keys);
                }
                break;

            case "keyboard_state":
                if (root.TryGetProperty("key", out var keyEl))
                {
                    var key = (keyEl.GetString() ?? string.Empty).Trim().ToUpperInvariant();
                    var down = root.TryGetProperty("down", out var downEl) && downEl.GetBoolean();
                    if (!string.IsNullOrEmpty(key) && _input.SendKeyState(key, down))
                    {
                        TrackHeldModifier(key, down);
                    }
                }
                break;
        }
    }

    private void TrackHeldModifier(string key, bool down)
    {
        lock (_heldKeysGate)
        {
            if (down)
            {
                _heldModifiers.Add(key);
                _heldKeyWatchdog?.Dispose();
                // Safety net: never allow a held modifier (e.g. ALT) to get stuck if the phone drops mid-gesture
                _heldKeyWatchdog = new System.Threading.Timer(_ => ReleaseAllHeldModifiers(), null, TimeSpan.FromSeconds(15), Timeout.InfiniteTimeSpan);
            }
            else
            {
                _heldModifiers.Remove(key);
                if (_heldModifiers.Count == 0)
                {
                    _heldKeyWatchdog?.Dispose();
                    _heldKeyWatchdog = null;
                }
            }
        }
    }

    public void ReleaseAllHeldModifiers()
    {
        List<string> toRelease;
        lock (_heldKeysGate)
        {
            if (_heldModifiers.Count == 0) return;
            toRelease = _heldModifiers.ToList();
            _heldModifiers.Clear();
            _heldKeyWatchdog?.Dispose();
            _heldKeyWatchdog = null;
        }

        foreach (var key in toRelease)
        {
            _input.SendKeyState(key, keyDown: false);
        }
    }

    public static IReadOnlyList<string> ParseHotkeyPayload(string payload)
    {
        if (string.IsNullOrWhiteSpace(payload)) return Array.Empty<string>();
        var trimmed = payload.Trim();

        if (trimmed.StartsWith('['))
        {
            try
            {
                var parsed = JsonSerializer.Deserialize<List<string>>(trimmed);
                if (parsed is not null)
                {
                    return parsed.Select(s => s.Trim().ToUpperInvariant()).Where(s => s.Length > 0).ToList();
                }
            }
            catch
            {
                return Array.Empty<string>();
            }
        }

        return trimmed
            .Split('+', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Select(s => s.ToUpperInvariant())
            .ToList();
    }

    public void Dispose()
    {
        ReleaseAllHeldModifiers();
        _audio.Dispose();
    }
}
