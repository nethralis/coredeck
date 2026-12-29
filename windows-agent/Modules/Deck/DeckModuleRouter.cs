using System.Text.Json;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Media;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record PowerActionRequest(string? Action, int DelaySeconds = 0);
public sealed record SleepTimerRequest(int? Minutes = null, string? Action = null);
public sealed record MasterAudioRequest(int? VolumePercent, bool? Mute);
public sealed record AudioDuckRequest(bool Active, int? TargetPercent = 18);
public sealed record MicAudioRequest(bool? Mute, bool Toggle = false);
public sealed record AppAudioRequest(int Pid, int? VolumePercent, bool? Mute);
public sealed record SwitchOutputRequest(string? DeviceId);
public sealed record CreateShortcutRequest(string? Label, string? Icon, string? ActionType, string? Payload);
public sealed record KeyComboRequest(List<string>? Keys);
public sealed record TypeTextRequest(string? Text);
public sealed record WindowActionRequest(long Hwnd, string? Action);
public sealed record CloseBatchRequest(List<long>? Hwnds);
public sealed record AppActionRequest(string? App, string? Action);
public sealed record WebSearchRequest(string? Engine, string? Query, string? Browser = null);
public sealed record OpenUrlRequest(string? Url, string? Browser = null);
public sealed record AutomationsConfigRequest(
    bool? AutoDucking = null,
    bool? HandoffEnabled = null,
    bool? AutoKillHang = null,
    bool? AutoCloseDuplicateTabs = null,
    bool? AutoFocusMonitor2 = null,
    bool? SmartReadLater = null,
    bool? CloseAllUndo = null,
    bool? AutoSortFiles = null,
    bool? AutoCleanTemp = null,
    bool? AutoClipScreenshots = null,
    bool? ContextMenuSendTo = null);
public sealed record KillHungRequest(int Pid);
public sealed record ReadLaterAddRequest(string? Url, string? Title = null);
public sealed record DiscordConfigRequest(string? ClientId, string? ClientSecret, string? AccessToken, string? RedirectUri);
public sealed record DiscordVoiceRequest(string? ChannelId, string? GuildQuery, string? ChannelQuery, bool Disconnect = false);
public sealed record DiscordVoiceSettingsRequest(bool? Mute = null, bool? Deaf = null);
public sealed record NaraTtsRequest(string? Text, string? Locale);
public sealed record NaraSttJsonRequest(string? AudioBase64, string? MimeType = null, string? Locale = null);
public sealed record NaraResolveRequest(string? Transcript, string? Locale, List<NaraHistoryTurn>? History = null);
public sealed record NaraConfigRequest(
    string? Provider = null,
    string? GeminiApiKey = null,
    string? GroqApiKey = null,
    string? OpenRouterApiKey = null,
    string? RoutingMode = null,
    string? PreferredProvider = null,
    bool? AutoFallback = null,
    string? GeminiModel = null,
    string? GroqModel = null,
    string? OpenRouterModel = null,
    string? PersonaTone = null);
public sealed record NaraTestProviderRequest(string? Provider, string? ApiKey = null, string? Model = null);
public sealed record AutoScrollRequest(string? Direction, int? Speed = null, string? Adjustment = null);
public sealed record NaraClickOnScreenRequest(string? Target, int DisplayIndex = 0);
public sealed record NaraScanScreenRequest(int DisplayIndex = 0);
public sealed record QuickWindowActionRequest(string? Action, string? App = null);
public sealed record NaraMemoryUpsertRequest(
    string? Id,
    string? TriggerPhrase,
    string? ActionType,
    string? ActionPayload,
    string? Description = null);
public sealed record NaraMemoryImportRequest(List<NaraMemoryUpsertRequest>? Items);
public sealed record ScrollInputRequest(string? Direction, int? Multiplier = null, int? Delta = null);
public sealed record ScrollSensitivityRequest(string? Action, int? Value = null);

public sealed class DeckModuleRouter : IDisposable
{
    public const string ScrollStepPrefKey = "nara_scroll_step";
    public const int DefaultScrollStep = 360;
    public const int MinScrollStep = 120;
    public const int MaxScrollStep = 1440;
    public const int ScrollStepIncrement = 120;
    private readonly PowerService _power;
    private readonly AudioMixerService _audio;
    private readonly InputService _input;
    private readonly WindowManagerService _windows;
    private readonly AppDbStore _dbStore;
    private readonly DiscordIpcService _discord;
    private readonly NaraAssistantService _nara;
    private readonly ScreenshotService _screenshot;
    private readonly TouchInputService _touch;
    private readonly AutomationsService _automations;
    private readonly SleepTimerService _sleepTimer;
    private CoreDeck.Agent.Core.Network.LocalApiHost? _apiHost;
    private NaraLiveProxyService? _naraLive;
    private readonly object _heldKeysGate = new();
    private readonly HashSet<string> _heldModifiers = new(StringComparer.OrdinalIgnoreCase);
    private System.Threading.Timer? _heldKeyWatchdog;

    public DeckModuleRouter(
        PowerService power,
        AudioMixerService audio,
        InputService input,
        WindowManagerService windows,
        AppDbStore dbStore,
        DiscordIpcService? discord = null,
        DpapiSecretStore? secretStore = null,
        NaraAssistantService? nara = null,
        ScreenshotService? screenshot = null,
        TouchInputService? touch = null,
        AutomationsService? automations = null,
        BrowserBridgeService? browser = null,
        SleepTimerService? sleepTimer = null)
    {
        _power = power;
        _audio = audio;
        _input = input;
        _windows = windows;
        _dbStore = dbStore;
        _discord = discord ?? new DiscordIpcService();
        _nara = nara ?? new NaraAssistantService(secretStore);
        _screenshot = screenshot ?? new ScreenshotService();
        _touch = touch ?? new TouchInputService();
        _automations = automations ?? new AutomationsService(dbStore, audio, windows, input, new FileTransferService());
        _sleepTimer = sleepTimer ?? new SleepTimerService(power, input, browser);
    }

    public AutomationsService Automations => _automations;
    public NaraAssistantService Nara => _nara;
    public SleepTimerService SleepTimer => _sleepTimer;

    public void AttachNaraLiveProxy(NaraLiveProxyService liveProxy)
    {
        _naraLive = liveProxy;
        _naraLive.AttachSleepTimerService(_sleepTimer);
        _naraLive.AttachSleepScheduler(delaySeconds =>
        {
            var mins = Math.Clamp((int)Math.Ceiling(delaySeconds / 60.0), SleepTimerService.MinMinutes, SleepTimerService.MaxMinutes);
            var st = _sleepTimer.Start(mins);
            return (st.Ok && st.Active, st.Active ? $"Sip, sleep timer dipasang {mins} menit." : "Gagal pasang sleep timer nih.");
        });
    }

    public void AttachApiHost(CoreDeck.Agent.Core.Network.LocalApiHost apiHost)
    {
        _apiHost = apiHost;
        _automations.AttachApiHost(apiHost);
        _sleepTimer.AttachBroadcaster(payload =>
        {
            _apiHost?.BroadcastState(JsonSerializer.Serialize(payload));
            return Task.CompletedTask;
        });
    }

    public void MapEndpoints(WebApplication app)
    {
        // --- Remote Power & Managed Sleep Timer ---
        app.MapGet("/api/v1/deck/power/status", () => Results.Ok(_power.GetStatus()));

        app.MapPost("/api/v1/deck/power/action", (PowerActionRequest req) =>
        {
            var res = _power.Execute(req.Action ?? string.Empty, req.DelaySeconds);
            return res.Success
                ? Results.Ok(res)
                : Results.BadRequest(res);
        });

        app.MapGet("/api/v1/deck/sleep-timer", () => Results.Ok(_sleepTimer.GetStatus()));

        app.MapPost("/api/v1/deck/sleep-timer", (SleepTimerRequest req) =>
        {
            var action = (req.Action ?? string.Empty).Trim().ToLowerInvariant();
            if (action is "cancel" or "stop" or "off")
            {
                return Results.Ok(_sleepTimer.Cancel());
            }

            if (req.Minutes.HasValue && req.Minutes.Value > 0)
            {
                return Results.Ok(_sleepTimer.Start(req.Minutes.Value));
            }

            return Results.BadRequest(new
            {
                ok = false,
                active = _sleepTimer.GetStatus().Active,
                remainingSeconds = _sleepTimer.GetStatus().RemainingSeconds,
                totalSeconds = _sleepTimer.GetStatus().TotalSeconds,
                targetUtcMs = _sleepTimer.GetStatus().TargetUtcMs,
                error = "Sebutin menit (> 0) atau action='cancel' ya."
            });
        });

        // --- Per-App Audio Mixer + Output Switcher + Mic ---
        app.MapGet("/api/v1/deck/audio", () => Results.Ok(_audio.GetSnapshot()));

        app.MapPost("/api/v1/deck/audio/master", (MasterAudioRequest req) =>
        {
            var ok = _audio.SetMaster(req.VolumePercent, req.Mute);
            return ok ? Results.Ok(new { ok = true }) : Results.Problem("Gagal mengatur volume master.");
        });

        app.MapPost("/api/v1/deck/audio/duck", (AudioDuckRequest req) =>
        {
            var acted = req.Active
                ? _audio.DuckPcSpeaker(req.TargetPercent ?? 18)
                : _audio.RestorePcSpeakerDuck();
            return Results.Ok(new { ok = true, ducked = _audio.IsPcSpeakerDucked, acted });
        });

        app.MapPost("/api/v1/deck/audio/mic", (MicAudioRequest req) =>
        {
            var (ok, muted) = _audio.SetMicMute(req.Mute, req.Toggle);
            return ok ? Results.Ok(new { ok = true, micMuted = muted }) : Results.Problem("Mic-nya nggak ketemu nih.");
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

        app.MapPost("/api/v1/deck/input/close-tab", () =>
        {
            var ok = _input.SendCloseTab();
            return ok ? Results.Ok(new { ok = true, keys = new[] { "CTRL", "W" } }) : Results.BadRequest(new { ok = false });
        });

        // --- Instant SendInput Scroll & Persistent SQLite Scroll Sensitivity (0ms, zero AI quota) ---
        app.MapPost("/api/v1/deck/input/scroll", (ScrollInputRequest req) =>
        {
            var dir = (req.Direction ?? "down").Trim().ToLowerInvariant();
            var baseStep = GetPersistedScrollStep();
            var mult = Math.Clamp(req.Multiplier ?? 1, 1, 5);
            var mag = Math.Clamp(req.Delta ?? (baseStep * mult), 60, 2400);

            int dy = 0, dx = 0;
            switch (dir)
            {
                case "up": dy = mag; break;
                case "down": dy = -mag; break;
                case "left": dx = -mag; break;
                case "right": dx = mag; break;
                default: return Results.BadRequest(new { ok = false, error = "invalid_direction" });
            }

            _input.MouseScroll(dy, dx);
            _nara.NotifyScrollActivity(Math.Abs(dy) + Math.Abs(dx));
            return Results.Ok(new { ok = true, direction = dir, scrollStep = baseStep, delta = mag });
        });

        app.MapGet("/api/v1/deck/input/scroll-sensitivity", () =>
        {
            var step = GetPersistedScrollStep();
            return Results.Ok(new { ok = true, scrollStep = step });
        });

        app.MapPost("/api/v1/deck/input/scroll-sensitivity", (ScrollSensitivityRequest req) =>
        {
            var cur = GetPersistedScrollStep();
            var act = (req.Action ?? "get").Trim().ToLowerInvariant();
            int next = act switch
            {
                "increase" or "up" or "more" => Math.Clamp(cur + ScrollStepIncrement, MinScrollStep, MaxScrollStep),
                "decrease" or "down" or "less" => Math.Clamp(cur - ScrollStepIncrement, MinScrollStep, MaxScrollStep),
                "set" when req.Value.HasValue => Math.Clamp(req.Value.Value, MinScrollStep, MaxScrollStep),
                _ => cur
            };

            if (act is "increase" or "up" or "more" or "decrease" or "down" or "less" or "set")
            {
                _dbStore.SetPref(ScrollStepPrefKey, next.ToString());
            }

            return Results.Ok(new
            {
                ok = true,
                scrollStep = next,
                message = $"Tersimpan: scroll {next}"
            });
        });

        IResult HandleTypeText(TypeTextRequest req)
        {
            if (string.IsNullOrEmpty(req.Text)) return Results.BadRequest(new { error = "empty_text" });
            _input.TypeText(req.Text);
            return Results.Ok(new
            {
                ok = true,
                length = Math.Min(req.Text.Length, InputService.MaxTypeTextLength)
            });
        }

        app.MapPost("/api/v1/deck/input/text", HandleTypeText);
        app.MapPost("/api/v1/deck/keyboard/text", HandleTypeText);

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
            var before = _windows.ListActiveWindows()
                .Where(w => hwnds.Contains(w.Hwnd) && !w.IsProtected)
                .ToList();
            var res = _windows.CloseBatchPolitely(hwnds);
            if (res.ClosedCount > 0)
            {
                _automations.RecordClosedBatch(before);
            }
            return Results.Ok(new
            {
                closedCount = res.ClosedCount,
                skippedProtectedCount = res.SkippedProtectedCount,
                canRestore = _automations.GetLastClosedBatch().Count > 0
            });
        });

        app.MapGet("/api/v1/deck/windows/last-closed", () =>
        {
            var batch = _automations.GetLastClosedBatch();
            return Results.Ok(new { count = batch.Count, items = batch });
        });

        app.MapPost("/api/v1/deck/windows/restore-last", () =>
        {
            var (restored, msg) = _automations.RestoreLastClosedBatch();
            return Results.Ok(new { ok = restored > 0, restoredCount = restored, message = msg });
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

        // --- Safe App Launcher & HTTPS Web Search (Jarvis + Deck) ---
        app.MapGet("/api/v1/deck/apps", () => Results.Ok(new
        {
            apps = AppLauncherService.Whitelist.Select(a => new
            {
                id = a.Id,
                displayName = a.DisplayName,
                aliases = a.Aliases
            })
        }));

        app.MapPost("/api/v1/deck/apps/action", (AppActionRequest req) =>
        {
            var act = (req.Action ?? "open").Trim().ToLowerInvariant();
            if (act is "close_tab" or "closetab")
            {
                // Strictly closes ONLY the active tab (Ctrl+W), NEVER the whole browser window!
                if (!string.IsNullOrWhiteSpace(req.App))
                {
                    var app = AppLauncherService.ResolveWhitelistedApp(req.App);
                    if (app is not null)
                    {
                        var openWin = _windows.ListActiveWindows().FirstOrDefault(w => AppLauncherService.MatchesWindow(app, w));
                        if (openWin is not null) _windows.FocusWindow(openWin.Hwnd);
                    }
                }
                var sent = _input.SendCloseTab();
                return sent
                    ? Results.Ok(new AppActionResult(true, "close_tab", req.App ?? string.Empty, "Tab Aktif", "Tab aktif ditutup (Ctrl+W)."))
                    : Results.BadRequest(new AppActionResult(false, "close_tab", req.App ?? string.Empty, "Tab Aktif", "Gagal menutup tab."));
            }

            var res = AppLauncherService.ExecuteAppAction(req.App, req.Action, _windows);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        app.MapPost("/api/v1/deck/search", async (WebSearchRequest req, CancellationToken ct) =>
        {
            if (_naraLive is not null && AppLauncherService.TryBuildSafeSearchUrl(req.Engine, req.Query, out var safeUri, out var normEng) && safeUri is not null)
            {
                var (ok, msg) = await _naraLive.OpenUrlWithReuseAsync(safeUri.AbsoluteUri, req.Browser, null, ct);
                return ok
                    ? Results.Ok(new WebSearchResult(true, normEng, safeUri.AbsoluteUri, msg))
                    : Results.BadRequest(new WebSearchResult(false, normEng, safeUri.AbsoluteUri, msg));
            }
            var res = AppLauncherService.OpenSearchUrl(req.Engine, req.Query, req.Browser);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        app.MapPost("/api/v1/deck/open-url", async (OpenUrlRequest req, CancellationToken ct) =>
        {
            if (_naraLive is not null)
            {
                var (ok, msg) = await _naraLive.OpenUrlWithReuseAsync(req.Url, req.Browser, null, ct);
                return ok
                    ? Results.Ok(new WebSearchResult(true, "url", req.Url, msg))
                    : Results.BadRequest(new WebSearchResult(false, "url", req.Url, msg));
            }
            var res = AppLauncherService.OpenUrl(req.Url, req.Browser);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        // --- Automations Settings & Actions ---
        app.MapGet("/api/v1/automations/config", () => Results.Ok(_automations.GetConfig()));

        app.MapPost("/api/v1/automations/config", (AutomationsConfigRequest req) =>
        {
            var updated = _automations.UpdateConfig(
                autoDucking: req.AutoDucking,
                handoffEnabled: req.HandoffEnabled,
                autoKillHang: req.AutoKillHang,
                autoCloseDuplicateTabs: req.AutoCloseDuplicateTabs,
                autoFocusMonitor2: req.AutoFocusMonitor2,
                smartReadLater: req.SmartReadLater,
                closeAllUndo: req.CloseAllUndo,
                autoSortFiles: req.AutoSortFiles,
                autoCleanTemp: req.AutoCleanTemp,
                autoClipScreenshots: req.AutoClipScreenshots,
                contextMenuSendTo: req.ContextMenuSendTo);
            return Results.Ok(updated);
        });

        app.MapPost("/api/v1/automations/kill-hung", (KillHungRequest req) =>
        {
            var (ok, msg) = _automations.KillHungProcessConfirmed(req.Pid);
            return Results.Ok(new { ok, message = msg });
        });

        app.MapPost("/api/v1/automations/close-duplicate-tabs", () =>
        {
            var (closed, msg) = _automations.CloseDuplicateBrowserWindows();
            return Results.Ok(new { ok = true, closedCount = closed, message = msg });
        });

        app.MapGet("/api/v1/automations/read-later", () => Results.Ok(new
        {
            items = _automations.ListReadLater()
        }));

        app.MapPost("/api/v1/automations/read-later", (ReadLaterAddRequest req) =>
        {
            var (ok, item, msg) = _automations.AddReadLater(req.Url, req.Title);
            return ok ? Results.Ok(new { ok = true, item, message = msg }) : Results.BadRequest(new { ok = false, message = msg });
        });

        app.MapDelete("/api/v1/automations/read-later", (string? id) =>
        {
            var removed = _automations.RemoveReadLater(id);
            return Results.Ok(new { ok = removed });
        });

        app.MapPost("/api/v1/nara/scan-screen", async (NaraScanScreenRequest? req, CancellationToken ct) =>
        {
            var dispIdx = Math.Clamp(req?.DisplayIndex ?? 0, 0, 3);
            var fg = _windows.GetForegroundWindowMeta();
            var scan = await _nara.ScanScreenAsync(dispIdx, _screenshot, fg, ct);
            return Results.Ok(new
            {
                ok = scan.Ok,
                appName = scan.AppName,
                windowTitle = scan.WindowTitle,
                elementCount = scan.ElementCount,
                elements = scan.Elements,
                provider = scan.Provider,
                message = scan.Message
            });
        });

        app.MapGet("/api/v1/nara/active-app", () =>
        {
            var fg = _windows.GetForegroundWindowMeta();
            return Results.Ok(new { ok = true, appName = fg.AppName, windowTitle = fg.Title });
        });

        app.MapPost("/api/v1/nara/click-on-screen", async (NaraClickOnScreenRequest req, CancellationToken ct) =>
        {
            var dispIdx = Math.Clamp(req.DisplayIndex, 0, 3);
            var fg = _windows.GetForegroundWindowMeta();
            var vision = await _nara.ClickOnScreenAsync(req.Target, dispIdx, _screenshot, fg, _touch, ct);

            if (!vision.Ok || !vision.Found)
            {
                return Results.Ok(new
                {
                    ok = false,
                    found = false,
                    fromCache = vision.FromCache,
                    label = vision.Label,
                    provider = vision.Provider,
                    message = vision.Reason ?? "Elemennya nggak ketemu di layar nih."
                });
            }

            var targetLabel = string.IsNullOrWhiteSpace(vision.Label) ? (req.Target ?? "elemen") : vision.Label;
            return Results.Ok(new
            {
                ok = true,
                found = true,
                fromCache = vision.FromCache,
                x = vision.X,
                y = vision.Y,
                label = targetLabel,
                provider = vision.Provider,
                message = $"Udah gue klik {targetLabel}."
            });
        });

        // --- Smooth Local / Browser Auto-Scroll ---
        app.MapPost("/api/v1/deck/auto-scroll", async (AutoScrollRequest req, CancellationToken ct) =>
        {
            if (_naraLive is not null)
            {
                var (ok, active, message) = await _naraLive.ControlAutoScrollAsync(req.Direction, req.Speed, ct, req.Adjustment);
                return Results.Ok(new
                {
                    ok,
                    active,
                    direction = _naraLive.CurrentAutoScrollDirection,
                    speed = _naraLive.CurrentAutoScrollSpeed,
                    message
                });
            }
            return Results.Json(new { ok = false, active = false, message = "Auto-scroll controller is not ready." }, statusCode: StatusCodes.Status503ServiceUnavailable);
        });

        // --- Discord Local IPC / RPC Integration (Named Pipe + DPAPI OAuth2) ---
        app.MapGet("/api/v1/deck/discord/status", () => Results.Ok(_discord.GetStatus()));

        app.MapPost("/api/v1/deck/discord/config", (DiscordConfigRequest req) =>
        {
            var status = _discord.SaveConfig(req.ClientId, req.ClientSecret, req.AccessToken, req.RedirectUri);
            return Results.Ok(status);
        });

        app.MapDelete("/api/v1/deck/discord/config", () => Results.Ok(_discord.ClearConfig()));

        app.MapPost("/api/v1/deck/discord/authorize", async (CancellationToken ct) =>
        {
            var status = await _discord.AuthorizeAsync(ct);
            return Results.Ok(status);
        });

        app.MapGet("/api/v1/deck/discord/guilds", async (string? q, CancellationToken ct) =>
        {
            var (ok, guilds, err) = await _discord.GetGuildsAsync(q, ct);
            return ok
                ? Results.Ok(new { ok = true, guilds })
                : Results.Json(new { ok = false, guilds = Array.Empty<DiscordGuildInfo>(), error = err }, statusCode: StatusCodes.Status503ServiceUnavailable);
        });

        app.MapGet("/api/v1/deck/discord/guilds/{guildId}/channels", async (string guildId, CancellationToken ct) =>
        {
            var (ok, channels, err) = await _discord.GetChannelsAsync(guildId, ct);
            return ok
                ? Results.Ok(new { ok = true, channels })
                : Results.Json(new { ok = false, channels = Array.Empty<DiscordChannelInfo>(), error = err }, statusCode: StatusCodes.Status503ServiceUnavailable);
        });

        app.MapPost("/api/v1/deck/discord/voice", async (DiscordVoiceRequest req, CancellationToken ct) =>
        {
            var res = await _discord.SelectVoiceChannelAsync(
                req.ChannelId,
                req.GuildQuery,
                req.ChannelQuery,
                req.Disconnect,
                ct);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        app.MapGet("/api/v1/deck/discord/voice-settings", async (CancellationToken ct) =>
        {
            var res = await _discord.GetVoiceSettingsAsync(ct);
            return res.Ok ? Results.Ok(res) : Results.Json(res, statusCode: StatusCodes.Status503ServiceUnavailable);
        });

        app.MapPost("/api/v1/deck/discord/voice-settings", async (DiscordVoiceSettingsRequest req, CancellationToken ct) =>
        {
            var res = await _discord.SetVoiceSettingsAsync(req.Mute, req.Deaf, ct);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        // --- Nara Voice & Chat Assistant: Multi-Provider Smart Hybrid + Edge Neural TTS (DPAPI Encrypted) ---
        static object FormatNaraConfigResponse(NaraPublicConfig cfg, bool? ok = null, string? error = null)
        {
            var dict = new Dictionary<string, object?>
            {
                ["provider"] = cfg.Provider,
                ["routingMode"] = cfg.RoutingMode,
                ["preferredProvider"] = cfg.PreferredProvider,
                ["autoFallback"] = cfg.AutoFallback,
                ["hasGeminiKey"] = cfg.HasGeminiKey,
                ["hasGroqKey"] = cfg.HasGroqKey,
                ["hasOpenRouterKey"] = cfg.HasOpenRouterKey,
                ["geminiConfigured"] = cfg.GeminiConfigured,
                ["geminiKeyHint"] = cfg.GeminiKeyHint,
                ["openRouterConfigured"] = cfg.OpenRouterConfigured,
                ["openRouterKeyHint"] = cfg.OpenRouterKeyHint,
                ["groqConfigured"] = cfg.GroqConfigured,
                ["groqKeyHint"] = cfg.GroqKeyHint,
                ["geminiModel"] = cfg.GeminiModel,
                ["geminiLiveModel"] = cfg.GeminiLiveModel,
                ["groqModel"] = cfg.GroqModel,
                ["openRouterModel"] = cfg.OpenRouterModel,
                ["ttsVoice"] = cfg.TtsVoice,
                ["personaTone"] = cfg.PersonaTone,
                ["availableModels"] = new
                {
                    gemini = cfg.AvailableModels?.Gemini ?? NaraAssistantService.AvailableGeminiModels,
                    groq = cfg.AvailableModels?.Groq ?? NaraAssistantService.AvailableGroqModels,
                    openrouter = cfg.AvailableModels?.Openrouter ?? NaraAssistantService.AvailableOpenRouterModels
                }
            };
            if (ok.HasValue) dict["ok"] = ok.Value;
            if (error is not null) dict["error"] = error;
            return dict;
        }

        app.MapGet("/api/v1/nara/config", () =>
        {
            var cfg = _nara.GetPublicConfig();
            return Results.Ok(FormatNaraConfigResponse(cfg));
        });

        app.MapPost("/api/v1/nara/config", (NaraConfigRequest req) =>
        {
            var (ok, cfg, err) = _nara.UpdateConfig(
                provider: req.Provider,
                geminiApiKey: req.GeminiApiKey,
                groqApiKey: req.GroqApiKey,
                openRouterApiKey: req.OpenRouterApiKey,
                routingMode: req.RoutingMode,
                preferredProvider: req.PreferredProvider,
                autoFallback: req.AutoFallback,
                geminiModel: req.GeminiModel,
                groqModel: req.GroqModel,
                openRouterModel: req.OpenRouterModel,
                personaTone: req.PersonaTone);
            if (!ok)
            {
                return Results.BadRequest(FormatNaraConfigResponse(cfg, ok: false, error: err ?? "invalid_nara_config"));
            }

            return Results.Ok(FormatNaraConfigResponse(cfg, ok: true));
        });

        app.MapPost("/api/v1/nara/test-provider", async (NaraTestProviderRequest req, CancellationToken ct) =>
        {
            var res = await _nara.TestProviderAsync(req.Provider, req.ApiKey, req.Model, ct);
            return Results.Ok(new
            {
                ok = res.Ok,
                provider = res.Provider,
                model = res.Model,
                latencyMs = res.LatencyMs,
                message = res.Message
            });
        });

        app.MapGet("/api/v1/nara/usage", async (CancellationToken ct) =>
        {
            var snapshot = await _nara.GetUsageSnapshotAsync(ct);
            return Results.Ok(snapshot);
        });

        app.MapPost("/api/v1/nara/stt", async (HttpContext ctx, CancellationToken ct) =>
        {
            const int maxSttBytes = 10 * 1024 * 1024;
            var contentType = ctx.Request.ContentType ?? string.Empty;
            var locale = ctx.Request.Query["locale"].FirstOrDefault();
            var mimeType = ctx.Request.Query["mimeType"].FirstOrDefault();
            byte[] audioBytes;

            if (contentType.Contains("application/json", StringComparison.OrdinalIgnoreCase))
            {
                NaraSttJsonRequest? body;
                try
                {
                    body = await ctx.Request.ReadFromJsonAsync<NaraSttJsonRequest>(cancellationToken: ct);
                }
                catch
                {
                    return Results.BadRequest(new { ok = false, text = "", error = "invalid_json" });
                }

                if (body is null || string.IsNullOrWhiteSpace(body.AudioBase64))
                {
                    return Results.BadRequest(new { ok = false, text = "", error = "empty_audio" });
                }

                try
                {
                    audioBytes = Convert.FromBase64String(body.AudioBase64.Trim());
                }
                catch
                {
                    return Results.BadRequest(new { ok = false, text = "", error = "invalid_base64" });
                }

                locale = !string.IsNullOrWhiteSpace(body.Locale) ? body.Locale : locale;
                mimeType = !string.IsNullOrWhiteSpace(body.MimeType) ? body.MimeType : mimeType;
            }
            else
            {
                using var ms = new MemoryStream();
                var buffer = new byte[16 * 1024];
                int read;
                while ((read = await ctx.Request.Body.ReadAsync(buffer, ct)) > 0)
                {
                    if (ms.Length + read > maxSttBytes)
                    {
                        return Results.Json(new { ok = false, text = "", error = "audio_too_large" }, statusCode: StatusCodes.Status413PayloadTooLarge);
                    }
                    ms.Write(buffer, 0, read);
                }
                audioBytes = ms.ToArray();
                if (string.IsNullOrWhiteSpace(mimeType)) mimeType = contentType;
            }

            if (audioBytes.Length == 0)
            {
                return Results.BadRequest(new { ok = false, text = "", error = "empty_audio" });
            }

            var stt = await _nara.TranscribeAudioGroqWhisperAsync(audioBytes, mimeType, locale, ct);
            return Results.Ok(new
            {
                ok = stt.Ok,
                text = stt.Text,
                language = stt.Language,
                latencyMs = stt.LatencyMs,
                provider = stt.Provider,
                model = stt.Model,
                rejectedNonLatin = stt.RejectedNonLatin,
                error = stt.Error
            });
        });

        app.MapPost("/api/v1/nara/tts", async (NaraTtsRequest req, CancellationToken ct) =>
        {
            var (ok, bytes, voice, err) = await _nara.SynthesizeNeuralTtsAsync(req.Text, req.Locale, ct);
            if (!ok || bytes.Length == 0)
            {
                return Results.Json(
                    new { ok = false, voice, error = err ?? "tts_unavailable" },
                    statusCode: StatusCodes.Status503ServiceUnavailable);
            }
            return Results.File(bytes, contentType: "audio/mpeg");
        });

        app.MapPost("/api/v1/nara/resolve", async (NaraResolveRequest req, CancellationToken ct) =>
        {
            var res = await _nara.ResolveIntentAsync(req.Transcript, req.Locale, req.History, ct);
            var isEn = NaraAssistantService.DetectIsEnglish(req.Transcript, req.Locale);
            var personaTone = _nara.GetPersonaTone();

            // Execute server-managed fast-path / browser / sleep-timer intents cleanly when NaraLiveProxy is attached
            if (res.Ok && _naraLive is not null)
            {
                string? serverTool = res.Intent switch
                {
                    "playerControl" => "player_control",
                    "switchTab" => "switch_tab",
                    "runVoiceRoutine" => "run_voice_routine",
                    "cancelSleepTimer" => "cancel_sleep_timer",
                    "showScreenNumbers" => "show_screen_numbers",
                    "hideScreenNumbers" => "hide_screen_numbers",
                    "clickNumberedElement" => "click_numbered_element",
                    "resumeLastWatched" => "resume_last_watched",
                    _ => null
                };
                if (serverTool is not null)
                {
                    JsonElement? toolArgs = serverTool switch
                    {
                        "player_control" => JsonSerializer.SerializeToElement(new { action = res.Target ?? "toggle_play" }),
                        "switch_tab" => res.Target is "next" or "prev"
                            ? JsonSerializer.SerializeToElement(new { direction = res.Target, includePinned = false })
                            : (res.NumberValue.HasValue
                                ? JsonSerializer.SerializeToElement(new { index = res.NumberValue.Value, includePinned = false })
                                : JsonSerializer.SerializeToElement(new { query = res.Target ?? string.Empty, includePinned = false })),
                        "run_voice_routine" => JsonSerializer.SerializeToElement(new { routine = res.Target ?? "watch", minutes = res.NumberValue }),
                        "click_numbered_element" => JsonSerializer.SerializeToElement(new { number = res.NumberValue ?? 1 }),
                        _ => null
                    };
                    var (execOk, execSummary) = await _naraLive.ExecuteLiveToolAsync(serverTool, toolArgs, ct, isEn: isEn, lastUserUtterance: req.Transcript);
                    var safeExecReply = NaraAssistantService.SanitizeUserFacingOutput(execSummary, isEn: isEn, toolName: serverTool, ok: execOk, personaTone: personaTone);
                    return Results.Ok(res with
                    {
                        Ok = execOk,
                        Intent = "reply",
                        Target = null,
                        SecondaryTarget = null,
                        NumberValue = null,
                        Reply = safeExecReply,
                        Actions = Array.Empty<NaraActionStep>()
                    });
                }
            }

            if (res.Ok && _apiHost is not null)
            {
                if (string.Equals(res.Intent, "setAudioOutput", StringComparison.OrdinalIgnoreCase) &&
                    !string.IsNullOrWhiteSpace(res.Target))
                {
                    _apiHost.BroadcastState(JsonSerializer.Serialize(new
                    {
                        type = "client_action",
                        action = "set_audio_output",
                        mode = res.Target
                    }));
                }
                else if (string.Equals(res.Intent, "togglePhoneMic", StringComparison.OrdinalIgnoreCase))
                {
                    _apiHost.BroadcastState(JsonSerializer.Serialize(new
                    {
                        type = "client_action",
                        action = "toggle_phone_mic",
                        state = res.Target ?? "toggle"
                    }));
                }
                else if (string.Equals(res.Intent, "setAiProvider", StringComparison.OrdinalIgnoreCase))
                {
                    _apiHost.BroadcastState(JsonSerializer.Serialize(new
                    {
                        type = "provider_changed",
                        provider = res.Provider ?? res.Target ?? "auto",
                        model = res.Model ?? res.SecondaryTarget ?? "smart_hybrid"
                    }));
                }
            }
            if (!string.IsNullOrWhiteSpace(res.Reply))
            {
                res = res with { Reply = NaraAssistantService.SanitizeUserFacingOutput(res.Reply, isEn: isEn, ok: res.Ok, personaTone: personaTone) };
            }
            return Results.Ok(res);
        });

        app.MapPost("/api/v1/nara/undo", async (HttpContext ctx, CancellationToken ct) =>
        {
            if (_naraLive is null)
            {
                return Results.Json(new { ok = false, message = "Engine Nara belum siap nih." }, statusCode: 503);
            }
            var locale = ctx.Request.Query["locale"].FirstOrDefault();
            var isEn = locale?.StartsWith("en", StringComparison.OrdinalIgnoreCase) == true;
            var (ok, summary) = await _naraLive.ExecuteLiveToolAsync("undo_last_action", null, ct, isEn: isEn);
            var safe = NaraAssistantService.SanitizeUserFacingOutput(summary, isEn: isEn, toolName: "undo_last_action", ok: ok, personaTone: _nara.GetPersonaTone());
            return Results.Ok(new { ok, message = safe });
        });

        app.MapGet("/api/v1/nara/system-status", async (HttpContext ctx, CancellationToken ct) =>
        {
            if (_naraLive is null)
            {
                return Results.Json(new { ok = false, message = "Engine Nara belum siap nih." }, statusCode: 503);
            }
            var locale = ctx.Request.Query["locale"].FirstOrDefault();
            var isEn = locale?.StartsWith("en", StringComparison.OrdinalIgnoreCase) == true;
            var (ok, summary) = await _naraLive.ExecuteLiveToolAsync("get_system_status", null, ct, isEn: isEn);
            var safe = NaraAssistantService.SanitizeUserFacingOutput(summary, isEn: isEn, toolName: "get_system_status", ok: ok, personaTone: _nara.GetPersonaTone());
            return Results.Ok(new { ok, message = safe });
        });

        app.MapGet("/api/v1/nara/active-context", () =>
        {
            var fg = _windows.GetForegroundWindowMeta();
            return Results.Ok(new
            {
                ok = true,
                appName = fg.AppName,
                processName = fg.ProcessName,
                title = fg.Title
            });
        });

        app.MapPost("/api/v1/nara/som/show", async (CancellationToken ct) =>
        {
            if (_naraLive is null) return Results.Ok(new { ok = false, message = "Nara lagi nggak aktif nih." });
            var (ok, summary) = await _naraLive.ExecuteLiveToolAsync("show_screen_numbers", null, ct, isEn: false);
            var safe = NaraAssistantService.SanitizeUserFacingOutput(summary, isEn: false, toolName: "show_screen_numbers", ok: ok, personaTone: _nara.GetPersonaTone());
            return Results.Ok(new { ok, message = safe });
        });

        app.MapPost("/api/v1/nara/som/hide", async (CancellationToken ct) =>
        {
            if (_naraLive is null) return Results.Ok(new { ok = false, message = "Nara lagi nggak aktif nih." });
            var (ok, summary) = await _naraLive.ExecuteLiveToolAsync("hide_screen_numbers", null, ct, isEn: false);
            var safe = NaraAssistantService.SanitizeUserFacingOutput(summary, isEn: false, toolName: "hide_screen_numbers", ok: ok, personaTone: _nara.GetPersonaTone());
            return Results.Ok(new { ok, message = safe });
        });

        app.MapPost("/api/v1/nara/som/click", async (HttpContext ctx, CancellationToken ct) =>
        {
            if (_naraLive is null) return Results.Ok(new { ok = false, message = "Nara lagi nggak aktif nih." });
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body, cancellationToken: ct);
            var (ok, summary) = await _naraLive.ExecuteLiveToolAsync("click_numbered_element", doc.RootElement.Clone(), ct, isEn: false);
            var safe = NaraAssistantService.SanitizeUserFacingOutput(summary, isEn: false, toolName: "click_numbered_element", ok: ok, personaTone: _nara.GetPersonaTone());
            return Results.Ok(new { ok, message = safe });
        });

        app.MapPost("/api/v1/nara/routine", async (HttpContext ctx, CancellationToken ct) =>
        {
            if (_naraLive is null) return Results.Ok(new { ok = false, message = "Nara lagi nggak aktif nih." });
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body, cancellationToken: ct);
            var (ok, summary) = await _naraLive.ExecuteLiveToolAsync("run_voice_routine", doc.RootElement.Clone(), ct, isEn: false);
            var safe = NaraAssistantService.SanitizeUserFacingOutput(summary, isEn: false, toolName: "run_voice_routine", ok: ok, personaTone: _nara.GetPersonaTone());
            return Results.Ok(new { ok, message = safe });
        });

        app.MapGet("/api/v1/nara/resume-history", () =>
        {
            var items = _naraLive?.GetResumeHistory() ?? Array.Empty<NaraLiveProxyService.WatchedResumeItem>();
            return Results.Ok(new { ok = true, count = items.Count, items });
        });

        // --- Fast Local Window Action (minimize / maximize / restore / focus / close) ---
        app.MapPost("/api/v1/deck/window-action", (QuickWindowActionRequest req) =>
        {
            var (ok, message) = _windows.ExecuteWindowAction(req.Action ?? "", req.App);
            return Results.Ok(new { ok, message });
        });

        // --- Nara Permanent Memory (Skills / Triggers) ---
        app.MapGet("/api/v1/nara/memories", () =>
        {
            var items = _dbStore.ListNaraMemories();
            var suggestions = _dbStore.ListNaraSuggestions(minCount: 3, limit: 5);
            return Results.Ok(new { ok = true, items, suggestions });
        });

        app.MapPost("/api/v1/nara/memories", (NaraMemoryUpsertRequest req) =>
        {
            if (string.IsNullOrWhiteSpace(req.TriggerPhrase) || string.IsNullOrWhiteSpace(req.ActionPayload))
            {
                return Results.BadRequest(new { ok = false, error = "Trigger dan aksi wajib diisi." });
            }
            var saved = _dbStore.UpsertNaraMemory(
                req.Id,
                req.TriggerPhrase,
                req.ActionType ?? "instruction",
                req.ActionPayload,
                req.Description);
            return Results.Ok(new { ok = true, item = saved });
        });

        app.MapDelete("/api/v1/nara/memories/{id}", (string id) =>
        {
            var deleted = _dbStore.DeleteNaraMemory(id);
            return Results.Ok(new { ok = deleted });
        });

        app.MapPost("/api/v1/nara/memories/{id}/run", async (string id, CancellationToken ct) =>
        {
            var mem = _dbStore.GetNaraMemory(id);
            if (mem is null)
            {
                return Results.NotFound(new { ok = false, message = "Memory-nya nggak ketemu nih." });
            }
            if (_naraLive is null)
            {
                return Results.Json(new { ok = false, message = "Engine Nara belum siap nih." }, statusCode: 503);
            }
            var (ok, summary) = await _naraLive.ExecuteMemoryAsync(mem, ct);
            var safeSummary = NaraAssistantService.SanitizeUserFacingOutput(summary, isEn: false, toolName: "run_memory", ok: ok, personaTone: _nara.GetPersonaTone());
            return Results.Ok(new { ok, message = safeSummary });
        });

        app.MapPost("/api/v1/nara/memories/import", (NaraMemoryImportRequest req) =>
        {
            var list = req.Items ?? new List<NaraMemoryUpsertRequest>();
            var records = list
                .Where(x => !string.IsNullOrWhiteSpace(x.TriggerPhrase) && !string.IsNullOrWhiteSpace(x.ActionPayload))
                .Select(x => new NaraMemoryRecord(
                    string.IsNullOrWhiteSpace(x.Id) ? $"mem_{Guid.NewGuid():N}"[..16] : x.Id!.Trim(),
                    x.TriggerPhrase!.Trim(),
                    string.IsNullOrWhiteSpace(x.ActionType) ? "instruction" : x.ActionType!.Trim(),
                    x.ActionPayload!.Trim(),
                    (x.Description ?? string.Empty).Trim(),
                    0,
                    DateTimeOffset.UtcNow.ToString("O"),
                    DateTimeOffset.UtcNow.ToString("O")));
            var imported = _dbStore.ImportNaraMemories(records);
            return Results.Ok(new { ok = true, imported, items = _dbStore.ListNaraMemories() });
        });

        // --- Nara Gemini Live API WebSocket Proxy (DPAPI key stays strictly on PC) ---
        app.MapGet("/api/v1/nara/live/status", () => Results.Ok(new
        {
            available = _naraLive?.IsConfigured == true,
            inputSampleRate = 16000,
            outputSampleRate = 24000,
            channels = 1
        }));

        app.Map("/ws/nara-live", async (HttpContext ctx) =>
        {
            if (!ctx.WebSockets.IsWebSocketRequest)
            {
                ctx.Response.StatusCode = StatusCodes.Status400BadRequest;
                return;
            }
            if (_naraLive is null)
            {
                ctx.Response.StatusCode = StatusCodes.Status503ServiceUnavailable;
                return;
            }
            var locale = ctx.Request.Query["locale"].FirstOrDefault();
            var manualVadRaw = ctx.Request.Query["manualVad"].FirstOrDefault();
            var manualVad = string.Equals(manualVadRaw, "true", StringComparison.OrdinalIgnoreCase) ||
                            string.Equals(manualVadRaw, "1", StringComparison.OrdinalIgnoreCase);
            using var socket = await ctx.WebSockets.AcceptWebSocketAsync();
            await _naraLive.HandleClientWebSocketAsync(socket, locale, ctx.RequestAborted, manualVad);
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
                _nara.NotifyScrollActivity(Math.Abs(sdy) + Math.Abs(sdx));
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

    public int GetPersistedScrollStep()
    {
        var raw = _dbStore.GetPref(ScrollStepPrefKey);
        if (int.TryParse(raw, out var parsed))
        {
            return Math.Clamp(parsed, MinScrollStep, MaxScrollStep);
        }
        return DefaultScrollStep;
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
        _sleepTimer.Dispose();
        _naraLive?.StopAutoScrollSync();
        ReleaseAllHeldModifiers();
        _automations.Dispose();
        _discord.Dispose();
        _audio.Dispose();
    }
}
