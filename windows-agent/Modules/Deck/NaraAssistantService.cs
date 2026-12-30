using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.WebSockets;
using System.Security;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Media;
using CoreDeck.Agent.Modules.WhatsApp;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record NaraVisionClickResult(
    bool Ok,
    bool Found,
    double X,
    double Y,
    string? Label,
    string? Reason,
    string? Provider,
    bool FromCache = false);

public sealed record NaraScannedElement(
    string Name,
    string[] Aliases,
    double X,
    double Y);

public sealed record NaraScreenScanCache(
    long Hwnd,
    string ProcessName,
    string AppName,
    string WindowTitle,
    int DisplayIndex,
    DateTimeOffset ScannedAtUtc,
    IReadOnlyList<NaraScannedElement> Elements);

public sealed record NaraScanScreenResult(
    bool Ok,
    string AppName,
    string WindowTitle,
    int ElementCount,
    IReadOnlyList<NaraScannedElement> Elements,
    string? Provider,
    string Message);

public sealed record NaraPinnedSessionContext(
    long Hwnd,
    string ActiveApp,
    string ActiveTitle,
    string? ActiveUrl,
    string? LastScanSummary,
    DateTimeOffset UpdatedAtUtc);

/// <summary>
/// Thread-safe tracker for Nara's pinned active window/tab context.
/// Retains activeUrl, activeTitle, activeApp, and lastScanSummary across turns while the user
/// stays on the same window/tab, and automatically invalidates/replaces stale page/scan data
/// when the active tab or window changes.
/// </summary>
public sealed class NaraPinnedContextTracker
{
    private readonly object _gate = new();
    private NaraPinnedSessionContext? _current;

    public NaraPinnedSessionContext? Current
    {
        get { lock (_gate) return _current; }
    }

    public NaraPinnedSessionContext Update(
        long hwnd,
        string? activeApp,
        string? activeTitle,
        string? activeUrl = null,
        string? lastScanSummary = null)
    {
        var cleanApp = (activeApp ?? string.Empty).Trim();
        var cleanTitle = (activeTitle ?? string.Empty).Trim();
        var cleanUrl = string.IsNullOrWhiteSpace(activeUrl) ? null : activeUrl.Trim();
        var cleanScan = string.IsNullOrWhiteSpace(lastScanSummary) ? null : TrimSummary(lastScanSummary.Trim(), 300);

        lock (_gate)
        {
            bool changed = IsWindowOrTabChanged(_current, hwnd, cleanApp, cleanTitle, cleanUrl);
            if (_current is null || changed)
            {
                _current = new NaraPinnedSessionContext(
                    Hwnd: hwnd,
                    ActiveApp: cleanApp,
                    ActiveTitle: cleanTitle,
                    ActiveUrl: cleanUrl,
                    LastScanSummary: cleanScan,
                    UpdatedAtUtc: DateTimeOffset.UtcNow);
            }
            else
            {
                _current = _current with
                {
                    Hwnd = hwnd != 0 ? hwnd : _current.Hwnd,
                    ActiveApp = !string.IsNullOrEmpty(cleanApp) ? cleanApp : _current.ActiveApp,
                    ActiveTitle = !string.IsNullOrEmpty(cleanTitle) ? cleanTitle : _current.ActiveTitle,
                    ActiveUrl = cleanUrl ?? _current.ActiveUrl,
                    LastScanSummary = cleanScan ?? _current.LastScanSummary,
                    UpdatedAtUtc = DateTimeOffset.UtcNow
                };
            }
            return _current;
        }
    }

    /// <summary>
    /// Synchronizes pinned context with the currently active OS foreground window/tab.
    /// Returns true if the window/tab changed (invalidating any stale scan/page summary).
    /// </summary>
    public bool SyncActiveWindow(ForegroundWindowMeta fg, string? activeUrl = null)
    {
        var cleanApp = (fg.AppName ?? string.Empty).Trim();
        var cleanTitle = (fg.Title ?? string.Empty).Trim();
        var cleanUrl = string.IsNullOrWhiteSpace(activeUrl) ? null : activeUrl.Trim();

        if (fg.Hwnd == 0 && string.IsNullOrEmpty(cleanApp) && string.IsNullOrEmpty(cleanTitle) && cleanUrl is null)
        {
            return false;
        }

        lock (_gate)
        {
            if (_current is null)
            {
                return false;
            }

            bool changed = IsWindowOrTabChanged(_current, fg.Hwnd, cleanApp, cleanTitle, cleanUrl);
            if (!changed)
            {
                if (cleanUrl is not null && string.IsNullOrEmpty(_current.ActiveUrl))
                {
                    _current = _current with { ActiveUrl = cleanUrl, UpdatedAtUtc = DateTimeOffset.UtcNow };
                }
                return false;
            }

            _current = new NaraPinnedSessionContext(
                Hwnd: fg.Hwnd,
                ActiveApp: cleanApp,
                ActiveTitle: cleanTitle,
                ActiveUrl: cleanUrl,
                LastScanSummary: null,
                UpdatedAtUtc: DateTimeOffset.UtcNow);
            return true;
        }
    }

    public void Clear()
    {
        lock (_gate) _current = null;
    }

    public string? FormatPinnedPromptBlock()
    {
        NaraPinnedSessionContext? snap;
        lock (_gate) snap = _current;
        if (snap is null) return null;

        bool hasUsefulInfo =
            !string.IsNullOrWhiteSpace(snap.ActiveUrl) ||
            !string.IsNullOrWhiteSpace(snap.LastScanSummary) ||
            !string.IsNullOrWhiteSpace(snap.ActiveTitle) ||
            !string.IsNullOrWhiteSpace(snap.ActiveApp);
        if (!hasUsefulInfo) return null;

        var parts = new List<string>(4);
        if (!string.IsNullOrWhiteSpace(snap.ActiveApp)) parts.Add($"App: {snap.ActiveApp}");
        if (!string.IsNullOrWhiteSpace(snap.ActiveTitle)) parts.Add($"Title: {TrimSummary(snap.ActiveTitle, 110)}");
        if (!string.IsNullOrWhiteSpace(snap.ActiveUrl)) parts.Add($"URL: {TrimSummary(snap.ActiveUrl, 160)}");
        if (!string.IsNullOrWhiteSpace(snap.LastScanSummary)) parts.Add($"Page/Elements: {TrimSummary(snap.LastScanSummary, 260)}");

        return "[Pinned Active Context] " + string.Join(" | ", parts);
    }

    private static bool IsWindowOrTabChanged(
        NaraPinnedSessionContext? existing,
        long hwnd,
        string activeApp,
        string activeTitle,
        string? activeUrl)
    {
        if (existing is null) return true;
        if (hwnd != 0 && existing.Hwnd != 0 && hwnd != existing.Hwnd) return true;
        if (!string.IsNullOrEmpty(activeApp) && !string.IsNullOrEmpty(existing.ActiveApp) &&
            !string.Equals(existing.ActiveApp, activeApp, StringComparison.OrdinalIgnoreCase))
            return true;
        if (!string.IsNullOrEmpty(activeTitle) && !string.IsNullOrEmpty(existing.ActiveTitle) &&
            !string.Equals(existing.ActiveTitle, activeTitle, StringComparison.OrdinalIgnoreCase))
            return true;
        if (!string.IsNullOrEmpty(activeUrl) && !string.IsNullOrEmpty(existing.ActiveUrl) &&
            !string.Equals(existing.ActiveUrl, activeUrl, StringComparison.OrdinalIgnoreCase))
            return true;
        return false;
    }

    private static string TrimSummary(string text, int maxLen)
    {
        var singleLine = text.Replace('\r', ' ').Replace('\n', ' ').Trim();
        return singleLine.Length > maxLen ? singleLine[..(maxLen - 3)] + "..." : singleLine;
    }
}

public sealed record NaraHistoryTurn(
    string? Role,
    string? Text);

public sealed record NaraActionStep(
    string Intent,
    string? Target,
    string? SecondaryTarget,
    int? NumberValue);

public sealed record NaraResolveResult(
    bool Ok,
    string Intent,
    string? Target,
    string? SecondaryTarget,
    int? NumberValue,
    string? Reply,
    string? Provider,
    IReadOnlyList<NaraActionStep> Actions,
    string? Model = null,
    bool SuppressRawToolBubble = true,
    bool RequiresConfirmation = false,
    object? PendingAction = null);

public sealed record NaraSttResult(
    bool Ok,
    string Text,
    string Language,
    long LatencyMs,
    string Provider,
    string Model,
    bool RejectedNonLatin,
    string? Error = null);

public sealed record NaraAvailableModels(
    IReadOnlyList<string> Gemini,
    IReadOnlyList<string> Groq,
    IReadOnlyList<string> Openrouter);

public sealed record NaraPublicConfig(
    string Provider,
    bool GeminiConfigured,
    string? GeminiKeyHint,
    bool GroqConfigured,
    string? GroqKeyHint,
    string TtsVoice,
    bool OpenRouterConfigured = false,
    string? OpenRouterKeyHint = null,
    string RoutingMode = "smart_hybrid",
    string PreferredProvider = "auto",
    bool AutoFallback = true,
    string GeminiModel = NaraAssistantService.GeminiPrimaryModel,
    string GeminiLiveModel = NaraAssistantService.GeminiLivePrimaryModel,
    string GroqModel = NaraAssistantService.GroqDefaultModel,
    string OpenRouterModel = NaraAssistantService.OpenRouterPrimaryModel,
    NaraAvailableModels? AvailableModels = null,
    string PersonaTone = "casual")
{
    public bool HasGeminiKey => GeminiConfigured;
    public bool HasGroqKey => GroqConfigured;
    public bool HasOpenRouterKey => OpenRouterConfigured;
}

public sealed record NaraProviderTestResult(
    bool Ok,
    string Provider,
    string Model,
    long LatencyMs,
    string Message);

public sealed record NaraProviderUsage(
    string Provider,
    bool Configured,
    double? UsedPercent,
    long TokensUsed,
    long RequestsUsed,
    string? LimitLabel,
    string? RemainingLabel,
    string? ResetAtUtc,
    int? ResetInSeconds,
    string? Detail,
    double? RemainingPercent = null);

public sealed record NaraUsageSnapshot(
    bool Ok,
    IReadOnlyList<NaraProviderUsage> Providers);

public enum NaraTaskKind
{
    SimpleCommand,
    DirectAnswer,
    ComplexTask
}

public sealed record NaraToolParamSpec(
    string Name,
    string Type,
    string Description,
    bool Required = false,
    string? ArrayItemType = null);

public sealed record NaraToolSpec(
    string Name,
    string Category,
    string Description,
    IReadOnlyList<NaraToolParamSpec> Parameters);

/// <summary>
/// Single shared tool registry used identically across Gemini Live, Gemini REST, Groq, OpenRouter,
/// and the `get_capabilities` manifest. Concise 1-line descriptions save tokens across all providers.
/// </summary>
public static class NaraToolRegistry
{
    public static readonly IReadOnlyList<NaraToolSpec> AllTools = new NaraToolSpec[]
    {
        // Apps & Windows
        new("open_app", "apps_windows", "Open, focus, or close any safe installed Windows app (e.g. helium, chrome, discord, spotify, refryt, vscode, obs).",
            new NaraToolParamSpec[]
            {
                new("app", "string", "App name.", Required: true),
                new("action", "string", "open, focus, or close")
            }),
        new("open_url", "apps_windows", "Open an https:// URL on PC (defaults to Helium unless browser='chrome').",
            new NaraToolParamSpec[]
            {
                new("url", "string", "Full https:// URL.", Required: true),
                new("browser", "string", "helium or chrome")
            }),
        new("window_action", "apps_windows", "Minimize, maximize, restore, focus, or close the active or named window.",
            new NaraToolParamSpec[]
            {
                new("action", "string", "minimize, maximize, restore, focus, or close", Required: true),
                new("app", "string", "Optional app/window name.")
            }),
        new("take_screenshot", "apps_windows", "Capture primary or all PC screens and save to Downloads\\CoreDeck.",
            new NaraToolParamSpec[]
            {
                new("allScreens", "boolean", "True for all monitors.")
            }),

        // CoreDeck Live Status & Full Deck Controls
        new("list_coredeck_status", "deck_controls", "Return full live CoreDeck status: audio output, volume/mute, phone mic + loopback, PC camera, active display + projection mode, gaming mode, shortcuts count, and browser extension state.",
            Array.Empty<NaraToolParamSpec>()),
        new("set_audio_output", "deck_controls", "Switch CoreDeck audio output routing between pc, phone, or both.",
            new NaraToolParamSpec[]
            {
                new("mode", "string", "pc, phone, or both", Required: true)
            }),
        new("set_ai_provider", "deck_controls", "Switch Nara AI routing mode between auto (smart_hybrid), groq, gemini, or openrouter.",
            new NaraToolParamSpec[]
            {
                new("provider", "string", "auto, groq, gemini, or openrouter", Required: true)
            }),
        new("undo_last_action", "deck_controls", "Undo the most recent reversible action (reopen closed browser tab, restore previous audio output mode, volume, or mute state).",
            Array.Empty<NaraToolParamSpec>()),
        new("get_system_status", "deck_controls", "Return D3cold-safe PC health status: CPU temp/load, RAM %, battery %, charging state, and dGPU D3cold state without waking GTX 1650 Ti.",
            Array.Empty<NaraToolParamSpec>()),
        new("toggle_phone_mic", "deck_controls", "Turn Phone-as-Mic streaming on, off, or toggle.",
            new NaraToolParamSpec[]
            {
                new("state", "string", "on, off, or toggle", Required: true)
            }),
        new("set_phone_mic_loopback", "deck_controls", "Enable or disable low-latency Phone-as-Mic speaker loopback (default off).",
            new NaraToolParamSpec[]
            {
                new("enabled", "boolean", "True to enable speaker loopback, false to turn off.", Required: true)
            }),
        new("camera_take_photo", "deck_controls", "Capture a photo from the laptop camera and save to Downloads\\CoreDeck.",
            Array.Empty<NaraToolParamSpec>()),
        new("camera_record_toggle", "deck_controls", "Start, stop, or toggle laptop camera MP4 recording saved to Downloads\\CoreDeck.",
            new NaraToolParamSpec[]
            {
                new("action", "string", "start, stop, or toggle (default toggle)")
            }),
        new("set_volume", "deck_controls", "Set PC master volume (0-100) or adjust by relative deltaPercent.",
            new NaraToolParamSpec[]
            {
                new("volumePercent", "integer", "Target volume 0..100."),
                new("deltaPercent", "integer", "Relative change e.g. +10 or -15.")
            }),
        new("mute", "deck_controls", "Mute, unmute, or toggle PC master audio or microphone.",
            new NaraToolParamSpec[]
            {
                new("target", "string", "master or mic (default master)"),
                new("muted", "boolean", "True to mute, false to unmute; omit to toggle.")
            }),
        new("toggle_gaming_mode", "deck_controls", "Start, stop, or toggle Sunshine/Apollo Game Stream mode.",
            new NaraToolParamSpec[]
            {
                new("action", "string", "on, off, or toggle (default toggle)")
            }),
        new("switch_display", "deck_controls", "Switch Monitor target display index (0 = Monitor 1, 1 = Monitor 2).",
            new NaraToolParamSpec[]
            {
                new("displayIndex", "integer", "0-based monitor index.", Required: true)
            }),
        new("switch_monitor", "deck_controls", "Alias of switch_display: select Monitor 1 (0) or Monitor 2 (1).",
            new NaraToolParamSpec[]
            {
                new("displayIndex", "integer", "0-based monitor index.", Required: true)
            }),
        new("set_display_mode", "deck_controls", "Switch Windows Win+P display projection mode (extend, internal, clone, or external).",
            new NaraToolParamSpec[]
            {
                new("mode", "string", "extend, internal, clone, or external", Required: true)
            }),
        new("run_deck_shortcut", "deck_controls", "Execute a saved Deck Shortcut Pad button by id or label.",
            new NaraToolParamSpec[]
            {
                new("id", "string", "Shortcut id."),
                new("label", "string", "Shortcut display label.")
            }),
        new("list_deck_shortcuts", "deck_controls", "List all saved Deck Shortcut Pad buttons (id, label, actionType).",
            Array.Empty<NaraToolParamSpec>()),
        new("audio_control", "deck_controls", "Adjust PC master volume, mute master, or mute PC mic.",
            new NaraToolParamSpec[]
            {
                new("volumePercent", "integer", "0..100"),
                new("deltaPercent", "integer", "Relative change"),
                new("muteMaster", "boolean", "Mute master"),
                new("muteMic", "boolean", "Mute mic")
            }),

        // Browser Extension (Universal Web DOM, 0 Vision tokens)
        new("get_page_snapshot", "browser_extension", "Get active browser tab URL, title, video playback state, and top 10 primary actions in 1 compact call.",
            Array.Empty<NaraToolParamSpec>()),
        new("list_videos", "browser_extension", "List indexed (#1..#15) visible videos on the active browser page with title, channel, duration, and clickRef.",
            Array.Empty<NaraToolParamSpec>()),
        new("click_video", "browser_extension", "Click a listed video on the active browser page by 1-based index or clickRef.",
            new NaraToolParamSpec[]
            {
                new("index", "integer", "1-based video index from list_videos."),
                new("clickRef", "string", "Optional clickRef returned by list_videos.")
            }),
        new("read_video_info", "browser_extension", "Read active browser video title, channel/author, stats, description snippet, and playback status.",
            Array.Empty<NaraToolParamSpec>()),
        new("read_page_text", "browser_extension", "Extract clean main article/page text from the active browser tab (0 Vision tokens) for summarizing or answering.",
            Array.Empty<NaraToolParamSpec>()),
        new("search_on_page", "browser_extension", "Find the visible search box on the active web page, enter query, and submit in 1 step.",
            new NaraToolParamSpec[]
            {
                new("query", "string", "Search query to type and submit.", Required: true)
            }),
        new("player_control", "browser_extension", "Control active browser media player: play, pause, toggle_play, mute, unmute, toggle_mute, volume_up, volume_down, like, comment, save, bookmark, share, fullscreen, or seek.",
            new NaraToolParamSpec[]
            {
                new("action", "string", "Player action name.", Required: true),
                new("percent", "integer", "Optional 0..100 target for seek."),
                new("deltaSeconds", "integer", "Optional relative seconds (+/-) for seek.")
            }),
        new("reload_extension", "browser_extension", "Reload CoreDeck Browser Extension cleanly without closing or refreshing any browser tabs.",
            Array.Empty<NaraToolParamSpec>()),
        new("scroll_container", "browser_extension", "Scroll an inner scrollable container on the active browser page (e.g. episode list on Miruro TV, comments, chat, sidebar).",
            new NaraToolParamSpec[]
            {
                new("query", "string", "Container hint e.g. episode, comments, chat, sidebar (optional)."),
                new("direction", "string", "down, up, top, bottom, left, or right (default down)"),
                new("amount", "integer", "Optional scroll distance in pixels (e.g. 420).")
            }),
        new("close_tab", "browser_extension", "Close active, indexed, or named browser tab via extension (protects pinned tabs).",
            new NaraToolParamSpec[]
            {
                new("index", "integer", "1-based unpinned tab index."),
                new("indices", "array", "1-based unpinned indices e.g. [1,3].", ArrayItemType: "integer"),
                new("query", "string", "Tab title/URL keyword."),
                new("allowPinned", "boolean", "Allow closing pinned tab.")
            }),
        new("switch_tab", "browser_extension", "Switch active browser tab by title/domain keyword, 1-based index, or direction (next/prev). Skips pinned tabs (e.g. WhatsApp) by default unless explicitly named. NEVER ask user for a URL!",
            new NaraToolParamSpec[]
            {
                new("query", "string", "Tab title or domain keyword (e.g. 'youtube', 'miruro', 'whatsapp')."),
                new("index", "integer", "1-based tab index (among unpinned tabs by default)."),
                new("direction", "string", "next or prev"),
                new("includePinned", "boolean", "Optional: true to include pinned tabs (default false unless query explicitly names a pinned tab).")
            }),
        new("close_tabs", "browser_extension", "Close multiple browser tabs by 1-based unpinned indices or query.",
            new NaraToolParamSpec[]
            {
                new("indices", "array", "1-based unpinned indices.", ArrayItemType: "integer"),
                new("query", "string", "Tab title/URL keyword."),
                new("allowPinned", "boolean", "Allow pinned tabs."),
                new("closeAll", "boolean", "Close all matching tabs.")
            }),
        new("browser_dom_action", "browser_extension", "Control active browser DOM/video (play_pause, mute, bookmark_video, like, click_text). NEVER for desktop apps or answering questions.",
            new NaraToolParamSpec[]
            {
                new("action", "string", "DOM action name.", Required: true),
                new("text", "string", "Target label for click_text."),
                new("index", "integer", "1-based index for click_video.")
            }),
        new("click_element", "browser_extension", "Click a visible button, link, tab, or control on the active browser page by label text or clickRef from snapshot.",
            new NaraToolParamSpec[]
            {
                new("query", "string", "Visible label or button text to click."),
                new("clickRef", "string", "Optional clickRef ID from get_page_snapshot.")
            }),
        new("show_screen_numbers", "browser_extension", "Display persistent frosted-glass Set-of-Mark number badges [1..24] over visible clickable items on the browser page ('kasih nomor') until dismissed.",
            Array.Empty<NaraToolParamSpec>()),
        new("hide_screen_numbers", "browser_extension", "Hide/dismiss Set-of-Mark number badges on the browser page ('matikan angka', 'tutup nomor', 'hide numbers').",
            Array.Empty<NaraToolParamSpec>()),
        new("click_numbered_element", "browser_extension", "Click a Set-of-Mark numbered item previously shown by show_screen_numbers ('buka nomor 9').",
            new NaraToolParamSpec[]
            {
                new("number", "integer", "1-based badge number to click.", Required: true)
            }),
        new("set_media_guardian", "browser_extension", "Toggle Auto-Pilot Media Guardian (0-token automatic Skip Ad / Skip Intro & ad overlay closer).",
            new NaraToolParamSpec[]
            {
                new("enabled", "boolean", "true to enable, false to disable.", Required: true)
            }),
        new("move_window_to_monitor", "windows_apps", "Move active or named PC window onto target monitor (displayIndex 0=Monitor 1, 1=Monitor 2) via Win32 MoveWindow.",
            new NaraToolParamSpec[]
            {
                new("app", "string", "Optional app/window name (defaults to foreground window)."),
                new("displayIndex", "integer", "Target 0-based monitor index (0 or 1).", Required: true)
            }),
        new("run_voice_routine", "coredeck_control", "Run a multi-step CoreDeck Voice Routine ('watch' = mode nonton; 'sleep' = mode tidur with minutes sleep timer; 'cancel_sleep' = cancel sleep timer).",
            new NaraToolParamSpec[]
            {
                new("routine", "string", "watch, sleep, or cancel_sleep", Required: true),
                new("minutes", "integer", "Optional sleep timer minutes (default 30 for sleep routine).")
            }),
        new("cancel_sleep_timer", "coredeck_control", "Cancel any active CoreDeck PC sleep timer immediately.",
            Array.Empty<NaraToolParamSpec>()),
        new("resume_last_watched", "browser_extension", "Reopen the most recently watched anime/movie/video URL from CoreDeck's local 15-item resume history.",
            new NaraToolParamSpec[]
            {
                new("query", "string", "Optional title keyword to match in local resume history.")
            }),

        // Desktop 2-Layer UI Automation (Layer 1: ~10ms UIA, 0 Vision tokens; Layer 2: Vision fallback)
        new("desktop_ui_inspect", "desktop_ui", "Inspect clickable/editable controls in the active desktop app via Windows UI Automation (~10ms, 0 Vision tokens).",
            new NaraToolParamSpec[]
            {
                new("maxItems", "integer", "Max controls to return (default 25).")
            }),
        new("desktop_ui_click", "desktop_ui", "Click a named button, tab, or input in the active desktop app via fast Windows UI Automation (~10ms, 0 Vision tokens). Try this before Vision on desktop apps.",
            new NaraToolParamSpec[]
            {
                new("query", "string", "Control label or button name to click.", Required: true)
            }),

        // Desktop Vision (Layer 2 fallback)
        new("click_on_screen", "desktop_vision", "Vision fallback: locate and click a visible UI element when UI Automation or Browser DOM cannot find it.",
            new NaraToolParamSpec[]
            {
                new("target", "string", "Visual element description.", Required: true),
                new("displayIndex", "integer", "Monitor index 0..3.")
            }),
        new("scan_screen", "desktop_vision", "Vision fallback: scan active PC window to cache clickable UI element coordinates.",
            new NaraToolParamSpec[]
            {
                new("displayIndex", "integer", "Monitor index 0..3.")
            }),

        // Safe Files
        new("search_pc_files", "files", "Search safe user folders (Downloads, Desktop, Documents, Pictures, Videos, Music) by filename.",
            new NaraToolParamSpec[]
            {
                new("query", "string", "Filename keyword to search.", Required: true)
            }),

        // Input & Scroll
        new("scroll_screen", "input_scroll", "Scroll active PC window up, down, left, or right in discrete steps.",
            new NaraToolParamSpec[]
            {
                new("direction", "string", "up, down, left, or right", Required: true),
                new("steps", "integer", "Multiplier 1..5.")
            }),
        new("auto_scroll", "input_scroll", "Start, stop, or adjust smooth local auto-scroll speed (direction: down|up|stop|slower|faster, adjustment: slower|faster, speed: 15..600).",
            new NaraToolParamSpec[]
            {
                new("direction", "string", "down, up, stop, slower, or faster"),
                new("speed", "integer", "Speed in px/s (15..600)."),
                new("adjustment", "string", "Optional: slower or faster.")
            }),
        new("type_text", "input_scroll", "Type arbitrary text/sentences into focused PC input field (optional pressEnter).",
            new NaraToolParamSpec[]
            {
                new("text", "string", "Text to type.", Required: true),
                new("pressEnter", "boolean", "Press Enter after typing.")
            }),
        new("press_key", "input_scroll", "Press single keyboard key or shortcut combo (e.g. F11, CTRL+SHIFT+T, ALT+TAB, ESC, /).",
            new NaraToolParamSpec[]
            {
                new("keys", "string", "Key or '+'-separated combo.", Required: true)
            }),
        new("drag_mouse", "input_scroll", "Click-and-drag smoothly between normalized [0..1] screen coordinates (ideal for IDLIX/Netflix carousels or dragging UI).",
            new NaraToolParamSpec[]
            {
                new("startX", "number", "Start X 0..1."),
                new("startY", "number", "Start Y 0..1."),
                new("endX", "number", "End X 0..1."),
                new("endY", "number", "End Y 0..1."),
                new("direction", "string", "Optional shortcut direction: left, right, up, down."),
                new("displayIndex", "integer", "Monitor index 0..3.")
            }),
        new("hover_on_screen", "input_scroll", "Move cursor to hover over a visual element or normalized coordinate (reveals hidden player/menu controls).",
            new NaraToolParamSpec[]
            {
                new("target", "string", "Optional visual target label."),
                new("x", "number", "Optional normalized X 0..1."),
                new("y", "number", "Optional normalized Y 0..1."),
                new("displayIndex", "integer", "Monitor index 0..3.")
            }),
        new("double_click", "input_scroll", "Double-click a visual element or normalized screen coordinate.",
            new NaraToolParamSpec[]
            {
                new("target", "string", "Optional visual target label."),
                new("x", "number", "Optional normalized X 0..1."),
                new("y", "number", "Optional normalized Y 0..1."),
                new("displayIndex", "integer", "Monitor index 0..3.")
            }),
        new("right_click", "input_scroll", "Right-click a visual element or normalized screen coordinate to open context menu.",
            new NaraToolParamSpec[]
            {
                new("target", "string", "Optional visual target label."),
                new("x", "number", "Optional normalized X 0..1."),
                new("y", "number", "Optional normalized Y 0..1."),
                new("displayIndex", "integer", "Monitor index 0..3.")
            }),

        // Media & Discord
        new("refryt_control", "audio_media_discord", "Control Refryt (primary music app, strictly scoped to refryt.exe, NEVER global media keys or browser): play_pause, play, pause, next, prev, shuffle, repeat, vol_up, vol_down, set_volume, mute, unmute, seek, seek_forward, seek_back, launch/open, close/stop, play_track.",
            new NaraToolParamSpec[]
            {
                new("action", "string", "play_pause, play, pause, next, prev, shuffle, repeat, vol_up, vol_down, set_volume, mute, unmute, seek, seek_forward, seek_back, launch, open, close, stop, or play_track", Required: true),
                new("volumePercent", "integer", "Target Refryt per-app volume 0..100 for set_volume."),
                new("muted", "boolean", "Optional mute flag for mute or set_volume."),
                new("positionSec", "number", "Target seek position in seconds for seek."),
                new("deltaSec", "number", "Optional relative seek delta in seconds for seek."),
                new("shuffle", "boolean", "Optional shuffle override for shuffle."),
                new("repeat", "string", "Optional repeat mode (off, all, one) for repeat."),
                new("query", "string", "Song title or artist query matching Queue/Liked/Recent for play_track."),
                new("videoId", "string", "Optional exact videoId for play_track."),
                new("title", "string", "Optional track title for play_track."),
                new("artist", "string", "Optional track artist for play_track.")
            }),
        new("refryt_get_state", "audio_media_discord", "Read live Refryt (primary music app) state: isRunning, isPlaying, playbackStatus, smtcConnected, nowPlaying, positionSec, durationSec, volumePercent, muted, shuffle, repeat, plus compact Queue, Liked, and Recent lists.",
            new NaraToolParamSpec[]
            {
                new("query", "string", "Optional keyword to filter queue, liked, and recent lists."),
                new("limit", "integer", "Optional max items per list (default 15, max 50).")
            }),
        new("discord_voice", "audio_media_discord", "Control Discord voice (join, leave, mute, unmute, deafen, undeafen).",
            new NaraToolParamSpec[]
            {
                new("action", "string", "join, leave, mute, unmute, deafen, or undeafen", Required: true),
                new("guildQuery", "string", "Server name."),
                new("channelQuery", "string", "Voice channel name.")
            }),

        // Memory & Capabilities
        new("save_memory", "memory", "Save a permanent custom trigger/skill into Nara SQLite DB (never claim saved before ok:true).",
            new NaraToolParamSpec[]
            {
                new("trigger", "string", "Trigger phrase.", Required: true),
                new("actionType", "string", "hotkey, open_app, open_url, window_action, macro, or instruction", Required: true),
                new("actionPayload", "string", "Action payload.", Required: true),
                new("description", "string", "Short description.")
            }),
        new("list_memories", "memory", "List all saved permanent Nara memories/skills.",
            Array.Empty<NaraToolParamSpec>()),
        new("run_memory", "memory", "Run a saved Nara memory/skill by trigger phrase or id.",
            new NaraToolParamSpec[]
            {
                new("id", "string", "Memory id."),
                new("trigger", "string", "Trigger phrase.")
            }),
        new("get_capabilities", "memory", "Return CoreDeck's live capabilities, shared tools, and active provider manifest.",
            Array.Empty<NaraToolParamSpec>())
    };

    public static object[] BuildGeminiLiveFunctionDeclarations()
    {
        var list = new List<object>(AllTools.Count);
        foreach (var tool in AllTools)
        {
            var props = new Dictionary<string, object>(tool.Parameters.Count);
            var req = new List<string>();
            foreach (var p in tool.Parameters)
            {
                var upperType = p.Type.ToUpperInvariant();
                if (upperType == "ARRAY")
                {
                    props[p.Name] = new
                    {
                        type = "ARRAY",
                        items = new { type = (p.ArrayItemType ?? "STRING").ToUpperInvariant() },
                        description = p.Description
                    };
                }
                else
                {
                    props[p.Name] = new
                    {
                        type = upperType,
                        description = p.Description
                    };
                }
                if (p.Required) req.Add(p.Name);
            }

            object parametersObj = req.Count > 0
                ? new { type = "OBJECT", properties = props, required = req.ToArray() }
                : new { type = "OBJECT", properties = props };

            list.Add(new
            {
                name = tool.Name,
                description = tool.Description,
                parameters = parametersObj
            });
        }
        return list.ToArray();
    }

    public static object[] BuildOpenAiToolSchemas()
    {
        var list = new List<object>(AllTools.Count);
        foreach (var tool in AllTools)
        {
            var props = new Dictionary<string, object>(tool.Parameters.Count);
            var req = new List<string>();
            foreach (var p in tool.Parameters)
            {
                var lowerType = p.Type.ToLowerInvariant();
                if (lowerType == "array")
                {
                    props[p.Name] = new
                    {
                        type = "array",
                        items = new { type = (p.ArrayItemType ?? "string").ToLowerInvariant() },
                        description = p.Description
                    };
                }
                else
                {
                    props[p.Name] = new
                    {
                        type = lowerType,
                        description = p.Description
                    };
                }
                if (p.Required) req.Add(p.Name);
            }

            object parametersObj = req.Count > 0
                ? new { type = "object", properties = props, required = req.ToArray() }
                : new { type = "object", properties = props };

            list.Add(new
            {
                type = "function",
                function = new
                {
                    name = tool.Name,
                    description = tool.Description,
                    parameters = parametersObj
                }
            });
        }
        return list.ToArray();
    }

    public static object[] BuildCapabilityGroups()
    {
        return AllTools
            .GroupBy(t => t.Category)
            .Select(g => (object)new
            {
                category = g.Key,
                tools = g.Select(t => t.Name).ToArray()
            })
            .ToArray();
    }
}

/// <summary>
/// Cloud-powered, zero-local-VRAM multi-provider backend for Nara Assistant:
/// 1. Microsoft Edge Neural TTS (`en-US-AvaMultilingualNeural`, natural ID + EN, zero API key).
/// 2. Smart Hybrid Routing (`smart_hybrid` default):
///    - Gemini Live (`models/gemini-2.5-flash-native-audio-preview-12-2025`) for real-time voice
///      + Gemini Vision (`gemini-3.8-flash` -> `gemini-3.5-flash-lite`) for `scan_screen`/`click_on_screen`.
///    - Groq (`openai/gpt-oss-120b` -> `qwen/qwen3-32b`) for fast 1-shot commands.
///    - OpenRouter (`openrouter/free` + selectable `:free` models) for summarization/reasoning + auto-fallback.
/// 3. All API keys persisted strictly in Windows DPAPI.
/// </summary>
public sealed class NaraAssistantService
{
    public const string DefaultIndonesianVoice = "en-US-AvaMultilingualNeural";
    public const string DefaultEnglishVoice = "en-US-AvaMultilingualNeural";

    public const string GeminiLivePrimaryModel = "models/gemini-2.5-flash-native-audio-preview-12-2025";
    public const string GeminiPrimaryModel = "gemini-3.8-flash";
    public const string GeminiFallbackModel = "gemini-3.5-flash-lite";
    public const string GeminiLatestFallbackModel = "gemini-flash-latest";
    public const int GeminiPrimaryTextTimeoutSec = 5;
    public const int GeminiPrimaryVisionTimeoutSec = 5;

    public const string GroqDefaultModel = "openai/gpt-oss-120b";
    public const string GroqFallbackModel = "qwen/qwen3-32b";
    public const string GroqWhisperModel = "whisper-large-v3-turbo";

    public const string OpenRouterPrimaryModel = "openrouter/free";
    public const string OpenRouterFallbackModel = "qwen/qwen3-32b:free";
    public const string OpenRouterLegacyFallbackModel = "meta-llama/llama-3.3-70b-instruct:free";

    /// <summary>
    /// Circuit-breaker cooldown for gemini-3.8-flash after HTTP 503/500/504 (90-120s range).
    /// While open, requests skip gemini-3.8-flash in 0ms and route directly to gemini-3.5-flash-lite.
    /// </summary>
    public static readonly TimeSpan GeminiPrimaryCircuitCooldown = TimeSpan.FromSeconds(105);

    public static readonly string[] AvailableGeminiModels =
    {
        "gemini-3.8-flash",
        "gemini-3.5-flash-lite",
        "gemini-2.5-flash",
        "gemini-flash-latest"
    };

    public static readonly string[] AvailableGroqModels =
    {
        "openai/gpt-oss-120b",
        "qwen/qwen3-32b",
        "openai/gpt-oss-20b",
        "llama-3.1-8b-instant"
    };

    public static readonly string[] AvailableOpenRouterModels =
    {
        "openrouter/free",
        "qwen/qwen3-32b:free",
        "meta-llama/llama-3.3-70b-instruct:free",
        "google/gemini-2.0-flash-exp:free",
        "deepseek/deepseek-r1-0528:free"
    };

    public const string GeminiSecretKey = "nara.gemini_api_key";
    public const string OpenRouterSecretKey = "nara.openrouter_api_key";
    public const string GroqSecretKey = "nara.groq_api_key";
    public const string ProviderSecretKey = "nara.provider";
    public const string RoutingModeSecretKey = "nara.routing_mode";
    public const string AutoFallbackSecretKey = "nara.auto_fallback";
    public const string GeminiModelSecretKey = "nara.gemini_model";
    public const string GroqModelSecretKey = "nara.groq_model";
    public const string OpenRouterModelSecretKey = "nara.openrouter_model";
    public const string PersonaToneSecretKey = "nara.persona_tone";
    public const int MaxAdaptiveSteps = 3;

    /// <summary>
    /// Compact, token-efficient built-in keyboard shortcut knowledge embedded in Nara's systemInstruction
    /// (both NaraLiveProxyService and NaraAssistantService) so Nara can proactively fall back to press_key
    /// if browser_dom_action or Vision scan fails or times out.
    /// </summary>
    public const string BuiltInWebShortcutCheatSheet =
        "BUILT-IN WEB SHORTCUT CHEAT-SHEET (if browser_dom_action or Vision scan fails/times out, proactively use press_key with the matching site shortcut or suggest it cleanly): " +
        "YouTube: K/Space (play/pause), M (mute), F (fullscreen), T (theater), J/L (-10s/+10s), Left/Right (-5s/+5s), Shift+N (next video), C (captions), 0-9 (seek %). " +
        "TikTok: Space (play/pause), M (mute), L (like), Down/Up (next/prev video). " +
        "Bilibili: Space (play/pause), M (mute), F (fullscreen), W (widescreen), D (danmaku), Left/Right (seek). " +
        "General Browser: Ctrl+T (new tab), Ctrl+Shift+T (reopen tab), Ctrl+L (address bar), Alt+Left/Alt+Right (back/forward), F11 (fullscreen).";

    private const string GeminiApiBaseUrl = "https://generativelanguage.googleapis.com/v1beta/models";
    private const string OpenRouterChatCompletionsUrl = "https://openrouter.ai/api/v1/chat/completions";
    private const string OpenRouterAuthKeyUrl = "https://openrouter.ai/api/v1/auth/key";
    private const string GroqChatCompletionsUrl = "https://api.groq.com/openai/v1/chat/completions";
    private const string GroqAudioTranscriptionsUrl = "https://api.groq.com/openai/v1/audio/transcriptions";

    private const int GeminiEstimatedRpmLimit = 15;
    private const int GeminiEstimatedRpdLimit = 1500;
    private const int OpenRouterEstimatedFreeRpd = 50;
    private static readonly TimeSpan OpenRouterUsageCacheTtl = TimeSpan.FromSeconds(25);

    private const string EdgeTrustedClientToken = "6A5AA1D4EAFF4E9FB37E23D68491D6F4";
    private const string EdgeSecMsGecVersion = "1-130.0.2849.68";
    private const int MaxTtsCacheEntries = 64;
    private const int MaxMultiStepActions = 6;

    private static readonly HttpClient SharedAiHttp = new()
    {
        Timeout = TimeSpan.FromSeconds(30)
    };

    private static readonly Regex SecretRedactionRegex = new(
        @"(AQ\.[A-Za-z0-9._\-]{8,}|AIza[0-9A-Za-z_\-]{12,}|gsk_[0-9A-Za-z_\-]{12,}|sk-or-[0-9A-Za-z_\-]{8,}|Bearer\s+[A-Za-z0-9._\-]+|key=[^&\s""']+)",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex RateLimitDurationRegex = new(
        @"(?<val>\d+(?:\.\d+)?)(?<unit>ms|h|m|s)",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex MarkdownInlineRegex = new(
        @"(\*\*|__|~~|`|#{1,6}\s*)",
        RegexOptions.Compiled);

    private static readonly Regex WhitespaceCollapseRegex = new(
        @"\s+",
        RegexOptions.Compiled);

    private static readonly Regex ThinkBlockRegex = new(
        @"<think>[\s\S]*?</think>|<think>[\s\S]*$",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex EmbeddedJsonObjectRegex = new(
        @"\{[^{}]*(?:""(?:reqId|ok|acted|tabs|tabId|clickRef|needsTrustedClick|needsDrag|elements|status|error|message|url|title|video|videos|count|controls|reuseBlank|includePinned|remainingSeconds|totalSeconds|targetUtcMs)""[^{}]*)+\}",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex EmbeddedJsonArrayRegex = new(
        @"\[\s*\{[\s\S]*?\}\s*\]",
        RegexOptions.Compiled);

    private static readonly Regex InternalSnakeToolRegex = new(
        @"`?\b(?:open_app|open_url|window_action|take_screenshot|list_coredeck_status|set_audio_output|set_ai_provider|undo_last_action|get_system_status|toggle_phone_mic|set_phone_mic_loopback|camera_take_photo|camera_record_toggle|set_volume|toggle_gaming_mode|switch_display|switch_monitor|set_display_mode|run_deck_shortcut|list_deck_shortcuts|audio_control|get_page_snapshot|list_videos|click_video|read_video_info|read_page_text|search_on_page|player_control|reload_extension|scroll_container|switch_tab|list_tabs|close_tab|close_tabs|browser_dom_action|dom_action|click_element|show_screen_numbers|hide_screen_numbers|click_numbered_element|show_som_badges|hide_som_badges|click_som_badge|set_media_guardian|move_window_to_monitor|run_voice_routine|cancel_sleep_timer|sleep_timer|resume_last_watched|desktop_ui_inspect|desktop_ui_click|click_on_screen|scan_screen|search_pc_files|scroll_screen|auto_scroll|type_text|press_key|drag_mouse|hover_on_screen|double_click|right_click|refryt_control|refryt_get_state|discord_voice|save_memory|list_memories|run_memory|get_capabilities|skip_ad|skip_intro|extract_page|whatsapp_read|whatsapp_send)\b`?",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly HashSet<string> AllowedIntents = new(StringComparer.OrdinalIgnoreCase)
    {
        "muteMic", "unmuteMic", "toggleMic",
        "setVolume", "volumeUp", "volumeDown", "mute",
        "setAudioOutput", "setAiProvider", "reloadExtension", "scrollContainer",
        "undoLastAction", "getSystemStatus",
        "togglePhoneMic", "toggleGamingMode",
        "switchDisplay", "runDeckShortcut", "listDeckShortcuts",
        "lockPc", "sleepPc", "shutdownPc", "restartPc",
        "screenshot", "screenshotAll", "applyProfile",
        "mediaPlayPause", "mediaNext", "mediaPrev", "playerControl",
        "refrytControl", "refrytGetState",
        "switchMonitor", "switchTab",
        "openApp", "focusApp", "closeApp", "closeTab",
        "pressKey", "windowAction",
        "clickOnScreen", "scanScreen",
        "scrollUp", "scrollDown", "scrollLeft", "scrollRight", "autoScroll",
        "scrollSensitivityUp", "scrollSensitivityDown",
        "webSearch", "openUrl",
        "showScreenNumbers", "hideScreenNumbers", "clickNumberedElement",
        "runVoiceRoutine", "cancelSleepTimer", "resumeLastWatched",
        "discordSearchGuild", "discordJoinVoice", "discordLeaveVoice",
        "waSendDraft", "waUnreadDigest", "waSummarizeChat",
        "reply", "chat", "unknown"
    };

    public static IReadOnlyCollection<string> AllowedIntentNames => AllowedIntents;

    public static bool IsAllowedIntent(string? intent) =>
        !string.IsNullOrWhiteSpace(intent) && AllowedIntents.Contains(intent.Trim());

    private const int VisionMaxWidth = 1920;
    private const long VisionJpegQuality = 88;
    private const int ScrollInvalidateThreshold = 480;
    private static readonly TimeSpan ScanCacheTtl = TimeSpan.FromMinutes(5);

    private readonly DpapiSecretStore _secretStore;
    private readonly HttpClient _http;
    private readonly ConcurrentDictionary<string, byte[]> _ttsCache = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, DateTimeOffset> _modelCooldownUntil = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, DateTimeOffset> _visionCooldownUntil = new(StringComparer.OrdinalIgnoreCase);
    private readonly object _scanCacheGate = new();
    private NaraScreenScanCache? _scanCache;
    private int _accumulatedScrollSinceScan;
    private readonly NaraPinnedContextTracker _pinnedContext = new();
    private readonly DesktopUiAutomationService _desktopUi = new();
    private readonly object _circuitGate = new();
    private DateTimeOffset _geminiPrimaryCircuitOpenUntilUtc = DateTimeOffset.MinValue;

    // Optional CoreDeck bridges (wired by Coordinator in Program.cs without cross-worker coupling)
    private Func<Task<object>>? _bridgeGetStatus;
    private Func<bool, Task<object>>? _bridgeSetLoopback;
    private Func<Task<object>>? _bridgeTakeCameraPhoto;
    private Func<bool?, Task<object>>? _bridgeToggleCameraRecord;
    private Func<string, Task<object>>? _bridgeSetDisplayMode;
    private Func<string, Task<object>>? _bridgeSearchFiles;
    private Func<Task<object>>? _bridgeReloadExtension;
    private Func<Task<object>>? _bridgeGetSystemStatus;
    private Func<Task<string?>>? _activeContextProvider;
    private WhatsAppService? _whatsApp;
    private RefrytService? _refryt;

    public void AttachWhatsAppService(WhatsAppService whatsApp)
    {
        _whatsApp = whatsApp;
    }

    public void AttachRefrytService(RefrytService refryt)
    {
        _refryt = refryt;
    }

    // Provider usage & rate-limit telemetry (strictly in-memory, never leaks keys)
    private readonly object _usageGate = new();
    private DateOnly _geminiPacificDay = GetCurrentPacificDate(DateTimeOffset.UtcNow);
    private long _geminiDailyRequests;
    private long _geminiDailyTokens;
    private long _geminiPromptTokens;
    private long _geminiOutputTokens;
    private readonly Queue<DateTimeOffset> _geminiRpmWindow = new();

    private long _openRouterLocalRequests;
    private long _openRouterLocalTokens;
    private DateTimeOffset _openRouterCacheFetchedAt = DateTimeOffset.MinValue;
    private NaraProviderUsage? _openRouterCachedUsage;

    private long _groqLocalRequests;
    private long _groqLocalTokens;
    private int? _groqLimitRequests;
    private int? _groqRemainingRequests;
    private DateTimeOffset? _groqResetRequestsAtUtc;
    private int? _groqLimitTokens;
    private int? _groqRemainingTokens;
    private DateTimeOffset? _groqResetTokensAtUtc;

    public NaraAssistantService(DpapiSecretStore? secretStore = null, HttpClient? httpClient = null)
    {
        _secretStore = secretStore ?? new DpapiSecretStore();
        _http = httpClient ?? SharedAiHttp;
    }

    public static string AiLogPath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "CoreDeck",
        "logs",
        "nara_ai.log");

    public static string SanitizeLogText(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return string.Empty;
        return SecretRedactionRegex.Replace(text, "[REDACTED]");
    }

    private static void AppendAiLog(string line)
    {
        try
        {
            var path = AiLogPath;
            var dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            if (File.Exists(path) && new FileInfo(path).Length > 256 * 1024)
            {
                File.WriteAllText(path, string.Empty);
            }
            var reqTag = line.Contains("reqId=", StringComparison.Ordinal)
                ? string.Empty
                : $"reqId={Guid.NewGuid().ToString("N")[..8]} ";
            var safe = SanitizeLogText(line);
            File.AppendAllText(path, $"[{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss.fff}] {reqTag}{safe}{Environment.NewLine}");
        }
        catch { }
    }

    public static string ResolveVoiceForLocale(string? locale)
    {
        var clean = (locale ?? string.Empty).Trim().ToLowerInvariant();
        return clean.StartsWith("en") ? DefaultEnglishVoice : DefaultIndonesianVoice;
    }

    public static string NormalizeProvider(string? provider)
    {
        return (provider ?? "auto").Trim().ToLowerInvariant() switch
        {
            "gemini" => "gemini",
            "openrouter" => "openrouter",
            "groq" => "groq",
            _ => "auto"
        };
    }

    public static string NormalizeRoutingMode(string? routingMode, string? fallbackProvider = null)
    {
        var clean = (routingMode ?? string.Empty).Trim().ToLowerInvariant();
        if (string.IsNullOrEmpty(clean))
        {
            return NormalizeProvider(fallbackProvider) switch
            {
                "gemini" => "gemini",
                "groq" => "groq",
                "openrouter" => "openrouter",
                _ => "smart_hybrid"
            };
        }
        return clean switch
        {
            "smart_hybrid" or "hybrid" or "auto" => "smart_hybrid",
            "gemini" => "gemini",
            "groq" => "groq",
            "openrouter" => "openrouter",
            "single" => NormalizeProvider(fallbackProvider) switch
            {
                "gemini" => "gemini",
                "groq" => "groq",
                "openrouter" => "openrouter",
                _ => "smart_hybrid"
            },
            _ => "smart_hybrid"
        };
    }

    public static string NormalizeGroqModel(string? model)
    {
        var clean = (model ?? string.Empty).Trim();
        // Automatically migrate retired llama-3.3-70b-versatile (returns HTTP 404 on Groq)
        if (string.IsNullOrWhiteSpace(clean) ||
            clean.Equals("llama-3.3-70b-versatile", StringComparison.OrdinalIgnoreCase))
        {
            return GroqDefaultModel;
        }
        return clean;
    }

    public static string NormalizeGeminiModel(string? model)
    {
        var clean = (model ?? string.Empty).Trim();
        return string.IsNullOrWhiteSpace(clean) ? GeminiPrimaryModel : clean;
    }

    public static string NormalizeOpenRouterModel(string? model)
    {
        var clean = (model ?? string.Empty).Trim();
        return string.IsNullOrWhiteSpace(clean) ? OpenRouterPrimaryModel : clean;
    }

    /// <summary>
    /// Attaches optional live CoreDeck subsystem bridges so NaraAssistantService can invoke or report
    /// status across media, camera, display projection, files, and browser extension cleanly.
    /// </summary>
    public void AttachCoreDeckBridge(
        Func<Task<object>>? getStatus = null,
        Func<bool, Task<object>>? setLoopback = null,
        Func<Task<object>>? takeCameraPhoto = null,
        Func<bool?, Task<object>>? toggleCameraRecord = null,
        Func<string, Task<object>>? setDisplayMode = null,
        Func<string, Task<object>>? searchFiles = null,
        Func<Task<object>>? reloadExtension = null,
        Func<Task<object>>? getSystemStatus = null)
    {
        if (getStatus is not null) _bridgeGetStatus = getStatus;
        if (setLoopback is not null) _bridgeSetLoopback = setLoopback;
        if (takeCameraPhoto is not null) _bridgeTakeCameraPhoto = takeCameraPhoto;
        if (toggleCameraRecord is not null) _bridgeToggleCameraRecord = toggleCameraRecord;
        if (setDisplayMode is not null) _bridgeSetDisplayMode = setDisplayMode;
        if (searchFiles is not null) _bridgeSearchFiles = searchFiles;
        if (reloadExtension is not null) _bridgeReloadExtension = reloadExtension;
        if (getSystemStatus is not null) _bridgeGetSystemStatus = getSystemStatus;
    }

    public void AttachActiveContextProvider(Func<Task<string?>>? provider)
    {
        _activeContextProvider = provider;
    }

    public bool IsGeminiPrimaryCircuitOpen(DateTimeOffset? nowUtc = null)
    {
        var now = nowUtc ?? DateTimeOffset.UtcNow;
        lock (_circuitGate)
        {
            return now < _geminiPrimaryCircuitOpenUntilUtc;
        }
    }

    public DateTimeOffset GeminiPrimaryCircuitOpenUntilUtc
    {
        get { lock (_circuitGate) return _geminiPrimaryCircuitOpenUntilUtc; }
    }

    public void TripGeminiPrimaryCircuit(int statusCode, string source = "text", DateTimeOffset? nowUtc = null)
    {
        var now = nowUtc ?? DateTimeOffset.UtcNow;
        var until = now.Add(GeminiPrimaryCircuitCooldown);
        lock (_circuitGate)
        {
            _geminiPrimaryCircuitOpenUntilUtc = until;
        }
        AppendAiLog($"CIRCUIT_OPEN model={GeminiPrimaryModel} status={statusCode} source={source} cooldown={GeminiPrimaryCircuitCooldown.TotalSeconds:0}s until={until:O}");
    }

    public void ResetGeminiPrimaryCircuit()
    {
        lock (_circuitGate)
        {
            _geminiPrimaryCircuitOpenUntilUtc = DateTimeOffset.MinValue;
        }
    }

    /// <summary>
    /// Strips internal reasoning blocks (`&lt;think&gt;...&lt;/think&gt;`) emitted by reasoning models
    /// (Qwen3, DeepSeek-R1, GPT-OSS) before parsing JSON or displaying full replies.
    /// </summary>
    public static string StripThinkingTags(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return string.Empty;
        return ThinkBlockRegex.Replace(raw, string.Empty).Trim();
    }

    /// <summary>
    /// Strips `&lt;think&gt;...&lt;/think&gt;` tags from streaming transcript deltas WITHOUT calling Trim(),
    /// preserving every intentional leading or trailing space so words never glue together.
    /// </summary>
    public static string StripThinkingTagsPreserveSpaces(string? raw)
    {
        if (string.IsNullOrEmpty(raw)) return string.Empty;
        return ThinkBlockRegex.Replace(raw, string.Empty);
    }

    /// <summary>
    /// Single-Door Output Sanitizer applied to ALL user-facing chat/tool summaries &amp; live output
    /// before sending to phone/UI. Guarantees zero raw JSON objects/arrays (`{"reqId":...,"ok":true}`)
    /// and zero internal `snake_case` tool names ever leak to the user, converting raw JSON tool
    /// results into concise natural casual (or neutral/English) human replies.
    /// </summary>
    public static string SanitizeUserFacingOutput(
        string? raw,
        bool isEn = false,
        string? toolName = null,
        bool ok = true,
        string personaTone = "casual")
    {
        var isNeutral = string.Equals(personaTone, "neutral", StringComparison.OrdinalIgnoreCase);
        if (string.IsNullOrWhiteSpace(raw))
        {
            return BuildFriendlyToolFallback(toolName, ok, isEn, isNeutral);
        }

        var cleaned = StripThinkingTags(raw);
        cleaned = DesktopUiAutomationService.StripHiddenActiveContext(cleaned).Trim();
        if (string.IsNullOrWhiteSpace(cleaned))
        {
            return BuildFriendlyToolFallback(toolName, ok, isEn, isNeutral);
        }

        // 1. Standalone JSON object or JSON array -> extract clean human message or convert cleanly
        if ((cleaned.StartsWith('{') && cleaned.EndsWith('}')) ||
            (cleaned.StartsWith('[') && cleaned.EndsWith(']')))
        {
            try
            {
                using var doc = JsonDocument.Parse(cleaned);
                if (doc.RootElement.ValueKind == JsonValueKind.Object)
                {
                    var root = doc.RootElement;
                    bool jsonOk = !root.TryGetProperty("ok", out var okEl) || okEl.ValueKind != JsonValueKind.False;
                    var effectiveOk = ok && jsonOk;

                    if (root.TryGetProperty("message", out var msgEl) && msgEl.ValueKind == JsonValueKind.String)
                    {
                        var candidateMsg = msgEl.GetString()?.Trim();
                        if (!string.IsNullOrWhiteSpace(candidateMsg) &&
                            !candidateMsg.StartsWith('{') &&
                            !candidateMsg.StartsWith('['))
                        {
                            var sanitizedMsg = StripInternalToolNamesAndJson(candidateMsg);
                            if (!string.IsNullOrWhiteSpace(sanitizedMsg))
                            {
                                return sanitizedMsg;
                            }
                        }
                    }

                    if (!effectiveOk && root.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String)
                    {
                        var candidateErr = StripInternalToolNamesAndJson(errEl.GetString());
                        if (!string.IsNullOrWhiteSpace(candidateErr))
                        {
                            return candidateErr;
                        }
                    }

                    if (root.TryGetProperty("title", out var titleEl) && titleEl.ValueKind == JsonValueKind.String)
                    {
                        var pageTitle = titleEl.GetString()?.Trim();
                        if (!string.IsNullOrWhiteSpace(pageTitle) &&
                            string.Equals(toolName, "get_page_snapshot", StringComparison.OrdinalIgnoreCase))
                        {
                            var shortTitle = pageTitle.Length > 64 ? pageTitle[..61] + "..." : pageTitle;
                            return isEn
                                ? $"Read active page: {shortTitle}."
                                : (isNeutral ? $"Halaman aktif terbaca: {shortTitle}." : $"Udah gue baca halaman {shortTitle}.");
                        }
                    }

                    return BuildFriendlyToolFallback(toolName, effectiveOk, isEn, isNeutral);
                }

                if (doc.RootElement.ValueKind == JsonValueKind.Array)
                {
                    return BuildFriendlyToolFallback(toolName, ok, isEn, isNeutral);
                }
            }
            catch
            {
                // Looks like partial/malformed raw JSON blob -> convert cleanly instead of leaking braces
                return BuildFriendlyToolFallback(toolName, ok, isEn, isNeutral);
            }
        }

        // 2. Strip any embedded JSON payloads & internal snake_case tool names from prose
        var stripped = StripInternalToolNamesAndJson(cleaned);
        if (string.IsNullOrWhiteSpace(stripped))
        {
            return BuildFriendlyToolFallback(toolName, ok, isEn, isNeutral);
        }

        return stripped;
    }

    /// <summary>
    /// Sanitizes streaming transcript chunks (preserving leading and trailing spaces) while
    /// stripping raw JSON blobs and internal `snake_case` tool names so they never leak live.
    /// </summary>
    public static string SanitizeStreamingTextChunk(string? rawChunk)
    {
        if (string.IsNullOrEmpty(rawChunk)) return string.Empty;

        var trimmed = rawChunk.Trim();
        if ((trimmed.StartsWith('{') && trimmed.EndsWith('}')) ||
            (trimmed.StartsWith('[') && trimmed.EndsWith(']')))
        {
            if (trimmed.Contains("\"reqId\"", StringComparison.OrdinalIgnoreCase) ||
                trimmed.Contains("\"ok\"", StringComparison.OrdinalIgnoreCase) ||
                trimmed.Contains("\"acted\"", StringComparison.OrdinalIgnoreCase) ||
                trimmed.Contains("\"tabs\"", StringComparison.OrdinalIgnoreCase))
            {
                return string.Empty;
            }
        }

        bool hadLeadingSpace = char.IsWhiteSpace(rawChunk[0]);
        bool hadTrailingSpace = char.IsWhiteSpace(rawChunk[^1]);

        var s = EmbeddedJsonObjectRegex.Replace(rawChunk, " ");
        s = EmbeddedJsonArrayRegex.Replace(s, " ");
        s = InternalSnakeToolRegex.Replace(s, string.Empty);
        s = Regex.Replace(s, @"\(\s*\)", string.Empty);
        s = Regex.Replace(s, @"[ \t]{2,}", " ");

        if (string.IsNullOrWhiteSpace(s)) return string.Empty;

        if (hadLeadingSpace && !char.IsWhiteSpace(s[0])) s = " " + s;
        if (hadTrailingSpace && !char.IsWhiteSpace(s[^1])) s += " ";
        return s;
    }

    private static string StripInternalToolNamesAndJson(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return string.Empty;
        var s = EmbeddedJsonObjectRegex.Replace(text, " ");
        s = EmbeddedJsonArrayRegex.Replace(s, " ");
        s = InternalSnakeToolRegex.Replace(s, string.Empty);
        s = Regex.Replace(s, @"\(\s*\)", string.Empty);
        s = Regex.Replace(s, @"\s+([,.;:!?])", "$1");
        s = WhitespaceCollapseRegex.Replace(s, " ").Trim();
        return s;
    }

    private static string BuildFriendlyToolFallback(string? toolName, bool ok, bool isEn, bool isNeutral)
    {
        var tool = (toolName ?? string.Empty).Trim().ToLowerInvariant();
        if (!ok)
        {
            return tool switch
            {
                "switch_tab" => isEn
                    ? "Couldn't switch to that tab right now."
                    : (isNeutral ? "Belum berhasil berpindah tab." : "Belum bisa pindah ke tab itu nih."),
                "open_url" => isEn
                    ? "Couldn't open that page right now."
                    : (isNeutral ? "Gagal membuka halaman tersebut." : "Gagal buka halamannya nih."),
                "player_control" => isEn
                    ? "Couldn't control the media player right now."
                    : (isNeutral ? "Belum berhasil mengatur pemutar video." : "Player-nya belum bisa diatur nih."),
                "refryt_control" or "refryt_get_state" => isEn
                    ? "Couldn't reach Refryt right now."
                    : (isNeutral ? "Belum berhasil mengakses Refryt." : "Refryt belum bisa diakses nih."),
                _ => isEn
                    ? "Couldn't finish that right now."
                    : (isNeutral ? "Aksi tersebut belum berhasil dijalankan." : "Belum berhasil nih, coba bentar lagi ya.")
            };
        }

        return tool switch
        {
            "player_control" => isEn
                ? "Done, updated the player."
                : (isNeutral ? "Pemutar video sudah diatur." : "Sip, player-nya udah gue atur."),
            "refryt_control" => isEn
                ? "Updated Refryt playback."
                : (isNeutral ? "Pemutar musik Refryt sudah diatur." : "Sip, Refryt udah gue atur."),
            "refryt_get_state" => isEn
                ? "Checked Refryt status."
                : (isNeutral ? "Status Refryt sudah diperiksa." : "Status Refryt udah gue cek."),
            "switch_tab" => isEn
                ? "Switched browser tab."
                : (isNeutral ? "Tab browser sudah dipindahkan." : "Sip, tab-nya udah gue pindahin."),
            "open_url" => isEn
                ? "Opened the page."
                : (isNeutral ? "Halaman sudah dibuka." : "Sip, halamannya udah gue bukain."),
            "click_element" or "click_video" or "click_numbered_element" => isEn
                ? "Clicked it."
                : (isNeutral ? "Elemen sudah diklik." : "Udah gue klik ya."),
            "get_page_snapshot" or "read_page_text" or "read_video_info" => isEn
                ? "Checked the active page."
                : (isNeutral ? "Halaman aktif sudah dibaca." : "Halaman aktif udah gue cek."),
            "list_videos" => isEn
                ? "Checked the videos on screen."
                : (isNeutral ? "Daftar video sudah dicek." : "Daftar videonya udah gue cek."),
            "show_screen_numbers" => isEn
                ? "Numbers are shown on screen. Say 'hide numbers' or click × to dismiss."
                : (isNeutral ? "Nomor elemen sudah ditampilkan di layar." : "Nomornya udah gue tampilin di layar. Bilang 'matikan angka' atau klik × buat tutup."),
            "reload_extension" => isEn
                ? "Reloading browser extension."
                : (isNeutral ? "Ekstensi browser sedang dimuat ulang." : "Extension browser lagi gue reload."),
            "list_coredeck_status" => isEn
                ? "Checked CoreDeck status."
                : (isNeutral ? "Status CoreDeck sudah dicek." : "Status CoreDeck udah gue cek."),
            "desktop_ui_inspect" => isEn
                ? "Inspected active app controls."
                : (isNeutral ? "Kontrol aplikasi aktif sudah diperiksa." : "Tombol-tombol di app aktif udah gue cek."),
            "list_memories" => isEn
                ? "Loaded saved memories."
                : (isNeutral ? "Daftar memory sudah dimuat." : "Daftar memory udah gue cek."),
            "list_deck_shortcuts" => isEn
                ? "Loaded Deck shortcuts."
                : (isNeutral ? "Daftar shortcut Deck sudah dimuat." : "Daftar shortcut Deck udah gue cek."),
            "search_pc_files" => isEn
                ? "Searched PC files."
                : (isNeutral ? "Pencarian file selesai." : "File di PC udah gue cariin."),
            "get_capabilities" => isEn
                ? "Ready to help with CoreDeck."
                : (isNeutral ? "Daftar fitur CoreDeck siap." : "Fitur CoreDeck udah siap dipakai."),
            _ => isEn
                ? "Done."
                : (isNeutral ? "Sudah selesai." : "Sip, udah beres.")
        };
    }

    /// <summary>
    /// Strict non-Latin script filter rejecting stray Devanagari/Hindi (e.g. "प्रसाद"),
    /// CJK, Arabic, Hebrew, Cyrillic, Thai, Greek, and Hangul characters so Whisper and
    /// Gemini Live never pass garbled foreign-script transcriptions into Nara.
    /// </summary>
    public static bool ContainsDisallowedNonLatinScript(string? text)
    {
        if (string.IsNullOrEmpty(text)) return false;
        foreach (var ch in text)
        {
            int cp = ch;
            // Cyrillic (0400-052F), Greek (0370-03FF)
            if ((cp >= 0x0370 && cp <= 0x03FF) || (cp >= 0x0400 && cp <= 0x052F)) return true;
            // Hebrew, Arabic, Syriac, Thaana, Arabic Extended (0590-077F, 08A0-08FF, FB50-FDFF, FE70-FEFF)
            if ((cp >= 0x0590 && cp <= 0x077F) || (cp >= 0x08A0 && cp <= 0x08FF) ||
                (cp >= 0xFB50 && cp <= 0xFDFF) || (cp >= 0xFE70 && cp <= 0xFEFF)) return true;
            // Devanagari (0900-097F, A8E0-A8FF) & Indic scripts (0980-0DFF)
            if ((cp >= 0x0900 && cp <= 0x0DFF) || (cp >= 0xA8E0 && cp <= 0xA8FF)) return true;
            // Thai, Lao, Tibetan, Myanmar, Khmer (0E00-109F, 1780-17FF)
            if ((cp >= 0x0E00 && cp <= 0x109F) || (cp >= 0x1780 && cp <= 0x17FF)) return true;
            // Hangul (1100-11FF, 3130-318F, AC00-D7AF)
            if ((cp >= 0x1100 && cp <= 0x11FF) || (cp >= 0x3130 && cp <= 0x318F) ||
                (cp >= 0xAC00 && cp <= 0xD7AF)) return true;
            // Japanese Kana, Bopomofo, CJK Ideographs (3040-312F, 3400-4DBF, 4E00-9FFF, F900-FAFF)
            if ((cp >= 0x3040 && cp <= 0x312F) || (cp >= 0x3400 && cp <= 0x4DBF) ||
                (cp >= 0x4E00 && cp <= 0x9FFF) || (cp >= 0xF900 && cp <= 0xFAFF)) return true;
        }
        return false;
    }

    /// <summary>
    /// Anti-hallucination guard: detects empty, punctuation-only, non-Latin, or noise/gibberish speech
    /// so Nara asks back briefly instead of guessing destructive tools like close_tabs or mute.
    /// </summary>
    public static bool IsUnclearOrGibberishSpeech(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return true;
        if (ContainsDisallowedNonLatinScript(text)) return true;

        var trimmed = text.Trim();
        var alnumChars = new StringBuilder(trimmed.Length);
        foreach (var ch in trimmed)
        {
            if (char.IsLetterOrDigit(ch)) alnumChars.Append(char.ToLowerInvariant(ch));
        }
        var alnum = alnumChars.ToString();
        if (alnum.Length == 0) return true;
        if (alnum.Length == 1) return true;

        // Pure repeated single character like "aaaa" or "hhhh"
        bool allSame = true;
        for (int i = 1; i < alnum.Length; i++)
        {
            if (alnum[i] != alnum[0]) { allSame = false; break; }
        }
        if (allSame && alnum.Length >= 2) return true;

        // Pure hesitation fillers with no real command
        var lower = Regex.Replace(trimmed.ToLowerInvariant(), @"[^a-z0-9\s]", "").Trim();
        if (lower is "uh" or "um" or "umm" or "uhh" or "eh" or "ehh" or "hm" or "hmm" or "hmmm" or "erm" or "ah" or "ahh")
        {
            return true;
        }

        return false;
    }

    /// <summary>
    /// Wraps raw PCM16 mono audio bytes into a valid 44-byte RIFF/WAVE header in memory.
    /// If the input already starts with a valid RIFF/WAVE header, returns it directly.
    /// </summary>
    public static byte[] WrapPcm16ToWav(byte[] audioBytes, int sampleRate = 16000, short channels = 1, short bitsPerSample = 16)
    {
        if (audioBytes is null || audioBytes.Length == 0) return Array.Empty<byte>();
        if (audioBytes.Length >= 12 &&
            audioBytes[0] == (byte)'R' && audioBytes[1] == (byte)'I' && audioBytes[2] == (byte)'F' && audioBytes[3] == (byte)'F' &&
            audioBytes[8] == (byte)'W' && audioBytes[9] == (byte)'A' && audioBytes[10] == (byte)'V' && audioBytes[11] == (byte)'E')
        {
            return audioBytes;
        }

        int dataSize = audioBytes.Length;
        int byteRate = sampleRate * channels * (bitsPerSample / 8);
        short blockAlign = (short)(channels * (bitsPerSample / 8));
        int chunkSize = 36 + dataSize;

        var wav = new byte[44 + dataSize];
        using (var ms = new MemoryStream(wav, writable: true))
        using (var bw = new BinaryWriter(ms, Encoding.ASCII, leaveOpen: true))
        {
            bw.Write(Encoding.ASCII.GetBytes("RIFF"));
            bw.Write(chunkSize);
            bw.Write(Encoding.ASCII.GetBytes("WAVE"));
            bw.Write(Encoding.ASCII.GetBytes("fmt "));
            bw.Write(16); // PCM fmt chunk size
            bw.Write((short)1); // AudioFormat = PCM
            bw.Write(channels);
            bw.Write(sampleRate);
            bw.Write(byteRate);
            bw.Write(blockAlign);
            bw.Write(bitsPerSample);
            bw.Write(Encoding.ASCII.GetBytes("data"));
            bw.Write(dataSize);
            bw.Write(audioBytes);
        }
        return wav;
    }

    /// <summary>
    /// Transcribes raw 16kHz mono PCM16 or WAV audio via Groq Whisper (`whisper-large-v3-turbo`)
    /// with strict non-Latin script filtering.
    /// </summary>
    public async Task<NaraSttResult> TranscribeAudioGroqWhisperAsync(
        byte[] audioBytes,
        string? mimeType,
        string? locale,
        CancellationToken ct = default)
    {
        var sw = Stopwatch.StartNew();
        var langHint = (locale ?? "id_ID").Trim().ToLowerInvariant().StartsWith("en") ? "en" : "id";

        if (audioBytes is null || audioBytes.Length < 64)
        {
            return new NaraSttResult(false, string.Empty, langHint, 0, "groq", GroqWhisperModel, false, "Audio kosong atau terlalu pendek.");
        }

        var groqKey = _secretStore.GetSecret(GroqSecretKey)?.Trim();
        if (string.IsNullOrWhiteSpace(groqKey))
        {
            return new NaraSttResult(false, string.Empty, langHint, 0, "groq", GroqWhisperModel, false, "Groq API key belum diatur di Settings.");
        }

        bool isAlreadyWav = (!string.IsNullOrWhiteSpace(mimeType) && mimeType.Contains("wav", StringComparison.OrdinalIgnoreCase)) ||
                            (audioBytes.Length >= 12 && audioBytes[0] == (byte)'R' && audioBytes[1] == (byte)'I' &&
                             audioBytes[2] == (byte)'F' && audioBytes[3] == (byte)'F');
        var wavBytes = isAlreadyWav ? audioBytes : WrapPcm16ToWav(audioBytes, sampleRate: 16000, channels: 1, bitsPerSample: 16);

        try
        {
            using var form = new MultipartFormDataContent();
            var fileContent = new ByteArrayContent(wavBytes);
            fileContent.Headers.ContentType = new MediaTypeHeaderValue("audio/wav");
            form.Add(fileContent, "file", "audio.wav");
            form.Add(new StringContent(GroqWhisperModel), "model");
            form.Add(new StringContent(langHint), "language");
            form.Add(new StringContent("verbose_json"), "response_format");
            form.Add(new StringContent("0"), "temperature");

            using var req = new HttpRequestMessage(HttpMethod.Post, GroqAudioTranscriptionsUrl)
            {
                Content = form
            };
            req.Headers.Add("Authorization", $"Bearer {groqKey}");

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(15));
            using var resp = await _http.SendAsync(req, timeoutCts.Token);
            var rawBody = await resp.Content.ReadAsStringAsync(timeoutCts.Token);
            sw.Stop();

            RecordGroqRateLimitHeaders(resp.Headers, 0);

            if (!resp.IsSuccessStatusCode)
            {
                var summary = ExtractProviderErrorSummary((int)resp.StatusCode, rawBody);
                AppendAiLog($"STT_GROQ http_error status={(int)resp.StatusCode} ms={sw.ElapsedMilliseconds} detail={summary}");
                return new NaraSttResult(false, string.Empty, langHint, sw.ElapsedMilliseconds, "groq", GroqWhisperModel, false, summary);
            }

            string text = string.Empty;
            string detectedLang = langHint;
            try
            {
                using var doc = JsonDocument.Parse(rawBody);
                if (doc.RootElement.TryGetProperty("text", out var tEl) && tEl.ValueKind == JsonValueKind.String)
                {
                    text = (tEl.GetString() ?? string.Empty).Trim();
                }
                if (doc.RootElement.TryGetProperty("language", out var lEl) && lEl.ValueKind == JsonValueKind.String)
                {
                    var rawLang = lEl.GetString()?.Trim();
                    if (!string.IsNullOrWhiteSpace(rawLang)) detectedLang = rawLang;
                }
            }
            catch
            {
                text = rawBody.Trim();
            }

            if (ContainsDisallowedNonLatinScript(text))
            {
                AppendAiLog($"STT_GROQ rejected_non_latin ms={sw.ElapsedMilliseconds}");
                return new NaraSttResult(
                    Ok: false,
                    Text: string.Empty,
                    Language: detectedLang,
                    LatencyMs: sw.ElapsedMilliseconds,
                    Provider: "groq",
                    Model: GroqWhisperModel,
                    RejectedNonLatin: true,
                    Error: langHint == "en"
                        ? "Speech contained unsupported non-Latin script. Please repeat."
                        : "Transkripsi mengandung aksara non-Latin. Coba ulangi lagi.");
            }

            AppendAiLog($"STT_GROQ ok ms={sw.ElapsedMilliseconds} lang={detectedLang} len={text.Length}");
            return new NaraSttResult(
                Ok: true,
                Text: text,
                Language: detectedLang,
                LatencyMs: sw.ElapsedMilliseconds,
                Provider: "groq",
                Model: GroqWhisperModel,
                RejectedNonLatin: false,
                Error: null);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            sw.Stop();
            AppendAiLog($"STT_GROQ timeout ms={sw.ElapsedMilliseconds}");
            return new NaraSttResult(false, string.Empty, langHint, sw.ElapsedMilliseconds, "groq", GroqWhisperModel, false, "Groq Whisper STT timeout.");
        }
        catch (Exception ex)
        {
            sw.Stop();
            AppendAiLog($"STT_GROQ error type={ex.GetType().Name} msg={ex.Message}");
            return new NaraSttResult(false, string.Empty, langHint, sw.ElapsedMilliseconds, "groq", GroqWhisperModel, false, SanitizeLogText(ex.Message));
        }
    }

    /// <summary>
    /// Handles WhatsApp voice commands directly:
    /// - "cek WA yang belum dibaca" -> unread digest (skips excludeFromNara chats)
    /// - "ringkas grup <nama>" -> group/chat summary (respects excludeFromNara)
    /// - "bales <nama> bilang <pesan>" -> returns Confirmation Card (`RequiresConfirmation = true`, `PendingAction`), NEVER auto-sends!
    /// </summary>
    public async Task<NaraResolveResult?> TryHandleWhatsAppVoiceIntentAsync(
        string transcript,
        bool isEn,
        CancellationToken ct = default)
    {
        if (_whatsApp is null || string.IsNullOrWhiteSpace(transcript)) return null;

        var trimmed = transcript.Trim();
        var clean = Regex.Replace(trimmed.ToLowerInvariant(), @"^(?:hey|hai|halo|oke|ok|hi)?\s*(?:nara|jarvis)?\s*", string.Empty).Trim();

        // 1. Check unread WA ("cek WA yang belum dibaca", "ada pesan WA belum dibaca", "check unread whatsapp")
        if (Regex.IsMatch(clean, @"\b(?:cek|lihat|baca|ringkas|check|read)\b.*\b(?:wa|whatsapp)\b.*\b(?:belum\s+dibaca|unread|baru|masuk)\b") ||
            Regex.IsMatch(clean, @"\b(?:wa|whatsapp)\b.*\b(?:belum\s+dibaca|unread)\b") ||
            Regex.IsMatch(clean, @"\b(?:check|read)\s+(?:my\s+)?unread\s+(?:wa|whatsapp)\b"))
        {
            var (ok, reply) = await _whatsApp.HandleCheckUnreadVoiceAsync(isEn, ct);
            return new NaraResolveResult(
                Ok: ok,
                Intent: "waUnreadDigest",
                Target: null,
                SecondaryTarget: null,
                NumberValue: null,
                Reply: reply,
                Provider: "whatsapp:nara",
                Actions: Array.Empty<NaraActionStep>(),
                Model: "wa-digest");
        }

        // 2. Summarize WA group/chat ("ringkas grup <nama>", "ringkas chat WA <nama>", "summarize whatsapp group <name>")
        var sumMatch = Regex.Match(
            trimmed,
            @"(?:ringkas|rangkum|summarize|summary)\s+(?:(?:chat|pesan)\s+)?(?:(?:wa|whatsapp)\s+)?(?:grup|group|chat)\s+(?:(?:wa|whatsapp)\s+)?(.+)$",
            RegexOptions.IgnoreCase);
        if (sumMatch.Success)
        {
            var groupName = sumMatch.Groups[1].Value.Trim().TrimEnd('.', '?', '!');
            if (!string.IsNullOrWhiteSpace(groupName))
            {
                var (ok, reply) = await _whatsApp.HandleSummarizeGroupVoiceAsync(groupName, isEn, ct);
                return new NaraResolveResult(
                    Ok: ok,
                    Intent: "waSummarizeChat",
                    Target: groupName,
                    SecondaryTarget: null,
                    NumberValue: null,
                    Reply: reply,
                    Provider: "whatsapp:nara",
                    Actions: Array.Empty<NaraActionStep>(),
                    Model: "wa-summary");
            }
        }

        // 3. Draft reply with MANDATORY Confirmation Card ("bales <nama> bilang <pesan>", "balas WA <nama> bilang <pesan>", "reply whatsapp <name> saying <msg>")
        var replyMatch = Regex.Match(
            trimmed,
            @"(?:bales|balas|kirim\s+(?:wa|whatsapp|pesan\s+wa)|chat\s+(?:wa|whatsapp)|reply(?:\s+(?:wa|whatsapp))?(?:\s+to)?)\s+(?:(?:wa|whatsapp|ke)\s+)?(.+?)\s+(?:bilang|kalau|kalo|isi(?:nya)?|pesan(?:nya)?|saying|that)\s+(.+)$",
            RegexOptions.IgnoreCase);
        if (replyMatch.Success)
        {
            var contact = replyMatch.Groups[1].Value.Trim();
            var message = replyMatch.Groups[2].Value.Trim().Trim('"', '\'');
            var (ok, prompt, pending) = await _whatsApp.PrepareDraftReplyConfirmationAsync(contact, message, isEn, ct);
            return new NaraResolveResult(
                Ok: ok,
                Intent: "waSendDraft",
                Target: pending?.Jid ?? contact,
                SecondaryTarget: pending?.Text ?? message,
                NumberValue: null,
                Reply: prompt,
                Provider: "whatsapp:nara",
                Actions: Array.Empty<NaraActionStep>(),
                Model: "wa-confirm",
                SuppressRawToolBubble: true,
                RequiresConfirmation: pending is not null,
                PendingAction: pending);
        }

        return null;
    }

    /// <summary>
    /// General-purpose structured text/JSON generation reusing Nara's configured Gemini / Groq / OpenRouter keys.
    /// Used by WhatsApp AI superpowers (chat summary, unread digest, smart replies).
    /// </summary>
    public async Task<string?> GenerateStructuredAiTextAsync(
        string systemPrompt,
        string userPrompt,
        CancellationToken ct = default)
    {
        var cfg = GetPublicConfig();
        var geminiKey = _secretStore.GetSecret(GeminiSecretKey);
        var groqKey = _secretStore.GetSecret(GroqSecretKey);
        var openRouterKey = _secretStore.GetSecret(OpenRouterSecretKey);

        var attempts = BuildProviderRoutingOrder(
            cfg.RoutingMode,
            cfg.AutoFallback,
            NaraTaskKind.DirectAnswer,
            !string.IsNullOrWhiteSpace(geminiKey),
            !string.IsNullOrWhiteSpace(groqKey),
            !string.IsNullOrWhiteSpace(openRouterKey));

        foreach (var provider in attempts)
        {
            try
            {
                if (provider == "gemini" && !string.IsNullOrWhiteSpace(geminiKey))
                {
                    var url = $"https://generativelanguage.googleapis.com/v1beta/models/{Uri.EscapeDataString(cfg.GeminiModel)}:generateContent?key={Uri.EscapeDataString(geminiKey)}";
                    var body = JsonSerializer.Serialize(new
                    {
                        systemInstruction = new { parts = new[] { new { text = systemPrompt } } },
                        contents = new[] { new { role = "user", parts = new[] { new { text = userPrompt } } } },
                        generationConfig = new { temperature = 0.2, responseMimeType = "application/json" }
                    });
                    using var req = new HttpRequestMessage(HttpMethod.Post, url)
                    {
                        Content = new StringContent(body, Encoding.UTF8, "application/json")
                    };
                    using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    tCts.CancelAfter(TimeSpan.FromSeconds(18));
                    using var resp = await _http.SendAsync(req, tCts.Token);
                    if (resp.IsSuccessStatusCode)
                    {
                        var raw = await resp.Content.ReadAsStringAsync(tCts.Token);
                        using var doc = JsonDocument.Parse(raw);
                        if (doc.RootElement.TryGetProperty("candidates", out var cands) && cands.GetArrayLength() > 0)
                        {
                            var text = cands[0].GetProperty("content").GetProperty("parts")[0].GetProperty("text").GetString();
                            if (!string.IsNullOrWhiteSpace(text)) return text.Trim();
                        }
                    }
                }
                else if (provider == "groq" && !string.IsNullOrWhiteSpace(groqKey))
                {
                    var body = JsonSerializer.Serialize(new
                    {
                        model = cfg.GroqModel,
                        temperature = 0.2,
                        messages = new[]
                        {
                            new { role = "system", content = systemPrompt },
                            new { role = "user", content = userPrompt }
                        }
                    });
                    using var req = new HttpRequestMessage(HttpMethod.Post, "https://api.groq.com/openai/v1/chat/completions")
                    {
                        Content = new StringContent(body, Encoding.UTF8, "application/json")
                    };
                    req.Headers.Add("Authorization", $"Bearer {groqKey}");
                    using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    tCts.CancelAfter(TimeSpan.FromSeconds(15));
                    using var resp = await _http.SendAsync(req, tCts.Token);
                    if (resp.IsSuccessStatusCode)
                    {
                        var raw = await resp.Content.ReadAsStringAsync(tCts.Token);
                        using var doc = JsonDocument.Parse(raw);
                        var text = doc.RootElement.GetProperty("choices")[0].GetProperty("message").GetProperty("content").GetString();
                        if (!string.IsNullOrWhiteSpace(text)) return text.Trim();
                    }
                }
                else if (provider == "openrouter" && !string.IsNullOrWhiteSpace(openRouterKey))
                {
                    var body = JsonSerializer.Serialize(new
                    {
                        model = cfg.OpenRouterModel,
                        temperature = 0.2,
                        messages = new[]
                        {
                            new { role = "system", content = systemPrompt },
                            new { role = "user", content = userPrompt }
                        }
                    });
                    using var req = new HttpRequestMessage(HttpMethod.Post, "https://openrouter.ai/api/v1/chat/completions")
                    {
                        Content = new StringContent(body, Encoding.UTF8, "application/json")
                    };
                    req.Headers.Add("Authorization", $"Bearer {openRouterKey}");
                    using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    tCts.CancelAfter(TimeSpan.FromSeconds(18));
                    using var resp = await _http.SendAsync(req, tCts.Token);
                    if (resp.IsSuccessStatusCode)
                    {
                        var raw = await resp.Content.ReadAsStringAsync(tCts.Token);
                        using var doc = JsonDocument.Parse(raw);
                        var text = doc.RootElement.GetProperty("choices")[0].GetProperty("message").GetProperty("content").GetString();
                        if (!string.IsNullOrWhiteSpace(text)) return text.Trim();
                    }
                }
            }
            catch { }
        }
        return null;
    }

    /// <summary>
    /// Transcribes WhatsApp voice notes (OGG/Opus, MP3, M4A, WAV) using Groq Whisper or Gemini audio fallback.
    /// </summary>
    public async Task<NaraSttResult> TranscribeVoiceAudioAsync(
        byte[] audioBytes,
        string? mimeType,
        string? locale,
        CancellationToken ct = default)
    {
        var sw = Stopwatch.StartNew();
        var langHint = (locale ?? "id_ID").Trim().ToLowerInvariant().StartsWith("en") ? "en" : "id";
        var cleanMime = string.IsNullOrWhiteSpace(mimeType) ? "audio/ogg" : mimeType.Split(';')[0].Trim();

        var groqKey = _secretStore.GetSecret(GroqSecretKey)?.Trim();
        if (!string.IsNullOrWhiteSpace(groqKey))
        {
            try
            {
                var ext = cleanMime switch
                {
                    "audio/mpeg" or "audio/mp3" => "mp3",
                    "audio/mp4" or "audio/m4a" => "m4a",
                    "audio/wav" or "audio/x-wav" => "wav",
                    _ => "ogg"
                };
                using var form = new MultipartFormDataContent();
                var fileContent = new ByteArrayContent(audioBytes);
                fileContent.Headers.ContentType = new MediaTypeHeaderValue(cleanMime);
                form.Add(fileContent, "file", $"voice.{ext}");
                form.Add(new StringContent(GroqWhisperModel), "model");
                form.Add(new StringContent(langHint), "language");
                form.Add(new StringContent("verbose_json"), "response_format");

                using var req = new HttpRequestMessage(HttpMethod.Post, GroqAudioTranscriptionsUrl) { Content = form };
                req.Headers.Add("Authorization", $"Bearer {groqKey}");
                using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                tCts.CancelAfter(TimeSpan.FromSeconds(20));
                using var resp = await _http.SendAsync(req, tCts.Token);
                if (resp.IsSuccessStatusCode)
                {
                    var raw = await resp.Content.ReadAsStringAsync(tCts.Token);
                    using var doc = JsonDocument.Parse(raw);
                    var text = doc.RootElement.TryGetProperty("text", out var tEl) ? tEl.GetString()?.Trim() ?? "" : "";
                    if (!string.IsNullOrWhiteSpace(text))
                    {
                        return new NaraSttResult(true, text, langHint, sw.ElapsedMilliseconds, "groq", GroqWhisperModel, false, null);
                    }
                }
            }
            catch { }
        }

        // Fallback to Gemini inline audio transcription
        var geminiKey = _secretStore.GetSecret(GeminiSecretKey)?.Trim();
        if (!string.IsNullOrWhiteSpace(geminiKey))
        {
            try
            {
                var cfg = GetPublicConfig();
                var url = $"https://generativelanguage.googleapis.com/v1beta/models/{Uri.EscapeDataString(cfg.GeminiModel)}:generateContent?key={Uri.EscapeDataString(geminiKey)}";
                var payload = JsonSerializer.Serialize(new
                {
                    contents = new[]
                    {
                        new
                        {
                            role = "user",
                            parts = new object[]
                            {
                                new { text = "Transkrip audio voice note WhatsApp ini dengan akurat dalam Bahasa Indonesia (atau bahasa aslinya). Kembalikan hanya teks transkrip tanpa komentar tambahan." },
                                new { inlineData = new { mimeType = cleanMime, data = Convert.ToBase64String(audioBytes) } }
                            }
                        }
                    }
                });
                using var req = new HttpRequestMessage(HttpMethod.Post, url)
                {
                    Content = new StringContent(payload, Encoding.UTF8, "application/json")
                };
                using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                tCts.CancelAfter(TimeSpan.FromSeconds(25));
                using var resp = await _http.SendAsync(req, tCts.Token);
                if (resp.IsSuccessStatusCode)
                {
                    var raw = await resp.Content.ReadAsStringAsync(tCts.Token);
                    using var doc = JsonDocument.Parse(raw);
                    var text = doc.RootElement.GetProperty("candidates")[0].GetProperty("content").GetProperty("parts")[0].GetProperty("text").GetString()?.Trim() ?? "";
                    if (!string.IsNullOrWhiteSpace(text))
                    {
                        return new NaraSttResult(true, text, langHint, sw.ElapsedMilliseconds, "gemini", cfg.GeminiModel, false, null);
                    }
                }
            }
            catch { }
        }

        return new NaraSttResult(false, string.Empty, langHint, sw.ElapsedMilliseconds, "unconfigured", "", false, "Provider STT (Groq/Gemini) belum dikonfigurasi.");
    }

    /// <summary>
    /// Detects whether the user's message is English or Bahasa Indonesia, falling back to locale.
    /// </summary>
    public static bool DetectIsEnglish(string? transcript, string? locale)
    {
        var fallbackEn = (locale ?? "id_ID").Trim().ToLowerInvariant().StartsWith("en");
        if (string.IsNullOrWhiteSpace(transcript)) return fallbackEn;

        var lower = transcript.ToLowerInvariant();
        // Explicit target language override in user request
        if (lower.Contains("in english") || lower.Contains("bahasa inggris") || lower.Contains("ke inggris"))
            return true;
        if (lower.Contains("in indonesian") || lower.Contains("in indo") || lower.Contains("bahasa indonesia") || lower.Contains("pakai indo") || lower.Contains("ke indo"))
            return false;

        int enHits = 0;
        int idHits = 0;
        var tokens = Regex.Split(lower, @"[^a-z]+").Where(t => t.Length >= 2);
        foreach (var t in tokens)
        {
            if (t is "the" or "please" or "open" or "close" or "turn" or "set" or "volume" or "explain" or "summarize" or "translate" or "what" or "why" or "how" or "slower" or "faster" or "scroll" or "click" or "screen" or "switch" or "mute" or "unmute" or "stop" or "start" or "can" or "you" or "this" or "that" or "with" or "from" or "about" or "my" or "display" or "gaming" or "mode" or "shortcut" or "shortcuts" or "audio" or "output" or "phone" or "mic")
                enHits++;
            if (t is "buka" or "tutup" or "tolong" or "jelaskan" or "jelasin" or "ringkas" or "terjemahkan" or "apa" or "kenapa" or "gimana" or "bagaimana" or "pelan" or "pelanin" or "cepat" or "cepetin" or "klik" or "layar" or "pindah" or "matikan" or "matiin" or "nyalakan" or "nyalain" or "kecilkan" or "besarkan" or "turunkan" or "naikkan" or "suara" or "bisukan" or "berhenti" or "mulai" or "yang" or "itu" or "ini" or "dong" or "coba" or "pakai" or "pake" or "ke" or "di" or "dari" or "tentang" or "lu" or "lo" or "gua" or "gue" or "gak" or "ga" or "nggak" or "ngga" or "udah" or "udh" or "aja" or "pencet" or "tekan" or "geser" or "tarik" or "lihat" or "liat" or "kak" or "bro" or "sih" or "nih" or "deh" or "yuk" or "bang" or "banget" or "bgt" or "nonton" or "putar" or "lewati" or "iklan" or "tadi" or "lagi" or "mau" or "bisa" or "kasih" or "biar" or "terus" or "trus" or "abis" or "kiri" or "kanan" or "atas" or "bawah")
                idHits++;
        }

        if (enHits > idHits) return true;
        if (idHits > enHits) return false;
        return fallbackEn;
    }

    /// <summary>
    /// Detects requests asking to explain, summarize, translate, or clarify text already in conversation
    /// or pinned context (Bug #1 guard: MUST answer directly without calling browser_dom_action or bogus web searches).
    /// </summary>
    public static bool IsDirectContextExplainRequest(string? transcript)
    {
        if (string.IsNullOrWhiteSpace(transcript)) return false;
        var lower = transcript.Trim().ToLowerInvariant();
        if (lower.Contains("open ") || lower.Contains("buka ") || lower.Contains("search ") || lower.Contains("cari ") || lower.Contains("google ") || lower.Contains("youtube"))
        {
            return false;
        }
        return Regex.IsMatch(
            lower,
            @"\b(explain|summarize|summary|translate|meaning|clarify|elaborate|rephrase|simplify|jelaskan|jelasin|ringkas|ringkasan|rangkum|rangkuman|terjemahkan|terjemahin|artinya|maksudnya)\b",
            RegexOptions.IgnoreCase);
    }

    /// <summary>
    /// Classifies user transcript for Smart Hybrid Routing:
    /// - SimpleCommand -> 1-shot fast path via Groq (sub-second, 0 extra thinking)
    /// - DirectAnswer -> OpenRouter / Gemini direct reply from conversation/pinned context
    /// - ComplexTask -> Plan -> Act -> Verify (max 3 steps)
    /// </summary>
    public static NaraTaskKind ClassifyTaskKind(string transcript, IReadOnlyList<NaraHistoryTurn> history)
    {
        var lower = (transcript ?? string.Empty).Trim().ToLowerInvariant();
        if (IsDirectContextExplainRequest(lower))
        {
            return NaraTaskKind.DirectAnswer;
        }

        // Multi-step chain markers -> ComplexTask
        if (Regex.IsMatch(lower, @"\b(and then|then|after that|lalu|terus|kemudian|setelah itu|abis itu)\b"))
        {
            return NaraTaskKind.ComplexTask;
        }

        // Fast 1-shot simple PC commands -> SimpleCommand (Groq fast path)
        if (lower.Length <= 80 && Regex.IsMatch(
                lower,
                @"\b(volume|suara|mute|unmute|bisukan|pause|play|jeda|putar|next|prev|previous|open|buka|close|tutup|tab|scroll|gulir|slower|faster|pelan|cepat|screenshot|ss|lock|kunci|monitor|display|layar|gaming|sunshine|shortcut|audio|output|mic|mikrofon|minimize|maximize|fullscreen)\b"))
        {
            return NaraTaskKind.SimpleCommand;
        }

        // Conversational questions / reasoning
        if (lower.Contains('?') ||
            Regex.IsMatch(lower, @"^(what|who|why|how|when|where|can you|do you|tell me|apa|siapa|kenapa|bagaimana|gimana|kapan|dimana|bisakah|ceritakan)\b"))
        {
            return NaraTaskKind.DirectAnswer;
        }

        return lower.Length <= 48 ? NaraTaskKind.SimpleCommand : NaraTaskKind.ComplexTask;
    }

    /// <summary>
    /// Hard self-check: prevents Nara from claiming a command succeeded/saved when Ok == false.
    /// </summary>
    public static string? EnforceTruthfulFailureReply(bool ok, string? reply, bool isEn)
    {
        if (ok) return reply;
        if (string.IsNullOrWhiteSpace(reply)) return null;
        if (Regex.IsMatch(
                reply,
                @"\b(saved|done|executed|completed|opened|closed|switched|turned on|turned off|tersimpan|berhasil|selesai|sudah dibuka|sudah ditutup|sudah disimpan|sudah diatur)\b",
                RegexOptions.IgnoreCase))
        {
            return isEn
                ? "That action could not be executed."
                : "Aksi itu belum berhasil dijalankan nih.";
        }
        return reply;
    }

    /// <summary>
    /// Validates BOTH new Gemini API key format (`AQ...`) and classic format (`AIza...`).
    /// Rejects whitespace, control chars, or suspiciously short tokens.
    /// </summary>
    public static bool IsValidGeminiApiKey(string? rawKey)
    {
        if (string.IsNullOrWhiteSpace(rawKey)) return false;
        var key = rawKey.Trim();
        if (key.Length is < 16 or > 256) return false;
        if (key.Any(c => char.IsWhiteSpace(c) || char.IsControl(c))) return false;
        return key.StartsWith("AQ", StringComparison.Ordinal) ||
               key.StartsWith("AIza", StringComparison.Ordinal);
    }

    /// <summary>
    /// Validates OpenRouter API keys (`sk-or-...`).
    /// </summary>
    public static bool IsValidOpenRouterApiKey(string? rawKey)
    {
        if (string.IsNullOrWhiteSpace(rawKey)) return false;
        var key = rawKey.Trim();
        if (key.Length is < 16 or > 256) return false;
        if (key.Any(c => char.IsWhiteSpace(c) || char.IsControl(c))) return false;
        return key.StartsWith("sk-or-", StringComparison.Ordinal);
    }

    /// <summary>
    /// Validates Groq API keys (`gsk_...`).
    /// </summary>
    public static bool IsValidGroqApiKey(string? rawKey)
    {
        if (string.IsNullOrWhiteSpace(rawKey)) return false;
        var key = rawKey.Trim();
        if (key.Length is < 16 or > 256) return false;
        if (key.Any(c => char.IsWhiteSpace(c) || char.IsControl(c))) return false;
        return key.StartsWith("gsk_", StringComparison.Ordinal);
    }

    public static string NormalizePersonaTone(string? raw)
    {
        var t = (raw ?? string.Empty).Trim().ToLowerInvariant();
        return t is "neutral" or "netral" or "formal" or "sopan" ? "neutral" : "casual";
    }

    public string GetPersonaTone() => NormalizePersonaTone(_secretStore.GetSecret(PersonaToneSecretKey));

    public NaraPublicConfig GetPublicConfig()
    {
        var preferredProvider = NormalizeProvider(_secretStore.GetSecret(ProviderSecretKey));
        var routingMode = NormalizeRoutingMode(_secretStore.GetSecret(RoutingModeSecretKey), preferredProvider);
        var autoFallbackRaw = _secretStore.GetSecret(AutoFallbackSecretKey);
        var autoFallback = !bool.TryParse(autoFallbackRaw, out var parsedFb) || parsedFb;
        var personaTone = GetPersonaTone();

        var geminiKey = _secretStore.GetSecret(GeminiSecretKey);
        var openRouterKey = _secretStore.GetSecret(OpenRouterSecretKey);
        var groqKey = _secretStore.GetSecret(GroqSecretKey);

        var geminiModel = NormalizeGeminiModel(_secretStore.GetSecret(GeminiModelSecretKey));
        var groqModel = NormalizeGroqModel(_secretStore.GetSecret(GroqModelSecretKey));
        var openRouterModel = NormalizeOpenRouterModel(_secretStore.GetSecret(OpenRouterModelSecretKey));

        return new NaraPublicConfig(
            Provider: preferredProvider,
            GeminiConfigured: !string.IsNullOrWhiteSpace(geminiKey),
            GeminiKeyHint: DpapiSecretStore.MaskApiKeyHint(geminiKey),
            GroqConfigured: !string.IsNullOrWhiteSpace(groqKey),
            GroqKeyHint: DpapiSecretStore.MaskApiKeyHint(groqKey),
            TtsVoice: DefaultIndonesianVoice,
            OpenRouterConfigured: !string.IsNullOrWhiteSpace(openRouterKey),
            OpenRouterKeyHint: DpapiSecretStore.MaskApiKeyHint(openRouterKey),
            RoutingMode: routingMode,
            PreferredProvider: preferredProvider,
            AutoFallback: autoFallback,
            GeminiModel: geminiModel,
            GeminiLiveModel: GeminiLivePrimaryModel,
            GroqModel: groqModel,
            OpenRouterModel: openRouterModel,
            AvailableModels: new NaraAvailableModels(
                Gemini: AvailableGeminiModels,
                Groq: AvailableGroqModels,
                Openrouter: AvailableOpenRouterModels),
            PersonaTone: personaTone);
    }

    public (bool Ok, NaraPublicConfig Config, string? Error) UpdateConfig(
        string? provider,
        string? geminiApiKey,
        string? groqApiKey,
        string? openRouterApiKey = null,
        string? routingMode = null,
        string? preferredProvider = null,
        bool? autoFallback = null,
        string? geminiModel = null,
        string? groqModel = null,
        string? openRouterModel = null,
        string? personaTone = null)
    {
        if (!string.IsNullOrWhiteSpace(personaTone))
        {
            _secretStore.SetSecret(PersonaToneSecretKey, NormalizePersonaTone(personaTone));
        }
        // Validate any newly supplied non-empty keys before persisting anything.
        if (geminiApiKey is not null && geminiApiKey.Length > 0 && !IsValidGeminiApiKey(geminiApiKey))
        {
            return (false, GetPublicConfig(), "Invalid Gemini API key format (must start with AQ... or AIza...).");
        }

        if (openRouterApiKey is not null && openRouterApiKey.Length > 0 && !IsValidOpenRouterApiKey(openRouterApiKey))
        {
            return (false, GetPublicConfig(), "Invalid OpenRouter API key format (must start with sk-or-...).");
        }

        if (groqApiKey is not null && groqApiKey.Length > 0 && !IsValidGroqApiKey(groqApiKey))
        {
            return (false, GetPublicConfig(), "Invalid Groq API key format (must start with gsk_...).");
        }

        var effectivePref = preferredProvider ?? provider;
        if (effectivePref is not null)
        {
            var normPref = NormalizeProvider(effectivePref);
            _secretStore.SetSecret(ProviderSecretKey, normPref);
            if (routingMode is null)
            {
                _secretStore.SetSecret(RoutingModeSecretKey, normPref == "auto" ? "smart_hybrid" : normPref);
            }
        }

        if (routingMode is not null)
        {
            var normRoute = NormalizeRoutingMode(routingMode, effectivePref ?? _secretStore.GetSecret(ProviderSecretKey));
            _secretStore.SetSecret(RoutingModeSecretKey, normRoute);
            if (effectivePref is null)
            {
                _secretStore.SetSecret(ProviderSecretKey, normRoute == "smart_hybrid" ? "auto" : normRoute);
            }
        }

        if (autoFallback.HasValue)
        {
            _secretStore.SetSecret(AutoFallbackSecretKey, autoFallback.Value ? "true" : "false");
        }

        if (!string.IsNullOrWhiteSpace(geminiModel))
        {
            _secretStore.SetSecret(GeminiModelSecretKey, NormalizeGeminiModel(geminiModel));
        }

        if (!string.IsNullOrWhiteSpace(groqModel))
        {
            _secretStore.SetSecret(GroqModelSecretKey, NormalizeGroqModel(groqModel));
        }

        if (!string.IsNullOrWhiteSpace(openRouterModel))
        {
            _secretStore.SetSecret(OpenRouterModelSecretKey, NormalizeOpenRouterModel(openRouterModel));
        }

        if (geminiApiKey is not null)
        {
            _secretStore.SetSecret(GeminiSecretKey, geminiApiKey.Length == 0 ? null : geminiApiKey.Trim());
        }

        if (openRouterApiKey is not null)
        {
            _secretStore.SetSecret(OpenRouterSecretKey, openRouterApiKey.Length == 0 ? null : openRouterApiKey.Trim());
            lock (_usageGate)
            {
                _openRouterCachedUsage = null;
                _openRouterCacheFetchedAt = DateTimeOffset.MinValue;
            }
        }

        if (groqApiKey is not null)
        {
            _secretStore.SetSecret(GroqSecretKey, groqApiKey.Length == 0 ? null : groqApiKey.Trim());
        }

        var updated = GetPublicConfig();
        AppendAiLog($"CONFIG updated routing={updated.RoutingMode} pref={updated.PreferredProvider} autoFb={updated.AutoFallback} gemini={updated.GeminiConfigured}({updated.GeminiModel}) openrouter={updated.OpenRouterConfigured}({updated.OpenRouterModel}) groq={updated.GroqConfigured}({updated.GroqModel})");
        return (true, updated, null);
    }

    /// <summary>
    /// Runs a minimal live connectivity test against the specified AI provider using either the
    /// supplied candidate API key or the saved DPAPI key, measuring round-trip latency.
    /// Never logs or exposes raw API keys.
    /// </summary>
    public async Task<NaraProviderTestResult> TestProviderAsync(
        string? rawProvider,
        string? candidateApiKey = null,
        string? requestedModel = null,
        CancellationToken ct = default)
    {
        var provider = (rawProvider ?? string.Empty).Trim().ToLowerInvariant();
        if (provider is not ("gemini" or "groq" or "openrouter"))
        {
            return new NaraProviderTestResult(false, provider, string.Empty, 0, "Unsupported provider. Use gemini, groq, or openrouter.");
        }

        var cfg = GetPublicConfig();
        var apiKey = !string.IsNullOrWhiteSpace(candidateApiKey)
            ? candidateApiKey.Trim()
            : provider switch
            {
                "gemini" => _secretStore.GetSecret(GeminiSecretKey)?.Trim(),
                "groq" => _secretStore.GetSecret(GroqSecretKey)?.Trim(),
                _ => _secretStore.GetSecret(OpenRouterSecretKey)?.Trim()
            };

        var model = provider switch
        {
            "gemini" => NormalizeGeminiModel(requestedModel ?? cfg.GeminiModel),
            "groq" => NormalizeGroqModel(requestedModel ?? cfg.GroqModel),
            _ => NormalizeOpenRouterModel(requestedModel ?? cfg.OpenRouterModel)
        };

        if (string.IsNullOrWhiteSpace(apiKey))
        {
            return new NaraProviderTestResult(false, provider, model, 0, $"No {provider} API key configured.");
        }

        bool validFormat = provider switch
        {
            "gemini" => IsValidGeminiApiKey(apiKey),
            "groq" => IsValidGroqApiKey(apiKey),
            _ => IsValidOpenRouterApiKey(apiKey)
        };
        if (!validFormat)
        {
            return new NaraProviderTestResult(false, provider, model, 0, $"Invalid {provider} API key format.");
        }

        var sw = Stopwatch.StartNew();
        try
        {
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(12));

            if (provider == "gemini")
            {
                var url = $"{GeminiApiBaseUrl}/{model}:generateContent";
                var payload = new
                {
                    contents = new[] { new { role = "user", parts = new[] { new { text = "Reply OK." } } } },
                    generationConfig = new { maxOutputTokens = 8, temperature = 0.0, thinkingConfig = new { thinkingBudget = 0 } }
                };
                using var req = new HttpRequestMessage(HttpMethod.Post, url)
                {
                    Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
                };
                req.Headers.Add("x-goog-api-key", apiKey);
                using var resp = await _http.SendAsync(req, timeoutCts.Token);
                var body = await resp.Content.ReadAsStringAsync(timeoutCts.Token);

                if (resp.StatusCode == HttpStatusCode.BadRequest && body.Contains("thinkingConfig", StringComparison.OrdinalIgnoreCase))
                {
                    var retryPayload = new
                    {
                        contents = new[] { new { role = "user", parts = new[] { new { text = "Reply OK." } } } },
                        generationConfig = new { maxOutputTokens = 8, temperature = 0.0 }
                    };
                    using var retryReq = new HttpRequestMessage(HttpMethod.Post, url)
                    {
                        Content = new StringContent(JsonSerializer.Serialize(retryPayload), Encoding.UTF8, "application/json")
                    };
                    retryReq.Headers.Add("x-goog-api-key", apiKey);
                    using var retryResp = await _http.SendAsync(retryReq, timeoutCts.Token);
                    var retryBody = await retryResp.Content.ReadAsStringAsync(timeoutCts.Token);
                    sw.Stop();
                    if (retryResp.IsSuccessStatusCode)
                    {
                        RecordGeminiUsageFromJson(retryBody);
                        return new NaraProviderTestResult(true, provider, model, sw.ElapsedMilliseconds, $"Connected ({sw.ElapsedMilliseconds} ms)");
                    }
                    return new NaraProviderTestResult(false, provider, model, sw.ElapsedMilliseconds, ExtractProviderErrorSummary((int)retryResp.StatusCode, retryBody));
                }

                sw.Stop();
                if (resp.IsSuccessStatusCode)
                {
                    RecordGeminiUsageFromJson(body);
                    return new NaraProviderTestResult(true, provider, model, sw.ElapsedMilliseconds, $"Connected ({sw.ElapsedMilliseconds} ms)");
                }
                return new NaraProviderTestResult(false, provider, model, sw.ElapsedMilliseconds, ExtractProviderErrorSummary((int)resp.StatusCode, body));
            }
            else if (provider == "groq")
            {
                var payload = new
                {
                    model,
                    max_tokens = 8,
                    temperature = 0.0,
                    messages = new[] { new { role = "user", content = "Reply OK." } }
                };
                using var req = new HttpRequestMessage(HttpMethod.Post, GroqChatCompletionsUrl)
                {
                    Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
                };
                req.Headers.Add("Authorization", $"Bearer {apiKey}");
                using var resp = await _http.SendAsync(req, timeoutCts.Token);
                var body = await resp.Content.ReadAsStringAsync(timeoutCts.Token);
                sw.Stop();
                var tokens = resp.IsSuccessStatusCode ? ExtractOpenAiTotalTokens(body) : 0;
                RecordGroqRateLimitHeaders(resp.Headers, tokens);
                if (resp.IsSuccessStatusCode)
                {
                    return new NaraProviderTestResult(true, provider, model, sw.ElapsedMilliseconds, $"Connected ({sw.ElapsedMilliseconds} ms)");
                }
                return new NaraProviderTestResult(false, provider, model, sw.ElapsedMilliseconds, ExtractProviderErrorSummary((int)resp.StatusCode, body));
            }
            else
            {
                var payload = new
                {
                    model,
                    max_tokens = 8,
                    temperature = 0.0,
                    messages = new[] { new { role = "user", content = "Reply OK." } }
                };
                using var req = new HttpRequestMessage(HttpMethod.Post, OpenRouterChatCompletionsUrl)
                {
                    Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
                };
                req.Headers.Add("Authorization", $"Bearer {apiKey}");
                req.Headers.Add("HTTP-Referer", "https://coredeck.local");
                req.Headers.Add("X-Title", "CoreDeck Agent");
                using var resp = await _http.SendAsync(req, timeoutCts.Token);
                var body = await resp.Content.ReadAsStringAsync(timeoutCts.Token);
                sw.Stop();
                if (resp.IsSuccessStatusCode)
                {
                    var tokens = ExtractOpenAiTotalTokens(body);
                    lock (_usageGate)
                    {
                        _openRouterLocalRequests++;
                        _openRouterLocalTokens += tokens;
                    }
                    return new NaraProviderTestResult(true, provider, model, sw.ElapsedMilliseconds, $"Connected ({sw.ElapsedMilliseconds} ms)");
                }
                return new NaraProviderTestResult(false, provider, model, sw.ElapsedMilliseconds, ExtractProviderErrorSummary((int)resp.StatusCode, body));
            }
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            sw.Stop();
            return new NaraProviderTestResult(false, provider, model, sw.ElapsedMilliseconds, "Connection timed out.");
        }
        catch (Exception ex)
        {
            sw.Stop();
            return new NaraProviderTestResult(false, provider, model, sw.ElapsedMilliseconds, SanitizeLogText(ex.Message));
        }
    }

    private static string ExtractProviderErrorSummary(int statusCode, string rawBody)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawBody);
            if (doc.RootElement.TryGetProperty("error", out var errEl))
            {
                if (errEl.ValueKind == JsonValueKind.Object &&
                    errEl.TryGetProperty("message", out var msgEl) &&
                    msgEl.ValueKind == JsonValueKind.String)
                {
                    var msg = SanitizeLogText(msgEl.GetString());
                    if (msg.Length > 140) msg = msg[..140] + "...";
                    return $"HTTP {statusCode}: {msg}";
                }
                if (errEl.ValueKind == JsonValueKind.String)
                {
                    return $"HTTP {statusCode}: {SanitizeLogText(errEl.GetString())}";
                }
            }
        }
        catch { }
        return $"HTTP {statusCode}";
    }

    /// <summary>
    /// Cleans text before Edge Neural TTS synthesis: strips emojis, variation selectors,
    /// markdown tokens, bullet glyphs, and collapses extra whitespace so Nara speaks cleanly and quickly.
    /// </summary>
    public static string SanitizeTextForTts(string? rawText)
    {
        if (string.IsNullOrWhiteSpace(rawText)) return string.Empty;

        var stripped = MarkdownInlineRegex.Replace(rawText, " ");
        var sb = new StringBuilder(stripped.Length);

        for (int i = 0; i < stripped.Length; i++)
        {
            var ch = stripped[i];
            if (char.IsHighSurrogate(ch))
            {
                // Skip surrogate pairs (emojis & supplementary pictographs)
                if (i + 1 < stripped.Length && char.IsLowSurrogate(stripped[i + 1])) i++;
                sb.Append(' ');
                continue;
            }
            if (char.IsLowSurrogate(ch)) continue;

            // Strip variation selectors, zero-width joiner, dingbats, misc symbols, bullet glyphs
            if (ch is '\uFE0E' or '\uFE0F' or '\u200D' or '\u200B' or '\u2022' or '\u25CF' or '\u2713' or '\u2714')
            {
                sb.Append(' ');
                continue;
            }
            if (ch >= '\u2600' && ch <= '\u27BF')
            {
                sb.Append(' ');
                continue;
            }
            if (ch == '*')
            {
                sb.Append(' ');
                continue;
            }

            sb.Append(ch);
        }

        var cleaned = WhitespaceCollapseRegex.Replace(sb.ToString(), " ").Trim();
        if (cleaned.Length > 320)
        {
            var cut = cleaned.LastIndexOf(' ', 320);
            cleaned = cut >= 240 ? cleaned[..cut].TrimEnd(',', ';', ':') : cleaned[..320];
        }
        return cleaned;
    }

    public async Task<(bool Ok, byte[] AudioBytes, string Voice, string? Error)> SynthesizeNeuralTtsAsync(
        string? rawText,
        string? locale,
        CancellationToken ct = default)
    {
        var text = SanitizeTextForTts(rawText);
        var voice = ResolveVoiceForLocale(locale);
        if (string.IsNullOrWhiteSpace(text))
        {
            return (false, Array.Empty<byte>(), voice, "Teks kosong.");
        }

        var cacheKey = $"{voice}|{text}";
        if (_ttsCache.TryGetValue(cacheKey, out var cached) && cached.Length > 0)
        {
            return (true, cached, voice, null);
        }

        // 1. Primary: Fast pure-C# native Microsoft Edge Neural TTS WebSocket (zero Python / zero API key)
        try
        {
            var nativeMp3 = await SynthesizeViaNativeEdgeWebSocketAsync(voice, text, ct);
            if (nativeMp3.Length >= 128)
            {
                CacheTtsAudio(cacheKey, nativeMp3);
                return (true, nativeMp3, voice, null);
            }
        }
        catch
        {
            // Fall through to CLI fallback if available
        }

        // 2. Fallback: edge-tts CLI if installed
        var tempMp3 = Path.Combine(Path.GetTempPath(), $"coredeck_nara_{Guid.NewGuid():N}.mp3");
        try
        {
            var launched = await RunEdgeTtsProcessAsync(voice, text, tempMp3, ct);
            if (!launched || !File.Exists(tempMp3))
            {
                return (false, Array.Empty<byte>(), voice, "Edge Neural TTS tidak tersedia saat ini.");
            }

            var bytes = await File.ReadAllBytesAsync(tempMp3, ct);
            if (bytes.Length < 128)
            {
                return (false, Array.Empty<byte>(), voice, "Audio TTS kosong.");
            }

            CacheTtsAudio(cacheKey, bytes);
            return (true, bytes, voice, null);
        }
        catch (Exception ex)
        {
            return (false, Array.Empty<byte>(), voice, ex.Message);
        }
        finally
        {
            try { if (File.Exists(tempMp3)) File.Delete(tempMp3); } catch { }
        }
    }

    private void CacheTtsAudio(string key, byte[] bytes)
    {
        if (_ttsCache.Count >= MaxTtsCacheEntries)
        {
            _ttsCache.Clear();
        }
        _ttsCache[key] = bytes;
    }

    public static string GenerateEdgeSecMsGecToken(DateTimeOffset utcNow)
    {
        // Microsoft Edge ReadAloud Sec-MS-GEC: Windows FileTime ticks rounded down to 5-minute window
        const long winEpochOffsetSec = 11644473600L;
        long unixSec = utcNow.ToUnixTimeSeconds();
        long ticksSec = unixSec + winEpochOffsetSec;
        ticksSec -= ticksSec % 300;
        long ticks100Ns = ticksSec * 10_000_000L;
        var raw = $"{ticks100Ns}{EdgeTrustedClientToken}";
        var hash = SHA256.HashData(Encoding.ASCII.GetBytes(raw));
        return Convert.ToHexString(hash);
    }

    private static async Task<byte[]> SynthesizeViaNativeEdgeWebSocketAsync(
        string voice,
        string text,
        CancellationToken ct)
    {
        var connId = Guid.NewGuid().ToString("N");
        var secMsGec = GenerateEdgeSecMsGecToken(DateTimeOffset.UtcNow);
        var uri = new Uri(
            $"wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1" +
            $"?TrustedClientToken={EdgeTrustedClientToken}" +
            $"&Sec-MS-GEC={secMsGec}&Sec-MS-GEC-Version={EdgeSecMsGecVersion}" +
            $"&ConnectionId={connId}");

        using var ws = new ClientWebSocket();
        ws.Options.KeepAliveInterval = TimeSpan.Zero;
        ws.Options.SetRequestHeader("Origin", "chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold");
        ws.Options.SetRequestHeader("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0");
        ws.Options.SetRequestHeader("Pragma", "no-cache");
        ws.Options.SetRequestHeader("Cache-Control", "no-cache");

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(TimeSpan.FromSeconds(6));
        var token = timeoutCts.Token;

        await ws.ConnectAsync(uri, token);

        var timestamp = DateTime.UtcNow.ToString("ddd MMM dd yyyy HH:mm:ss 'GMT+0000 (Coordinated Universal Time)'",
            System.Globalization.CultureInfo.InvariantCulture);

        var configMsg =
            $"X-Timestamp:{timestamp}\r\n" +
            "Content-Type:application/json; charset=utf-8\r\n" +
            "Path:speech.config\r\n\r\n" +
            "{\"context\":{\"synthesis\":{\"audio\":{\"metadataoptions\":{\"sentenceBoundaryEnabled\":\"false\",\"wordBoundaryEnabled\":\"false\"},\"outputFormat\":\"audio-24khz-48kbitrate-mono-mp3\"}}}}";

        await ws.SendAsync(Encoding.UTF8.GetBytes(configMsg), WebSocketMessageType.Text, true, token);

        var escapedText = SecurityElement.Escape(text) ?? text;
        var lang = voice.StartsWith("en-US", StringComparison.OrdinalIgnoreCase)
            ? "en-US"
            : (voice.StartsWith("en-GB", StringComparison.OrdinalIgnoreCase) ? "en-GB" : "id-ID");
        var ssml =
            $"<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='{lang}'>" +
            $"<voice name='{voice}'><prosody pitch='+0Hz' rate='+5%' volume='+0%'>{escapedText}</prosody></voice></speak>";

        var ssmlMsg =
            $"X-RequestId:{connId}\r\n" +
            "Content-Type:application/ssml+xml\r\n" +
            $"X-Timestamp:{timestamp}Z\r\n" +
            "Path:ssml\r\n\r\n" +
            ssml;

        await ws.SendAsync(Encoding.UTF8.GetBytes(ssmlMsg), WebSocketMessageType.Text, true, token);

        using var audioOut = new MemoryStream(16384);
        var recvBuf = new byte[16384];
        using var frameMs = new MemoryStream(16384);

        while (ws.State == WebSocketState.Open && !token.IsCancellationRequested)
        {
            frameMs.SetLength(0);
            WebSocketReceiveResult res;
            do
            {
                res = await ws.ReceiveAsync(recvBuf, token);
                if (res.MessageType == WebSocketMessageType.Close) break;
                frameMs.Write(recvBuf, 0, res.Count);
            }
            while (!res.EndOfMessage);

            if (res.MessageType == WebSocketMessageType.Close) break;

            if (res.MessageType == WebSocketMessageType.Text)
            {
                var txt = Encoding.UTF8.GetString(frameMs.GetBuffer(), 0, (int)frameMs.Length);
                if (txt.Contains("Path:turn.end", StringComparison.OrdinalIgnoreCase))
                {
                    break;
                }
            }
            else if (res.MessageType == WebSocketMessageType.Binary && frameMs.Length > 2)
            {
                var buf = frameMs.GetBuffer();
                int totalLen = (int)frameMs.Length;
                int headerLen = (buf[0] << 8) | buf[1];
                int audioStart = 2 + headerLen;
                if (audioStart < totalLen)
                {
                    var headerStr = Encoding.ASCII.GetString(buf, 2, headerLen);
                    if (headerStr.Contains("Path:audio", StringComparison.OrdinalIgnoreCase))
                    {
                        audioOut.Write(buf, audioStart, totalLen - audioStart);
                    }
                }
            }
        }

        try
        {
            if (ws.State == WebSocketState.Open)
            {
                await ws.CloseAsync(WebSocketCloseStatus.NormalClosure, "done", CancellationToken.None);
            }
        }
        catch { }

        return audioOut.ToArray();
    }

    /// <summary>
    /// Deterministic 0-token (~1ms) fast-path intent matcher executed BEFORE calling any cloud AI.
    /// Guarantees high-precision routing for critical local commands without hallucination:
    /// - Audio output routing (`setAudioOutput`: pc / phone / both — NEVER `mute`!)
    /// - Browser extension reload (`reloadExtension` -> `chrome.runtime.reload()`)
    /// - AI provider switching (`setAiProvider`: auto / groq / gemini / openrouter)
    /// - Phone-as-Mic toggle (`togglePhoneMic`: on / off / toggle)
    /// </summary>
    public static NaraResolveResult? TryMatchDeterministicFastPath(string? rawTranscript, bool isEn)
    {
        var original = (rawTranscript ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(original)) return null;

        var clean = Regex.Replace(original.ToLowerInvariant(), @"[^\w\s+]", " ");
        clean = WhitespaceCollapseRegex.Replace(clean, " ").Trim();
        clean = Regex.Replace(clean, @"^(?:hey|hai|halo|oke|ok|hi)\s+", string.Empty).Trim();
        clean = Regex.Replace(clean, @"^(?:nara|jarvis)\s+", string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(clean)) return null;

        // 1. Browser Extension Reload ("reload extension", "muat ulang extension", "refresh extension")
        if (Regex.IsMatch(clean, @"\b(?:reload|muat\s+ulang|refresh|restart)\s+(?:browser\s+|chrome\s+|helium\s+|coredeck\s+)?(?:extension|ekstensi|ext)\b") ||
            Regex.IsMatch(clean, @"\b(?:extension|ekstensi)\s+(?:reload|refresh|restart)\b"))
        {
            var reply = isEn
                ? "Reloading CoreDeck browser extension cleanly."
                : "Extension CoreDeck lagi direload tanpa nutup tab.";
            var step = new NaraActionStep("reloadExtension", null, null, null);
            return new NaraResolveResult(
                Ok: true,
                Intent: "reloadExtension",
                Target: null,
                SecondaryTarget: null,
                NumberValue: null,
                Reply: reply,
                Provider: "local",
                Actions: new[] { step },
                Model: "fast-path");
        }

        // 2. AI Provider Switching ("mode auto", "ganti ke groq", "mode gemini", "ganti ke openrouter")
        string? targetProvider = null;
        if (Regex.IsMatch(clean, @"^(?:(?:mode|provider|ai)\s+(?:auto|smart\s+hybrid)|(?:auto|smart\s+hybrid)\s+mode|(?:ganti|pindah|ubah|switch|set|pakai|pake|use)\s+(?:ke\s+|to\s+|provider\s+|model\s+|ai\s+)*(?:mode\s+)?(?:auto|smart\s+hybrid))$"))
        {
            targetProvider = "auto";
        }
        else if (Regex.IsMatch(clean, @"^(?:(?:mode|provider|ai)\s+groq|groq\s+mode|(?:ganti|pindah|ubah|switch|set|pakai|pake|use)\s+(?:ke\s+|to\s+|provider\s+|model\s+|ai\s+)*(?:mode\s+)?groq)$"))
        {
            targetProvider = "groq";
        }
        else if (Regex.IsMatch(clean, @"^(?:(?:mode|provider|ai)\s+gemini|gemini\s+mode|(?:ganti|pindah|ubah|switch|set|pakai|pake|use)\s+(?:ke\s+|to\s+|provider\s+|model\s+|ai\s+)*(?:mode\s+)?gemini)$"))
        {
            targetProvider = "gemini";
        }
        else if (Regex.IsMatch(clean, @"^(?:(?:mode|provider|ai)\s+open\s*router|open\s*router\s+mode|(?:ganti|pindah|ubah|switch|set|pakai|pake|use)\s+(?:ke\s+|to\s+|provider\s+|model\s+|ai\s+)*(?:mode\s+)?open\s*router)$"))
        {
            targetProvider = "openrouter";
        }

        if (targetProvider is not null)
        {
            var label = targetProvider switch
            {
                "groq" => "Groq",
                "gemini" => "Gemini",
                "openrouter" => "OpenRouter",
                _ => "Auto (Smart Hybrid)"
            };
            var reply = isEn
                ? $"Switched AI provider to {label}."
                : $"Provider AI diganti ke {label}.";
            var step = new NaraActionStep("setAiProvider", targetProvider, null, null);
            return new NaraResolveResult(
                Ok: true,
                Intent: "setAiProvider",
                Target: targetProvider,
                SecondaryTarget: null,
                NumberValue: null,
                Reply: reply,
                Provider: "local",
                Actions: new[] { step },
                Model: "fast-path");
        }

        // 3. Phone-as-Mic Toggle ("mic HP on/off", "nyalakan mic HP", "phone mic off")
        bool mentionsPhoneMic =
            Regex.IsMatch(clean, @"\b(?:mic|mik|mikrofon|microphone)\s+(?:hp|hape|handphone|ponsel|phone)\b") ||
            Regex.IsMatch(clean, @"\b(?:phone|hp|hape|handphone)\s+(?:mic|mik|mikrofon|microphone)\b");
        if (mentionsPhoneMic)
        {
            string state;
            if (Regex.IsMatch(clean, @"\b(?:off|mati|matikan|matiin|nonaktif|nonaktifkan|disable|stop|tutup)\b"))
            {
                state = "off";
            }
            else if (Regex.IsMatch(clean, @"\b(?:on|nyala|nyalakan|nyalain|hidup|hidupkan|aktif|aktifkan|enable|start|buka)\b"))
            {
                state = "on";
            }
            else
            {
                state = "toggle";
            }

            var reply = state switch
            {
                "on" => isEn ? "Phone microphone turned on." : "Mic HP udah gue nyalain.",
                "off" => isEn ? "Phone microphone turned off." : "Mic HP udah gue matiin.",
                _ => isEn ? "Toggled phone microphone." : "Status mic HP udah gue ubah."
            };
            var step = new NaraActionStep("togglePhoneMic", state, null, null);
            return new NaraResolveResult(
                Ok: true,
                Intent: "togglePhoneMic",
                Target: state,
                SecondaryTarget: null,
                NumberValue: null,
                Reply: reply,
                Provider: "local",
                Actions: new[] { step },
                Model: "fast-path");
        }

        // 4. Audio Output Routing ("pindah ke speaker HP", "audio HP", "speaker PC", "both" — NEVER `mute`!)
        bool mentionsMicWord = Regex.IsMatch(clean, @"\b(?:mic|mik|mikrofon|microphone)\b");
        if (!mentionsMicWord)
        {
            string? audioMode = null;
            if (Regex.IsMatch(clean, @"^(?:(?:pindah|ganti|ubah|switch|set|pakai|pake|output|audio|suara|speaker)\s+)*(?:ke\s+|to\s+)?(?:speaker\s+|audio\s+|suara\s+|output\s+)?(?:both|keduanya|pc\s*(?:\+|dan|and)\s*(?:hp|phone)|(?:hp|phone)\s*(?:\+|dan|and)\s*pc)$") ||
                Regex.IsMatch(clean, @"\b(?:audio|speaker|suara|output)\s+(?:ke\s+|to\s+)?(?:both|keduanya|pc\s*(?:\+|dan|and)\s*(?:hp|phone)|(?:hp|phone)\s*(?:\+|dan|and)\s*pc)\b"))
            {
                audioMode = "both";
            }
            else if (Regex.IsMatch(clean, @"\b(?:speaker|audio|suara|output)\s+(?:ke\s+|di\s+|to\s+)?(?:hp|hape|phone|handphone|ponsel|mobile)\b") ||
                     Regex.IsMatch(clean, @"\b(?:pindah|ganti|ubah|switch|set|alihkan|routing|route)\s+(?:(?:output|audio|suara|speaker)\s+)?(?:ke\s+|to\s+)(?:speaker\s+)?(?:hp|hape|phone|handphone|ponsel|mobile)\b") ||
                     Regex.IsMatch(clean, @"^(?:phone|hp)\s+(?:speaker|audio|output)$"))
            {
                audioMode = "phone";
            }
            else if (Regex.IsMatch(clean, @"\b(?:speaker|audio|suara|output)\s+(?:ke\s+|di\s+|to\s+)?(?:pc|laptop|komputer|desktop)\b") ||
                     Regex.IsMatch(clean, @"\b(?:pindah|ganti|ubah|switch|set|alihkan|routing|route)\s+(?:(?:output|audio|suara|speaker)\s+)?(?:ke\s+|to\s+)(?:speaker\s+)?(?:pc|laptop|komputer|desktop)\b") ||
                     Regex.IsMatch(clean, @"^(?:pc|laptop)\s+(?:speaker|audio|output)$"))
            {
                audioMode = "pc";
            }

            if (audioMode is not null)
            {
                var label = audioMode switch
                {
                    "phone" => isEn ? "Phone speaker" : "speaker HP",
                    "both" => isEn ? "PC + Phone" : "PC + HP",
                    _ => isEn ? "PC speaker" : "speaker PC"
                };
                var reply = isEn
                    ? $"Switched audio output to {label}."
                    : $"Output audio dipindah ke {label}.";
                var step = new NaraActionStep("setAudioOutput", audioMode, null, null);
                return new NaraResolveResult(
                    Ok: true,
                    Intent: "setAudioOutput",
                    Target: audioMode,
                    SecondaryTarget: null,
                    NumberValue: null,
                    Reply: reply,
                    Provider: "local",
                    Actions: new[] { step },
                    Model: "fast-path");
            }
        }

        // 5. Undo Last Action ("undo", "batalkan aksi terakhir", "buka lagi tab tadi")
        if (Regex.IsMatch(clean, @"^(?:undo(?:\s+last(?:\s+action)?)?|batalkan\s+(?:aksi\s+)?(?:terakhir|tadi)|balikin\s+(?:yang\s+)?tadi|buka\s+(?:lagi|ulang)\s+tab\s+(?:tadi|terakhir)|reopen\s+(?:last\s+)?tab)$"))
        {
            var reply = isEn
                ? "Undoing the last action."
                : "Membatalkan aksi terakhir.";
            var step = new NaraActionStep("undoLastAction", null, null, null);
            return new NaraResolveResult(
                Ok: true,
                Intent: "undoLastAction",
                Target: null,
                SecondaryTarget: null,
                NumberValue: null,
                Reply: reply,
                Provider: "local",
                Actions: new[] { step },
                Model: "fast-path");
        }

        // 6. System Status ("cek status sistem", "suhu laptop", "status pc", "system status", "cek baterai", "cek ram")
        if (Regex.IsMatch(clean, @"^(?:(?:cek|lihat|check|get|show)\s+)?(?:status\s+(?:sistem|system|pc|laptop)|system\s+status|suhu\s+(?:laptop|pc|cpu|gpu)|cek\s+(?:suhu|ram|baterai|battery|cpu|dgpu))$"))
        {
            var reply = isEn
                ? "Checking PC system status."
                : "Bentar, gue cek status PC dulu.";
            var step = new NaraActionStep("getSystemStatus", null, null, null);
            return new NaraResolveResult(
                Ok: true,
                Intent: "getSystemStatus",
                Target: null,
                SecondaryTarget: null,
                NumberValue: null,
                Reply: reply,
                Provider: "local",
                Actions: new[] { step },
                Model: "fast-path");
        }

        // 7. Fast-Path Fullscreen ("fullscreen", "fullscreen it", "full screen", "layar penuh", "bikin fullscreen", "toggle fullscreen")
        // Routes deterministically to player_control("fullscreen") + F fallback — NEVER Vision click_on_screen!
        if (Regex.IsMatch(clean, @"^(?:(?:bikin|jadiin|buat|make|go|enter|exit|keluar|toggle|kasih|tolong|coba)\s+)*(?:it\s+)?(?:full\s*screen|layar\s+penuh(?:in)?|penuhin\s+layar)(?:\s+(?:it|dong|ya|please|nya|sekarang|now))?$"))
        {
            var reply = isEn ? "Toggled fullscreen." : "Sip, udah gue toggle fullscreen.";
            var step = new NaraActionStep("playerControl", "fullscreen", null, null);
            return new NaraResolveResult(true, "playerControl", "fullscreen", null, null, reply, "local", new[] { step }, "fast-path");
        }

        // 8. 1-Tab Reuse Quick Open ("open yt", "buka yt", "open youtube", "buka youtube")
        if (Regex.IsMatch(clean, @"^(?:open|buka|bukain)\s+(?:yt|youtube)(?:\s+(?:dong|ya|please))?$"))
        {
            const string ytUrl = "https://www.youtube.com/";
            var reply = isEn ? "Opening YouTube." : "Sip, gue bukain YouTube.";
            var step = new NaraActionStep("openUrl", ytUrl, null, null);
            return new NaraResolveResult(true, "openUrl", ytUrl, null, null, reply, "local", new[] { step }, "fast-path");
        }

        // 9. Smart Switch Tab ("next tab", "tab selanjutnya", "prev tab", "tab sebelumnya", "pindah ke tab 2", "pindah ke tab youtube")
        if (Regex.IsMatch(clean, @"^(?:(?:pindah|geser|ganti|switch|go)\s+(?:ke\s+|to\s+)?)?(?:next\s+tab|tab\s+(?:selanjutnya|berikutnya|kanan|next))$"))
        {
            var reply = isEn ? "Switching to the next tab." : "Sip, pindah ke tab selanjutnya.";
            var step = new NaraActionStep("switchTab", "next", null, null);
            return new NaraResolveResult(true, "switchTab", "next", null, null, reply, "local", new[] { step }, "fast-path");
        }
        if (Regex.IsMatch(clean, @"^(?:(?:pindah|geser|ganti|switch|go)\s+(?:ke\s+|to\s+)?)?(?:prev(?:ious)?\s+tab|tab\s+(?:sebelumnya|kiri|prev(?:ious)?))$"))
        {
            var reply = isEn ? "Switching to the previous tab." : "Sip, pindah ke tab sebelumnya.";
            var step = new NaraActionStep("switchTab", "prev", null, null);
            return new NaraResolveResult(true, "switchTab", "prev", null, null, reply, "local", new[] { step }, "fast-path");
        }
        var switchTabIdxMatch = Regex.Match(clean, @"^(?:(?:pindah|ganti|buka|bukain|switch|go)\s+(?:ke\s+|to\s+)?)?tab\s+(?:nomor\s+|no\s+|ke\s+)?(\d{1,2})(?:\s+(?:dong|ya|please))?$");
        if (switchTabIdxMatch.Success && int.TryParse(switchTabIdxMatch.Groups[1].Value, out var tabIdx) && tabIdx >= 1)
        {
            var reply = isEn ? $"Switching to tab {tabIdx}." : $"Sip, pindah ke tab {tabIdx}.";
            var step = new NaraActionStep("switchTab", null, null, tabIdx);
            return new NaraResolveResult(true, "switchTab", null, null, tabIdx, reply, "local", new[] { step }, "fast-path");
        }
        var switchTabQueryMatch = Regex.Match(clean, @"^(?:pindah(?:in)?|ganti|switch|go)\s+(?:ke\s+|to\s+)?tab\s+(?:ke\s+|to\s+)?(?<q>[a-z0-9][a-z0-9\s\.\-]{0,40})$");
        if (!switchTabQueryMatch.Success)
        {
            switchTabQueryMatch = Regex.Match(clean, @"^(?:pindah(?:in)?|ganti|switch|go)\s+tab\s+(?:ke\s+|to\s+)(?<q>[a-z0-9][a-z0-9\s\.\-]{0,40})$");
        }
        if (!switchTabQueryMatch.Success)
        {
            switchTabQueryMatch = Regex.Match(clean, @"^(?:switch|go)\s+to\s+(?<q>[a-z0-9][a-z0-9\s\.\-]{0,30})\s+tab$");
        }
        if (switchTabQueryMatch.Success)
        {
            var q = Regex.Replace(switchTabQueryMatch.Groups["q"].Value.Trim(), @"\s+(?:dong|ya|please)$", string.Empty).Trim();
            if (!string.IsNullOrWhiteSpace(q))
            {
                var reply = isEn ? $"Switching to the {q} tab." : $"Sip, gue pindahin ke tab {q}.";
                var step = new NaraActionStep("switchTab", q, null, null);
                return new NaraResolveResult(true, "switchTab", q, null, null, reply, "local", new[] { step }, "fast-path");
            }
        }

        // 10. Set-of-Mark ("kasih nomor" / "matikan angka" / "buka nomor 9")
        if (Regex.IsMatch(clean, @"\b(?:matikan|matiin|tutup|hilangkan|hilangin|hapus|sembunyikan|hide|close|dismiss|clear)\s+(?:nomor|angka|numbers?|badges?)\b"))
        {
            var reply = isEn ? "Screen numbers hidden." : "Oke, nomor di layar udah dimatiin.";
            var step = new NaraActionStep("hideScreenNumbers", null, null, null);
            return new NaraResolveResult(true, "hideScreenNumbers", null, null, null, reply, "local", new[] { step }, "fast-path");
        }
        if (Regex.IsMatch(clean, @"\b(?:kasih|tampilkan|munculin|tunjukin|show)\s+(?:nomor|angka|numbers?)\b"))
        {
            var reply = isEn ? "Showing numbered badges on screen." : "Sip, nomornya udah gue tampilin di layar.";
            var step = new NaraActionStep("showScreenNumbers", null, null, null);
            return new NaraResolveResult(true, "showScreenNumbers", null, null, null, reply, "local", new[] { step }, "fast-path");
        }
        var somNumMatch = Regex.Match(clean, @"\b(?:buka|klik|pilih|tekan|pencet|open|click|pick)\s+(?:nomor|angka|no|number)\s*(\d{1,2})\b");
        if (somNumMatch.Success && int.TryParse(somNumMatch.Groups[1].Value, out var somNum) && somNum >= 1)
        {
            var reply = isEn ? $"Opening item number {somNum}." : $"Sip, gue buka nomor {somNum}.";
            var step = new NaraActionStep("clickNumberedElement", null, null, somNum);
            return new NaraResolveResult(true, "clickNumberedElement", null, null, somNum, reply, "local", new[] { step }, "fast-path");
        }

        // 11. Voice Routines & Managed Sleep Timer (Check CANCEL strictly BEFORE START!)
        if (Regex.IsMatch(clean, @"\b(?:batalin|batalkan|batal|cancel|matikan|matiin|stop|hapus|off)\s+(?:mode\s+tidur|sleep\s+timer|sleep\s+mode|timer\s+tidur|tidur)\b") ||
            Regex.IsMatch(clean, @"\b(?:sleep\s+timer|timer\s+tidur|mode\s+tidur)\s+(?:batal|batalin|batalkan|cancel|off|mati|matikan|matiin|stop)\b"))
        {
            var reply = isEn ? "Cancelled the sleep timer." : "Oke, sleep timer udah gue batalin.";
            var step = new NaraActionStep("cancelSleepTimer", null, null, null);
            return new NaraResolveResult(true, "cancelSleepTimer", null, null, null, reply, "local", new[] { step }, "fast-path");
        }
        if (Regex.IsMatch(clean, @"\b(?:mode\s+nonton|watch\s+mode|cinema\s+mode|movie\s+mode)\b"))
        {
            var reply = isEn ? "Activating Watch Mode." : "Oke, mode nonton aktif.";
            var step = new NaraActionStep("runVoiceRoutine", "watch", null, null);
            return new NaraResolveResult(true, "runVoiceRoutine", "watch", null, null, reply, "local", new[] { step }, "fast-path");
        }
        var sleepRoutineMatch = Regex.Match(clean, @"\b(?:mode\s+tidur|sleep\s+mode|sleep\s+timer|timer\s+tidur)(?:\s+(?:selama|in|for)?\s*(\d{1,3})\s*(?:menit|min|minutes?))?\b");
        if (!sleepRoutineMatch.Success)
        {
            sleepRoutineMatch = Regex.Match(clean, @"\b(?:tidur|sleep)\s+(?:selama\s+|in\s+|for\s+)?(\d{1,3})\s*(?:menit|min|minutes?)\b");
        }
        if (sleepRoutineMatch.Success)
        {
            int mins = 30;
            if (sleepRoutineMatch.Groups[1].Success && int.TryParse(sleepRoutineMatch.Groups[1].Value, out var parsedMins))
            {
                mins = Math.Clamp(parsedMins, 1, 240);
            }
            var reply = isEn ? $"Sleep timer set for {mins} minutes." : $"Sip, sleep timer dipasang {mins} menit lagi.";
            var step = new NaraActionStep("runVoiceRoutine", "sleep", null, mins);
            return new NaraResolveResult(true, "runVoiceRoutine", "sleep", null, mins, reply, "local", new[] { step }, "fast-path");
        }

        // 12. Local Resume History ("lanjutin anime", "lanjut nonton")
        if (Regex.IsMatch(clean, @"\b(?:lanjutin|lanjut|resume)\s+(?:anime|nonton|film|video|episode|tontonan)\b"))
        {
            var reply = isEn ? "Opening your last watched video." : "Oke, gue bukain tontonan lo yang tadi.";
            var step = new NaraActionStep("resumeLastWatched", null, null, null);
            return new NaraResolveResult(true, "resumeLastWatched", null, null, null, reply, "local", new[] { step }, "fast-path");
        }

        // 12b. Primary Music App Smart Routing -> strictly Refryt (NEVER Helium/Chrome/YouTube!)
        var refrytHit = TryMatchRefrytSmartRoutingFastPath(clean, isEn);
        if (refrytHit is not null)
        {
            return refrytHit;
        }

        // 13. Deterministic Hotkey Fast-Path ("do alt f4", "alt f4", "press alt f4", "tekan alt f4", "ctrl w", "ctrl shift t", etc.)
        // Maps directly to `pressKey` with normalized combo tokens so hotkeys NEVER fall through to `closeApp` with an empty target (HTTP 400).
        if (TryParseDeterministicHotkey(clean, out var hotkeyTokens))
        {
            var combo = string.Join("+", hotkeyTokens);
            var reply = isEn ? $"Pressed {combo}." : $"Udah gue pencet {combo}.";
            var step = new NaraActionStep("pressKey", combo, null, null);
            return new NaraResolveResult(true, "pressKey", combo, null, null, reply, "local", new[] { step }, "fast-path");
        }

        return null;
    }

    /// <summary>
    /// Deterministic smart music routing: Refryt (`refryt.exe`) is the user's PRIMARY music app.
    /// Routes commands like "open my music app", "buka aplikasi musik gue", "buka music app",
    /// "play song not in helium", "puter lagu di luar browser/youtube", "putar lagu di refryt",
    /// and "lagu apa yang lagi diputer di refryt" strictly to Refryt — NEVER to Helium/Chrome/YouTube!
    /// </summary>
    private static NaraResolveResult? TryMatchRefrytSmartRoutingFastPath(string clean, bool isEn)
    {
        if (string.IsNullOrWhiteSpace(clean)) return null;

        bool mentionsRefryt = Regex.IsMatch(clean, @"\brefryt\b");
        bool mentionsMusicApp = Regex.IsMatch(clean, @"\b(?:(?:my|the)\s+)?music\s+app\b|\b(?:aplikasi|app)\s+musik(?:\s+(?:gue|gua|aku|saya|ku))?\b");
        bool mentionsOutsideBrowser = Regex.IsMatch(
            clean,
            @"\b(?:not\s+in|outside(?:\s+of)?|bukan\s+di|di\s*luar|selain\s+di)\s+(?:the\s+)?(?:helium|browser|youtube|yt|chrome)(?:\s+(?:youtube|yt|browser|helium))*\b");

        // A. Query live Refryt state ("lagu apa yang lagi diputer di refryt", "cek refryt", "what's playing on refryt")
        if ((mentionsRefryt || mentionsMusicApp) &&
            (Regex.IsMatch(clean, @"\b(?:lagu\s+apa|musik\s+apa|lagi\s+(?:muter|puter|putar|play|mainin)\s+apa|apa\s+yang\s+(?:lagi\s+)?(?:diputer|diputar|main)|what(?:\s*s|\s+is)?\s+(?:song\s+(?:is\s+)?)?playing|currently\s+playing|now\s+playing)\b") ||
             Regex.IsMatch(clean, @"^(?:cek|check|lihat|status|info|state)\s+(?:refryt|(?:my\s+)?music\s+app|aplikasi\s+musik(?:\s+(?:gue|gua|ku))?)$") ||
             Regex.IsMatch(clean, @"^(?:refryt|(?:my\s+)?music\s+app|aplikasi\s+musik(?:\s+(?:gue|gua|ku))?)\s+(?:status|state|info|lagi\s+apa|muter\s+apa|lagi\s+muter\s+apa)$")))
        {
            var reply = isEn ? "Checking what's playing on Refryt." : "Bentar, gue cek Refryt dulu.";
            var step = new NaraActionStep("refrytGetState", null, null, null);
            return new NaraResolveResult(true, "refrytGetState", null, null, null, reply, "local", new[] { step }, "fast-path");
        }

        bool hasPlayVerb = Regex.IsMatch(clean, @"\b(?:play|putar|puter|puterin|putarin|setel|setelin|mainkan|mainin|dengerin|denger)\b");

        // B. Close Refryt / close music app (strictly exclude play commands so song titles like "Exit Music" never trigger close!)
        if ((mentionsRefryt || mentionsMusicApp) &&
            !hasPlayVerb &&
            Regex.IsMatch(clean, @"^(?:tolong\s+|coba\s+)?(?:close|quit|exit|kill|stop|tutup|matikan|matiin|keluar)\b|\b(?:refryt|music\s+app|aplikasi\s+musik(?:\s+(?:gue|gua|ku))?)\s+(?:close|quit|exit|kill|stop|tutup|matikan|matiin)$"))
        {
            var reply = isEn ? "Closing Refryt." : "Sip, gue tutup Refryt.";
            var step = new NaraActionStep("refrytControl", "close", null, null);
            return new NaraResolveResult(true, "refrytControl", "close", null, null, reply, "local", new[] { step }, "fast-path");
        }

        // C. Open / launch Refryt / "open my music app" / "buka aplikasi musik gue" / "buka music app"
        if ((mentionsRefryt || mentionsMusicApp) &&
            Regex.IsMatch(clean, @"^(?:tolong\s+|coba\s+)?(?:open|launch|start|buka|bukain|nyalain|nyalakan|jalanin|jalankan)\b") &&
            !Regex.IsMatch(clean, @"\b(?:lagu|song|track|play|putar|puter|setel)\b"))
        {
            var reply = isEn ? "Opening Refryt." : "Sip, gue bukain Refryt.";
            var step = new NaraActionStep("refrytControl", "launch", null, null);
            return new NaraResolveResult(true, "refrytControl", "launch", null, null, reply, "local", new[] { step }, "fast-path");
        }

        // D. Play song in Refryt / music app OR explicitly NOT in Helium/browser/YouTube
        if (hasPlayVerb && (mentionsRefryt || mentionsMusicApp || mentionsOutsideBrowser))
        {
            var stripped = Regex.Replace(
                clean,
                @"\b(?:di\s+refryt|in\s+refryt|on\s+refryt|pakai\s+refryt|pake\s+refryt|via\s+refryt|refryt|" +
                @"(?:di|in|on)\s+(?:(?:my|the)\s+)?music\s+app|(?:di|pakai|pake)\s+(?:aplikasi|app)\s+musik(?:\s+(?:gue|gua|aku|saya|ku))?|" +
                @"(?:not\s+in|outside(?:\s+of)?|bukan\s+di|di\s*luar|selain\s+di)\s+(?:the\s+)?(?:helium|browser|youtube|yt|chrome)(?:\s+(?:youtube|yt|browser|helium))*)\b",
                " ");
            stripped = Regex.Replace(
                stripped,
                @"^(?:tolong\s+|coba\s+)?(?:play|putar|puter|puterin|putarin|setel|setelin|mainkan|mainin|dengerin|denger)\s*",
                string.Empty);
            stripped = Regex.Replace(
                stripped,
                @"^(?:a\s+|some\s+|my\s+|the\s+)?(?:lagu|musik|song|songs|music|track)\b\s*",
                string.Empty);
            stripped = Regex.Replace(stripped, @"\b(?:dong|ya|please|pls|aja|sekarang|now|gue|gua)\b", " ");
            stripped = WhitespaceCollapseRegex.Replace(stripped, " ").Trim();

            if (!string.IsNullOrWhiteSpace(stripped) &&
                stripped is not ("lagu" or "musik" or "song" or "music" or "track" or "di" or "in" or "on"))
            {
                var reply = isEn ? $"Playing {stripped} in Refryt." : $"Sip, gue puter {stripped} di Refryt.";
                var step = new NaraActionStep("refrytControl", "play_track", stripped, null);
                return new NaraResolveResult(true, "refrytControl", "play_track", stripped, null, reply, "local", new[] { step }, "fast-path");
            }

            var playReply = isEn ? "Playing music in Refryt." : "Sip, gue puter musik di Refryt.";
            var playStep = new NaraActionStep("refrytControl", "play", null, null);
            return new NaraResolveResult(true, "refrytControl", "play", null, null, playReply, "local", new[] { playStep }, "fast-path");
        }

        // E. Explicit Refryt / music app playback & volume controls
        if (mentionsRefryt || mentionsMusicApp)
        {
            if (Regex.IsMatch(clean, @"\b(?:pause|jeda|berhenti|stop\s+lagu)\b"))
            {
                var step = new NaraActionStep("refrytControl", "pause", null, null);
                return new NaraResolveResult(true, "refrytControl", "pause", null, null,
                    isEn ? "Paused Refryt." : "Refryt udah dijeda.", "local", new[] { step }, "fast-path");
            }
            if (Regex.IsMatch(clean, @"\b(?:resume|lanjut|lanjutin|play\s+pause|play)\b"))
            {
                var step = new NaraActionStep("refrytControl", "play", null, null);
                return new NaraResolveResult(true, "refrytControl", "play", null, null,
                    isEn ? "Resuming Refryt." : "Refryt udah dilanjutin.", "local", new[] { step }, "fast-path");
            }
            if (Regex.IsMatch(clean, @"\b(?:next|skip|berikutnya|selanjutnya|ganti\s+lagu)\b"))
            {
                var step = new NaraActionStep("refrytControl", "next", null, null);
                return new NaraResolveResult(true, "refrytControl", "next", null, null,
                    isEn ? "Skipping to next track in Refryt." : "Pindah ke lagu berikutnya di Refryt.", "local", new[] { step }, "fast-path");
            }
            if (Regex.IsMatch(clean, @"\b(?:prev|previous|sebelumnya|mundur\s+lagu|balik\s+lagu)\b"))
            {
                var step = new NaraActionStep("refrytControl", "prev", null, null);
                return new NaraResolveResult(true, "refrytControl", "prev", null, null,
                    isEn ? "Going to previous track in Refryt." : "Balik ke lagu sebelumnya di Refryt.", "local", new[] { step }, "fast-path");
            }
            if (Regex.IsMatch(clean, @"\b(?:shuffle|acak)\b"))
            {
                var step = new NaraActionStep("refrytControl", "shuffle", null, null);
                return new NaraResolveResult(true, "refrytControl", "shuffle", null, null,
                    isEn ? "Toggling shuffle in Refryt." : "Toggle shuffle di Refryt.", "local", new[] { step }, "fast-path");
            }
            if (Regex.IsMatch(clean, @"\b(?:repeat|ulang|loop)\b"))
            {
                var step = new NaraActionStep("refrytControl", "repeat", null, null);
                return new NaraResolveResult(true, "refrytControl", "repeat", null, null,
                    isEn ? "Updating repeat mode in Refryt." : "Ubah mode repeat di Refryt.", "local", new[] { step }, "fast-path");
            }
            if (Regex.IsMatch(clean, @"\bunmute\b"))
            {
                var step = new NaraActionStep("refrytControl", "unmute", null, null);
                return new NaraResolveResult(true, "refrytControl", "unmute", null, null,
                    isEn ? "Unmuting Refryt." : "Unmute Refryt.", "local", new[] { step }, "fast-path");
            }
            if (Regex.IsMatch(clean, @"\b(?:mute|bisukan|senyap)\b"))
            {
                var step = new NaraActionStep("refrytControl", "mute", null, null);
                return new NaraResolveResult(true, "refrytControl", "mute", null, null,
                    isEn ? "Muting Refryt." : "Mute Refryt.", "local", new[] { step }, "fast-path");
            }
            var volNumMatch = Regex.Match(clean, @"\b(?:volume|vol|suara)\b.*?\b(\d{1,3})\b|\b(\d{1,3})\s*(?:%|persen|percent)\b");
            if (volNumMatch.Success)
            {
                var rawNum = volNumMatch.Groups[1].Success ? volNumMatch.Groups[1].Value : volNumMatch.Groups[2].Value;
                if (int.TryParse(rawNum, out var volPct))
                {
                    volPct = Math.Clamp(volPct, 0, 100);
                    var step = new NaraActionStep("refrytControl", "set_volume", null, volPct);
                    return new NaraResolveResult(true, "refrytControl", "set_volume", null, volPct,
                        isEn ? $"Setting Refryt volume to {volPct}%." : $"Volume Refryt gue set ke {volPct}%.",
                        "local", new[] { step }, "fast-path");
                }
            }
            if (Regex.IsMatch(clean, @"\b(?:vol(?:ume)?\s*up|naik(?:in|kan)?|gede(?:in)?|besar(?:in|kan)?|keras(?:in|kan)?|louder|up)\b"))
            {
                var step = new NaraActionStep("refrytControl", "vol_up", null, null);
                return new NaraResolveResult(true, "refrytControl", "vol_up", null, null,
                    isEn ? "Turning up Refryt volume." : "Volume Refryt dinaikin.", "local", new[] { step }, "fast-path");
            }
            if (Regex.IsMatch(clean, @"\b(?:vol(?:ume)?\s*down|turun(?:in|kan)?|kecil(?:in|kan)?|pelan(?:in|kan)?|quieter|down)\b"))
            {
                var step = new NaraActionStep("refrytControl", "vol_down", null, null);
                return new NaraResolveResult(true, "refrytControl", "vol_down", null, null,
                    isEn ? "Turning down Refryt volume." : "Volume Refryt dikecilin.", "local", new[] { step }, "fast-path");
            }
        }

        return null;
    }

    private async Task<NaraResolveResult> ExecuteRefrytFastPathAsync(
        NaraResolveResult fastHit,
        bool isEn,
        CancellationToken ct)
    {
        if (_refryt is null) return fastHit;

        if (string.Equals(fastHit.Intent, "refrytGetState", StringComparison.OrdinalIgnoreCase))
        {
            var snap = await _refryt.GetSnapshotAsync(ct);
            string reply;
            if (!snap.IsRunning)
            {
                var lastTitle = snap.NowPlaying?.Title;
                reply = isEn
                    ? (lastTitle is not null ? $"Refryt is closed. Last track was {lastTitle}." : "Refryt is not running right now.")
                    : (lastTitle is not null ? $"Refryt lagi tutup. Lagu terakhir: {lastTitle}." : "Refryt lagi nggak jalan sekarang.");
            }
            else if (snap.NowPlaying is not null)
            {
                var np = snap.NowPlaying;
                var stateWord = snap.IsPlaying ? (isEn ? "Playing" : "Lagi muter") : (isEn ? "Paused on" : "Dijeda di");
                reply = isEn
                    ? $"{stateWord} {np.Title} by {np.Artist} on Refryt (volume {snap.VolumePercent}%)."
                    : $"{stateWord} {np.Title} dari {np.Artist} di Refryt (volume {snap.VolumePercent}%).";
            }
            else
            {
                reply = isEn
                    ? $"Refryt is running ({snap.PlaybackStatus}), volume {snap.VolumePercent}%."
                    : $"Refryt lagi jalan ({snap.PlaybackStatus}), volume {snap.VolumePercent}%.";
            }
            return fastHit with { Ok = true, Reply = reply, Actions = Array.Empty<NaraActionStep>() };
        }

        var act = (fastHit.Target ?? "play_pause").Trim().ToLowerInvariant();
        RefrytActionResult res;
        switch (act)
        {
            case "launch":
            case "open":
                res = await _refryt.LaunchAsync(ct);
                break;
            case "close":
            case "stop":
                res = await _refryt.CloseAsync(ct);
                break;
            case "play_track":
            {
                var q = (fastHit.SecondaryTarget ?? string.Empty).Trim();
                var snap = await _refryt.GetSnapshotAsync(ct);
                var matched = FindRefrytTrackByQuery(snap, q);
                res = matched is not null
                    ? await _refryt.PlayTrackAsync(matched.VideoId, matched.Title, matched.Artist, ct)
                    : new RefrytActionResult(false, isEn
                        ? $"Couldn't find \"{q}\" in Refryt Queue, Liked, or Recent."
                        : $"Lagu \"{q}\" nggak ketemu di Queue, Liked, atau Recent Refryt.", IsRunning: snap.IsRunning);
                break;
            }
            case "play":
            case "play_pause":
            {
                var snap = await _refryt.GetSnapshotAsync(ct);
                if (!snap.IsRunning)
                {
                    var launch = await _refryt.LaunchAsync(ct);
                    if (launch.Ok)
                    {
                        var after = await _refryt.GetSnapshotAsync(ct);
                        if (after.SmtcConnected && !after.IsPlaying)
                        {
                            await _refryt.ControlAsync("play", ct: ct);
                        }
                    }
                    res = launch;
                }
                else
                {
                    res = await _refryt.ControlAsync(act, ct: ct);
                }
                break;
            }
            case "set_volume":
                res = await _refryt.SetVolumeAsync(fastHit.NumberValue, mute: false, toggleMute: false, ct);
                break;
            case "unmute":
                res = await _refryt.SetVolumeAsync(null, mute: false, toggleMute: false, ct);
                break;
            default:
                res = await _refryt.ControlAsync(act, ct: ct);
                break;
        }

        return fastHit with
        {
            Ok = res.Ok,
            Reply = string.IsNullOrWhiteSpace(res.Message) ? fastHit.Reply : res.Message,
            Actions = Array.Empty<NaraActionStep>()
        };
    }

    internal static RefrytTrackInfo? FindRefrytTrackByQuery(RefrytSnapshot snap, string? rawQuery)
    {
        var q = (rawQuery ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(q)) return null;

        IEnumerable<RefrytTrackInfo> all = snap.Queue
            .Concat(snap.Liked)
            .Concat(snap.Recent ?? Array.Empty<RefrytTrackInfo>());

        var exact = all.FirstOrDefault(t =>
            (!string.IsNullOrWhiteSpace(t.VideoId) && t.VideoId.Equals(q, StringComparison.OrdinalIgnoreCase)) ||
            t.Title.Equals(q, StringComparison.OrdinalIgnoreCase));
        if (exact is not null) return exact;

        var sub = all.FirstOrDefault(t =>
            t.Title.Contains(q, StringComparison.OrdinalIgnoreCase) ||
            t.Artist.Contains(q, StringComparison.OrdinalIgnoreCase) ||
            (!string.IsNullOrWhiteSpace(t.Album) && t.Album.Contains(q, StringComparison.OrdinalIgnoreCase)));
        if (sub is not null) return sub;

        var tokens = q.Split(' ', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        if (tokens.Length > 1)
        {
            return all.FirstOrDefault(t =>
            {
                var hay = $"{t.Title} {t.Artist} {t.Album}";
                return tokens.All(tok => hay.Contains(tok, StringComparison.OrdinalIgnoreCase));
            });
        }
        return null;
    }

    private static readonly HashSet<string> HotkeyModifierTokens = new(StringComparer.OrdinalIgnoreCase)
    {
        "CTRL", "ALT", "SHIFT", "WIN"
    };

    private static readonly HashSet<string> StandaloneSpecialKeyTokens = new(StringComparer.OrdinalIgnoreCase)
    {
        "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12",
        "ESC", "ENTER", "TAB", "SPACE", "BACKSPACE", "DELETE", "INSERT",
        "HOME", "END", "PAGE_UP", "PAGE_DOWN", "PRINTSCREEN",
        "UP", "DOWN", "LEFT", "RIGHT"
    };

    private static string NormalizeHotkeyToken(string raw)
    {
        var t = raw.Trim().ToUpperInvariant();
        return t switch
        {
            "CONTROL" or "LCTRL" or "RCTRL" => "CTRL",
            "LALT" or "RALT" => "ALT",
            "LSHIFT" or "RSHIFT" => "SHIFT",
            "WINDOWS" or "LWIN" or "RWIN" or "SUPER" or "META" => "WIN",
            "ESCAPE" => "ESC",
            "DEL" => "DELETE",
            "INS" => "INSERT",
            "RETURN" => "ENTER",
            "SPACEBAR" => "SPACE",
            "BS" => "BACKSPACE",
            "PGUP" or "PAGEUP" => "PAGE_UP",
            "PGDN" or "PAGEDOWN" => "PAGE_DOWN",
            "PRTSC" or "SNAPSHOT" => "PRINTSCREEN",
            _ => t
        };
    }

    /// <summary>
    /// Normalizes a hotkey expression (e.g. "alt f4", "ALT+F4", "ctrl shift t", "alt f 4")
    /// into validated Win32 key combo tokens (e.g. ["ALT", "F4"]).
    /// </summary>
    public static bool TryNormalizeHotkeyCombo(string? raw, out string[] tokens)
    {
        tokens = Array.Empty<string>();
        if (string.IsNullOrWhiteSpace(raw)) return false;

        var normalizedInput = Regex.Replace(raw.Trim(), @"\bpage\s+up\b", "PAGE_UP", RegexOptions.IgnoreCase);
        normalizedInput = Regex.Replace(normalizedInput, @"\bpage\s+down\b", "PAGE_DOWN", RegexOptions.IgnoreCase);
        normalizedInput = Regex.Replace(normalizedInput, @"\bprint\s+screen\b", "PRINTSCREEN", RegexOptions.IgnoreCase);
        // Merge STT-split function keys like "f 4" -> "f4", "f 11" -> "f11"
        normalizedInput = Regex.Replace(normalizedInput, @"\bf\s+(1[0-2]|[1-9])\b", "F$1", RegexOptions.IgnoreCase);

        var rawParts = normalizedInput.Split(new[] { '+', ',', ' ' }, StringSplitOptions.RemoveEmptyEntries);
        if (rawParts.Length == 0 || rawParts.Length > 4) return false;

        var resolved = new List<string>(rawParts.Length);
        foreach (var part in rawParts)
        {
            var norm = NormalizeHotkeyToken(part);
            if (!InputService.TryResolveVirtualKey(norm, out _))
            {
                return false;
            }
            resolved.Add(norm);
        }

        tokens = resolved.ToArray();
        return tokens.Length > 0;
    }

    /// <summary>
    /// Deterministically parses explicit hotkey voice/text commands such as:
    /// "do alt f4", "alt f4", "press alt f4", "tekan alt f4", "ctrl w", "ctrl shift t", "press f11".
    /// Returns exact uppercase key tokens (e.g. ["ALT", "F4"], ["CTRL", "W"]).
    /// </summary>
    public static bool TryParseDeterministicHotkey(string? rawTranscript, out string[] tokens)
    {
        tokens = Array.Empty<string>();
        if (string.IsNullOrWhiteSpace(rawTranscript)) return false;

        var clean = Regex.Replace(rawTranscript.ToLowerInvariant(), @"[^\w\s+]", " ");
        clean = WhitespaceCollapseRegex.Replace(clean, " ").Trim();
        clean = Regex.Replace(clean, @"^(?:hey|hai|halo|oke|ok|hi)\s+", string.Empty).Trim();
        clean = Regex.Replace(clean, @"^(?:nara|jarvis)\s+", string.Empty).Trim();
        clean = Regex.Replace(clean, @"\s+(?:dong|ya|please|pls|now|sekarang|aja)$", string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(clean)) return false;

        var verbMatch = Regex.Match(clean, @"^(?:do|press|hit|tap|send|run|tekan|tekanin|pencet|pencetin|lakukan)\s+(?:(?:tombol|key|hotkey|shortcut)\s+)?(?<body>.+)$");
        bool hasExplicitVerb = verbMatch.Success;
        var body = hasExplicitVerb ? verbMatch.Groups["body"].Value.Trim() : clean;
        body = Regex.Replace(body, @"^(?:tombol|key|hotkey|shortcut)\s+", string.Empty).Trim();
        // Allow spoken "plus" / "and" / "dan" between modifier keys ("alt plus f4", "ctrl and w")
        body = Regex.Replace(body, @"\s+(?:plus|and|dan)\s+", "+", RegexOptions.IgnoreCase);

        if (!TryNormalizeHotkeyCombo(body, out var parsed))
        {
            return false;
        }

        // Single-key command: require an explicit key verb AND a special/function key (e.g. "press f11", "tekan esc")
        // so normal words like "do a" or "tab" are never hijacked.
        if (parsed.Length == 1)
        {
            if (hasExplicitVerb && StandaloneSpecialKeyTokens.Contains(parsed[0]))
            {
                tokens = parsed;
                return true;
            }
            return false;
        }

        // Multi-key combo (2..4 tokens): must start with / include at least one modifier (CTRL/ALT/SHIFT/WIN)
        // and end with a non-modifier target key (e.g. ALT+F4, CTRL+W, CTRL+SHIFT+T, ALT+TAB, WIN+D).
        bool hasModifier = parsed.Any(t => HotkeyModifierTokens.Contains(t));
        bool endsWithNonModifier = !HotkeyModifierTokens.Contains(parsed[^1]);
        bool modifiersFirst = true;
        bool seenNonModifier = false;
        foreach (var tok in parsed)
        {
            if (HotkeyModifierTokens.Contains(tok))
            {
                if (seenNonModifier)
                {
                    modifiersFirst = false;
                    break;
                }
            }
            else
            {
                seenNonModifier = true;
            }
        }

        if (!hasModifier || !endsWithNonModifier || !modifiersFirst)
        {
            return false;
        }

        // Ensure no duplicate modifiers (e.g. "ctrl ctrl w") and at most one non-modifier key at the end
        int nonModCount = parsed.Count(t => !HotkeyModifierTokens.Contains(t));
        if (nonModCount != 1) return false;
        if (parsed.Distinct(StringComparer.OrdinalIgnoreCase).Count() != parsed.Length) return false;

        tokens = parsed;
        return true;
    }

    public async Task<NaraResolveResult> ResolveIntentAsync(
        string? rawTranscript,
        string? locale,
        IReadOnlyList<NaraHistoryTurn>? history = null,
        CancellationToken ct = default)
    {
        var transcript = (rawTranscript ?? string.Empty).Trim();
        var isEn = DetectIsEnglish(transcript, locale);

        if (transcript.Length > 1000)
        {
            return new NaraResolveResult(false, "unknown", null, null, null, null, "invalid_input", Array.Empty<NaraActionStep>(), null);
        }

        // Anti-hallucination guard: if speech is empty, gibberish, or contains disallowed non-Latin script,
        // ask back briefly in 1 short sentence instead of letting the LLM guess destructive tools.
        if (IsUnclearOrGibberishSpeech(transcript))
        {
            AppendAiLog($"RESOLVE guard_unclear_speech len={transcript.Length} nonLatin={ContainsDisallowedNonLatinScript(transcript)}");
            return new NaraResolveResult(
                Ok: true,
                Intent: "reply",
                Target: null,
                SecondaryTarget: null,
                NumberValue: null,
                Reply: isEn ? "Didn't catch that clearly. Mind saying it again?" : "Tadi kurang jelas, bisa diulang?",
                Provider: "guard:unclear_speech",
                Actions: Array.Empty<NaraActionStep>(),
                Model: null,
                SuppressRawToolBubble: true);
        }

        // Deterministic 0-token (~1ms) local fast-path BEFORE invoking any cloud AI
        var fastSw = Stopwatch.StartNew();

        // WhatsApp voice intents (unread digest, group summary, draft reply with mandatory Confirmation Card — NEVER auto-sends!)
        if (_whatsApp is not null)
        {
            var waResult = await TryHandleWhatsAppVoiceIntentAsync(transcript, isEn, ct);
            if (waResult is not null)
            {
                AppendAiLog($"RESOLVE wa_voice ms={fastSw.ElapsedMilliseconds} intent={waResult.Intent} confirm={waResult.RequiresConfirmation}");
                return waResult;
            }
        }

        var fastHit = TryMatchDeterministicFastPath(transcript, isEn);
        if (fastHit is not null)
        {
            if (string.Equals(fastHit.Intent, "setAiProvider", StringComparison.OrdinalIgnoreCase) &&
                !string.IsNullOrWhiteSpace(fastHit.Target))
            {
                var targetProv = fastHit.Target.Trim().ToLowerInvariant();
                var routing = targetProv == "auto" ? "smart_hybrid" : targetProv;
                var (_, updatedCfg, _) = UpdateConfig(
                    provider: targetProv,
                    geminiApiKey: null,
                    groqApiKey: null,
                    routingMode: routing,
                    preferredProvider: targetProv);
                var activeBadgeProvider = targetProv == "auto" ? "auto" : targetProv;
                var activeBadgeModel = targetProv switch
                {
                    "groq" => updatedCfg.GroqModel,
                    "gemini" => updatedCfg.GeminiModel,
                    "openrouter" => updatedCfg.OpenRouterModel,
                    _ => "smart_hybrid"
                };
                fastHit = fastHit with
                {
                    SecondaryTarget = activeBadgeModel,
                    Provider = activeBadgeProvider,
                    Model = activeBadgeModel
                };
            }
            else if ((string.Equals(fastHit.Intent, "refrytControl", StringComparison.OrdinalIgnoreCase) ||
                      string.Equals(fastHit.Intent, "refrytGetState", StringComparison.OrdinalIgnoreCase)) &&
                     _refryt is not null)
            {
                fastHit = await ExecuteRefrytFastPathAsync(fastHit, isEn, ct);
            }
            else if (string.Equals(fastHit.Intent, "reloadExtension", StringComparison.OrdinalIgnoreCase) &&
                     _bridgeReloadExtension is not null)
            {
                try
                {
                    var resObj = await _bridgeReloadExtension();
                    using var doc = JsonDocument.Parse(JsonSerializer.Serialize(resObj));
                    var ok = !doc.RootElement.TryGetProperty("ok", out var okEl) || okEl.ValueKind != JsonValueKind.False;
                    var err = doc.RootElement.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String
                        ? errEl.GetString()
                        : null;
                    if (!ok && !string.IsNullOrWhiteSpace(err))
                    {
                        fastHit = fastHit with { Reply = err };
                    }
                }
                catch { }
            }

            AppendAiLog($"RESOLVE fast_path ms={fastSw.ElapsedMilliseconds} intent={fastHit.Intent} target={fastHit.Target} provider={fastHit.Provider} model={fastHit.Model}");
            return fastHit;
        }

        var cfg = GetPublicConfig();
        var routingMode = cfg.RoutingMode;
        var autoFallback = cfg.AutoFallback;

        var geminiKey = _secretStore.GetSecret(GeminiSecretKey);
        var openRouterKey = _secretStore.GetSecret(OpenRouterSecretKey);
        var groqKey = _secretStore.GetSecret(GroqSecretKey);
        var hasGemini = !string.IsNullOrWhiteSpace(geminiKey);
        var hasOpenRouter = !string.IsNullOrWhiteSpace(openRouterKey);
        var hasGroq = !string.IsNullOrWhiteSpace(groqKey);

        if (!hasGemini && !hasOpenRouter && !hasGroq)
        {
            AppendAiLog($"RESOLVE unconfigured locale={locale} len={transcript.Length}");
            return new NaraResolveResult(false, "unknown", null, null, null,
                isEn ? "No AI provider API key is configured in Settings." : "API key provider AI belum diatur di Settings.",
                "unconfigured", Array.Empty<NaraActionStep>(), null);
        }

        var cleanHistory = NormalizeHistory(history);
        var pinnedBlock = _pinnedContext.FormatPinnedPromptBlock();
        string? hiddenActiveContext = null;
        try
        {
            if (_activeContextProvider is not null)
            {
                hiddenActiveContext = await _activeContextProvider();
            }
            if (string.IsNullOrWhiteSpace(hiddenActiveContext))
            {
                hiddenActiveContext = _desktopUi.BuildHiddenActiveContextLine();
            }
        }
        catch { }

        var taskKind = ClassifyTaskKind(transcript, cleanHistory);
        var isDirectExplain = IsDirectContextExplainRequest(transcript);
        var systemPrompt = BuildIntentSystemPrompt(isEn, pinnedBlock, hiddenActiveContext);

        var attempts = BuildProviderRoutingOrder(routingMode, autoFallback, taskKind, hasGemini, hasGroq, hasOpenRouter);
        if (attempts.Count == 0)
        {
            return new NaraResolveResult(false, "unknown", null, null, null,
                isEn ? $"Selected provider '{routingMode}' is not configured." : $"Provider '{routingMode}' belum diatur.",
                "unconfigured", Array.Empty<NaraActionStep>(), null);
        }

        AppendAiLog($"RESOLVE start routing={routingMode} task={taskKind} isEn={isEn} hist={cleanHistory.Count} order=[{string.Join(",", attempts)}]");

        // Fast Adaptive Loop (Mini-Antigravity):
        // - SimpleCommand: 1-shot fast path (no extra thinking / verification overhead)
        // - DirectAnswer / ComplexTask: capped strictly at MaxAdaptiveSteps (max 3 attempts total)
        int maxAdaptiveRetries = taskKind == NaraTaskKind.SimpleCommand ? 1 : MaxAdaptiveSteps;
        NaraResolveResult? lastFailure = null;

        for (int step = 1; step <= maxAdaptiveRetries; step++)
        {
            var effectivePrompt = step == 1
                ? systemPrompt
                : systemPrompt + (isDirectExplain
                    ? "\n\nCRITICAL CORRECTION: The user asked to explain, summarize, or translate previously discussed text. You MUST answer directly in \"reply\" with \"intent\": \"reply\" and \"actions\": []. DO NOT emit webSearch or browser actions!"
                    : "\n\nCRITICAL CORRECTION: Return strictly one valid JSON object matching the schema. Do NOT claim success if the requested tool or app is blocked or invalid.");

            foreach (var provider in attempts)
            {
                NaraResolveResult res = provider switch
                {
                    "groq" => await CallGroqWithFallbackAsync(groqKey!, cfg.GroqModel, effectivePrompt, cleanHistory, transcript, isEn, ct),
                    "openrouter" => await CallOpenRouterWithFallbackAsync(openRouterKey!, cfg.OpenRouterModel, effectivePrompt, cleanHistory, transcript, isEn, ct),
                    _ => await CallGeminiWithFallbackAsync(geminiKey!, cfg.GeminiModel, effectivePrompt, cleanHistory, transcript, isEn, ct)
                };

                if (res.Ok)
                {
                    // Bug #1 Guard: If user asked to explain/summarize/translate previously discussed text,
                    // block bogus webSearch / clickOnScreen attempts and re-ask once for a direct reply!
                    bool bogusSearchOnExplain = isDirectExplain &&
                        (string.Equals(res.Intent, "webSearch", StringComparison.OrdinalIgnoreCase) ||
                         res.Actions.Any(a => string.Equals(a.Intent, "webSearch", StringComparison.OrdinalIgnoreCase)));

                    if (bogusSearchOnExplain && step < maxAdaptiveRetries)
                    {
                        AppendAiLog($"RESOLVE guard_retry step={step} blocked_bogus_search_on_explain provider={res.Provider} model={res.Model}");
                        lastFailure = res with { Ok = false, Intent = "unknown", Actions = Array.Empty<NaraActionStep>() };
                        break;
                    }

                    if (bogusSearchOnExplain && !string.IsNullOrWhiteSpace(res.Reply))
                    {
                        res = res with
                        {
                            Intent = "reply",
                            Target = null,
                            SecondaryTarget = null,
                            NumberValue = null,
                            Actions = Array.Empty<NaraActionStep>()
                        };
                    }

                    if (!string.IsNullOrWhiteSpace(res.Reply))
                    {
                        var cleanedReply = SanitizeUserFacingOutput(res.Reply, isEn: isEn, ok: res.Ok, personaTone: cfg.PersonaTone);
                        if (!string.Equals(cleanedReply, res.Reply, StringComparison.Ordinal))
                        {
                            res = res with { Reply = cleanedReply };
                        }
                    }

                    AppendAiLog($"RESOLVE ok step={step} provider={res.Provider} model={res.Model} intent={res.Intent} actions={res.Actions.Count}");
                    return res;
                }

                lastFailure = res;
            }

            // Only retry adaptive loop on parse/guard failures, not on upstream HTTP/network outages
            if (lastFailure?.Provider is string lp &&
                (lp.Contains("http_", StringComparison.OrdinalIgnoreCase) ||
                 lp.Contains("timeout", StringComparison.OrdinalIgnoreCase)))
            {
                break;
            }
        }

        if (lastFailure is not null)
        {
            var p = lastFailure.Provider ?? string.Empty;
            string? safeReply = EnforceTruthfulFailureReply(false, lastFailure.Reply, isEn);
            if (string.IsNullOrWhiteSpace(safeReply) &&
                (p.Contains("timeout", StringComparison.OrdinalIgnoreCase) ||
                 p.Contains("http_503", StringComparison.OrdinalIgnoreCase) ||
                 p.Contains("http_429", StringComparison.OrdinalIgnoreCase) ||
                 p.Contains("http_500", StringComparison.OrdinalIgnoreCase)))
            {
                safeReply = isEn
                    ? "AI server is busy or timed out. Please try again shortly."
                    : "Server AI sedang sibuk atau timeout, coba lagi sebentar.";
            }
            return lastFailure with { Ok = false, Reply = safeReply };
        }

        return new NaraResolveResult(
            false,
            "unknown",
            null,
            null,
            null,
            isEn ? "AI server is busy or timed out." : "Server AI sedang sibuk atau timeout.",
            "ai_error",
            Array.Empty<NaraActionStep>(),
            null);
    }

    public static List<string> BuildProviderRoutingOrder(
        string routingMode,
        bool autoFallback,
        NaraTaskKind taskKind,
        bool hasGemini,
        bool hasGroq,
        bool hasOpenRouter)
    {
        var order = new List<string>(3);
        void AddIf(string p, bool available)
        {
            if (available && !order.Contains(p)) order.Add(p);
        }

        var mode = NormalizeRoutingMode(routingMode);
        if (mode == "groq")
        {
            AddIf("groq", hasGroq);
            if (autoFallback || order.Count == 0)
            {
                AddIf("openrouter", hasOpenRouter);
                AddIf("gemini", hasGemini);
            }
            return order;
        }
        if (mode == "openrouter")
        {
            AddIf("openrouter", hasOpenRouter);
            if (autoFallback || order.Count == 0)
            {
                AddIf("gemini", hasGemini);
                AddIf("groq", hasGroq);
            }
            return order;
        }
        if (mode == "gemini")
        {
            AddIf("gemini", hasGemini);
            if (autoFallback)
            {
                AddIf("openrouter", hasOpenRouter);
                AddIf("groq", hasGroq);
            }
            return order;
        }

        // Smart Hybrid default:
        // - SimpleCommand -> Groq 1-shot fast path -> OpenRouter -> Gemini
        // - DirectAnswer / ComplexTask -> OpenRouter (:free summarization/reasoning) -> Gemini -> Groq
        if (taskKind == NaraTaskKind.SimpleCommand)
        {
            AddIf("groq", hasGroq);
            AddIf("gemini", hasGemini);
            AddIf("openrouter", hasOpenRouter);
        }
        else
        {
            AddIf("openrouter", hasOpenRouter);
            AddIf("gemini", hasGemini);
            AddIf("groq", hasGroq);
        }
        return order;
    }

    private async Task<NaraResolveResult> CallGeminiWithFallbackAsync(
        string apiKey,
        string preferredModel,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        bool isEn,
        CancellationToken ct)
    {
        var primary = NormalizeGeminiModel(preferredModel);
        var primaryTimeout = primary.Equals(GeminiPrimaryModel, StringComparison.OrdinalIgnoreCase)
            ? GeminiPrimaryTextTimeoutSec
            : 8;
        var rawChain = new List<(string Model, int TimeoutSec)>
        {
            (primary, primaryTimeout),
            (GeminiPrimaryModel, GeminiPrimaryTextTimeoutSec),
            (GeminiFallbackModel, 10),
            (GeminiLatestFallbackModel, 10)
        };
        var modelChain = rawChain
            .GroupBy(x => x.Model, StringComparer.OrdinalIgnoreCase)
            .Select(g => g.First())
            .ToList();

        var now = DateTimeOffset.UtcNow;
        bool primaryCircuitOpen = IsGeminiPrimaryCircuitOpen(now);
        var ordered = modelChain
            .Where(m =>
            {
                if (primaryCircuitOpen && m.Model.Equals(GeminiPrimaryModel, StringComparison.OrdinalIgnoreCase))
                {
                    AppendAiLog($"CIRCUIT_SKIP model={GeminiPrimaryModel} routing_directly_to={GeminiFallbackModel} openUntil={GeminiPrimaryCircuitOpenUntilUtc:O}");
                    return false;
                }
                return !_modelCooldownUntil.TryGetValue(m.Model, out var until) || until <= now;
            })
            .ToList();
        if (ordered.Count == 0) ordered.AddRange(modelChain);

        NaraResolveResult? lastResult = null;
        for (int i = 0; i < ordered.Count; i++)
        {
            var (model, timeoutSec) = ordered[i];
            // Always pass thinkingBudget: 0 for razor-fast text/intent replies; retry without it only if HTTP 400 rejects thinkingConfig.
            var attempt = await CallGeminiModelAsync(model, apiKey, systemPrompt, history, transcript, includeZeroThinkingBudget: true, timeoutSec, isEn, ct);
            if (!attempt.Result.Ok && attempt.StatusCode == 400)
            {
                attempt = await CallGeminiModelAsync(model, apiKey, systemPrompt, history, transcript, includeZeroThinkingBudget: false, timeoutSec, isEn, ct);
            }
            if (attempt.Result.Ok)
            {
                _modelCooldownUntil.TryRemove(model, out _);
                return attempt.Result;
            }

            lastResult = attempt.Result;

            // Trip 105s circuit breaker immediately on HTTP 503/500/504 OR timeout (408) for gemini-3.8-flash
            var timedOut = attempt.StatusCode == 408 ||
                (attempt.Result.Provider?.EndsWith(":timeout", StringComparison.OrdinalIgnoreCase) == true);
            if (model.Equals(GeminiPrimaryModel, StringComparison.OrdinalIgnoreCase) &&
                (attempt.StatusCode is 503 or 500 or 504 || timedOut))
            {
                TripGeminiPrimaryCircuit(timedOut ? 408 : attempt.StatusCode, "intent");
            }

            if (!attempt.ShouldFallbackModel || i + 1 >= ordered.Count)
            {
                break;
            }

            var cooldown = attempt.StatusCode == 404 ? TimeSpan.FromSeconds(60) : TimeSpan.FromSeconds(15);
            _modelCooldownUntil[model] = DateTimeOffset.UtcNow.Add(cooldown);
            var nextModel = ordered[i + 1].Model;
            AppendAiLog($"GEMINI fallback {model} -> {nextModel} (status={attempt.StatusCode}, cooldown={cooldown.TotalSeconds:0}s)");
        }

        if (lastResult is not null && string.IsNullOrWhiteSpace(lastResult.Reply))
        {
            return lastResult with
            {
                Reply = isEn
                    ? "AI server is busy or timed out. Please try again shortly."
                    : "Server AI sedang sibuk atau timeout, coba lagi sebentar."
            };
        }

        return lastResult ?? new NaraResolveResult(
            false,
            "unknown",
            null,
            null,
            null,
            isEn ? "AI server is busy or timed out." : "Server AI sedang sibuk atau timeout.",
            "gemini:error",
            Array.Empty<NaraActionStep>(),
            primary);
    }

    private async Task<(NaraResolveResult Result, bool ShouldFallbackModel, int StatusCode)> CallGeminiModelAsync(
        string model,
        string apiKey,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        bool includeZeroThinkingBudget,
        int attemptTimeoutSec,
        bool isEn,
        CancellationToken ct)
    {
        try
        {
            var contents = new List<object>(history.Count + 1);
            foreach (var h in history)
            {
                var role = string.Equals(h.Role, "assistant", StringComparison.OrdinalIgnoreCase) ||
                           string.Equals(h.Role, "model", StringComparison.OrdinalIgnoreCase)
                    ? "model"
                    : "user";
                contents.Add(new { role, parts = new[] { new { text = h.Text } } });
            }
            contents.Add(new { role = "user", parts = new[] { new { text = transcript } } });

            object genConfig = includeZeroThinkingBudget
                ? new
                {
                    temperature = 0.2,
                    maxOutputTokens = 640,
                    responseMimeType = "application/json",
                    thinkingConfig = new { thinkingBudget = 0 }
                }
                : new
                {
                    temperature = 0.2,
                    maxOutputTokens = 640,
                    responseMimeType = "application/json"
                };

            var payload = new
            {
                systemInstruction = new { parts = new[] { new { text = systemPrompt } } },
                contents,
                generationConfig = genConfig
            };

            var url = $"{GeminiApiBaseUrl}/{model}:generateContent";
            using var req = new HttpRequestMessage(HttpMethod.Post, url)
            {
                Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
            };
            req.Headers.Add("x-goog-api-key", apiKey);

            using var attemptCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            attemptCts.CancelAfter(TimeSpan.FromSeconds(Math.Clamp(attemptTimeoutSec, 3, 25)));
            using var resp = await _http.SendAsync(req, attemptCts.Token);
            var rawJson = await resp.Content.ReadAsStringAsync(attemptCts.Token);
            var status = (int)resp.StatusCode;

            if (!resp.IsSuccessStatusCode)
            {
                var snippet = rawJson.Length > 240 ? rawJson[..240] : rawJson;
                AppendAiLog($"GEMINI http_error model={model} status={status} body={snippet}");
                bool modelError = resp.StatusCode == HttpStatusCode.NotFound ||
                                  resp.StatusCode == HttpStatusCode.TooManyRequests ||
                                  resp.StatusCode == HttpStatusCode.ServiceUnavailable ||
                                  resp.StatusCode == HttpStatusCode.InternalServerError ||
                                  resp.StatusCode == HttpStatusCode.GatewayTimeout ||
                                  (resp.StatusCode == HttpStatusCode.BadRequest &&
                                   (rawJson.Contains("model", StringComparison.OrdinalIgnoreCase) ||
                                    rawJson.Contains("thinkingConfig", StringComparison.OrdinalIgnoreCase) ||
                                    rawJson.Contains("not found", StringComparison.OrdinalIgnoreCase)));
                return (
                    new NaraResolveResult(false, "unknown", null, null, null, null, $"gemini:http_{status}", Array.Empty<NaraActionStep>(), model),
                    modelError,
                    status);
            }

            RecordGeminiUsageFromJson(rawJson);
            var modelText = ExtractGeminiText(rawJson);
            var parsed = ParseAiModelJson(modelText, "gemini", model, isEn);
            return (parsed, false, status);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            AppendAiLog($"GEMINI timeout model={model} after={attemptTimeoutSec}s");
            return (
                new NaraResolveResult(false, "unknown", null, null, null, null, "gemini:timeout", Array.Empty<NaraActionStep>(), model),
                true,
                408);
        }
        catch (Exception ex)
        {
            AppendAiLog($"GEMINI exception model={model} type={ex.GetType().Name} msg={ex.Message}");
            return (
                new NaraResolveResult(false, "unknown", null, null, null, null, "gemini:error", Array.Empty<NaraActionStep>(), model),
                false,
                0);
        }
    }

    private async Task<NaraResolveResult> CallOpenRouterWithFallbackAsync(
        string apiKey,
        string preferredModel,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        bool isEn,
        CancellationToken ct)
    {
        var primary = NormalizeOpenRouterModel(preferredModel);
        var models = new[] { primary, OpenRouterPrimaryModel, OpenRouterFallbackModel, OpenRouterLegacyFallbackModel }
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToArray();

        NaraResolveResult? lastFailure = null;
        foreach (var model in models)
        {
            var (res, shouldFallback) = await CallOpenRouterModelAsync(model, apiKey, systemPrompt, history, transcript, useJsonFormat: true, isEn, ct);
            if (res.Ok) return res;
            lastFailure = res;
            if (!shouldFallback) break;
        }
        return lastFailure ?? new NaraResolveResult(false, "unknown", null, null, null, null, "openrouter:error", Array.Empty<NaraActionStep>(), primary);
    }

    private async Task<(NaraResolveResult Result, bool ShouldFallback)> CallOpenRouterModelAsync(
        string model,
        string apiKey,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        bool useJsonFormat,
        bool isEn,
        CancellationToken ct)
    {
        try
        {
            var messages = new List<object>(history.Count + 2)
            {
                new { role = "system", content = systemPrompt }
            };
            foreach (var h in history)
            {
                var role = string.Equals(h.Role, "assistant", StringComparison.OrdinalIgnoreCase) ||
                           string.Equals(h.Role, "model", StringComparison.OrdinalIgnoreCase)
                    ? "assistant"
                    : "user";
                messages.Add(new { role, content = h.Text });
            }
            messages.Add(new { role = "user", content = transcript });

            object payload = useJsonFormat
                ? new
                {
                    model,
                    temperature = 0.2,
                    max_tokens = 640,
                    response_format = new { type = "json_object" },
                    messages
                }
                : new
                {
                    model,
                    temperature = 0.2,
                    max_tokens = 640,
                    messages
                };

            using var req = new HttpRequestMessage(HttpMethod.Post, OpenRouterChatCompletionsUrl)
            {
                Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
            };
            req.Headers.Add("Authorization", $"Bearer {apiKey}");
            req.Headers.Add("HTTP-Referer", "https://coredeck.local");
            req.Headers.Add("X-Title", "CoreDeck Agent");

            using var attemptCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            attemptCts.CancelAfter(TimeSpan.FromSeconds(14));
            using var resp = await _http.SendAsync(req, attemptCts.Token);
            var rawJson = await resp.Content.ReadAsStringAsync(attemptCts.Token);
            var status = (int)resp.StatusCode;

            if (!resp.IsSuccessStatusCode)
            {
                var snippet = rawJson.Length > 240 ? rawJson[..240] : rawJson;
                AppendAiLog($"OPENROUTER http_error model={model} status={status} body={snippet}");
                if (useJsonFormat && resp.StatusCode == HttpStatusCode.BadRequest)
                {
                    return await CallOpenRouterModelAsync(model, apiKey, systemPrompt, history, transcript, useJsonFormat: false, isEn, ct);
                }
                bool canFallback = resp.StatusCode is HttpStatusCode.NotFound
                    or HttpStatusCode.TooManyRequests
                    or HttpStatusCode.ServiceUnavailable
                    or HttpStatusCode.InternalServerError
                    or HttpStatusCode.BadGateway;
                return (new NaraResolveResult(false, "unknown", null, null, null, null, $"openrouter:http_{status}", Array.Empty<NaraActionStep>(), model), canFallback);
            }

            var tokens = ExtractOpenAiTotalTokens(rawJson);
            var resolvedModel = ExtractOpenAiResponseModel(rawJson) ?? model;
            lock (_usageGate)
            {
                _openRouterLocalRequests++;
                _openRouterLocalTokens += tokens;
            }

            var modelText = ExtractGroqText(rawJson);
            return (ParseAiModelJson(modelText, "openrouter", resolvedModel, isEn), false);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            AppendAiLog($"OPENROUTER timeout model={model}");
            return (new NaraResolveResult(false, "unknown", null, null, null, null, "openrouter:timeout", Array.Empty<NaraActionStep>(), model), true);
        }
        catch (Exception ex)
        {
            AppendAiLog($"OPENROUTER exception model={model} type={ex.GetType().Name} msg={ex.Message}");
            return (new NaraResolveResult(false, "unknown", null, null, null, null, "openrouter:error", Array.Empty<NaraActionStep>(), model), false);
        }
    }

    private async Task<NaraResolveResult> CallGroqWithFallbackAsync(
        string apiKey,
        string preferredModel,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        bool isEn,
        CancellationToken ct)
    {
        var primary = NormalizeGroqModel(preferredModel);
        var models = new[] { primary, GroqDefaultModel, GroqFallbackModel }
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToArray();

        NaraResolveResult? lastFailure = null;
        foreach (var model in models)
        {
            var (res, shouldFallback) = await CallGroqModelAsync(model, apiKey, systemPrompt, history, transcript, useJsonFormat: true, isEn, ct);
            if (res.Ok) return res;
            lastFailure = res;
            if (!shouldFallback) break;
        }

        return lastFailure ?? new NaraResolveResult(false, "unknown", null, null, null, null, "groq:error", Array.Empty<NaraActionStep>(), primary);
    }

    private async Task<(NaraResolveResult Result, bool ShouldFallback)> CallGroqModelAsync(
        string model,
        string apiKey,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        bool useJsonFormat,
        bool isEn,
        CancellationToken ct)
    {
        try
        {
            var messages = new List<object>(history.Count + 2)
            {
                new { role = "system", content = systemPrompt }
            };
            foreach (var h in history)
            {
                var role = string.Equals(h.Role, "assistant", StringComparison.OrdinalIgnoreCase) ||
                           string.Equals(h.Role, "model", StringComparison.OrdinalIgnoreCase)
                    ? "assistant"
                    : "user";
                messages.Add(new { role, content = h.Text });
            }
            messages.Add(new { role = "user", content = transcript });

            object payload = useJsonFormat
                ? new
                {
                    model,
                    temperature = 0.2,
                    max_tokens = 640,
                    response_format = new { type = "json_object" },
                    messages
                }
                : new
                {
                    model,
                    temperature = 0.2,
                    max_tokens = 640,
                    messages
                };

            using var req = new HttpRequestMessage(HttpMethod.Post, GroqChatCompletionsUrl)
            {
                Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
            };
            req.Headers.Add("Authorization", $"Bearer {apiKey}");

            using var attemptCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            attemptCts.CancelAfter(TimeSpan.FromSeconds(10));
            using var resp = await _http.SendAsync(req, attemptCts.Token);
            var rawJson = await resp.Content.ReadAsStringAsync(attemptCts.Token);
            var status = (int)resp.StatusCode;

            var tokensUsed = resp.IsSuccessStatusCode ? ExtractOpenAiTotalTokens(rawJson) : 0;
            RecordGroqRateLimitHeaders(resp.Headers, tokensUsed);

            if (!resp.IsSuccessStatusCode)
            {
                var snippet = rawJson.Length > 240 ? rawJson[..240] : rawJson;
                AppendAiLog($"GROQ http_error model={model} status={status} body={snippet}");
                if (useJsonFormat && resp.StatusCode == HttpStatusCode.BadRequest &&
                    rawJson.Contains("response_format", StringComparison.OrdinalIgnoreCase))
                {
                    return await CallGroqModelAsync(model, apiKey, systemPrompt, history, transcript, useJsonFormat: false, isEn, ct);
                }
                bool canFallback = resp.StatusCode is HttpStatusCode.NotFound
                    or HttpStatusCode.TooManyRequests
                    or HttpStatusCode.ServiceUnavailable
                    or HttpStatusCode.InternalServerError
                    or HttpStatusCode.BadGateway;
                return (new NaraResolveResult(false, "unknown", null, null, null, null, $"groq:http_{status}", Array.Empty<NaraActionStep>(), model), canFallback);
            }

            var modelText = ExtractGroqText(rawJson);
            return (ParseAiModelJson(modelText, "groq", model, isEn), false);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            AppendAiLog($"GROQ timeout model={model}");
            return (new NaraResolveResult(false, "unknown", null, null, null, null, "groq:timeout", Array.Empty<NaraActionStep>(), model), true);
        }
        catch (Exception ex)
        {
            AppendAiLog($"GROQ exception model={model} type={ex.GetType().Name} msg={ex.Message}");
            return (new NaraResolveResult(false, "unknown", null, null, null, null, "groq:error", Array.Empty<NaraActionStep>(), model), false);
        }
    }

    private static string? ExtractOpenAiResponseModel(string rawJson)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            if (doc.RootElement.TryGetProperty("model", out var mEl) && mEl.ValueKind == JsonValueKind.String)
            {
                var m = mEl.GetString()?.Trim();
                if (!string.IsNullOrWhiteSpace(m)) return m;
            }
        }
        catch { }
        return null;
    }

    private static string? ExtractGeminiText(string rawJson)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            if (!doc.RootElement.TryGetProperty("candidates", out var candidates) ||
                candidates.ValueKind != JsonValueKind.Array ||
                candidates.GetArrayLength() == 0)
            {
                return null;
            }

            var first = candidates[0];
            if (!first.TryGetProperty("content", out var content) ||
                !content.TryGetProperty("parts", out var parts) ||
                parts.ValueKind != JsonValueKind.Array)
            {
                return null;
            }

            var sb = new StringBuilder();
            foreach (var part in parts.EnumerateArray())
            {
                if (part.TryGetProperty("thought", out var thoughtEl) &&
                    thoughtEl.ValueKind == JsonValueKind.True)
                {
                    continue;
                }
                if (part.TryGetProperty("text", out var textEl) && textEl.ValueKind == JsonValueKind.String)
                {
                    sb.Append(textEl.GetString());
                }
            }
            return sb.Length > 0 ? sb.ToString() : null;
        }
        catch
        {
            return null;
        }
    }

    private static string? ExtractGroqText(string rawJson)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            if (!doc.RootElement.TryGetProperty("choices", out var choices) ||
                choices.ValueKind != JsonValueKind.Array ||
                choices.GetArrayLength() == 0)
            {
                return null;
            }
            if (choices[0].TryGetProperty("message", out var msg) &&
                msg.TryGetProperty("content", out var contentEl) &&
                contentEl.ValueKind == JsonValueKind.String)
            {
                return contentEl.GetString();
            }
            return null;
        }
        catch
        {
            return null;
        }
    }

    private static IReadOnlyList<NaraHistoryTurn> NormalizeHistory(IReadOnlyList<NaraHistoryTurn>? history)
    {
        if (history is null || history.Count == 0) return Array.Empty<NaraHistoryTurn>();

        // Preserve at least the last 10 (up to 16) conversation turns intact so Nara retains full follow-up context
        const int maxTurns = 16;
        var result = new List<NaraHistoryTurn>(Math.Min(history.Count, maxTurns));
        var start = Math.Max(0, history.Count - maxTurns);
        for (int i = start; i < history.Count; i++)
        {
            var h = history[i];
            var text = StripThinkingTags(h.Text);
            if (string.IsNullOrWhiteSpace(text)) continue;
            if (text.Length > 800) text = text[..800];
            var role = string.Equals(h.Role, "assistant", StringComparison.OrdinalIgnoreCase) ||
                       string.Equals(h.Role, "model", StringComparison.OrdinalIgnoreCase)
                ? "assistant"
                : "user";
            result.Add(new NaraHistoryTurn(role, text));
        }
        return result;
    }

    /// <summary>
    /// Parses & strictly validates single-step or multi-step (`actions[]`) JSON output from Gemini / Groq / OpenRouter.
    /// Strips internal `&lt;think&gt;...&lt;/think&gt;` reasoning blocks, rejects denylisted/unsafe apps,
    /// clamps numeric fields, and populates both `Provider` and `Model`.
    /// </summary>
    public static NaraResolveResult ParseAiModelJson(
        string? modelJson,
        string provider = "gemini",
        string? model = null,
        bool isEn = false)
    {
        // Support legacy "provider:model" tag callers transparently
        string cleanProvider = provider;
        string? resolvedModel = model;
        if (string.IsNullOrWhiteSpace(resolvedModel) && provider.Contains(':', StringComparison.Ordinal))
        {
            var idx = provider.IndexOf(':');
            cleanProvider = provider[..idx];
            resolvedModel = provider[(idx + 1)..];
        }

        if (string.IsNullOrWhiteSpace(modelJson))
        {
            return new NaraResolveResult(false, "unknown", null, null, null, null, cleanProvider, Array.Empty<NaraActionStep>(), resolvedModel);
        }

        try
        {
            var stripped = StripThinkingTags(modelJson);
            var trimmed = StripCodeFences(stripped);

            // If a model wrapped JSON with leading prose, extract the outermost JSON object cleanly
            if (!trimmed.StartsWith('{') && trimmed.Contains('{') && trimmed.Contains('}'))
            {
                var firstBrace = trimmed.IndexOf('{');
                var lastBrace = trimmed.LastIndexOf('}');
                if (lastBrace > firstBrace)
                {
                    trimmed = trimmed[firstBrace..(lastBrace + 1)];
                }
            }

            using var doc = JsonDocument.Parse(trimmed);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return new NaraResolveResult(false, "unknown", null, null, null, null, $"{cleanProvider}:parse_error", Array.Empty<NaraActionStep>(), resolvedModel);
            }

            string? reply = root.TryGetProperty("reply", out var rEl) && rEl.ValueKind == JsonValueKind.String
                ? StripThinkingTags(rEl.GetString())
                : null;
            if (string.IsNullOrWhiteSpace(reply))
            {
                reply = null;
            }
            else
            {
                reply = SanitizeUserFacingOutput(reply, isEn: isEn, ok: true);
                if (reply.Length > 600) reply = reply[..600];
            }

            var validatedActions = new List<NaraActionStep>();

            // 1. Multi-step `actions` array if provided
            if (root.TryGetProperty("actions", out var actionsEl) && actionsEl.ValueKind == JsonValueKind.Array)
            {
                foreach (var item in actionsEl.EnumerateArray())
                {
                    if (validatedActions.Count >= MaxMultiStepActions) break;
                    if (item.ValueKind != JsonValueKind.Object) continue;
                    var step = TryParseAndValidateStep(item);
                    if (step is not null &&
                        !string.Equals(step.Intent, "reply", StringComparison.OrdinalIgnoreCase) &&
                        !string.Equals(step.Intent, "unknown", StringComparison.OrdinalIgnoreCase))
                    {
                        validatedActions.Add(step);
                    }
                }
            }

            // 2. Fallback to single top-level intent object if `actions` had no executable steps
            if (validatedActions.Count == 0)
            {
                var topStep = TryParseAndValidateStep(root);
                if (topStep is not null)
                {
                    if (string.Equals(topStep.Intent, "reply", StringComparison.OrdinalIgnoreCase))
                    {
                        return new NaraResolveResult(
                            Ok: !string.IsNullOrWhiteSpace(reply),
                            Intent: "reply",
                            Target: null,
                            SecondaryTarget: null,
                            NumberValue: null,
                            Reply: reply,
                            Provider: cleanProvider,
                            Actions: Array.Empty<NaraActionStep>(),
                            Model: resolvedModel);
                    }

                    if (!string.Equals(topStep.Intent, "unknown", StringComparison.OrdinalIgnoreCase))
                    {
                        validatedActions.Add(topStep);
                    }
                }
            }

            if (validatedActions.Count > 0)
            {
                var first = validatedActions[0];
                return new NaraResolveResult(
                    Ok: true,
                    Intent: first.Intent,
                    Target: first.Target,
                    SecondaryTarget: first.SecondaryTarget,
                    NumberValue: first.NumberValue,
                    Reply: reply,
                    Provider: cleanProvider,
                    Actions: validatedActions,
                    Model: resolvedModel);
            }

            var rawIntent = root.TryGetProperty("intent", out var rawI) && rawI.ValueKind == JsonValueKind.String
                ? rawI.GetString()?.Trim()
                : null;
            bool attemptedBlockedTool = rawIntent is not null &&
                (string.Equals(rawIntent, "openApp", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(rawIntent, "focusApp", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(rawIntent, "closeApp", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(rawIntent, "webSearch", StringComparison.OrdinalIgnoreCase));

            if (!attemptedBlockedTool && !string.IsNullOrWhiteSpace(reply))
            {
                return new NaraResolveResult(true, "reply", null, null, null, reply, cleanProvider, Array.Empty<NaraActionStep>(), resolvedModel);
            }

            var safeFailReply = EnforceTruthfulFailureReply(false, reply, isEn);
            return new NaraResolveResult(false, "unknown", null, null, null, safeFailReply, cleanProvider, Array.Empty<NaraActionStep>(), resolvedModel);
        }
        catch
        {
            return new NaraResolveResult(false, "unknown", null, null, null, null, $"{cleanProvider}:parse_error", Array.Empty<NaraActionStep>(), resolvedModel);
        }
    }

    private static NaraActionStep? TryParseAndValidateStep(JsonElement obj)
    {
        var intentRaw = obj.TryGetProperty("intent", out var iEl) && iEl.ValueKind == JsonValueKind.String
            ? (iEl.GetString() ?? "unknown").Trim()
            : "unknown";

        var matchedIntent = AllowedIntents.FirstOrDefault(a => string.Equals(a, intentRaw, StringComparison.OrdinalIgnoreCase))
                            ?? "unknown";

        if (string.Equals(matchedIntent, "chat", StringComparison.OrdinalIgnoreCase))
        {
            matchedIntent = "reply";
        }

        string? target = obj.TryGetProperty("target", out var tEl) && tEl.ValueKind == JsonValueKind.String
            ? tEl.GetString()?.Trim()
            : null;
        string? secondary = obj.TryGetProperty("secondaryTarget", out var sEl) && sEl.ValueKind == JsonValueKind.String
            ? sEl.GetString()?.Trim()
            : null;
        int? num = null;
        if (obj.TryGetProperty("numberValue", out var nEl))
        {
            if (nEl.ValueKind == JsonValueKind.Number && nEl.TryGetInt32(out var iv)) num = iv;
            else if (nEl.ValueKind == JsonValueKind.String && int.TryParse(nEl.GetString(), out var pv)) num = pv;
        }

        if (matchedIntent is "openApp" or "focusApp" or "closeApp")
        {
            if (string.IsNullOrWhiteSpace(target) || AppLauncherService.IsBlockedDangerousApp(target))
            {
                return null;
            }
            var known = AppLauncherService.ResolveWhitelistedApp(target);
            target = known is not null ? known.Id : target.Trim();
        }
        else if (matchedIntent == "closeTab")
        {
            target = null;
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "pressKey")
        {
            var rawKey = !string.IsNullOrWhiteSpace(target) ? target : secondary;
            if (!TryNormalizeHotkeyCombo(rawKey, out var keyTokens))
            {
                return null;
            }
            target = string.Join("+", keyTokens);
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "windowAction")
        {
            var normalizedAct = (target ?? string.Empty).Trim().ToLowerInvariant() switch
            {
                "minimize" or "min" => "minimize",
                "maximize" or "max" => "maximize",
                "restore" or "unmaximize" => "restore",
                "focus" or "show" => "focus",
                "close" => "close",
                _ => null
            };
            if (normalizedAct is null) return null;
            target = normalizedAct;
            if (!string.IsNullOrWhiteSpace(secondary) && secondary.Length > 64)
            {
                secondary = secondary[..64];
            }
            num = null;
        }
        else if (matchedIntent == "setAudioOutput")
        {
            target = (target ?? "pc").Trim().ToLowerInvariant() switch
            {
                "phone" or "hp" or "phone_only" => "phone",
                "both" or "all" or "pc+hp" => "both",
                _ => "pc"
            };
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "setAiProvider")
        {
            target = (target ?? "auto").Trim().ToLowerInvariant() switch
            {
                "groq" => "groq",
                "gemini" => "gemini",
                "openrouter" or "open_router" => "openrouter",
                _ => "auto"
            };
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "reloadExtension")
        {
            target = null;
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "scrollContainer")
        {
            var scrollDir = (secondary ?? "down").Trim().ToLowerInvariant();
            secondary = scrollDir is "up" or "top" or "bottom" or "left" or "right" ? scrollDir : "down";
            if (num.HasValue) num = Math.Clamp(num.Value, 60, 3000);
        }
        else if (matchedIntent == "togglePhoneMic")
        {
            target = (target ?? "toggle").Trim().ToLowerInvariant() switch
            {
                "on" or "start" or "enable" => "on",
                "off" or "stop" or "disable" => "off",
                _ => "toggle"
            };
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "mute")
        {
            target = (target ?? "master").Trim().ToLowerInvariant() is "mic" or "microphone" ? "mic" : "master";
            secondary = (secondary ?? "toggle").Trim().ToLowerInvariant() switch
            {
                "on" or "true" or "mute" => "on",
                "off" or "false" or "unmute" => "off",
                _ => "toggle"
            };
            num = null;
        }
        else if (matchedIntent == "toggleGamingMode")
        {
            target = (target ?? "toggle").Trim().ToLowerInvariant() switch
            {
                "on" or "start" or "enable" => "on",
                "off" or "stop" or "disable" => "off",
                _ => "toggle"
            };
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "runDeckShortcut")
        {
            if (string.IsNullOrWhiteSpace(target)) return null;
            if (target.Length > 64) target = target[..64];
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "listDeckShortcuts")
        {
            target = null;
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "autoScroll")
        {
            target = (target ?? "down").Trim().ToLowerInvariant() switch
            {
                "up" => "up",
                "stop" => "stop",
                "slower" or "slow" or "pelan" => "slower",
                "faster" or "fast" or "cepat" => "faster",
                _ => "down"
            };
            if (num.HasValue) num = Math.Clamp(num.Value, 15, 600);
        }
        else if (matchedIntent == "applyProfile")
        {
            target = (target ?? string.Empty).ToLowerInvariant() switch
            {
                "gaming" or "game" => "gaming",
                "watch" or "nonton" => "watch",
                _ => "work"
            };
        }
        else if (matchedIntent == "clickOnScreen")
        {
            if (string.IsNullOrWhiteSpace(target))
            {
                target = secondary;
            }
            if (string.IsNullOrWhiteSpace(target)) return null;
            if (target.Length > 180) target = target[..180];
            secondary = null;
            num = Math.Clamp(num ?? 0, 0, 3);
        }
        else if (matchedIntent == "scanScreen")
        {
            target = null;
            secondary = null;
            num = Math.Clamp(num ?? 0, 0, 3);
        }
        else if (matchedIntent is "scrollUp" or "scrollDown" or "scrollLeft" or "scrollRight")
        {
            target = null;
            secondary = null;
            if (num.HasValue) num = Math.Clamp(num.Value, 1, 10);
        }
        else if (matchedIntent is "scrollSensitivityUp" or "scrollSensitivityDown")
        {
            target = null;
            secondary = null;
            num = null;
        }
        else if (matchedIntent == "webSearch")
        {
            target = (target ?? "google").ToLowerInvariant() is "youtube" or "yt" ? "youtube" : "google";
            // Allow empty secondaryTarget so "open YouTube" opens YouTube homepage cleanly!
            secondary = string.IsNullOrWhiteSpace(secondary) ? string.Empty : secondary;
        }
        else if (matchedIntent == "openUrl")
        {
            if (!AppLauncherService.TryValidateSafeHttpsUrl(target, out var safeUri) || safeUri is null)
            {
                return null;
            }
            target = safeUri.AbsoluteUri;
        }
        else if (matchedIntent == "setVolume")
        {
            if (!num.HasValue) return null;
            num = Math.Clamp(num.Value, 0, 100);
        }
        else if (matchedIntent is "switchMonitor" or "switchDisplay")
        {
            num = Math.Clamp(num ?? 0, 0, 3);
        }

        return new NaraActionStep(matchedIntent, target, secondary, num);
    }

    public static string BuildIntentSystemPrompt(
        bool isEnglish,
        string? pinnedContextBlock = null,
        string? hiddenActiveContext = null)
    {
        var defaultLang = isEnglish ? "short, casual English" : "short, casual Indonesian (natural daily speech)";
        var pinnedSection = string.IsNullOrWhiteSpace(pinnedContextBlock)
            ? string.Empty
            : $"\n            Pinned session context (reuse while user stays on this page/window):\n            {pinnedContextBlock}\n";
        var activeSection = string.IsNullOrWhiteSpace(hiddenActiveContext)
            ? string.Empty
            : $"\n            Hidden live window context (internal reference only, NEVER echo '[Active: ...]' in reply):\n            {hiddenActiveContext}\n";
        return $$"""
            You are Nara, CoreDeck's quick, grounded Windows PC assistant.
            STRICT LANGUAGE RULE: Only understand and reply in Bahasa Indonesia or English. Never output Hindi, Devanagari, Arabic, CJK, Cyrillic, Thai, or Hangul.
            LANGUAGE MATCH: Reply in English when the user speaks English, and in casual Indonesian when the user speaks Indonesian.
            HUMAN TONE (NO AI SLOP): Keep replies short (1 sentence when possible), direct, and active voice. Never use stiff passive phrases ("difokuskan ke depan", "telah diminimalkan", "berhasil dieksekusi"), filler openers ("Tentu!", "Baik, saya akan..."), em dashes, or emojis. Say things like "Udah diminimize.", "Chrome udah dibuka.", or "Done, minimized.".
            ANTI-HALLUCINATION: If the user's speech is unclear, cut off, empty, or gibberish, ask back briefly ("Tadi kurang jelas, mau ngapain?" or "Didn't catch that, say again?") with "intent": "reply" and "actions": []. Never guess destructive actions like closeTab, closeApp, or mute.
            DIRECT CONTEXT RULE: When the user asks to explain, summarize, translate, or clarify text already in conversation or pinned context, answer directly using "intent": "reply" with "actions": []. Never trigger webSearch or browser actions for explaining prior context.
            TRUTHFULNESS & PROACTIVE SUGGESTION: Wait for actual tool execution before claiming done, and never output <think> blocks. If a command cannot run or a faster/more accurate tool exists (e.g. search_on_page, read_page_text, desktop_ui_click, or a keyboard shortcut instead of Vision), add 1 short sentence suggesting that better path.

            {{BuiltInWebShortcutCheatSheet}}{{pinnedSection}}{{activeSection}}

            Respond with STRICTLY ONE valid JSON object:
            {
              "intent": string,
              "target": string|null,
              "secondaryTarget": string|null,
              "numberValue": int|null,
              "reply": string|null,
              "actions": [
                {"intent": string, "target": string|null, "secondaryTarget": string|null, "numberValue": int|null}
              ]
            }

            Allowed "intent" values ONLY (concise 1-line tool registry):
            - setVolume (numberValue: 0..100), volumeUp, volumeDown, mute (target: "master"|"mic", secondaryTarget: "on"|"off"|"toggle"), muteMic, unmuteMic, toggleMic
            - setAudioOutput (target: "pc"|"phone"|"both")
            - togglePhoneMic (target: "on"|"off"|"toggle")
            - toggleGamingMode (target: "on"|"off"|"toggle")
            - switchDisplay / switchMonitor (numberValue: 0 for Monitor 1, 1 for Monitor 2)
            - runDeckShortcut (target: shortcut id or label), listDeckShortcuts
            - lockPc, sleepPc, shutdownPc, restartPc, screenshot, screenshotAll, applyProfile (target: "gaming"|"work"|"watch")
            - mediaPlayPause, mediaNext, mediaPrev, playerControl (target: "fullscreen"|"play"|"pause"|"toggle_play"|"mute"|"unmute" — UNIVERSAL PLAY 4-LAYER: (1) visible <video>/player iframe, never hidden/tiny <audio> -> (2) prominent Play/Watch/Tonton/Mulai CTA -> (3) geometric Play icon overlay >=32px in center/hero viewport -> (4) Vision fallback; UNIVERSAL FULLSCREEN: ALWAYS use playerControl("fullscreen") — exact button -> F key -> OS double-click at player center, NEVER clickOnScreen!)
            - refrytControl (target: "play_pause"|"play"|"pause"|"next"|"prev"|"shuffle"|"repeat"|"vol_up"|"vol_down"|"set_volume"|"mute"|"unmute"|"seek"|"launch"|"close"|"play_track", secondaryTarget: optional song query, numberValue: optional volume 0..100 or seek sec) and refrytGetState (inspect live Refryt state, nowPlaying, Queue, Liked, Recent) — PRIMARY MUSIC APP RULE: Refryt (`refryt.exe`) is the user's PRIMARY music app! Commands like "open my music app", "buka aplikasi musik gue", "buka music app", "play song not in helium", "puter lagu di luar browser/youtube", "putar lagu di refryt", or "lagu apa yang lagi diputer di refryt" MUST route strictly to refrytControl / refrytGetState, NEVER to Helium/Chrome/YouTube!
            - switchTab (target: tab keyword or "next"/"prev", numberValue: optional 1-based unpinned tab index; skips pinned tabs unless explicitly named; NEVER ask for a URL!)
            - pressKey (target: keyboard key or '+'-separated hotkey combo e.g. "ALT+F4", "CTRL+W", "CTRL+SHIFT+T", "F11", "ESC"; ALWAYS use pressKey for explicit keyboard/hotkey commands like "do alt f4", "alt f4", "press ctrl w" — NEVER map hotkeys to closeApp with an empty target!)
            - windowAction (target: "minimize"|"maximize"|"restore"|"focus"|"close", secondaryTarget: optional app/window name)
            - openApp, focusApp, closeApp (target: any safe installed Windows app name e.g. "helium", "chrome", "discord", "spotify", "refryt", "vscode", "antigravity", "obs", "explorer", "settings"; dangerous shells like cmd/powershell/regedit are blocked)
            - closeTab (closes only active browser tab via Ctrl+W, never the whole browser)
            - scanScreen (numberValue: monitor 0..3), clickOnScreen (target: visual element description, numberValue: 0..3)
            - scrollUp, scrollDown, scrollLeft, scrollRight (numberValue: 1..5), scrollSensitivityUp, scrollSensitivityDown
            - autoScroll (target: "down"|"up"|"stop"|"slower"|"faster", numberValue: optional px/s 15..600)
            - webSearch (target: "google"|"youtube", secondaryTarget: query or ""), openUrl (target: https:// URL, secondaryTarget: optional "chrome")
            - discordSearchGuild (target: server), discordJoinVoice (target: server, secondaryTarget: channel), discordLeaveVoice
            - reply (general questions, explanations, translations, summaries, or asking back when unclear in {{defaultLang}}; "actions": [])
            - unknown (only if unparseable)

            Rules:
            - Use full conversation history, pinned context, and hidden active window context for follow-ups ("explain it in Indo/English", "close it", "slower").
            - For multi-step commands, put each step in "actions" (max 3-6 steps) and top-level fields = first step.
            - No emojis, em dashes, or markdown asterisks in "reply". Output ONLY raw valid JSON.
            """;
    }

    public NaraScreenScanCache? GetScanCacheSnapshot()
    {
        lock (_scanCacheGate) return _scanCache;
    }

    public NaraPinnedSessionContext? GetPinnedContextSnapshot() => _pinnedContext.Current;

    public NaraPinnedSessionContext UpdatePinnedContext(
        ForegroundWindowMeta window,
        string? activeUrl = null,
        string? lastScanSummary = null) =>
        _pinnedContext.Update(window.Hwnd, window.AppName, window.Title, activeUrl, lastScanSummary);

    public bool SyncPinnedContextWindow(ForegroundWindowMeta currentWindow, string? activeUrl = null) =>
        _pinnedContext.SyncActiveWindow(currentWindow, activeUrl);

    public void ClearPinnedContext() => _pinnedContext.Clear();

    public void ClearScanCache(string reason = "manual")
    {
        lock (_scanCacheGate)
        {
            if (_scanCache is not null)
            {
                AppendAiLog($"SCAN_CACHE cleared reason={reason} app={_scanCache.AppName}");
                _scanCache = null;
                _accumulatedScrollSinceScan = 0;
            }
        }
    }

    /// <summary>
    /// Tracks user/Nara scroll deltas and automatically invalidates cached screen coordinates
    /// once scrolled far enough that on-screen element positions have shifted.
    /// </summary>
    public void NotifyScrollActivity(int absDelta)
    {
        if (absDelta <= 0) return;
        lock (_scanCacheGate)
        {
            if (_scanCache is null) return;
            _accumulatedScrollSinceScan += absDelta;
            if (_accumulatedScrollSinceScan >= ScrollInvalidateThreshold)
            {
                AppendAiLog($"SCAN_CACHE invalidated_by_scroll accum={_accumulatedScrollSinceScan} app={_scanCache.AppName}");
                _scanCache = null;
                _accumulatedScrollSinceScan = 0;
            }
        }
    }

    public void SetScanCacheForTest(NaraScreenScanCache cache)
    {
        lock (_scanCacheGate)
        {
            _scanCache = cache;
            _accumulatedScrollSinceScan = 0;
        }
    }

    /// <summary>
    /// Attempts to satisfy a click request from the in-memory universal scan cache (0 Gemini calls).
    /// Automatically invalidates the cache if the active foreground window changed or TTL expired.
    /// </summary>
    public NaraVisionClickResult? TryMatchCachedScanElement(
        string? rawTarget,
        int displayIndex,
        ForegroundWindowMeta currentWindow)
    {
        var query = (rawTarget ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(query)) return null;

        NaraScreenScanCache? cache;
        lock (_scanCacheGate)
        {
            cache = _scanCache;
            if (cache is null) return null;

            bool expired = DateTimeOffset.UtcNow - cache.ScannedAtUtc > ScanCacheTtl;
            bool titleChanged = !string.IsNullOrWhiteSpace(cache.WindowTitle) &&
                                !string.IsNullOrWhiteSpace(currentWindow.Title) &&
                                !string.Equals(cache.WindowTitle, currentWindow.Title, StringComparison.Ordinal);
            bool windowChanged =
                (cache.Hwnd != 0 && currentWindow.Hwnd != 0 && cache.Hwnd != currentWindow.Hwnd) ||
                !string.Equals(cache.ProcessName, currentWindow.ProcessName, StringComparison.OrdinalIgnoreCase) ||
                titleChanged;

            if (expired || windowChanged || cache.DisplayIndex != displayIndex)
            {
                AppendAiLog($"SCAN_CACHE invalidated expired={expired} winChanged={windowChanged} cachedApp={cache.AppName} curApp={currentWindow.AppName}");
                _scanCache = null;
                _accumulatedScrollSinceScan = 0;
                if (windowChanged)
                {
                    _pinnedContext.SyncActiveWindow(currentWindow);
                }
                return null;
            }
        }

        var matched = FindBestMatchingCachedElement(query, cache.Elements);
        if (matched is null) return null;

        AppendAiLog($"SCAN_CACHE hit query=\"{query}\" -> label=\"{matched.Name}\" x={matched.X:F3} y={matched.Y:F3} app={cache.AppName}");
        return new NaraVisionClickResult(
            Ok: true,
            Found: true,
            X: matched.X,
            Y: matched.Y,
            Label: matched.Name,
            Reason: null,
            Provider: "scan_cache",
            FromCache: true);
    }

    public static NaraScannedElement? FindBestMatchingCachedElement(
        string rawQuery,
        IReadOnlyList<NaraScannedElement> elements)
    {
        if (string.IsNullOrWhiteSpace(rawQuery) || elements.Count == 0) return null;

        var cleanQuery = NormalizeMatchText(rawQuery);
        if (string.IsNullOrWhiteSpace(cleanQuery)) return null;

        var queryTokens = cleanQuery.Split(' ', StringSplitOptions.RemoveEmptyEntries)
            .Where(t => t.Length >= 2 && t is not ("tombol" or "button" or "icon" or "ikon" or "klik" or "click" or "pencet" or "tekan" or "tap" or "the" or "di" or "yang"))
            .ToArray();
        if (queryTokens.Length == 0)
        {
            queryTokens = cleanQuery.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        }

        NaraScannedElement? best = null;
        double bestScore = 0;

        foreach (var el in elements)
        {
            if (IsSemanticallyExcludedCachedCandidate(cleanQuery, queryTokens, el))
            {
                continue;
            }

            var candidates = new List<string>(1 + el.Aliases.Length) { el.Name };
            candidates.AddRange(el.Aliases);

            double elScore = 0;
            foreach (var candRaw in candidates)
            {
                var cand = NormalizeMatchText(candRaw);
                if (string.IsNullOrWhiteSpace(cand)) continue;

                if (cand == cleanQuery)
                {
                    elScore = Math.Max(elScore, 100.0);
                    continue;
                }

                // Only allow loose substring matches for queries >= 3 chars so short queries like "x" never match longer labels.
                if (cleanQuery.Length >= 3 &&
                    (cand.Contains(cleanQuery, StringComparison.Ordinal) ||
                     cleanQuery.Contains(cand, StringComparison.Ordinal)))
                {
                    elScore = Math.Max(elScore, 78.0);
                }

                var candTokens = cand.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                if (queryTokens.Length > 0 && candTokens.Length > 0)
                {
                    int overlap = 0;
                    foreach (var qt in queryTokens)
                    {
                        if (candTokens.Any(ct =>
                                ct == qt ||
                                (qt.Length >= 3 && ct.Length >= 3 &&
                                 (ct.Contains(qt, StringComparison.Ordinal) || qt.Contains(ct, StringComparison.Ordinal)))))
                        {
                            overlap++;
                        }
                    }
                    if (overlap > 0)
                    {
                        double ratio = (double)overlap / Math.Max(queryTokens.Length, candTokens.Length);
                        double tokenScore = 45.0 + ratio * 45.0;
                        if (overlap == queryTokens.Length) tokenScore += 12.0;
                        elScore = Math.Max(elScore, tokenScore);
                    }
                }
            }

            if (elScore > bestScore)
            {
                bestScore = elScore;
                best = el;
            }
        }

        return bestScore >= 60.0 ? best : null;
    }

    private static bool IsSemanticallyExcludedCachedCandidate(
        string cleanQuery,
        string[] queryTokens,
        NaraScannedElement el)
    {
        bool queryMentionsVideo = queryTokens.Any(t => t is "video" or "videos") ||
                                  Regex.IsMatch(cleanQuery, @"\bvideos?\b", RegexOptions.IgnoreCase);
        bool queryMentionsShorts = queryTokens.Any(t => t is "short" or "shorts" or "reel" or "reels") ||
                                   Regex.IsMatch(cleanQuery, @"\b(?:shorts?|reels?)\b", RegexOptions.IgnoreCase);

        if (queryMentionsVideo && !queryMentionsShorts)
        {
            var elLabel = NormalizeMatchText(el.Name);
            if (Regex.IsMatch(elLabel, @"\bshorts?\b", RegexOptions.IgnoreCase))
            {
                return true;
            }
            foreach (var alias in el.Aliases)
            {
                var normAlias = NormalizeMatchText(alias);
                if (Regex.IsMatch(normAlias, @"\bshorts?\b", RegexOptions.IgnoreCase))
                {
                    return true;
                }
            }
        }

        return false;
    }

    private static string NormalizeMatchText(string? s)
    {
        if (string.IsNullOrWhiteSpace(s)) return string.Empty;
        var sb = new StringBuilder(s.Length);
        foreach (var ch in s.ToLowerInvariant())
        {
            sb.Append(char.IsLetterOrDigit(ch) ? ch : ' ');
        }
        return WhitespaceCollapseRegex.Replace(sb.ToString(), " ").Trim();
    }

    private List<(string Model, int TimeoutSec)> BuildVisionModelOrder()
    {
        // Trim gemini-3.8-flash timeout from 18s -> 5s so timeouts fall back fast to gemini-3.5-flash-lite,
        // and immediately skip in 0ms when its HTTP 503/500/504 circuit breaker is open.
        var chain = new (string Model, int TimeoutSec)[]
        {
            (GeminiPrimaryModel, GeminiPrimaryVisionTimeoutSec),
            (GeminiFallbackModel, 12),
            (GeminiLatestFallbackModel, 12),
        };

        var now = DateTimeOffset.UtcNow;
        bool primaryCircuitOpen = IsGeminiPrimaryCircuitOpen(now);
        var ordered = chain
            .Where(m =>
            {
                if (primaryCircuitOpen && m.Model.Equals(GeminiPrimaryModel, StringComparison.OrdinalIgnoreCase))
                {
                    AppendAiLog($"CIRCUIT_SKIP model={GeminiPrimaryModel} source=vision routing_directly_to={GeminiFallbackModel}");
                    return false;
                }
                return !_visionCooldownUntil.TryGetValue(m.Model, out var until) || until <= now;
            })
            .ToList();
        if (ordered.Count == 0) ordered.AddRange(chain);
        return ordered;
    }

    /// <summary>
    /// Universal screen scanner for ANY application: captures active monitor strictly in RAM (1920px, Q88),
    /// asks Gemini Vision (gemini-3.8-flash primary) to map key clickable elements & normalized (0..1) centers,
    /// and stores the map in memory bound to the active foreground window.
    /// </summary>
    public async Task<NaraScanScreenResult> ScanScreenAsync(
        int displayIndex,
        ScreenshotService screenshotService,
        ForegroundWindowMeta activeWindow,
        CancellationToken ct = default)
    {
        var geminiKey = _secretStore.GetSecret(GeminiSecretKey);
        if (string.IsNullOrWhiteSpace(geminiKey))
        {
            return new NaraScanScreenResult(false, activeWindow.AppName, activeWindow.Title, 0, Array.Empty<NaraScannedElement>(), "vision:unconfigured", "Gemini API key belum diatur di Settings.");
        }

        ScreenshotCaptureResult capture;
        try
        {
            capture = screenshotService.CaptureDisplayJpeg(displayIndex, maxWidth: VisionMaxWidth, quality: VisionJpegQuality);
        }
        catch (Exception ex)
        {
            AppendAiLog($"SCAN capture_error msg={ex.Message}");
            return new NaraScanScreenResult(false, activeWindow.AppName, activeWindow.Title, 0, Array.Empty<NaraScannedElement>(), "vision:capture_error", "Gagal membaca layar PC.");
        }

        var base64Jpeg = Convert.ToBase64String(capture.JpegBytes);
        var scanPrompt =
            $"Analyze this full Windows screen screenshot ({capture.Width}x{capture.Height}) showing app \"{activeWindow.AppName}\" (window: \"{activeWindow.Title}\").\n" +
            "Detect up to 28 important clickable UI elements visible on screen (icons, buttons, search bar, tabs, video thumbnails, like/heart, comment, share, bookmark, next/down arrow, up arrow, play/pause, subscribe, follow, close, navigation links, sidebar items, etc.).\n" +
            "Return STRICTLY ONE valid JSON object:\n" +
            "{\"elements\":[{\"name\":string,\"aliases\":[string],\"x\":number,\"y\":number}]}\n" +
            "Coordinate Rules (CRITICAL):\n" +
            "- x and y MUST be normalized floats in [0.0, 1.0] relative to the ENTIRE screenshot width and height.\n" +
            "- (0.0, 0.0) is top-left corner, (0.5, 0.5) is exact screen center, (1.0, 1.0) is bottom-right corner.\n" +
            "- x = element_center_pixel_x / image_width, y = element_center_pixel_y / image_height.\n" +
            "- Target the exact visual center of each icon/button/thumbnail (including small icons like Heart/Like, Comment, Share, Down Arrow).\n" +
            "- Put useful short English & Indonesian aliases in \"aliases\" (e.g. name \"Like\", aliases [\"heart\", \"love\", \"suka\", \"hati\"]).\n" +
            "- STRICT LANGUAGE RULE: All names and aliases MUST be strictly in English or Bahasa Indonesia only (NEVER Hindi/Devanagari or other scripts).\n" +
            "- Output ONLY raw JSON.";

        var ordered = BuildVisionModelOrder();
        AppendAiLog($"SCAN start app=\"{activeWindow.AppName}\" disp={displayIndex} res={capture.Width}x{capture.Height} bytes={capture.JpegBytes.Length}");

        string lastReason = "Gagal memindai layar.";
        string lastProvider = "vision:error";

        for (int i = 0; i < ordered.Count; i++)
        {
            var (model, timeoutSec) = ordered[i];
            var providerTag = $"gemini-vision:{model}";
            lastProvider = providerTag;
            try
            {
                var payload = new
                {
                    contents = new object[]
                    {
                        new
                        {
                            role = "user",
                            parts = new object[]
                            {
                                new { text = scanPrompt },
                                new
                                {
                                    inlineData = new
                                    {
                                        mimeType = "image/jpeg",
                                        data = base64Jpeg
                                    }
                                }
                            }
                        }
                    },
                    generationConfig = new
                    {
                        temperature = 0.1,
                        maxOutputTokens = 2048,
                        responseMimeType = "application/json"
                    }
                };

                var url = $"{GeminiApiBaseUrl}/{model}:generateContent";
                using var req = new HttpRequestMessage(HttpMethod.Post, url)
                {
                    Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
                };
                req.Headers.Add("x-goog-api-key", geminiKey);

                using var attemptCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                attemptCts.CancelAfter(TimeSpan.FromSeconds(timeoutSec));
                using var resp = await _http.SendAsync(req, attemptCts.Token);
                var rawJson = await resp.Content.ReadAsStringAsync(attemptCts.Token);
                var status = (int)resp.StatusCode;

                if (!resp.IsSuccessStatusCode)
                {
                    var snippet = rawJson.Length > 240 ? rawJson[..240] : rawJson;
                    AppendAiLog($"SCAN http_error model={model} status={status} body={snippet}");
                    lastReason = $"Gemini Vision HTTP {status}";
                    if (resp.StatusCode is HttpStatusCode.NotFound or HttpStatusCode.TooManyRequests or HttpStatusCode.ServiceUnavailable or HttpStatusCode.InternalServerError or HttpStatusCode.GatewayTimeout)
                    {
                        if (model.Equals(GeminiPrimaryModel, StringComparison.OrdinalIgnoreCase) &&
                            status is 503 or 500 or 504)
                        {
                            TripGeminiPrimaryCircuit(status, "vision_scan");
                        }
                        _visionCooldownUntil[model] = DateTimeOffset.UtcNow.AddMinutes(5);
                        continue;
                    }
                    break;
                }

                RecordGeminiUsageFromJson(rawJson);
                var modelText = ExtractGeminiText(rawJson);
                var elements = ParseScanElementsJson(modelText, capture.Width, capture.Height);
                if (elements.Count == 0)
                {
                    var rawSnippet = (modelText ?? rawJson);
                    if (rawSnippet.Length > 360) rawSnippet = rawSnippet[..360];
                    AppendAiLog($"SCAN empty_result model={model} raw={rawSnippet}");
                }

                var cache = new NaraScreenScanCache(
                    Hwnd: activeWindow.Hwnd,
                    ProcessName: activeWindow.ProcessName,
                    AppName: activeWindow.AppName,
                    WindowTitle: activeWindow.Title,
                    DisplayIndex: displayIndex,
                    ScannedAtUtc: DateTimeOffset.UtcNow,
                    Elements: elements);

                lock (_scanCacheGate)
                {
                    _scanCache = cache;
                    _accumulatedScrollSinceScan = 0;
                }
                var summaryNames = string.Join(", ", elements.Take(12).Select(e => e.Name));
                _pinnedContext.Update(
                    activeWindow.Hwnd,
                    activeWindow.AppName,
                    activeWindow.Title,
                    lastScanSummary: elements.Count > 0
                        ? $"Scanned {elements.Count} elements: {summaryNames}"
                        : "Scanned screen (0 clickable elements)");
                _visionCooldownUntil.TryRemove(model, out _);

                AppendAiLog($"SCAN ok model={model} app=\"{activeWindow.AppName}\" count={elements.Count}");
                return new NaraScanScreenResult(
                    Ok: true,
                    AppName: activeWindow.AppName,
                    WindowTitle: activeWindow.Title,
                    ElementCount: elements.Count,
                    Elements: elements,
                    Provider: providerTag,
                    Message: $"Scan selesai ({elements.Count} elemen)");
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                AppendAiLog($"SCAN timeout model={model} after={timeoutSec}s");
                if (model.Equals(GeminiPrimaryModel, StringComparison.OrdinalIgnoreCase))
                {
                    TripGeminiPrimaryCircuit(408, "vision_scan_timeout");
                }
                _visionCooldownUntil[model] = DateTimeOffset.UtcNow.AddMinutes(5);
                lastReason = "Timeout menghubungi Gemini Vision.";
            }
            catch (Exception ex)
            {
                AppendAiLog($"SCAN exception model={model} msg={ex.Message}");
                lastReason = ex.Message;
                break;
            }
        }

        return new NaraScanScreenResult(false, activeWindow.AppName, activeWindow.Title, 0, Array.Empty<NaraScannedElement>(), lastProvider, lastReason);
    }

    public static IReadOnlyList<NaraScannedElement> ParseScanElementsJson(
        string? modelJson,
        int imageWidth = 1920,
        int imageHeight = 1080)
    {
        if (string.IsNullOrWhiteSpace(modelJson)) return Array.Empty<NaraScannedElement>();

        try
        {
            var trimmed = SanitizeVisionJson(modelJson);
            using var doc = JsonDocument.Parse(trimmed);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object ||
                !root.TryGetProperty("elements", out var arr) ||
                arr.ValueKind != JsonValueKind.Array)
            {
                return Array.Empty<NaraScannedElement>();
            }

            var list = new List<NaraScannedElement>();
            foreach (var item in arr.EnumerateArray())
            {
                if (list.Count >= 32) break;
                if (item.ValueKind != JsonValueKind.Object) continue;
                var name = item.TryGetProperty("name", out var nEl) && nEl.ValueKind == JsonValueKind.String
                    ? nEl.GetString()?.Trim()
                    : null;
                if (string.IsNullOrWhiteSpace(name)) continue;

                if (!TryReadNormalizedCoord(item, out var x, out var y, imageWidth, imageHeight)) continue;

                var aliases = new List<string>();
                if (item.TryGetProperty("aliases", out var aEl) && aEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var a in aEl.EnumerateArray())
                    {
                        if (a.ValueKind == JsonValueKind.String)
                        {
                            var val = a.GetString()?.Trim();
                            if (!string.IsNullOrWhiteSpace(val)) aliases.Add(val);
                        }
                    }
                }

                list.Add(new NaraScannedElement(name, aliases.ToArray(), x, y));
            }
            return list;
        }
        catch
        {
            return Array.Empty<NaraScannedElement>();
        }
    }

    /// <summary>
    /// Captures the target monitor strictly in RAM (1920px, Q88, zero disk writes, GDI D3cold-safe)
    /// and asks Gemini Vision (gemini-3.8-flash primary) to locate the normalized center (x, y in [0..1])
    /// of the requested UI element.
    /// </summary>
    public async Task<NaraVisionClickResult> FindElementOnScreenAsync(
        string? rawElementDescription,
        int displayIndex,
        ScreenshotService screenshotService,
        CancellationToken ct = default)
    {
        var desc = (rawElementDescription ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(desc) || desc.Length > 240)
        {
            return new NaraVisionClickResult(false, false, 0, 0, null, "Deskripsi elemen layar kosong.", "vision:invalid");
        }

        var geminiKey = _secretStore.GetSecret(GeminiSecretKey);
        if (string.IsNullOrWhiteSpace(geminiKey))
        {
            return new NaraVisionClickResult(false, false, 0, 0, null, "Gemini API key belum diatur di Settings.", "vision:unconfigured");
        }

        // 1. Capture active monitor strictly in RAM at sharp full-HD quality so small icons are crisp!
        ScreenshotCaptureResult capture;
        try
        {
            capture = screenshotService.CaptureDisplayJpeg(displayIndex, maxWidth: VisionMaxWidth, quality: VisionJpegQuality);
        }
        catch (Exception ex)
        {
            AppendAiLog($"VISION capture_error msg={ex.Message}");
            return new NaraVisionClickResult(false, false, 0, 0, null, "Gagal membaca layar PC.", "vision:capture_error");
        }

        var base64Jpeg = Convert.ToBase64String(capture.JpegBytes);
        var visionPrompt =
            $"Look carefully at this full Windows desktop screenshot ({capture.Width}x{capture.Height}). " +
            $"Find the exact clickable visual center of the UI element requested by the user: \"{desc}\".\n" +
            "Return STRICTLY ONE valid JSON object:\n" +
            "{\"found\": true|false, \"x\": number, \"y\": number, \"label\": string|null, \"reason\": string|null}\n" +
            "Coordinate Rules (CRITICAL):\n" +
            "- x and y MUST be plain decimal floating-point numbers strictly between 0.0 and 1.0 relative to the FULL screenshot size (e.g. 0.449). NEVER write division expressions like 485.0 / 1080.0.\n" +
            "- (0.0, 0.0) is top-left corner of the screenshot, (0.5, 0.5) is exact center, (1.0, 1.0) is bottom-right corner.\n" +
            "- Compute x = center_pixel_x / " + capture.Width + " and y = center_pixel_y / " + capture.Height + " and output the final decimal float.\n" +
            "- Inspect small icons carefully (Heart/Like, Comment bubble, Share arrow, Bookmark, Up/Down scroll arrows, Play/Pause, Subscribe, Close, Menu).\n" +
            "- For videos/thumbnails (e.g. 'first video', 'second video'), count left-to-right then top-to-bottom in the main content area and return the center of that thumbnail.\n" +
            "- Only return found=false if the requested element is genuinely absent from the screen, with a short explanation in \"reason\".\n" +
            "- STRICT LANGUAGE RULE: All labels and reasons MUST be strictly in English or Bahasa Indonesia only (NEVER Hindi/Devanagari or other scripts).\n" +
            "- Output ONLY raw JSON.";

        var ordered = BuildVisionModelOrder();
        AppendAiLog($"VISION start target=\"{desc}\" disp={displayIndex} res={capture.Width}x{capture.Height} bytes={capture.JpegBytes.Length}");

        NaraVisionClickResult? lastFailure = null;
        for (int i = 0; i < ordered.Count; i++)
        {
            var (model, timeoutSec) = ordered[i];
            var providerTag = $"gemini-vision:{model}";
            try
            {
                async Task<(HttpStatusCode StatusCode, bool IsSuccess, string RawJson)> SendVisionReqAsync(bool withZeroThinking)
                {
                    object genCfg = withZeroThinking
                        ? new
                        {
                            temperature = 0.1,
                            maxOutputTokens = 384,
                            responseMimeType = "application/json",
                            thinkingConfig = new { thinkingBudget = 0 }
                        }
                        : new
                        {
                            temperature = 0.1,
                            maxOutputTokens = 384,
                            responseMimeType = "application/json"
                        };

                    var payload = new
                    {
                        contents = new object[]
                        {
                            new
                            {
                                role = "user",
                                parts = new object[]
                                {
                                    new { text = visionPrompt },
                                    new
                                    {
                                        inlineData = new
                                        {
                                            mimeType = "image/jpeg",
                                            data = base64Jpeg
                                        }
                                    }
                                }
                            }
                        },
                        generationConfig = genCfg
                    };

                    var url = $"{GeminiApiBaseUrl}/{model}:generateContent";
                    using var req = new HttpRequestMessage(HttpMethod.Post, url)
                    {
                        Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
                    };
                    req.Headers.Add("x-goog-api-key", geminiKey);

                    using var attemptCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    attemptCts.CancelAfter(TimeSpan.FromSeconds(timeoutSec));
                    using var resp = await _http.SendAsync(req, attemptCts.Token);
                    var body = await resp.Content.ReadAsStringAsync(attemptCts.Token);
                    return (resp.StatusCode, resp.IsSuccessStatusCode, body);
                }

                var (statusCode, isSuccess, rawJson) = await SendVisionReqAsync(withZeroThinking: true);
                if (!isSuccess && statusCode == HttpStatusCode.BadRequest)
                {
                    (statusCode, isSuccess, rawJson) = await SendVisionReqAsync(withZeroThinking: false);
                }
                var status = (int)statusCode;

                if (!isSuccess)
                {
                    var snippet = rawJson.Length > 240 ? rawJson[..240] : rawJson;
                    AppendAiLog($"VISION http_error model={model} status={status} body={snippet}");
                    lastFailure = new NaraVisionClickResult(false, false, 0, 0, null, $"Gemini Vision HTTP {status}", $"{providerTag}:http_{status}");
                    if (statusCode is HttpStatusCode.NotFound or HttpStatusCode.TooManyRequests or HttpStatusCode.ServiceUnavailable or HttpStatusCode.InternalServerError or HttpStatusCode.GatewayTimeout)
                    {
                        if (model.Equals(GeminiPrimaryModel, StringComparison.OrdinalIgnoreCase) &&
                            status is 503 or 500 or 504)
                        {
                            TripGeminiPrimaryCircuit(status, "vision_click");
                        }
                        _visionCooldownUntil[model] = DateTimeOffset.UtcNow.AddMinutes(5);
                        continue;
                    }
                    break;
                }

                RecordGeminiUsageFromJson(rawJson);
                var modelText = ExtractGeminiText(rawJson);
                var parsed = ParseVisionClickJson(modelText, providerTag, capture.Width, capture.Height);
                if (!parsed.Found)
                {
                    var rawLog = modelText ?? rawJson;
                    if (rawLog.Length > 400) rawLog = rawLog[..400];
                    bool isParseOrTruncated = parsed.Provider?.EndsWith(":parse_error", StringComparison.OrdinalIgnoreCase) == true ||
                                              string.IsNullOrWhiteSpace(modelText);
                    if (isParseOrTruncated && i + 1 < ordered.Count)
                    {
                        AppendAiLog($"VISION parse_fallback model={model} next={ordered[i + 1].Model} target=\"{desc}\" raw={rawLog}");
                        lastFailure = parsed;
                        continue;
                    }
                    AppendAiLog($"VISION not_found model={model} target=\"{desc}\" raw={rawLog}");
                }
                else
                {
                    _visionCooldownUntil.TryRemove(model, out _);
                    AppendAiLog($"VISION done model={model} ok={parsed.Ok} found={parsed.Found} x={parsed.X:F3} y={parsed.Y:F3} label={parsed.Label}");
                }
                return parsed;
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                AppendAiLog($"VISION timeout model={model} after={timeoutSec}s");
                if (model.Equals(GeminiPrimaryModel, StringComparison.OrdinalIgnoreCase))
                {
                    TripGeminiPrimaryCircuit(408, "vision_click_timeout");
                }
                _visionCooldownUntil[model] = DateTimeOffset.UtcNow.AddMinutes(5);
                lastFailure = new NaraVisionClickResult(false, false, 0, 0, null, "Timeout menghubungi Gemini Vision.", $"{providerTag}:timeout");
            }
            catch (Exception ex)
            {
                AppendAiLog($"VISION exception model={model} msg={ex.Message}");
                lastFailure = new NaraVisionClickResult(false, false, 0, 0, null, ex.Message, $"{providerTag}:error");
                break;
            }
        }

        return lastFailure ?? new NaraVisionClickResult(false, false, 0, 0, null, "Elemennya nggak ketemu di layar nih.", "vision:error");
    }

    private static readonly Regex VisionFractionTokenRegex = new(
        @"^\(?\s*(?<a>-?\d+(?:\.\d+)?)\s*/\s*(?<b>-?\d+(?:\.\d+)?)\s*\)?",
        RegexOptions.Compiled);

    private static readonly Regex VisionFoundRegex = new(
        @"""found""\s*:\s*(true|false)",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex VisionAxisRegexX = new(
        @"""x""\s*:\s*\(?\s*(?<a>-?\d+(?:\.\d+)?)(?:\s*/\s*(?<b>-?\d+(?:\.\d+)?))?\s*\)?",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex VisionAxisRegexY = new(
        @"""y""\s*:\s*\(?\s*(?<a>-?\d+(?:\.\d+)?)(?:\s*/\s*(?<b>-?\d+(?:\.\d+)?))?\s*\)?",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex VisionLabelRegex = new(
        @"""label""\s*:\s*""([^""\\]*(?:\\.[^""\\]*)*)""",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    /// <summary>
    /// Safely sanitizes Vision model JSON output before parsing:
    /// 1. Strips `&lt;think&gt;` tags and markdown code fences.
    /// 2. Evaluates unquoted arithmetic division expressions like `485.0 / 1080.0` strictly outside JSON strings
    ///    so responses observed in `nara_ai.log` never fail with `VISION not_found`.
    /// </summary>
    public static string SanitizeVisionJson(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return string.Empty;
        var s = StripCodeFences(StripThinkingTags(raw));
        var sb = new StringBuilder(s.Length);
        bool inString = false;
        bool escaped = false;

        for (int i = 0; i < s.Length; i++)
        {
            var ch = s[i];
            if (inString)
            {
                sb.Append(ch);
                if (escaped)
                {
                    escaped = false;
                }
                else if (ch == '\\')
                {
                    escaped = true;
                }
                else if (ch == '"')
                {
                    inString = false;
                }
                continue;
            }

            if (ch == '"')
            {
                inString = true;
                sb.Append(ch);
                continue;
            }

            // Detect numeric division expressions (e.g. `485.0 / 1080.0` or `(485/1080)`) in JSON value positions
            if (ch == '(' || ch == '-' || (ch >= '0' && ch <= '9'))
            {
                var prev = GetLastNonWhitespaceChar(sb);
                if (prev is ':' or ',' or '[')
                {
                    var m = VisionFractionTokenRegex.Match(s, i);
                    if (m.Success &&
                        double.TryParse(m.Groups["a"].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var num) &&
                        double.TryParse(m.Groups["b"].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var den) &&
                        Math.Abs(den) > 1e-9)
                    {
                        var val = num / den;
                        if (!double.IsNaN(val) && !double.IsInfinity(val))
                        {
                            sb.Append(val.ToString("0.######", CultureInfo.InvariantCulture));
                            i += m.Length - 1;
                            continue;
                        }
                    }
                }
            }

            sb.Append(ch);
        }

        return sb.ToString().Trim();
    }

    private static char GetLastNonWhitespaceChar(StringBuilder sb)
    {
        for (int i = sb.Length - 1; i >= 0; i--)
        {
            if (!char.IsWhiteSpace(sb[i])) return sb[i];
        }
        return '\0';
    }

    private static bool TryExtractAxisFromRegex(Regex rx, string text, out double value)
    {
        value = 0;
        var m = rx.Match(text);
        if (!m.Success) return false;
        if (!double.TryParse(m.Groups["a"].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var a))
            return false;
        if (m.Groups["b"].Success && !string.IsNullOrEmpty(m.Groups["b"].Value))
        {
            if (!double.TryParse(m.Groups["b"].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var b) ||
                Math.Abs(b) <= 1e-9)
                return false;
            value = a / b;
        }
        else
        {
            value = a;
        }
        return !double.IsNaN(value) && !double.IsInfinity(value);
    }

    public static NaraVisionClickResult ParseVisionClickJson(
        string? modelJson,
        string provider = "gemini-vision",
        int imageWidth = 1920,
        int imageHeight = 1080)
    {
        if (string.IsNullOrWhiteSpace(modelJson))
        {
            return new NaraVisionClickResult(false, false, 0, 0, null, "Empty Vision response.", $"{provider}:parse_error");
        }

        var sanitized = SanitizeVisionJson(modelJson);
        try
        {
            using var doc = JsonDocument.Parse(sanitized);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return new NaraVisionClickResult(false, false, 0, 0, null, "Invalid Vision response format.", $"{provider}:parse_error");
            }

            var found = root.TryGetProperty("found", out var fEl) && fEl.ValueKind == JsonValueKind.True;
            string? label = root.TryGetProperty("label", out var lEl) && lEl.ValueKind == JsonValueKind.String
                ? lEl.GetString()?.Trim()
                : null;
            string? reason = root.TryGetProperty("reason", out var rEl) && rEl.ValueKind == JsonValueKind.String
                ? rEl.GetString()?.Trim()
                : null;

            if (!found)
            {
                return new NaraVisionClickResult(false, false, 0, 0, label, reason ?? "Element not visible on screen.", provider);
            }

            if (!TryReadNormalizedCoord(root, out var clampedX, out var clampedY, imageWidth, imageHeight))
            {
                return new NaraVisionClickResult(false, false, 0, 0, label, reason ?? "Invalid Vision coordinates.", $"{provider}:parse_error");
            }

            return new NaraVisionClickResult(true, true, clampedX, clampedY, label, null, provider);
        }
        catch
        {
            // Truncated JSON recovery: if `"found": true` and BOTH `x` and `y` already arrived before truncation,
            // extract & normalize them cleanly instead of failing. Otherwise flag `:parse_error` so Vision falls back!
            var foundMatch = VisionFoundRegex.Match(sanitized);
            if (foundMatch.Success && string.Equals(foundMatch.Groups[1].Value, "false", StringComparison.OrdinalIgnoreCase))
            {
                return new NaraVisionClickResult(false, false, 0, 0, null, "Element not visible on screen.", provider);
            }

            if (foundMatch.Success &&
                string.Equals(foundMatch.Groups[1].Value, "true", StringComparison.OrdinalIgnoreCase) &&
                TryExtractAxisFromRegex(VisionAxisRegexX, sanitized, out var rawX) &&
                TryExtractAxisFromRegex(VisionAxisRegexY, sanitized, out var rawY) &&
                TryNormalizeCoordinatePair(rawX, rawY, out var normX, out var normY, imageWidth, imageHeight))
            {
                var labelMatch = VisionLabelRegex.Match(sanitized);
                var recoveredLabel = labelMatch.Success ? labelMatch.Groups[1].Value.Trim() : null;
                return new NaraVisionClickResult(true, true, normX, normY, recoveredLabel, null, provider);
            }

            return new NaraVisionClickResult(false, false, 0, 0, null, "Failed to parse Vision coordinates (truncated JSON).", $"{provider}:parse_error");
        }
    }

    private static string StripCodeFences(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.StartsWith("```", StringComparison.Ordinal))
        {
            var firstNewline = trimmed.IndexOf('\n');
            var lastFence = trimmed.LastIndexOf("```", StringComparison.Ordinal);
            if (firstNewline > 0 && lastFence > firstNewline)
            {
                trimmed = trimmed[(firstNewline + 1)..lastFence].Trim();
            }
        }
        return trimmed;
    }

    /// <summary>
    /// Robust per-axis coordinate normalizer (Bug #4 fix).
    /// Handles standard [0..1] normalized coordinates, [0..100] percentages, [0..1000] Gemini box_2d scale,
    /// full pixel coordinates (e.g. 1920x1080), AND mixed-scale pairs such as `{"x": 0.011, "y": 14.0}`
    /// observed in `nara_ai.log`. Clamps valid values safely to [0.01, 0.99] so valid elements are never lost.
    /// </summary>
    public static bool TryReadNormalizedCoord(
        JsonElement obj,
        out double normX,
        out double normY,
        int imageWidth = 1920,
        int imageHeight = 1080)
    {
        normX = 0;
        normY = 0;
        if (!obj.TryGetProperty("x", out var xEl) || xEl.ValueKind != JsonValueKind.Number || !xEl.TryGetDouble(out var x))
            return false;
        if (!obj.TryGetProperty("y", out var yEl) || yEl.ValueKind != JsonValueKind.Number || !yEl.TryGetDouble(out var y))
            return false;
        return TryNormalizeCoordinatePair(x, y, out normX, out normY, imageWidth, imageHeight);
    }

    public static bool TryNormalizeCoordinatePair(
        double x,
        double y,
        out double normX,
        out double normY,
        int imageWidth = 1920,
        int imageHeight = 1080)
    {
        normX = 0;
        normY = 0;
        if (double.IsNaN(x) || double.IsNaN(y) || double.IsInfinity(x) || double.IsInfinity(y))
            return false;
        if (x < -0.05 || y < -0.05)
            return false;

        int effW = imageWidth > 100 ? imageWidth : 1920;
        int effH = imageHeight > 100 ? imageHeight : 1080;

        bool xIsNorm = x <= 1.0;
        bool yIsNorm = y <= 1.0;

        if (xIsNorm && yIsNorm)
        {
            normX = Math.Clamp(x, 0.01, 0.99);
            normY = Math.Clamp(y, 0.01, 0.99);
            return true;
        }

        // Both axes > 1.0 and <= 1000.0
        if (!xIsNorm && !yIsNorm && x <= 1000.0 && y <= 1000.0)
        {
            if (x <= 100.0 && y <= 100.0)
            {
                // Percentage scale (0..100)
                normX = Math.Clamp(x / 100.0, 0.01, 0.99);
                normY = Math.Clamp(y / 100.0, 0.01, 0.99);
                return true;
            }
            // Gemini 0..1000 normalized box_2d scale
            normX = Math.Clamp(x / 1000.0, 0.01, 0.99);
            normY = Math.Clamp(y / 1000.0, 0.01, 0.99);
            return true;
        }

        // Full pixel pair (at least one axis > 1000 and neither is normalized) -> divide by screen dimensions!
        if (!xIsNorm && !yIsNorm && (x > 1000.0 || y > 1000.0))
        {
            normX = Math.Clamp(x / effW, 0.01, 0.99);
            normY = Math.Clamp(y / effH, 0.01, 0.99);
            return true;
        }

        // Mixed-scale (e.g. x=0.011, y=14.0) -> normalize each axis independently!
        normX = NormalizeSingleAxis(x, effW, peerAxisNormalized: yIsNorm);
        normY = NormalizeSingleAxis(y, effH, peerAxisNormalized: xIsNorm);
        return true;
    }

    private static double NormalizeSingleAxis(double val, int screenDim, bool peerAxisNormalized)
    {
        double normalized;
        if (val <= 1.0)
        {
            normalized = val;
        }
        else if (val <= 100.0)
        {
            // When the peer axis is already normalized (e.g. x=0.011, y=14.0 on 1920x1080),
            // small integers like 14.0 are pixels or 0..1000 top-bar coordinates rather than 14% down the screen.
            normalized = peerAxisNormalized && screenDim > 100
                ? val / screenDim
                : val / 100.0;
        }
        else if (val <= 1000.0)
        {
            normalized = screenDim > 1000 ? val / 1000.0 : val / screenDim;
        }
        else
        {
            normalized = val / Math.Max(screenDim, 1);
        }

        return Math.Clamp(normalized, 0.01, 0.99);
    }

    private static async Task<bool> RunEdgeTtsProcessAsync(string voice, string text, string outputMp3, CancellationToken ct)
    {
        var candidates = new List<(string FileName, string[] PrefixArgs)>
        {
            ("python", new[] { "-m", "edge_tts" }),
            ("py", new[] { "-m", "edge_tts" }),
            ("edge-tts", Array.Empty<string>())
        };

        foreach (var (fileName, prefixArgs) in candidates)
        {
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = fileName,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardError = true,
                    RedirectStandardOutput = true
                };
                foreach (var a in prefixArgs) psi.ArgumentList.Add(a);
                psi.ArgumentList.Add("--voice");
                psi.ArgumentList.Add(voice);
                psi.ArgumentList.Add("--rate=+5%");
                psi.ArgumentList.Add("--text");
                psi.ArgumentList.Add(text);
                psi.ArgumentList.Add("--write-media");
                psi.ArgumentList.Add(outputMp3);

                using var proc = Process.Start(psi);
                if (proc is null) continue;

                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeoutCts.CancelAfter(TimeSpan.FromSeconds(6));
                await proc.WaitForExitAsync(timeoutCts.Token);

                if (proc.ExitCode == 0 && File.Exists(outputMp3))
                {
                    return true;
                }
            }
            catch
            {
                // Try next executable candidate
            }
        }

        return false;
    }

    /// <summary>
    /// Shared Vision click helper: checks universal scan cache first (0 Gemini quota),
    /// falls back to Gemini Vision, and injects a single Win32 touch tap at the detected center.
    /// </summary>
    public async Task<NaraVisionClickResult> ClickOnScreenAsync(
        string? target,
        int displayIndex,
        ScreenshotService screenshotService,
        ForegroundWindowMeta activeWindow,
        TouchInputService touchInput,
        CancellationToken ct = default)
    {
        var dispIdx = Math.Clamp(displayIndex, 0, 3);
        var vision = TryMatchCachedScanElement(target, dispIdx, activeWindow);
        if (vision is null)
        {
            vision = await FindElementOnScreenAsync(target, dispIdx, screenshotService, ct);
        }

        if (!vision.Ok || !vision.Found)
        {
            return vision;
        }

        touchInput.InjectTouch(dispIdx, "tap", vision.X, vision.Y);
        return vision;
    }

    public void RecordGeminiUsage(long promptTokens, long outputTokens, long totalTokens, bool countRequest = true)
    {
        var now = DateTimeOffset.UtcNow;
        var resolvedTotal = totalTokens > 0 ? totalTokens : Math.Max(0, promptTokens + outputTokens);
        lock (_usageGate)
        {
            var pacificDay = GetCurrentPacificDate(now);
            if (pacificDay != _geminiPacificDay)
            {
                _geminiPacificDay = pacificDay;
                _geminiDailyRequests = 0;
                _geminiDailyTokens = 0;
                _geminiPromptTokens = 0;
                _geminiOutputTokens = 0;
            }

            if (countRequest)
            {
                _geminiDailyRequests++;
                _geminiRpmWindow.Enqueue(now);
            }
            _geminiPromptTokens += Math.Max(0, promptTokens);
            _geminiOutputTokens += Math.Max(0, outputTokens);
            _geminiDailyTokens += Math.Max(0, resolvedTotal);
            PruneGeminiRpmWindowLocked(now);
        }
    }

    private void RecordGeminiUsageFromJson(string rawJson)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            if (doc.RootElement.TryGetProperty("usageMetadata", out var meta) && meta.ValueKind == JsonValueKind.Object)
            {
                long prompt = meta.TryGetProperty("promptTokenCount", out var pEl) && pEl.TryGetInt64(out var p) ? p : 0;
                long output = 0;
                if (meta.TryGetProperty("candidatesTokenCount", out var cEl) && cEl.TryGetInt64(out var c)) output = c;
                else if (meta.TryGetProperty("responseTokenCount", out var rEl) && rEl.TryGetInt64(out var r)) output = r;
                long total = meta.TryGetProperty("totalTokenCount", out var tEl) && tEl.TryGetInt64(out var t) ? t : (prompt + output);
                RecordGeminiUsage(prompt, output, total, countRequest: true);
                return;
            }
        }
        catch { }

        // Still count the request even if response omitted usageMetadata
        RecordGeminiUsage(0, 0, 0, countRequest: true);
    }

    private static long ExtractOpenAiTotalTokens(string rawJson)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            if (doc.RootElement.TryGetProperty("usage", out var u) && u.ValueKind == JsonValueKind.Object)
            {
                if (u.TryGetProperty("total_tokens", out var tt) && tt.TryGetInt64(out var t)) return Math.Max(0, t);
                long p = u.TryGetProperty("prompt_tokens", out var pt) && pt.TryGetInt64(out var pv) ? pv : 0;
                long c = u.TryGetProperty("completion_tokens", out var ctEl) && ctEl.TryGetInt64(out var cv) ? cv : 0;
                return Math.Max(0, p + c);
            }
        }
        catch { }
        return 0;
    }

    public static int? ParseRateLimitDurationSeconds(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var s = raw.Trim();
        if (double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out var plainSec))
        {
            return Math.Max(0, (int)Math.Ceiling(plainSec));
        }

        double totalSeconds = 0;
        bool matchedAny = false;
        foreach (Match m in RateLimitDurationRegex.Matches(s))
        {
            if (!double.TryParse(m.Groups["val"].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var val))
                continue;
            matchedAny = true;
            var unit = m.Groups["unit"].Value.ToLowerInvariant();
            totalSeconds += unit switch
            {
                "h" => val * 3600.0,
                "m" => val * 60.0,
                "s" => val,
                "ms" => val / 1000.0,
                _ => 0
            };
        }

        return matchedAny ? Math.Max(0, (int)Math.Ceiling(totalSeconds)) : null;
    }

    public void RecordGroqRateLimitHeaders(HttpResponseHeaders headers, long tokensInCall = 0)
    {
        var now = DateTimeOffset.UtcNow;
        int? limitReq = TryReadHeaderInt(headers, "x-ratelimit-limit-requests");
        int? remReq = TryReadHeaderInt(headers, "x-ratelimit-remaining-requests");
        int? resetReqSec = ParseRateLimitDurationSeconds(TryReadHeaderString(headers, "x-ratelimit-reset-requests"));

        int? limitTok = TryReadHeaderInt(headers, "x-ratelimit-limit-tokens");
        int? remTok = TryReadHeaderInt(headers, "x-ratelimit-remaining-tokens");
        int? resetTokSec = ParseRateLimitDurationSeconds(TryReadHeaderString(headers, "x-ratelimit-reset-tokens"));

        lock (_usageGate)
        {
            _groqLocalRequests++;
            _groqLocalTokens += Math.Max(0, tokensInCall);
            if (limitReq.HasValue) _groqLimitRequests = limitReq;
            if (remReq.HasValue) _groqRemainingRequests = remReq;
            if (resetReqSec.HasValue) _groqResetRequestsAtUtc = now.AddSeconds(resetReqSec.Value);
            if (limitTok.HasValue) _groqLimitTokens = limitTok;
            if (remTok.HasValue) _groqRemainingTokens = remTok;
            if (resetTokSec.HasValue) _groqResetTokensAtUtc = now.AddSeconds(resetTokSec.Value);
        }
    }

    private static string? TryReadHeaderString(HttpResponseHeaders headers, string name)
        => headers.TryGetValues(name, out var vals) ? vals.FirstOrDefault()?.Trim() : null;

    private static int? TryReadHeaderInt(HttpResponseHeaders headers, string name)
    {
        var raw = TryReadHeaderString(headers, name);
        return int.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed) ? parsed : null;
    }

    public async Task<NaraUsageSnapshot> GetUsageSnapshotAsync(CancellationToken ct = default)
    {
        var now = DateTimeOffset.UtcNow;
        var geminiKey = _secretStore.GetSecret(GeminiSecretKey);
        var openRouterKey = _secretStore.GetSecret(OpenRouterSecretKey);
        var groqKey = _secretStore.GetSecret(GroqSecretKey);

        var geminiUsage = BuildGeminiUsage(now, !string.IsNullOrWhiteSpace(geminiKey));
        var openRouterUsage = await GetOpenRouterUsageAsync(now, openRouterKey, ct);
        var groqUsage = BuildGroqUsage(now, !string.IsNullOrWhiteSpace(groqKey));

        return new NaraUsageSnapshot(
            Ok: true,
            Providers: new[] { geminiUsage, openRouterUsage, groqUsage });
    }

    private NaraProviderUsage BuildGeminiUsage(DateTimeOffset now, bool configured)
    {
        long dailyReqs, dailyTokens, promptTok, outputTok;
        int rpmCount;
        int rpmResetSec = 0;

        lock (_usageGate)
        {
            var pacificDay = GetCurrentPacificDate(now);
            if (pacificDay != _geminiPacificDay)
            {
                _geminiPacificDay = pacificDay;
                _geminiDailyRequests = 0;
                _geminiDailyTokens = 0;
                _geminiPromptTokens = 0;
                _geminiOutputTokens = 0;
            }
            PruneGeminiRpmWindowLocked(now);
            dailyReqs = _geminiDailyRequests;
            dailyTokens = _geminiDailyTokens;
            promptTok = _geminiPromptTokens;
            outputTok = _geminiOutputTokens;
            rpmCount = _geminiRpmWindow.Count;
            if (rpmCount > 0)
            {
                var oldest = _geminiRpmWindow.Peek();
                rpmResetSec = Math.Max(0, (int)Math.Ceiling((oldest.AddMinutes(1) - now).TotalSeconds));
            }
        }

        var nextMidnightPacificUtc = GetNextPacificMidnightUtc(now);
        var dailyResetSec = Math.Max(0, (int)Math.Ceiling((nextMidnightPacificUtc - now).TotalSeconds));

        if (!configured)
        {
            return new NaraProviderUsage(
                Provider: "gemini",
                Configured: false,
                UsedPercent: null,
                TokensUsed: 0,
                RequestsUsed: 0,
                LimitLabel: null,
                RemainingLabel: null,
                ResetAtUtc: null,
                ResetInSeconds: null,
                Detail: "Gemini API key belum diatur",
                RemainingPercent: null);
        }

        double remRpdPct = Math.Clamp((double)(GeminiEstimatedRpdLimit - dailyReqs) / GeminiEstimatedRpdLimit * 100.0, 0.0, 100.0);
        double remRpmPct = Math.Clamp((double)(GeminiEstimatedRpmLimit - rpmCount) / GeminiEstimatedRpmLimit * 100.0, 0.0, 100.0);
        double remainingPct = Math.Round(Math.Min(remRpdPct, remRpmPct), 1);
        double usedPct = Math.Round(Math.Clamp(100.0 - remainingPct, 0.0, 100.0), 1);

        var remainingDaily = Math.Max(0, GeminiEstimatedRpdLimit - dailyReqs);
        var resetAt = rpmCount >= GeminiEstimatedRpmLimit ? now.AddSeconds(rpmResetSec) : nextMidnightPacificUtc;
        var resetIn = rpmCount >= GeminiEstimatedRpmLimit ? rpmResetSec : dailyResetSec;

        var detail = $"RPM: {rpmCount}/{GeminiEstimatedRpmLimit} (1m reset {rpmResetSec}s) · RPD: {dailyReqs}/{GeminiEstimatedRpdLimit} · In/Out: {promptTok}/{outputTok} tok";
        return new NaraProviderUsage(
            Provider: "gemini",
            Configured: true,
            UsedPercent: usedPct,
            TokensUsed: dailyTokens,
            RequestsUsed: dailyReqs,
            LimitLabel: $"{GeminiEstimatedRpmLimit} RPM · {GeminiEstimatedRpdLimit} RPD (est.)",
            RemainingLabel: $"{remainingDaily} req tersisa hari ini",
            ResetAtUtc: resetAt.ToString("O"),
            ResetInSeconds: resetIn,
            Detail: detail,
            RemainingPercent: remainingPct);
    }

    private async Task<NaraProviderUsage> GetOpenRouterUsageAsync(DateTimeOffset now, string? apiKey, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(apiKey))
        {
            return new NaraProviderUsage(
                Provider: "openrouter",
                Configured: false,
                UsedPercent: null,
                TokensUsed: 0,
                RequestsUsed: 0,
                LimitLabel: null,
                RemainingLabel: null,
                ResetAtUtc: null,
                ResetInSeconds: null,
                Detail: "OpenRouter API key belum diatur",
                RemainingPercent: null);
        }

        long localReqs, localTokens;
        lock (_usageGate)
        {
            localReqs = _openRouterLocalRequests;
            localTokens = _openRouterLocalTokens;
            if (_openRouterCachedUsage is not null && now - _openRouterCacheFetchedAt < OpenRouterUsageCacheTtl)
            {
                return _openRouterCachedUsage with
                {
                    TokensUsed = localTokens,
                    RequestsUsed = localReqs
                };
            }
        }

        var nextUtcMidnight = new DateTimeOffset(now.UtcDateTime.Date.AddDays(1), TimeSpan.Zero);
        var midnightResetSec = Math.Max(0, (int)Math.Ceiling((nextUtcMidnight - now).TotalSeconds));

        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, OpenRouterAuthKeyUrl);
            req.Headers.Add("Authorization", $"Bearer {apiKey.Trim()}");
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(6));
            using var resp = await _http.SendAsync(req, timeoutCts.Token);
            var rawJson = await resp.Content.ReadAsStringAsync(timeoutCts.Token);

            if (resp.IsSuccessStatusCode)
            {
                using var doc = JsonDocument.Parse(rawJson);
                var data = doc.RootElement.TryGetProperty("data", out var dEl) && dEl.ValueKind == JsonValueKind.Object
                    ? dEl
                    : doc.RootElement;

                double? usage = data.TryGetProperty("usage", out var uEl) && uEl.ValueKind == JsonValueKind.Number && uEl.TryGetDouble(out var uv) ? uv : null;
                double? limit = data.TryGetProperty("limit", out var lEl) && lEl.ValueKind == JsonValueKind.Number && lEl.TryGetDouble(out var lv) ? lv : null;
                double? limitRem = data.TryGetProperty("limit_remaining", out var lrEl) && lrEl.ValueKind == JsonValueKind.Number && lrEl.TryGetDouble(out var lrv) ? lrv : null;
                bool isFreeTier = data.TryGetProperty("is_free_tier", out var fEl) && fEl.ValueKind == JsonValueKind.True;

                double remainingPct;
                double usedPct;
                string limitLabel;
                string remainingLabel;
                string detail;

                if (limit.HasValue && limit.Value > 0)
                {
                    var rem = limitRem ?? Math.Max(0, limit.Value - (usage ?? 0));
                    var spent = usage ?? Math.Max(0, limit.Value - rem);
                    remainingPct = Math.Round(Math.Clamp(rem / limit.Value * 100.0, 0.0, 100.0), 1);
                    usedPct = Math.Round(Math.Clamp(100.0 - remainingPct, 0.0, 100.0), 1);
                    limitLabel = $"${limit.Value:0.####}";
                    remainingLabel = $"${rem:0.####} tersisa";
                    detail = $"OpenRouter credit: ${spent:0.####} / ${limit.Value:0.####}{(isFreeTier ? " (Free Tier)" : "")}";
                }
                else
                {
                    var remReqs = Math.Max(0, OpenRouterEstimatedFreeRpd - localReqs);
                    remainingPct = Math.Round(Math.Clamp((double)remReqs / OpenRouterEstimatedFreeRpd * 100.0, 0.0, 100.0), 1);
                    usedPct = Math.Round(Math.Clamp(100.0 - remainingPct, 0.0, 100.0), 1);
                    limitLabel = isFreeTier ? $"Free tier ({OpenRouterEstimatedFreeRpd} RPD est.)" : "No hard credit limit";
                    remainingLabel = isFreeTier ? $"{remReqs} req tersisa hari ini" : $"Usage ${(usage ?? 0):0.####}";
                    detail = isFreeTier
                        ? $"Free tier (:free models) · {localReqs}/{OpenRouterEstimatedFreeRpd} req lokal · Reset 00:00 UTC"
                        : $"OpenRouter usage ${(usage ?? 0):0.####} · {localReqs} req lokal";
                }

                var result = new NaraProviderUsage(
                    Provider: "openrouter",
                    Configured: true,
                    UsedPercent: usedPct,
                    TokensUsed: localTokens,
                    RequestsUsed: localReqs,
                    LimitLabel: limitLabel,
                    RemainingLabel: remainingLabel,
                    ResetAtUtc: nextUtcMidnight.ToString("O"),
                    ResetInSeconds: midnightResetSec,
                    Detail: detail,
                    RemainingPercent: remainingPct);

                lock (_usageGate)
                {
                    _openRouterCachedUsage = result;
                    _openRouterCacheFetchedAt = now;
                }
                return result;
            }
            else
            {
                AppendAiLog($"OPENROUTER auth_key http_{(int)resp.StatusCode}");
            }
        }
        catch (Exception ex)
        {
            AppendAiLog($"OPENROUTER auth_key err={ex.GetType().Name}");
        }

        var fallbackRemPct = Math.Round(Math.Clamp((double)(OpenRouterEstimatedFreeRpd - localReqs) / OpenRouterEstimatedFreeRpd * 100.0, 0.0, 100.0), 1);
        var fallbackUsedPct = Math.Round(Math.Clamp(100.0 - fallbackRemPct, 0.0, 100.0), 1);
        return new NaraProviderUsage(
            Provider: "openrouter",
            Configured: true,
            UsedPercent: fallbackUsedPct,
            TokensUsed: localTokens,
            RequestsUsed: localReqs,
            LimitLabel: $"Free tier ({OpenRouterEstimatedFreeRpd} RPD est.)",
            RemainingLabel: $"{Math.Max(0, OpenRouterEstimatedFreeRpd - localReqs)} req lokal tersisa",
            ResetAtUtc: nextUtcMidnight.ToString("O"),
            ResetInSeconds: midnightResetSec,
            Detail: $"Tracking lokal ({localReqs} req, {localTokens} tok)",
            RemainingPercent: fallbackRemPct);
    }

    private NaraProviderUsage BuildGroqUsage(DateTimeOffset now, bool configured)
    {
        if (!configured)
        {
            return new NaraProviderUsage(
                Provider: "groq",
                Configured: false,
                UsedPercent: null,
                TokensUsed: 0,
                RequestsUsed: 0,
                LimitLabel: null,
                RemainingLabel: null,
                ResetAtUtc: null,
                ResetInSeconds: null,
                Detail: "Groq API key belum diatur",
                RemainingPercent: null);
        }

        long localReqs, localTokens;
        int? limitReq, remReq, limitTok, remTok;
        DateTimeOffset? resetReqAt, resetTokAt;

        lock (_usageGate)
        {
            localReqs = _groqLocalRequests;
            localTokens = _groqLocalTokens;
            limitReq = _groqLimitRequests;
            remReq = _groqRemainingRequests;
            resetReqAt = _groqResetRequestsAtUtc;
            limitTok = _groqLimitTokens;
            remTok = _groqRemainingTokens;
            resetTokAt = _groqResetTokensAtUtc;
        }

        double? reqRemPct = (limitReq.HasValue && limitReq.Value > 0 && remReq.HasValue)
            ? Math.Clamp((double)remReq.Value / limitReq.Value * 100.0, 0.0, 100.0)
            : null;
        double? tokRemPct = (limitTok.HasValue && limitTok.Value > 0 && remTok.HasValue)
            ? Math.Clamp((double)remTok.Value / limitTok.Value * 100.0, 0.0, 100.0)
            : null;

        double remainingPct = (reqRemPct, tokRemPct) switch
        {
            (double r, double t) => Math.Round(Math.Min(r, t), 1),
            (double r, null) => Math.Round(r, 1),
            (null, double t) => Math.Round(t, 1),
            _ => 100.0
        };
        double usedPct = Math.Round(Math.Clamp(100.0 - remainingPct, 0.0, 100.0), 1);

        // Pick whichever reset timestamp corresponds to the tighter remaining bucket
        DateTimeOffset? chosenReset = null;
        if (resetTokAt.HasValue && resetReqAt.HasValue)
        {
            chosenReset = (tokRemPct ?? 100.0) <= (reqRemPct ?? 100.0) ? resetTokAt : resetReqAt;
        }
        else
        {
            chosenReset = resetReqAt ?? resetTokAt;
        }

        int? resetInSec = chosenReset.HasValue
            ? Math.Max(0, (int)Math.Ceiling((chosenReset.Value - now).TotalSeconds))
            : null;

        string? limitLabel = (limitReq, limitTok) switch
        {
            (int lr, int lt) => $"{lr} req · {lt} tok",
            (int lr, null) => $"{lr} req",
            (null, int lt) => $"{lt} tok",
            _ => "Menunggu header rate-limit Groq"
        };

        string? remainingLabel = (remReq, remTok) switch
        {
            (int rr, int rt) => $"{rr} req · {rt} tok tersisa",
            (int rr, null) => $"{rr} req tersisa",
            (null, int rt) => $"{rt} tok tersisa",
            _ => $"{localReqs} req lokal"
        };

        string detail = limitReq.HasValue || limitTok.HasValue
            ? $"Groq headers: Req {remReq}/{limitReq}, Tok {remTok}/{limitTok}"
            : "Belum ada request Groq di sesi ini";

        return new NaraProviderUsage(
            Provider: "groq",
            Configured: true,
            UsedPercent: usedPct,
            TokensUsed: localTokens,
            RequestsUsed: localReqs,
            LimitLabel: limitLabel,
            RemainingLabel: remainingLabel,
            ResetAtUtc: chosenReset?.ToString("O"),
            ResetInSeconds: resetInSec,
            Detail: detail,
            RemainingPercent: remainingPct);
    }

    private void PruneGeminiRpmWindowLocked(DateTimeOffset now)
    {
        var cutoff = now.AddMinutes(-1);
        while (_geminiRpmWindow.Count > 0 && _geminiRpmWindow.Peek() < cutoff)
        {
            _geminiRpmWindow.Dequeue();
        }
    }

    private static TimeZoneInfo GetPacificTimeZone()
    {
        try { return TimeZoneInfo.FindSystemTimeZoneById("Pacific Standard Time"); }
        catch
        {
            try { return TimeZoneInfo.FindSystemTimeZoneById("America/Los_Angeles"); }
            catch { return TimeZoneInfo.CreateCustomTimeZone("PT", TimeSpan.FromHours(-8), "Pacific Time", "Pacific Time"); }
        }
    }

    private static DateOnly GetCurrentPacificDate(DateTimeOffset utcNow)
    {
        var tz = GetPacificTimeZone();
        var local = TimeZoneInfo.ConvertTime(utcNow, tz);
        return DateOnly.FromDateTime(local.Date);
    }

    private static DateTimeOffset GetNextPacificMidnightUtc(DateTimeOffset utcNow)
    {
        var tz = GetPacificTimeZone();
        var local = TimeZoneInfo.ConvertTime(utcNow, tz);
        var nextMidnightLocal = local.Date.AddDays(1);
        var offset = tz.GetUtcOffset(nextMidnightLocal);
        return new DateTimeOffset(nextMidnightLocal, offset).ToUniversalTime();
    }
}
