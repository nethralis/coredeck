using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Diagnostics;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Media;
using CoreDeck.Agent.Modules.WhatsApp;

namespace CoreDeck.Agent.Modules.Deck;

/// <summary>
/// Authenticated Windows Agent WebSocket proxy (/ws/nara-live) bridging Android PCM16 16kHz mic audio
/// to Google Gemini Live API (BidiGenerateContent) using the Gemini API key stored strictly in Windows DPAPI.
/// Streams 24kHz PCM audio replies back to Android with barge-in interrupt support, executes native
/// Gemini function_calls directly against CoreDeck's PC services, and writes full diagnostics to
/// %LOCALAPPDATA%\CoreDeck\logs\nara_live.log (strictly redacting any secret/API key).
/// </summary>
public sealed class NaraLiveProxyService
{
    private const string GeminiLiveWsBase =
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent";

    // Verified live against v1beta BidiGenerateContent
    private static readonly string[] LiveModelCandidates =
    {
        "models/gemini-2.5-flash-native-audio-preview-12-2025",
        "models/gemini-2.5-flash-native-audio-preview-09-2025"
    };

    private static readonly TimeSpan IdleTimeout = TimeSpan.FromSeconds(45);
    private static readonly object LiveLogGate = new();
    private static volatile string? _preferredModel;

    private readonly DpapiSecretStore _secretStore;
    private readonly AudioMixerService _audio;
    private readonly InputService _input;
    private readonly WindowManagerService _windows;
    private readonly DiscordIpcService _discord;
    private readonly ScreenshotService _screenshot;
    private readonly FileTransferService _files;
    private readonly BrowserBridgeService? _browser;
    private readonly RefrytService? _refryt;
    private readonly Func<int> _getScrollStep;
    private readonly AppDbStore? _dbStore;
    private readonly NaraAssistantService? _nara;
    private readonly TouchInputService? _touch;
    private readonly AudioStreamService? _audioStream;
    private readonly PhoneMicService? _phoneMic;
    private readonly DesktopUiAutomationService _desktopUi;
    private readonly ConcurrentDictionary<string, Func<object, Task>> _activeLiveEmitters = new();
    private readonly ConcurrentDictionary<string, NaraPinnedContextTracker> _sessionPinnedContexts = new();
    private readonly ConcurrentDictionary<string, IReadOnlyList<NaraMemoryRecord>> _sessionKnownMemories = new();
    private readonly NaraPinnedContextTracker _defaultPinnedContext = new();
    private volatile IReadOnlyList<NaraMemoryRecord> _lastKnownMemories = Array.Empty<NaraMemoryRecord>();
    private readonly object _autoScrollGate = new();
    private CancellationTokenSource? _autoScrollCts;
    private bool _autoScrollViaBrowser;
    private bool _autoScrollActive;
    private string _autoScrollDirection = "down";
    private int _autoScrollSpeed = 110;

    // Optional CoreDeck bridges (wired by Coordinator in Program.cs without cross-worker coupling)
    private Func<Task<object>>? _bridgeGetStatus;
    private Func<bool, Task<object>>? _bridgeSetLoopback;
    private Func<Task<object>>? _bridgeTakeCameraPhoto;
    private Func<bool?, Task<object>>? _bridgeToggleCameraRecord;
    private Func<string, Task<object>>? _bridgeSetDisplayMode;
    private Func<string, Task<object>>? _bridgeSearchFiles;
    private Func<Task<object>>? _bridgeReloadExtension;
    private Func<Task<object>>? _bridgeGetSystemStatus;
    private Func<object, Task>? _bridgeBroadcastControl;
    private WhatsAppService? _whatsApp;

    public void AttachWhatsAppService(WhatsAppService whatsApp)
    {
        _whatsApp = whatsApp;
        _nara?.AttachWhatsAppService(whatsApp);
    }

    private sealed record UndoActionRecord(
        string Kind,
        string? PreviousMode = null,
        int? PreviousVolume = null,
        bool? PreviousMuted = null,
        string? Target = null);

    private readonly object _undoGate = new();
    private readonly Stack<UndoActionRecord> _undoStack = new();

    private void PushUndoRecord(UndoActionRecord record)
    {
        lock (_undoGate)
        {
            if (_undoStack.Count >= 12)
            {
                var recent = _undoStack.Take(11).Reverse().ToList();
                _undoStack.Clear();
                foreach (var r in recent) _undoStack.Push(r);
            }
            _undoStack.Push(record);
        }
    }

    public bool HasUndoAction
    {
        get { lock (_undoGate) return _undoStack.Count > 0; }
    }

    public const int MinAutoScrollSpeed = 15;
    public const int MaxAutoScrollSpeed = 600;
    public const int DefaultAutoScrollSpeed = 110;
    public const int SilencePaddingMs = 480;
    public const int SilencePaddingBytes16kMono = 16000 * 2 * SilencePaddingMs / 1000; // 15,360 bytes (480ms at 16kHz 16-bit mono)

    private static readonly string[] KnownBrowserKeywords =
    {
        "helium", "chrome", "msedge", "edge", "brave", "firefox", "opera", "vivaldi", "arc"
    };

    public NaraLiveProxyService(
        DpapiSecretStore secretStore,
        AudioMixerService audio,
        InputService input,
        WindowManagerService windows,
        DiscordIpcService discord,
        ScreenshotService screenshot,
        FileTransferService files,
        BrowserBridgeService? browser = null,
        RefrytService? refryt = null,
        Func<int>? getScrollStep = null,
        AppDbStore? dbStore = null,
        NaraAssistantService? nara = null,
        TouchInputService? touch = null,
        AudioStreamService? audioStream = null,
        PhoneMicService? phoneMic = null)
    {
        _secretStore = secretStore;
        _audio = audio;
        _input = input;
        _windows = windows;
        _discord = discord;
        _screenshot = screenshot;
        _files = files;
        _browser = browser;
        _refryt = refryt;
        _getScrollStep = getScrollStep ?? (() => DeckModuleRouter.DefaultScrollStep);
        _dbStore = dbStore;
        _nara = nara;
        _touch = touch;
        _audioStream = audioStream;
        _phoneMic = phoneMic;
        _desktopUi = new DesktopUiAutomationService(windows, touch);
        _nara?.AttachActiveContextProvider(() => BuildHiddenLiveActiveContextAsync(null, CancellationToken.None));
        if (refryt is not null) _nara?.AttachRefrytService(refryt);
    }

    /// <summary>
    /// Attaches optional live CoreDeck subsystem bridges so Nara can query full live status,
    /// control Phone Mic loopback, capture laptop camera photo/video, switch Win+P display mode,
    /// search PC files, and reload the browser extension cleanly without cross-worker compile coupling.
    /// </summary>
    public void AttachCoreDeckBridge(
        Func<Task<object>>? getStatus = null,
        Func<bool, Task<object>>? setLoopback = null,
        Func<Task<object>>? takeCameraPhoto = null,
        Func<bool?, Task<object>>? toggleCameraRecord = null,
        Func<string, Task<object>>? setDisplayMode = null,
        Func<string, Task<object>>? searchFiles = null,
        Func<Task<object>>? reloadExtension = null,
        Func<object, Task>? broadcastControl = null,
        Func<Task<object>>? getSystemStatus = null)
    {
        if (getStatus is not null) _bridgeGetStatus = getStatus;
        if (setLoopback is not null) _bridgeSetLoopback = setLoopback;
        if (takeCameraPhoto is not null) _bridgeTakeCameraPhoto = takeCameraPhoto;
        if (toggleCameraRecord is not null) _bridgeToggleCameraRecord = toggleCameraRecord;
        if (setDisplayMode is not null) _bridgeSetDisplayMode = setDisplayMode;
        if (searchFiles is not null) _bridgeSearchFiles = searchFiles;
        if (reloadExtension is not null) _bridgeReloadExtension = reloadExtension;
        if (broadcastControl is not null) _bridgeBroadcastControl = broadcastControl;
        if (getSystemStatus is not null) _bridgeGetSystemStatus = getSystemStatus;

        _nara?.AttachCoreDeckBridge(
            getStatus: getStatus,
            setLoopback: setLoopback,
            takeCameraPhoto: takeCameraPhoto,
            toggleCameraRecord: toggleCameraRecord,
            setDisplayMode: setDisplayMode,
            searchFiles: searchFiles,
            reloadExtension: reloadExtension,
            getSystemStatus: getSystemStatus);
    }

    /// <summary>
    /// Builds zero PCM16 silence frames (~480ms = 15,360 bytes at 16kHz 16-bit mono)
    /// streamed to Gemini Live right before ACTIVITY_END so the final word is never truncated.
    /// </summary>
    public static IReadOnlyList<byte[]> BuildSilencePaddingFrames(
        int totalBytes = SilencePaddingBytes16kMono,
        int chunkBytes = 3200)
    {
        if (totalBytes <= 0) return Array.Empty<byte[]>();
        var step = Math.Clamp(chunkBytes, 320, 16000);
        var frames = new List<byte[]>((totalBytes + step - 1) / step);
        int remaining = totalBytes;
        while (remaining > 0)
        {
            int len = Math.Min(step, remaining);
            frames.Add(new byte[len]);
            remaining -= len;
        }
        return frames;
    }

    /// <summary>
    /// Sanitizes streaming INPUT_TRANSCRIPT and OUTPUT_TRANSCRIPT deltas while strictly preserving
    /// every intentional leading and trailing space (NEVER calls Trim()) and rejecting disallowed
    /// non-Latin scripts (Devanagari/Hindi, CJK, Arabic, Cyrillic, Thai, Hangul).
    /// </summary>
    private readonly object _rollingMemoryLock = new();
    private readonly LinkedList<(string User, string Assistant)> _rollingMemory = new();
    private const int MaxRollingMemoryTurns = 8;

    private readonly object _resumeHistoryLock = new();
    private readonly List<WatchedResumeItem> _resumeHistory = new();
    private const int MaxResumeHistoryItems = 15;
    private static readonly string ResumeHistoryFilePath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "CoreDeck",
        "resume_history.json");
    private bool _resumeHistoryLoaded;
    private Func<int, (bool Ok, string Message)>? _sleepScheduler;
    private SleepTimerService? _sleepTimer;

    public sealed record WatchedResumeItem(string Url, string Title, DateTimeOffset WatchedAtUtc);

    public sealed record BrowserTabInfo(
        int Id,
        int Index,
        string Title,
        string Url,
        bool Active,
        bool Pinned,
        bool Audible);

    public void AttachSleepScheduler(Func<int, (bool Ok, string Message)> scheduler)
    {
        _sleepScheduler = scheduler;
    }

    public void AttachSleepTimerService(SleepTimerService sleepTimer)
    {
        _sleepTimer = sleepTimer;
    }

    private string CurrentPersonaTone => _nara?.GetPersonaTone() ?? "casual";
    private bool IsNeutralPersona => string.Equals(CurrentPersonaTone, "neutral", StringComparison.OrdinalIgnoreCase);

    public void RecordWatchedHistory(string? url, string? title)
    {
        if (string.IsNullOrWhiteSpace(url)) return;
        var cleanUrl = url.Trim();
        if (!cleanUrl.StartsWith("http://", StringComparison.OrdinalIgnoreCase) &&
            !cleanUrl.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
        {
            return;
        }
        var lower = cleanUrl.ToLowerInvariant();
        var isWatchCandidate = lower.Contains("/watch") || lower.Contains("/episode") ||
                               lower.Contains("/ep") || lower.Contains("/movie") ||
                               lower.Contains("/tv/") || lower.Contains("miruro") ||
                               lower.Contains("idlix") || lower.Contains("youtube.com/watch") ||
                               lower.Contains("youtu.be/") || lower.Contains("netflix.com/watch") ||
                               lower.Contains("hianime") || lower.Contains("bilibili");
        if (!isWatchCandidate) return;

        var cleanTitle = string.IsNullOrWhiteSpace(title) ? cleanUrl : title.Trim();
        if (cleanTitle.Length > 120) cleanTitle = cleanTitle[..120];

        lock (_resumeHistoryLock)
        {
            EnsureResumeHistoryLoadedLocked();
            _resumeHistory.RemoveAll(x => string.Equals(x.Url, cleanUrl, StringComparison.OrdinalIgnoreCase));
            _resumeHistory.Insert(0, new WatchedResumeItem(cleanUrl, cleanTitle, DateTimeOffset.UtcNow));
            if (_resumeHistory.Count > MaxResumeHistoryItems)
            {
                _resumeHistory.RemoveRange(MaxResumeHistoryItems, _resumeHistory.Count - MaxResumeHistoryItems);
            }
            SaveResumeHistoryLocked();
        }
    }

    public IReadOnlyList<WatchedResumeItem> GetResumeHistory()
    {
        lock (_resumeHistoryLock)
        {
            EnsureResumeHistoryLoadedLocked();
            return _resumeHistory.ToArray();
        }
    }

    private void EnsureResumeHistoryLoadedLocked()
    {
        if (_resumeHistoryLoaded) return;
        _resumeHistoryLoaded = true;
        try
        {
            if (!File.Exists(ResumeHistoryFilePath)) return;
            var raw = File.ReadAllText(ResumeHistoryFilePath);
            var parsed = JsonSerializer.Deserialize<List<WatchedResumeItem>>(raw);
            if (parsed is not null)
            {
                _resumeHistory.Clear();
                _resumeHistory.AddRange(parsed.Take(MaxResumeHistoryItems));
            }
        }
        catch { }
    }

    private void SaveResumeHistoryLocked()
    {
        try
        {
            var dir = Path.GetDirectoryName(ResumeHistoryFilePath);
            if (!string.IsNullOrWhiteSpace(dir)) Directory.CreateDirectory(dir);
            File.WriteAllText(ResumeHistoryFilePath, JsonSerializer.Serialize(_resumeHistory));
        }
        catch { }
    }

    public void RecordRollingTurn(string? userText, string? assistantText)
    {
        var u = (userText ?? string.Empty).Trim();
        var a = (assistantText ?? string.Empty).Trim();
        if (u.Length == 0 && a.Length == 0) return;
        if (u.Length > 180) u = u[..180] + "...";
        if (a.Length > 220) a = a[..220] + "...";
        lock (_rollingMemoryLock)
        {
            _rollingMemory.AddLast((u, a));
            while (_rollingMemory.Count > MaxRollingMemoryTurns)
            {
                _rollingMemory.RemoveFirst();
            }
        }
    }

    public string FormatRollingMemoryBlock()
    {
        lock (_rollingMemoryLock)
        {
            if (_rollingMemory.Count == 0) return string.Empty;
            var sb = new StringBuilder();
            foreach (var (u, a) in _rollingMemory)
            {
                if (!string.IsNullOrEmpty(u)) sb.AppendLine($"- User: {u}");
                if (!string.IsNullOrEmpty(a)) sb.AppendLine($"  Nara: {a}");
            }
            return sb.ToString().Trim();
        }
    }

    public static string SanitizeStreamingTranscriptDelta(string? rawDelta, out bool rejectedNonLatin)
    {
        rejectedNonLatin = false;
        if (string.IsNullOrEmpty(rawDelta)) return string.Empty;
        if (NaraAssistantService.ContainsDisallowedNonLatinScript(rawDelta))
        {
            rejectedNonLatin = true;
            return string.Empty;
        }

        var cleaned = NaraAssistantService.StripThinkingTagsPreserveSpaces(rawDelta);
        cleaned = DesktopUiAutomationService.StripHiddenActiveContext(cleaned);
        cleaned = NaraAssistantService.SanitizeStreamingTextChunk(cleaned);
        return cleaned;
    }

    private Task<string?> BuildHiddenLiveActiveContextAsync(string? sessionId, CancellationToken ct)
    {
        try
        {
            var fg = _windows.GetForegroundWindowMeta();
            var tracker = GetPinnedTracker(sessionId);
            tracker.SyncActiveWindow(fg);
            var snap = tracker.Current;
            var tabTitle = IsBrowserWindow(fg) ? (snap?.ActiveTitle ?? fg.Title) : null;
            var tabUrl = IsBrowserWindow(fg) ? snap?.ActiveUrl : null;
            var line = _desktopUi.BuildHiddenActiveContextLine(fg, tabTitle, tabUrl);
            return Task.FromResult<string?>(string.IsNullOrWhiteSpace(line) ? null : line);
        }
        catch
        {
            return Task.FromResult<string?>(null);
        }
    }

    public static bool IsBrowserWindow(ForegroundWindowMeta fg)
    {
        var combined = $"{fg.ProcessName} {fg.AppName} {fg.Title}".ToLowerInvariant();
        if (string.IsNullOrWhiteSpace(combined)) return false;
        foreach (var kw in KnownBrowserKeywords)
        {
            if (combined.Contains(kw, StringComparison.Ordinal)) return true;
        }
        return false;
    }

    public bool IsAutoScrollActive
    {
        get { lock (_autoScrollGate) return _autoScrollActive; }
    }

    public int CurrentAutoScrollSpeed
    {
        get { lock (_autoScrollGate) return _autoScrollSpeed; }
    }

    public string CurrentAutoScrollDirection
    {
        get { lock (_autoScrollGate) return _autoScrollDirection; }
    }

    public bool IsConfigured => !string.IsNullOrWhiteSpace(_secretStore.GetSecret(NaraAssistantService.GeminiSecretKey));

    private NaraPinnedContextTracker GetPinnedTracker(string? sessionId)
    {
        if (string.IsNullOrWhiteSpace(sessionId)) return _defaultPinnedContext;
        return _sessionPinnedContexts.GetOrAdd(sessionId, _ => new NaraPinnedContextTracker());
    }

    public NaraPinnedSessionContext? GetPinnedContextSnapshot(string? sessionId = null) =>
        GetPinnedTracker(sessionId).Current;

    public bool SyncSessionPinnedWindow(ForegroundWindowMeta fg, string? activeUrl = null, string? sessionId = null)
    {
        var changed = GetPinnedTracker(sessionId).SyncActiveWindow(fg, activeUrl);
        _nara?.SyncPinnedContextWindow(fg, activeUrl);
        return changed;
    }

    public IReadOnlyList<NaraMemoryRecord> GetSessionKnownMemories(string? sessionId = null)
    {
        if (!string.IsNullOrWhiteSpace(sessionId) && _sessionKnownMemories.TryGetValue(sessionId, out var mems))
        {
            return mems;
        }
        return _lastKnownMemories;
    }

    private IReadOnlyList<NaraMemoryRecord> ReloadKnownMemories(string? sessionId = null)
    {
        var fresh = _dbStore?.ListNaraMemories() ?? Array.Empty<NaraMemoryRecord>();
        _lastKnownMemories = fresh;
        if (!string.IsNullOrWhiteSpace(sessionId))
        {
            _sessionKnownMemories[sessionId] = fresh;
        }
        foreach (var key in _sessionKnownMemories.Keys)
        {
            _sessionKnownMemories[key] = fresh;
        }
        return fresh;
    }

    public static string GetLiveLogPath() => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "CoreDeck",
        "logs",
        "nara_live.log");

    public static void AppendLiveLog(string message)
    {
        try
        {
            var path = GetLiveLogPath();
            var dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            var safe = CoreDeckDiagnosticsLogger.Redact(message);
            var line = $"[{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff}] {safe}{Environment.NewLine}";
            lock (LiveLogGate)
            {
                if (File.Exists(path) && new FileInfo(path).Length > 512 * 1024)
                {
                    File.WriteAllText(path, line, Encoding.UTF8);
                }
                else
                {
                    File.AppendAllText(path, line, Encoding.UTF8);
                }
            }
        }
        catch { }
    }

    public async Task HandleClientWebSocketAsync(
        WebSocket phoneWs,
        string? locale,
        CancellationToken ct,
        bool manualVad = false)
    {
        var sessionId = Guid.NewGuid().ToString("N")[..8];
        var apiKey = _secretStore.GetSecret(NaraAssistantService.GeminiSecretKey)?.Trim();
        AppendLiveLog($"[{sessionId}] CLIENT_CONNECT locale={locale ?? "id_ID"} manualVad={manualVad} hasKey={!string.IsNullOrWhiteSpace(apiKey)}");

        if (string.IsNullOrWhiteSpace(apiKey))
        {
            AppendLiveLog($"[{sessionId}] ERROR unconfigured_gemini_key");
            await SendPhoneTextAsync(phoneWs, new
            {
                type = "live_error",
                code = "unconfigured",
                message = "Gemini API Key belum diatur di Settings PC."
            }, ct);
            return;
        }

        var isEn = (locale ?? "id_ID").Trim().ToLowerInvariant().StartsWith("en");
        ClientWebSocket? geminiWs = null;
        string? connectedModel = null;
        string? lastError = null;
        bool activeManualVad = manualVad;

        // Order candidates with last verified working model first for fastest handshake (~180-250ms)
        var orderedModels = new List<string>(LiveModelCandidates.Length);
        var pref = _preferredModel;
        if (!string.IsNullOrWhiteSpace(pref) && LiveModelCandidates.Contains(pref))
        {
            orderedModels.Add(pref);
        }
        foreach (var m in LiveModelCandidates)
        {
            if (!orderedModels.Contains(m)) orderedModels.Add(m);
        }

        foreach (var model in orderedModels)
        {
            var candidate = new ClientWebSocket();
            candidate.Options.KeepAliveInterval = TimeSpan.FromSeconds(20);
            try
            {
                var sw = Stopwatch.StartNew();
                AppendLiveLog($"[{sessionId}] UPSTREAM_CONNECT model={model} manualVad={manualVad}");
                using var connectCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                connectCts.CancelAfter(TimeSpan.FromSeconds(6));
                var uri = new Uri($"{GeminiLiveWsBase}?key={Uri.EscapeDataString(apiKey)}");
                await candidate.ConnectAsync(uri, connectCts.Token);

                var memories = ReloadKnownMemories(sessionId);
                var sessionPinned = GetPinnedTracker(sessionId);
                var currentFg = _windows.GetForegroundWindowMeta();
                var inheritedPinned = _nara?.GetPinnedContextSnapshot();
                if (inheritedPinned is not null)
                {
                    sessionPinned.Update(
                        inheritedPinned.Hwnd,
                        inheritedPinned.ActiveApp,
                        inheritedPinned.ActiveTitle,
                        inheritedPinned.ActiveUrl,
                        inheritedPinned.LastScanSummary);
                    sessionPinned.SyncActiveWindow(currentFg);
                }
                var initialPinnedBlock = sessionPinned.FormatPinnedPromptBlock();
                var initialActiveContext = await BuildHiddenLiveActiveContextAsync(sessionId, connectCts.Token);
                var setupJson = BuildSetupPayload(
                    model,
                    isEn,
                    manualVad,
                    includeThinkingBudgetZero: true,
                    memories: memories,
                    pinnedContextBlock: initialPinnedBlock,
                    hiddenActiveContext: initialActiveContext,
                    includeVadSensitivity: true,
                    personaTone: _nara?.GetPersonaTone() ?? "casual",
                    rollingMemoryBlock: FormatRollingMemoryBlock(),
                    includeWhatsAppTools: _whatsApp is not null);
                await candidate.SendAsync(Encoding.UTF8.GetBytes(setupJson), WebSocketMessageType.Text, true, connectCts.Token);

                var firstMsg = await ReceiveFullMessageAsync(candidate, connectCts.Token);
                if (firstMsg.Closed)
                {
                    lastError = $"WS closed ({firstMsg.CloseStatus}): {firstMsg.CloseDescription}";
                    AppendLiveLog($"[{sessionId}] SETUP_CLOSED model={model} {lastError}");
                    candidate.Dispose();
                    // If thinkingConfig, VAD sensitivity, or manualVad caused InvalidPayloadData on a specific model, retry cleanly
                    if (firstMsg.CloseStatus == WebSocketCloseStatus.InvalidPayloadData)
                    {
                        var retryModes = new[] { (manualVad, true, false), (manualVad, false, false), (false, false, false) };
                        foreach (var (rVad, rThink, rSens) in retryModes)
                        {
                            var fallbackCandidate = new ClientWebSocket();
                            fallbackCandidate.Options.KeepAliveInterval = TimeSpan.FromSeconds(20);
                            try
                            {
                                using var fbCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                                fbCts.CancelAfter(TimeSpan.FromSeconds(6));
                                await fallbackCandidate.ConnectAsync(uri, fbCts.Token);
                                var fbSetup = BuildSetupPayload(
                                    model,
                                    isEn,
                                    manualVad: rVad,
                                    includeThinkingBudgetZero: rThink,
                                    memories: memories,
                                    pinnedContextBlock: initialPinnedBlock,
                                    hiddenActiveContext: initialActiveContext,
                                    includeVadSensitivity: rSens,
                                    personaTone: _nara?.GetPersonaTone() ?? "casual",
                                    rollingMemoryBlock: FormatRollingMemoryBlock());
                                await fallbackCandidate.SendAsync(Encoding.UTF8.GetBytes(fbSetup), WebSocketMessageType.Text, true, fbCts.Token);
                                var fbMsg = await ReceiveFullMessageAsync(fallbackCandidate, fbCts.Token);
                                if (!fbMsg.Closed && !string.IsNullOrWhiteSpace(fbMsg.Text) &&
                                    fbMsg.Text.Contains("setupComplete", StringComparison.OrdinalIgnoreCase))
                                {
                                    geminiWs = fallbackCandidate;
                                    connectedModel = model;
                                    activeManualVad = rVad;
                                    _preferredModel = model;
                                    AppendLiveLog($"[{sessionId}] SETUP_COMPLETE_FALLBACK model={model} manualVad={rVad} thinkZero={rThink} vadSens={rSens} ms={sw.ElapsedMilliseconds}");
                                    break;
                                }
                            }
                            catch { }
                            fallbackCandidate.Dispose();
                        }
                        if (geminiWs is not null) break;
                    }
                    continue;
                }

                if (!string.IsNullOrWhiteSpace(firstMsg.Text) &&
                    firstMsg.Text.Contains("setupComplete", StringComparison.OrdinalIgnoreCase))
                {
                    geminiWs = candidate;
                    connectedModel = model;
                    activeManualVad = manualVad;
                    _preferredModel = model;
                    AppendLiveLog($"[{sessionId}] SETUP_COMPLETE model={model} manualVad={activeManualVad} ms={sw.ElapsedMilliseconds}");
                    break;
                }

                var snippet = (firstMsg.Text ?? string.Empty);
                if (snippet.Length > 200) snippet = snippet[..200];
                lastError = $"Setup unexpected response: {snippet}";
                AppendLiveLog($"[{sessionId}] SETUP_UNEXPECTED model={model} {lastError}");
                candidate.Dispose();
            }
            catch (Exception ex)
            {
                lastError = $"{ex.GetType().Name}: {ex.Message}";
                AppendLiveLog($"[{sessionId}] SETUP_EXCEPTION model={model} {lastError}");
                candidate.Dispose();
            }
        }

        if (geminiWs is null || connectedModel is null)
        {
            var errMsg = isEn
                ? "Gemini Live unavailable, switching to standard mode."
                : "Gemini Live gagal terhubung, beralih ke mode standar.";
            AppendLiveLog($"[{sessionId}] ALL_MODELS_FAILED lastError={lastError}");
            await SendPhoneTextAsync(phoneWs, new
            {
                type = "live_error",
                code = "connect_failed",
                message = errMsg,
                detail = lastError
            }, ct);
            return;
        }

        using var upstream = geminiWs;
        using var sessionCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var phoneSendLock = new SemaphoreSlim(1, 1);
        var geminiSendLock = new SemaphoreSlim(1, 1);
        long lastActivityTicks = DateTime.UtcNow.Ticks;
        long pcmInChunks = 0;
        long pcmInBytes = 0;
        long pcmOutChunks = 0;
        long pcmOutBytes = 0;
        long lastLiveTotalTokens = 0;
        var displayModel = connectedModel.StartsWith("models/", StringComparison.OrdinalIgnoreCase)
            ? connectedModel[7..]
            : connectedModel;
        const string liveProvider = "gemini-live";
        bool sessionIsEn = isEn;
        string? lastUserUtterance = null;
        string lastAssistantOutput = string.Empty;
        int turnToolRounds = 0;
        int holdTurnActive = 0;
        int awaitingTurnComplete = 0;
        var turnCompleteWaiter = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        const int TurnCompleteCloseGraceMs = 9000;

        _activeLiveEmitters[sessionId] = payload =>
            SendPhoneTextLockedAsync(phoneWs, phoneSendLock, payload, CancellationToken.None);

        await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
        {
            type = "live_ready",
            sampleRate = 24000,
            channels = 1,
            provider = liveProvider,
            model = displayModel,
            manualVad = activeManualVad
        }, sessionCts.Token);

        // Idle watchdog: automatically closes Gemini Live session on inactivity to save free-tier quota
        var idleTask = Task.Run(async () =>
        {
            try
            {
                while (!sessionCts.Token.IsCancellationRequested)
                {
                    await Task.Delay(3000, sessionCts.Token);
                    var elapsed = TimeSpan.FromTicks(DateTime.UtcNow.Ticks - Volatile.Read(ref lastActivityTicks));
                    if (elapsed >= IdleTimeout)
                    {
                        AppendLiveLog($"[{sessionId}] IDLE_TIMEOUT after={elapsed.TotalSeconds:0.0}s");
                        await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                        {
                            type = "live_idle_timeout",
                            message = isEn ? "Live session closed (idle)." : "Sesi Live ditutup otomatis (idle)."
                        }, CancellationToken.None);
                        sessionCts.Cancel();
                        break;
                    }
                }
            }
            catch { }
        }, sessionCts.Token);

        // Pump 1: Phone -> Gemini Live (Binary PCM16 16kHz audio chunks & control JSON)
        var phoneToGeminiTask = Task.Run(async () =>
        {
            var buf = new byte[32 * 1024];
            using var ms = new MemoryStream(32 * 1024);
            var lastLogSw = Stopwatch.StartNew();
            try
            {
                while (phoneWs.State == WebSocketState.Open &&
                       upstream.State == WebSocketState.Open &&
                       !sessionCts.Token.IsCancellationRequested)
                {
                    ms.SetLength(0);
                    WebSocketReceiveResult res;
                    do
                    {
                        res = await phoneWs.ReceiveAsync(buf, sessionCts.Token);
                        if (res.MessageType == WebSocketMessageType.Close)
                        {
                            AppendLiveLog($"[{sessionId}] PHONE_WS_CLOSE status={res.CloseStatus} desc={res.CloseStatusDescription}");
                            return;
                        }
                        if (ms.Length + res.Count > 512 * 1024) break;
                        ms.Write(buf, 0, res.Count);
                    }
                    while (!res.EndOfMessage);

                    Volatile.Write(ref lastActivityTicks, DateTime.UtcNow.Ticks);

                    if (res.MessageType == WebSocketMessageType.Binary && ms.Length > 0)
                    {
                        var len = (int)ms.Length;
                        var chunks = Interlocked.Increment(ref pcmInChunks);
                        var bytes = Interlocked.Add(ref pcmInBytes, len);
                        if (chunks == 1 || lastLogSw.ElapsedMilliseconds >= 2500)
                        {
                            AppendLiveLog($"[{sessionId}] PCM_IN chunks={chunks} totalBytes={bytes} lastChunk={len}B");
                            lastLogSw.Restart();
                        }

                        var b64 = Convert.ToBase64String(ms.GetBuffer(), 0, len);
                        var chunkJson = JsonSerializer.Serialize(new
                        {
                            realtimeInput = new
                            {
                                audio = new
                                {
                                    mimeType = "audio/pcm;rate=16000",
                                    data = b64
                                }
                            }
                        });
                        await SendGeminiTextLockedAsync(upstream, geminiSendLock, chunkJson, sessionCts.Token);
                    }
                    else if (res.MessageType == WebSocketMessageType.Text && ms.Length > 0)
                    {
                        var text = Encoding.UTF8.GetString(ms.GetBuffer(), 0, (int)ms.Length);
                        using var doc = JsonDocument.Parse(text);
                        var msgType = doc.RootElement.TryGetProperty("type", out var tEl) ? tEl.GetString() : null;
                        if (string.Equals(msgType, "close", StringComparison.OrdinalIgnoreCase))
                        {
                            if (Volatile.Read(ref awaitingTurnComplete) == 1)
                            {
                                AppendLiveLog($"[{sessionId}] PHONE_REQUEST_CLOSE deferred (awaiting TURN_COMPLETE up to {TurnCompleteCloseGraceMs}ms)");
                                var waiter = Volatile.Read(ref turnCompleteWaiter);
                                await Task.WhenAny(waiter.Task, Task.Delay(TurnCompleteCloseGraceMs, sessionCts.Token));
                            }
                            AppendLiveLog($"[{sessionId}] PHONE_REQUEST_CLOSE");
                            return;
                        }
                        if (string.Equals(msgType, "activity_start", StringComparison.OrdinalIgnoreCase))
                        {
                            _audio.DuckPcSpeaker(18);
                            Volatile.Write(ref awaitingTurnComplete, 0);
                            if (activeManualVad)
                            {
                                Volatile.Write(ref holdTurnActive, 1);
                                AppendLiveLog($"[{sessionId}] ACTIVITY_START");
                                var startJson = JsonSerializer.Serialize(new
                                {
                                    realtimeInput = new { activityStart = new { } }
                                });
                                await SendGeminiTextLockedAsync(upstream, geminiSendLock, startJson, sessionCts.Token);
                            }
                        }
                        if (string.Equals(msgType, "activity_end", StringComparison.OrdinalIgnoreCase))
                        {
                            Volatile.Write(ref holdTurnActive, 0);
                            Volatile.Write(ref turnCompleteWaiter, new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously));
                            Volatile.Write(ref awaitingTurnComplete, 1);
                            // Stream ~480ms (15,360 bytes at 16kHz 16-bit mono) of zero PCM16 silence frames
                            // right before activityEnd so the final word is never truncated.
                            var padFrames = BuildSilencePaddingFrames(SilencePaddingBytes16kMono);
                            foreach (var padFrame in padFrames)
                            {
                                var padJson = JsonSerializer.Serialize(new
                                {
                                    realtimeInput = new
                                    {
                                        audio = new
                                        {
                                            mimeType = "audio/pcm;rate=16000",
                                            data = Convert.ToBase64String(padFrame)
                                        }
                                    }
                                });
                                await SendGeminiTextLockedAsync(upstream, geminiSendLock, padJson, sessionCts.Token);
                            }
                            AppendLiveLog($"[{sessionId}] ACTIVITY_END manualVad={activeManualVad} silencePadBytes={SilencePaddingBytes16kMono}");
                            var endJson = activeManualVad
                                ? JsonSerializer.Serialize(new
                                {
                                    realtimeInput = new { activityEnd = new { } }
                                })
                                : JsonSerializer.Serialize(new
                                {
                                    realtimeInput = new { audioStreamEnd = true }
                                });
                            await SendGeminiTextLockedAsync(upstream, geminiSendLock, endJson, sessionCts.Token);
                        }
                        if (string.Equals(msgType, "audio_stream_end", StringComparison.OrdinalIgnoreCase))
                        {
                            AppendLiveLog($"[{sessionId}] AUDIO_STREAM_END");
                            var endJson = JsonSerializer.Serialize(new
                            {
                                realtimeInput = new { audioStreamEnd = true }
                            });
                            await SendGeminiTextLockedAsync(upstream, geminiSendLock, endJson, sessionCts.Token);
                        }
                        if (string.Equals(msgType, "text", StringComparison.OrdinalIgnoreCase) &&
                            doc.RootElement.TryGetProperty("text", out var txtEl))
                        {
                            var userText = txtEl.GetString()?.Trim();
                            if (!string.IsNullOrEmpty(userText))
                            {
                                if (NaraAssistantService.ContainsDisallowedNonLatinScript(userText))
                                {
                                    AppendLiveLog($"[{sessionId}] PHONE_TEXT_REJECTED_NON_LATIN");
                                    await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                                    {
                                        type = "output_transcript",
                                        text = sessionIsEn ? "Didn't catch that clearly. Mind saying it again?" : "Tadi kurang jelas, bisa diulang?",
                                        provider = liveProvider,
                                        model = displayModel
                                    }, sessionCts.Token);
                                    await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                                    {
                                        type = "turn_complete",
                                        provider = liveProvider,
                                        model = displayModel
                                    }, sessionCts.Token);
                                    continue;
                                }

                                lastUserUtterance = userText;
                                sessionIsEn = NaraAssistantService.DetectIsEnglish(userText, locale);
                                Interlocked.Exchange(ref turnToolRounds, 0);

                                // Deterministic 0-token (~1ms) local fast-path BEFORE sending to Gemini Live
                                var fastHit = NaraAssistantService.TryMatchDeterministicFastPath(userText, sessionIsEn);
                                if (fastHit is not null)
                                {
                                    var fastToolName = fastHit.Intent switch
                                    {
                                        "setAudioOutput" => "set_audio_output",
                                        "reloadExtension" => "reload_extension",
                                        "setAiProvider" => "set_ai_provider",
                                        "togglePhoneMic" => "toggle_phone_mic",
                                        "undoLastAction" => "undo_last_action",
                                        "getSystemStatus" => "get_system_status",
                                        "playerControl" => "player_control",
                                        "pressKey" => "press_key",
                                        "windowAction" => "window_action",
                                        "switchTab" => "switch_tab",
                                        "openUrl" => "open_url",
                                        "showScreenNumbers" => "show_screen_numbers",
                                        "hideScreenNumbers" => "hide_screen_numbers",
                                        "clickNumberedElement" => "click_numbered_element",
                                        "runVoiceRoutine" => "run_voice_routine",
                                        "cancelSleepTimer" => "cancel_sleep_timer",
                                        "resumeLastWatched" => "resume_last_watched",
                                        "refrytControl" => "refryt_control",
                                        "refrytGetState" => "refryt_get_state",
                                        _ => null
                                    };
                                    if (fastToolName is not null)
                                    {
                                        JsonElement? fastArgs = fastToolName switch
                                        {
                                            "set_audio_output" => JsonSerializer.SerializeToElement(new { mode = fastHit.Target ?? "pc" }),
                                            "set_ai_provider" => JsonSerializer.SerializeToElement(new { provider = fastHit.Target ?? "auto" }),
                                            "toggle_phone_mic" => JsonSerializer.SerializeToElement(new { state = fastHit.Target ?? "toggle" }),
                                            "player_control" => JsonSerializer.SerializeToElement(new { action = fastHit.Target ?? "toggle_play" }),
                                            "press_key" => JsonSerializer.SerializeToElement(new { keys = fastHit.Target ?? string.Empty }),
                                            "window_action" => JsonSerializer.SerializeToElement(new { action = fastHit.Target ?? "minimize", app = fastHit.SecondaryTarget }),
                                            "switch_tab" => fastHit.Target is "next" or "prev"
                                                ? JsonSerializer.SerializeToElement(new { direction = fastHit.Target, includePinned = false })
                                                : (fastHit.NumberValue.HasValue
                                                    ? JsonSerializer.SerializeToElement(new { index = fastHit.NumberValue.Value, includePinned = false })
                                                    : JsonSerializer.SerializeToElement(new { query = fastHit.Target ?? string.Empty, includePinned = false })),
                                            "open_url" => JsonSerializer.SerializeToElement(new { url = fastHit.Target ?? string.Empty }),
                                            "click_numbered_element" => JsonSerializer.SerializeToElement(new { number = fastHit.NumberValue ?? 1 }),
                                            "run_voice_routine" => JsonSerializer.SerializeToElement(new { routine = fastHit.Target ?? "watch", minutes = fastHit.NumberValue }),
                                            "refryt_control" => fastHit.Target == "play_track"
                                                ? JsonSerializer.SerializeToElement(new { action = "play_track", query = fastHit.SecondaryTarget ?? string.Empty })
                                                : (fastHit.Target == "set_volume" && fastHit.NumberValue.HasValue
                                                    ? JsonSerializer.SerializeToElement(new { action = "set_volume", volumePercent = fastHit.NumberValue.Value })
                                                    : JsonSerializer.SerializeToElement(new { action = fastHit.Target ?? "play_pause" })),
                                            "refryt_get_state" => JsonSerializer.SerializeToElement(new { }),
                                            _ => null
                                        };
                                        var (fastOk, fastSummary) = await ExecuteLiveToolAsync(
                                            fastToolName, fastArgs, sessionCts.Token, sessionId, isEn: sessionIsEn, lastUserUtterance: userText);

                                        var safeSummary = NaraAssistantService.SanitizeUserFacingOutput(
                                            fastSummary,
                                            isEn: sessionIsEn,
                                            toolName: fastToolName,
                                            ok: fastOk,
                                            personaTone: CurrentPersonaTone);

                                        var badgeProvider = "local";
                                        var badgeModel = "fast-path";
                                        if (fastToolName == "set_ai_provider" && _nara is not null)
                                        {
                                            var updatedCfg = _nara.GetPublicConfig();
                                            var reqProv = (fastHit.Target ?? "auto").Trim().ToLowerInvariant();
                                            badgeProvider = reqProv == "auto" ? "auto" : reqProv;
                                            badgeModel = reqProv switch
                                            {
                                                "groq" => updatedCfg.GroqModel,
                                                "gemini" => updatedCfg.GeminiModel,
                                                "openrouter" => updatedCfg.OpenRouterModel,
                                                _ => "smart_hybrid"
                                            };
                                        }

                                        AppendLiveLog($"[{sessionId}] FAST_PATH tool={fastToolName} ok={fastOk} provider={badgeProvider} model={badgeModel}");
                                        await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                                        {
                                            type = "tool_executed",
                                            name = fastToolName,
                                            ok = fastOk,
                                            summary = safeSummary,
                                            suppressRawToolBubble = true,
                                            provider = badgeProvider,
                                            model = badgeModel
                                        }, sessionCts.Token);
                                        await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                                        {
                                            type = "output_transcript",
                                            text = safeSummary,
                                            provider = badgeProvider,
                                            model = badgeModel
                                        }, sessionCts.Token);
                                        await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                                        {
                                            type = "turn_complete",
                                            provider = badgeProvider,
                                            model = badgeModel
                                        }, sessionCts.Token);
                                        continue;
                                    }
                                }

                                AppendLiveLog($"[{sessionId}] PHONE_TEXT len={userText.Length} isEn={sessionIsEn}");
                                SyncSessionPinnedWindow(_windows.GetForegroundWindowMeta(), null, sessionId);
                                var pinnedNote = GetPinnedTracker(sessionId).FormatPinnedPromptBlock();
                                var hiddenActiveCtx = await BuildHiddenLiveActiveContextAsync(sessionId, sessionCts.Token);
                                var contextPrefix = string.Join("\n", new[] { hiddenActiveCtx, pinnedNote }.Where(s => !string.IsNullOrWhiteSpace(s)));
                                var turnText = string.IsNullOrWhiteSpace(contextPrefix)
                                    ? userText
                                    : $"{contextPrefix}\n{userText}";
                                var clientTurn = JsonSerializer.Serialize(new
                                {
                                    clientContent = new
                                    {
                                        turns = new[]
                                        {
                                            new
                                            {
                                                role = "user",
                                                parts = new[] { new { text = turnText } }
                                            }
                                        },
                                        turnComplete = true
                                    }
                                });
                                await SendGeminiTextLockedAsync(upstream, geminiSendLock, clientTurn, sessionCts.Token);
                            }
                        }
                    }
                }
            }
            catch (OperationCanceledException) { }
            catch (Exception ex)
            {
                AppendLiveLog($"[{sessionId}] PHONE_TO_GEMINI_ERR {ex.GetType().Name}: {ex.Message}");
            }
        }, sessionCts.Token);

        // Pump 2: Gemini Live -> Phone (24kHz PCM audio, transcripts, barge-in interrupt, native toolCall)
        var geminiToPhoneTask = Task.Run(async () =>
        {
            var lastOutLogSw = Stopwatch.StartNew();
            try
            {
                while (upstream.State == WebSocketState.Open &&
                       phoneWs.State == WebSocketState.Open &&
                       !sessionCts.Token.IsCancellationRequested)
                {
                    var msg = await ReceiveFullMessageAsync(upstream, sessionCts.Token);
                    if (msg.Closed)
                    {
                        AppendLiveLog($"[{sessionId}] GEMINI_WS_CLOSE status={msg.CloseStatus} desc={msg.CloseDescription}");
                        await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                        {
                            type = "live_error",
                            code = "upstream_closed",
                            message = string.IsNullOrWhiteSpace(msg.CloseDescription)
                                ? $"Koneksi Gemini Live ditutup ({msg.CloseStatus})."
                                : $"Gemini Live ditutup: {msg.CloseDescription}"
                        }, CancellationToken.None);
                        return;
                    }
                    if (string.IsNullOrWhiteSpace(msg.Text)) continue;

                    Volatile.Write(ref lastActivityTicks, DateTime.UtcNow.Ticks);

                    using var doc = JsonDocument.Parse(msg.Text);
                    var root = doc.RootElement;

                    if (root.TryGetProperty("usageMetadata", out var usageEl) && usageEl.ValueKind == JsonValueKind.Object)
                    {
                        long promptTok = usageEl.TryGetProperty("promptTokenCount", out var pEl) && pEl.TryGetInt64(out var pv) ? pv : 0;
                        long respTok = 0;
                        if (usageEl.TryGetProperty("responseTokenCount", out var rEl) && rEl.TryGetInt64(out var rv)) respTok = rv;
                        else if (usageEl.TryGetProperty("candidatesTokenCount", out var cEl) && cEl.TryGetInt64(out var cv)) respTok = cv;
                        long totalTok = usageEl.TryGetProperty("totalTokenCount", out var tEl) && tEl.TryGetInt64(out var tv) ? tv : (promptTok + respTok);
                        long delta = totalTok >= lastLiveTotalTokens ? (totalTok - lastLiveTotalTokens) : totalTok;
                        if (totalTok > 0) lastLiveTotalTokens = totalTok;
                        if (delta > 0)
                        {
                            _nara?.RecordGeminiUsage(promptTok, respTok, delta, countRequest: true);
                        }
                    }

                    if (root.TryGetProperty("serverContent", out var sc))
                    {
                        if (sc.TryGetProperty("interrupted", out var intEl) && intEl.ValueKind == JsonValueKind.True)
                        {
                            // In Hold-to-Talk (manualVad) mode, suppress spurious server barge-in interrupts
                            // unless the client explicitly started a new hold turn.
                            if (activeManualVad && Volatile.Read(ref holdTurnActive) == 0)
                            {
                                AppendLiveLog($"[{sessionId}] BARGE_IN_SUPPRESSED_MANUAL_VAD");
                            }
                            else
                            {
                                AppendLiveLog($"[{sessionId}] BARGE_IN_INTERRUPTED");
                                await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new { type = "interrupted" }, sessionCts.Token);
                            }
                        }

                        if (sc.TryGetProperty("inputTranscription", out var inTr) &&
                            inTr.TryGetProperty("text", out var inTxt) &&
                            !string.IsNullOrEmpty(inTxt.GetString()))
                        {
                            var rawIn = inTxt.GetString()!;
                            var tr = SanitizeStreamingTranscriptDelta(rawIn, out var rejectedNonLatin);
                            if (rejectedNonLatin)
                            {
                                AppendLiveLog($"[{sessionId}] INPUT_TRANSCRIPT_REJECTED_NON_LATIN");
                            }
                            else if (!string.IsNullOrEmpty(tr))
                            {
                                lastUserUtterance = (lastUserUtterance ?? string.Empty) + tr;
                                if (lastUserUtterance.Length > 400) lastUserUtterance = lastUserUtterance[^400..];
                                sessionIsEn = NaraAssistantService.DetectIsEnglish(lastUserUtterance, locale);
                                Interlocked.Exchange(ref turnToolRounds, 0);
                                AppendLiveLog($"[{sessionId}] INPUT_TRANSCRIPT \"{tr}\"");
                                await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                                {
                                    type = "input_transcript",
                                    text = tr,
                                    provider = liveProvider,
                                    model = displayModel
                                }, sessionCts.Token);
                            }
                        }

                        if (sc.TryGetProperty("outputTranscription", out var outTr) &&
                            outTr.TryGetProperty("text", out var outTxt) &&
                            !string.IsNullOrEmpty(outTxt.GetString()))
                        {
                            var rawOut = outTxt.GetString()!;
                            var tr = SanitizeStreamingTranscriptDelta(rawOut, out var rejectedOutNonLatin);
                            if (!rejectedOutNonLatin && !string.IsNullOrEmpty(tr))
                            {
                                lastAssistantOutput += tr;
                                if (lastAssistantOutput.Length > 320) lastAssistantOutput = lastAssistantOutput[^320..];
                                AppendLiveLog($"[{sessionId}] OUTPUT_TRANSCRIPT \"{tr}\"");
                                await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                                {
                                    type = "output_transcript",
                                    text = tr,
                                    provider = liveProvider,
                                    model = displayModel
                                }, sessionCts.Token);
                            }
                        }

                        if (sc.TryGetProperty("modelTurn", out var mt) &&
                            mt.TryGetProperty("parts", out var parts) &&
                            parts.ValueKind == JsonValueKind.Array)
                        {
                            foreach (var part in parts.EnumerateArray())
                            {
                                // Strictly filter out internal Gemini thinking/reasoning parts so zero thought leaks into chat!
                                if (part.TryGetProperty("thought", out var thoughtEl) &&
                                    thoughtEl.ValueKind == JsonValueKind.True)
                                {
                                    continue;
                                }

                                if (part.TryGetProperty("inlineData", out var inlineData) &&
                                    inlineData.TryGetProperty("data", out var dataEl) &&
                                    dataEl.ValueKind == JsonValueKind.String)
                                {
                                    var b64 = dataEl.GetString();
                                    if (!string.IsNullOrEmpty(b64))
                                    {
                                        var pcmBytes = Convert.FromBase64String(b64);
                                        var oc = Interlocked.Increment(ref pcmOutChunks);
                                        var ob = Interlocked.Add(ref pcmOutBytes, pcmBytes.Length);
                                        if (oc == 1 || lastOutLogSw.ElapsedMilliseconds >= 2500)
                                        {
                                            AppendLiveLog($"[{sessionId}] PCM_OUT chunks={oc} totalBytes={ob} lastChunk={pcmBytes.Length}B");
                                            lastOutLogSw.Restart();
                                        }
                                        await SendPhoneBinaryLockedAsync(phoneWs, phoneSendLock, pcmBytes, sessionCts.Token);
                                    }
                                }
                                else if (part.TryGetProperty("text", out var textPart) &&
                                         !string.IsNullOrEmpty(textPart.GetString()))
                                {
                                    var rawText = SanitizeStreamingTranscriptDelta(textPart.GetString()!, out var rejectedPartNonLatin);
                                    if (rejectedPartNonLatin || string.IsNullOrEmpty(rawText)) continue;
                                    // Extra guard: never forward markdown-bold internal reasoning headers like "**Confirming ...**"
                                    if (rawText.TrimStart().StartsWith("**", StringComparison.Ordinal) &&
                                        rawText.Contains("\n\n", StringComparison.Ordinal))
                                    {
                                        continue;
                                    }
                                    await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                                    {
                                        type = "output_transcript",
                                        text = rawText,
                                        provider = liveProvider,
                                        model = displayModel
                                    }, sessionCts.Token);
                                }
                            }
                        }

                        if (sc.TryGetProperty("turnComplete", out var tcEl) && tcEl.ValueKind == JsonValueKind.True)
                        {
                            _audio.RestorePcSpeakerDuck();
                            if (!string.IsNullOrWhiteSpace(lastUserUtterance) || !string.IsNullOrWhiteSpace(lastAssistantOutput))
                            {
                                RecordRollingTurn(lastUserUtterance, lastAssistantOutput);
                            }
                            var finishedRounds = Interlocked.Exchange(ref turnToolRounds, 0);
                            lastUserUtterance = null;
                            lastAssistantOutput = string.Empty;
                            Volatile.Write(ref holdTurnActive, 0);
                            Volatile.Write(ref awaitingTurnComplete, 0);
                            Volatile.Read(ref turnCompleteWaiter).TrySetResult(true);
                            AppendLiveLog($"[{sessionId}] STATE_TRANSITION to=ready reason=turn_complete toolRounds={finishedRounds}");
                            await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                            {
                                type = "turn_complete",
                                provider = liveProvider,
                                model = displayModel
                            }, sessionCts.Token);
                        }
                    }

                    if (root.TryGetProperty("toolCall", out var toolCall) &&
                        toolCall.TryGetProperty("functionCalls", out var fcs) &&
                        fcs.ValueKind == JsonValueKind.Array)
                    {
                        var round = Interlocked.Increment(ref turnToolRounds);
                        var turnId = $"{sessionId}-r{round}-{DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() % 100000}";
                        var responses = new List<object>();
                        foreach (var fc in fcs.EnumerateArray())
                        {
                            var callId = fc.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? "" : "";
                            var reqId = string.IsNullOrWhiteSpace(callId) ? Guid.NewGuid().ToString("N")[..8] : callId;
                            var name = fc.TryGetProperty("name", out var nameEl) ? nameEl.GetString() ?? "" : "";
                            JsonElement? args = fc.TryGetProperty("args", out var argsEl) ? argsEl.Clone() : null;
                            var argsSnippet = args.HasValue
                                ? CoreDeckDiagnosticsLogger.TrimSnippet(args.Value.GetRawText(), 140)
                                : "{}";
                            var toolSw = Stopwatch.StartNew();

                            bool ok;
                            string summary;
                            if (!string.IsNullOrWhiteSpace(lastUserUtterance) &&
                                IsNoiseOrGibberishUtterance(lastUserUtterance))
                            {
                                ok = false;
                                summary = sessionIsEn
                                    ? "Ignored background noise or unclear speech — did not execute tool."
                                    : "Suara tidak jelas atau noise latar — aksi dibatalkan demi keamanan.";
                                AppendLiveLog($"[{sessionId}] TOOL_BLOCKED_NOISE turnId={turnId} reqId={reqId} name={name} utterance=\"{CoreDeckDiagnosticsLogger.TrimSnippet(lastUserUtterance, 80)}\"");
                            }
                            else if (round > NaraAssistantService.MaxAdaptiveSteps)
                            {
                                ok = false;
                                summary = sessionIsEn
                                    ? "Adaptive step limit reached (max 3 steps). Please summarize what happened honestly."
                                    : "Batas langkah adaptif tercapai (maks 3 langkah). Jelaskan hasilnya dengan jujur.";
                            }
                            else
                            {
                                (ok, summary) = await ExecuteLiveToolAsync(
                                    name,
                                    args,
                                    sessionCts.Token,
                                    sessionId,
                                    isEn: sessionIsEn,
                                    lastUserUtterance: lastUserUtterance);
                            }

                            var resultSnippet = CoreDeckDiagnosticsLogger.TrimSnippet(summary, 180);
                            AppendLiveLog($"[{sessionId}] TOOL_CALL turnId={turnId} reqId={reqId} round={round} name={name} ms={toolSw.ElapsedMilliseconds} ok={ok} args={argsSnippet} result=\"{resultSnippet}\"");

                            var safeToolSummary = NaraAssistantService.SanitizeUserFacingOutput(
                                summary,
                                isEn: sessionIsEn,
                                toolName: name,
                                ok: ok,
                                personaTone: CurrentPersonaTone);

                            await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                            {
                                type = "tool_executed",
                                name,
                                ok,
                                summary = safeToolSummary,
                                suppressRawToolBubble = true,
                                provider = liveProvider,
                                model = displayModel
                            }, sessionCts.Token);

                            var pinnedBlock = GetPinnedTracker(sessionId).FormatPinnedPromptBlock();
                            var activeCtx = await BuildHiddenLiveActiveContextAsync(sessionId, sessionCts.Token);
                            string? selfCheck = ok
                                ? null
                                : "HARD SELF-CHECK: Action returned ok=false. Never claim saved, done, or executed. Report honestly in 1 short casual sentence and NEVER mention internal tool names.";

                            object respPayload = string.Equals(name, "save_memory", StringComparison.OrdinalIgnoreCase) && ok
                                ? new
                                {
                                    ok,
                                    result = summary,
                                    activeContext = activeCtx,
                                    pinnedContext = pinnedBlock,
                                    knownMemories = GetSessionKnownMemories(sessionId)
                                        .Take(25)
                                        .Select(m => new { id = m.Id, trigger = m.TriggerPhrase, actionType = m.ActionType, actionPayload = m.ActionPayload })
                                        .ToArray()
                                }
                                : new
                                {
                                    ok,
                                    result = summary,
                                    activeContext = activeCtx,
                                    pinnedContext = pinnedBlock,
                                    selfCheck
                                };

                            responses.Add(new
                            {
                                id = callId,
                                name,
                                response = respPayload
                            });
                        }

                        if (responses.Count > 0)
                        {
                            var respWire = JsonSerializer.Serialize(new
                            {
                                toolResponse = new { functionResponses = responses }
                            });
                            await SendGeminiTextLockedAsync(upstream, geminiSendLock, respWire, sessionCts.Token);
                        }
                    }
                }
            }
            catch (OperationCanceledException) { }
            catch (Exception ex)
            {
                AppendLiveLog($"[{sessionId}] GEMINI_TO_PHONE_ERR {ex.GetType().Name}: {ex.Message}");
                await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                {
                    type = "live_error",
                    code = "stream_error",
                    message = $"Error Gemini Live: {ex.Message}"
                }, CancellationToken.None);
            }
        }, sessionCts.Token);

        await Task.WhenAny(phoneToGeminiTask, geminiToPhoneTask, idleTask);
        sessionCts.Cancel();
        try { await Task.WhenAll(phoneToGeminiTask, geminiToPhoneTask, idleTask); } catch { }
        _activeLiveEmitters.TryRemove(sessionId, out _);
        _sessionPinnedContexts.TryRemove(sessionId, out _);
        _sessionKnownMemories.TryRemove(sessionId, out _);
        _audio.RestorePcSpeakerDuck();

        AppendLiveLog($"[{sessionId}] SESSION_END model={connectedModel} pcmIn={pcmInBytes}B({pcmInChunks}) pcmOut={pcmOutBytes}B({pcmOutChunks})");

        if (upstream.State == WebSocketState.Open)
        {
            try { await upstream.CloseAsync(WebSocketCloseStatus.NormalClosure, "session_ended", CancellationToken.None); } catch { }
        }
        if (phoneWs.State == WebSocketState.Open)
        {
            try { await phoneWs.CloseAsync(WebSocketCloseStatus.NormalClosure, "session_ended", CancellationToken.None); } catch { }
        }
        phoneSendLock.Dispose();
        geminiSendLock.Dispose();
    }

    public async Task<(bool Ok, string Summary)> ExecuteLiveToolAsync(
        string name,
        JsonElement? args,
        CancellationToken ct,
        string? sessionId = null,
        bool isEn = false,
        string? lastUserUtterance = null)
    {
        var pinned = GetPinnedTracker(sessionId);
        try
        {
            switch (name.Trim().ToLowerInvariant())
            {
                case "list_coredeck_status":
                {
                    if (_bridgeGetStatus is not null)
                    {
                        var statusObj = await _bridgeGetStatus();
                        return (true, JsonSerializer.Serialize(statusObj));
                    }

                    var audioSnap = _audio.GetSnapshot();
                    var displays = SecondScreenService.ListDisplays();
                    var activeUi = _desktopUi.GetActiveContextSummary(maxNodesForCount: 0);
                    var shortcutsCount = _dbStore?.ListShortcuts().Count ?? 0;
                    var phoneMicStatus = _phoneMic?.GetStatus();

                    var fallbackStatus = new
                    {
                        audioOutput = _audioStream is not null ? _audioStream.GetStatus().Mode : "pc",
                        volumePercent = audioSnap.MasterVolumePercent,
                        masterMuted = audioSnap.MasterMuted,
                        micMuted = audioSnap.MicMuted,
                        phoneMicStreaming = phoneMicStatus?.Streaming ?? false,
                        phoneMicLoopback = false,
                        pcCamera = new { streaming = false, recording = false },
                        displayCount = displays.Count,
                        gamingModeRunning = SunshineService.IsProcessRunning(),
                        pinnedShortcutsCount = shortcutsCount,
                        browserExtensionConnected = _browser?.IsConnected == true,
                        activeWindow = new
                        {
                            app = activeUi.AppName ?? activeUi.ProcessName,
                            title = activeUi.WindowTitle,
                            isBrowser = activeUi.IsBrowser
                        }
                    };
                    return (true, JsonSerializer.Serialize(fallbackStatus));
                }

                case "set_phone_mic_loopback":
                {
                    var enabled = GetBool(args, "enabled") ?? false;
                    object? bridgeRes = null;
                    if (_bridgeSetLoopback is not null)
                    {
                        bridgeRes = await _bridgeSetLoopback(enabled);
                    }
                    await EmitDeckActionAsync(new
                    {
                        type = "deck_action",
                        action = "set_phone_mic_loopback",
                        enabled
                    });
                    if (bridgeRes is not null)
                    {
                        return (true, isEn
                            ? (enabled ? "Phone mic loopback on." : "Phone mic loopback off.")
                            : (enabled ? "Loopback mic HP nyala." : "Loopback mic HP mati."));
                    }
                    return (true, isEn
                        ? (enabled ? "Phone mic loopback turned on." : "Phone mic loopback turned off.")
                        : (enabled ? "Loopback mic HP dinyalain." : "Loopback mic HP dimatiin."));
                }

                case "camera_take_photo":
                {
                    if (_bridgeTakeCameraPhoto is not null)
                    {
                        var resObj = await _bridgeTakeCameraPhoto();
                        var json = JsonSerializer.Serialize(resObj);
                        using var doc = JsonDocument.Parse(json);
                        var ok = !doc.RootElement.TryGetProperty("ok", out var okEl) || okEl.ValueKind != JsonValueKind.False;
                        var fname = doc.RootElement.TryGetProperty("fileName", out var fEl) && fEl.ValueKind == JsonValueKind.String
                            ? fEl.GetString()
                            : null;
                        if (ok)
                        {
                            return (true, isEn
                                ? $"Photo saved{(fname is not null ? $" ({fname})" : "")}."
                                : $"Foto kamera disimpan{(fname is not null ? $" ({fname})" : "")}.");
                        }
                        var err = doc.RootElement.TryGetProperty("error", out var eEl) && eEl.ValueKind == JsonValueKind.String
                            ? eEl.GetString()
                            : null;
                        return (false, err ?? (isEn ? "Could not take laptop camera photo." : "Gagal ambil foto dari kamera laptop."));
                    }
                    return (false, isEn
                        ? "Laptop camera bridge is not connected yet. Open PC Camera from Deck to capture."
                        : "Bridge kamera laptop belum terhubung. Coba buka menu PC Camera di Deck.");
                }

                case "camera_record_toggle":
                {
                    var act = (GetStr(args, "action") ?? "toggle").Trim().ToLowerInvariant();
                    bool? desired = act switch
                    {
                        "start" or "on" or "record" => true,
                        "stop" or "off" => false,
                        _ => null
                    };
                    if (_bridgeToggleCameraRecord is not null)
                    {
                        var resObj = await _bridgeToggleCameraRecord(desired);
                        var json = JsonSerializer.Serialize(resObj);
                        using var doc = JsonDocument.Parse(json);
                        var ok = !doc.RootElement.TryGetProperty("ok", out var okEl) || okEl.ValueKind != JsonValueKind.False;
                        var rec = doc.RootElement.TryGetProperty("recording", out var rEl) && rEl.ValueKind == JsonValueKind.True;
                        if (ok)
                        {
                            return (true, rec
                                ? (isEn ? "Camera recording started." : "Rekam kamera mulai.")
                                : (isEn ? "Camera recording stopped and saved." : "Rekaman kamera berhenti dan tersimpan."));
                        }
                        var err = doc.RootElement.TryGetProperty("error", out var eEl) && eEl.ValueKind == JsonValueKind.String
                            ? eEl.GetString()
                            : null;
                        return (false, err ?? (isEn ? "Could not toggle camera recording." : "Gagal ubah status rekam kamera."));
                    }
                    return (false, isEn
                        ? "Laptop camera bridge is not connected yet. Open PC Camera from Deck to record."
                        : "Bridge kamera laptop belum terhubung. Coba buka menu PC Camera di Deck.");
                }

                case "set_display_mode":
                {
                    var mode = (GetStr(args, "mode") ?? "extend").Trim().ToLowerInvariant();
                    if (mode is not ("extend" or "internal" or "clone" or "external"))
                    {
                        return (false, isEn
                            ? "Mode must be extend, internal, clone, or external."
                            : "Mode layar harus extend, internal, clone, atau external.");
                    }

                    if (_bridgeSetDisplayMode is not null)
                    {
                        await _bridgeSetDisplayMode(mode);
                    }
                    else
                    {
                        var arg = mode switch
                        {
                            "internal" => "/internal",
                            "clone" => "/clone",
                            "external" => "/external",
                            _ => "/extend"
                        };
                        try
                        {
                            Process.Start(new ProcessStartInfo
                            {
                                FileName = "DisplaySwitch.exe",
                                Arguments = arg,
                                UseShellExecute = false,
                                CreateNoWindow = true
                            });
                        }
                        catch (Exception ex)
                        {
                            return (false, isEn ? $"Failed to switch display mode: {ex.Message}" : $"Gagal ubah mode layar: {ex.Message}");
                        }
                    }

                    return (true, isEn
                        ? $"Display mode switched to {mode}."
                        : $"Mode layar pindah ke {mode}.");
                }

                case "search_pc_files":
                {
                    var query = (GetStr(args, "query") ?? string.Empty).Trim();
                    if (string.IsNullOrWhiteSpace(query))
                    {
                        return (false, isEn ? "Tell me the filename keyword to search." : "Sebutkan nama file yang mau dicari.");
                    }
                    if (_bridgeSearchFiles is not null)
                    {
                        var resObj = await _bridgeSearchFiles(query);
                        return (true, JsonSerializer.Serialize(resObj));
                    }

                    var matches = SearchSafeUserFiles(query, maxResults: 20);
                    return (true, JsonSerializer.Serialize(new { query, count = matches.Count, files = matches }));
                }

                case "reload_extension":
                {
                    if (_bridgeReloadExtension is not null)
                    {
                        var resObj = await _bridgeReloadExtension();
                        return (true, JsonSerializer.Serialize(resObj));
                    }
                    if (_browser is null || !_browser.IsConnected)
                    {
                        return (false, isEn
                            ? "Browser extension is offline. Reload it once from chrome://extensions."
                            : "Extension browser lagi offline. Reload manual sekali dari chrome://extensions.");
                    }
                    var (relOk, _, relErr) = await _browser.SendCommandAsync("reload_extension", null, 4500, ct);
                    return (relOk, relOk
                        ? (isEn ? "Reloading CoreDeck extension without closing tabs." : "Extension CoreDeck lagi direload tanpa nutup tab.")
                        : (relErr ?? (isEn ? "Extension reload failed." : "Gagal reload extension.")));
                }

                case "get_page_snapshot":
                case "list_videos":
                case "click_video":
                case "read_video_info":
                case "read_page_text":
                case "search_on_page":
                case "player_control":
                case "scroll_container":
                case "click_element":
                {
                    return await ExecuteUniversalBrowserToolAsync(name.Trim().ToLowerInvariant(), args, pinned, ct, isEn);
                }

                case "drag_mouse":
                {
                    if (_touch is null)
                    {
                        return (false, isEn ? "Mouse drag control is not ready." : "Kontrol drag mouse belum aktif.");
                    }
                    var dispIdx = Math.Clamp(GetInt(args, "displayIndex") ?? 0, 0, 3);
                    var dir = (GetStr(args, "direction") ?? string.Empty).Trim().ToLowerInvariant();
                    var sx = GetDouble(args, "startX");
                    var sy = GetDouble(args, "startY");
                    var ex = GetDouble(args, "endX");
                    var ey = GetDouble(args, "endY");

                    if (!sx.HasValue || !sy.HasValue || !ex.HasValue || !ey.HasValue)
                    {
                        (sx, sy, ex, ey) = dir switch
                        {
                            "right" or "next" or "kanan" => (0.76, 0.54, 0.22, 0.54),
                            "left" or "prev" or "kiri" => (0.24, 0.54, 0.78, 0.54),
                            "up" or "atas" => (0.50, 0.74, 0.50, 0.26),
                            _ => (0.50, 0.28, 0.50, 0.74)
                        };
                    }

                    await _touch.DragNormalizedAsync(dispIdx, sx.Value, sy.Value, ex.Value, ey.Value, 260, ct);
                    return (true, isEn ? "Dragged smoothly." : "Udah gue geser.");
                }

                case "hover_on_screen":
                case "double_click":
                case "right_click":
                {
                    if (_touch is null)
                    {
                        return (false, isEn ? "Pointer control is not ready." : "Kontrol kursor belum aktif.");
                    }
                    var op = name.Trim().ToLowerInvariant();
                    var dispIdx = Math.Clamp(GetInt(args, "displayIndex") ?? 0, 0, 3);
                    var x = GetDouble(args, "x");
                    var y = GetDouble(args, "y");
                    var target = GetStr(args, "target") ?? GetStr(args, "query");

                    if ((!x.HasValue || !y.HasValue) && !string.IsNullOrWhiteSpace(target) && _nara is not null)
                    {
                        var fgMeta = _windows.GetForegroundWindowMeta();
                        var cached = _nara.TryMatchCachedScanElement(target, dispIdx, fgMeta);
                        if (cached is { Ok: true, Found: true })
                        {
                            x = cached.X;
                            y = cached.Y;
                        }
                        else
                        {
                            var vis = await _nara.FindElementOnScreenAsync(target, dispIdx, _screenshot, ct);
                            if (vis.Ok && vis.Found)
                            {
                                x = vis.X;
                                y = vis.Y;
                            }
                        }
                    }

                    if (!x.HasValue || !y.HasValue)
                    {
                        return (false, isEn ? "Couldn't locate that target on screen." : "Target-nya nggak ketemu di layar.");
                    }

                    var touchAction = op switch
                    {
                        "hover_on_screen" => "hover",
                        "double_click" => "double_click",
                        _ => "right_click"
                    };
                    _touch.InjectTouch(dispIdx, touchAction, x.Value, y.Value);
                    var labelStr = string.IsNullOrWhiteSpace(target) ? (isEn ? "target" : "posisi itu") : target!;
                    return (true, op switch
                    {
                        "hover_on_screen" => isEn ? $"Hovered over {labelStr}." : $"Kursor udah gue arahin ke {labelStr}.",
                        "double_click" => isEn ? $"Double-clicked {labelStr}." : $"Udah gue klik dua kali {labelStr}.",
                        _ => isEn ? $"Right-clicked {labelStr}." : $"Udah gue klik kanan {labelStr}."
                    });
                }

                case "desktop_ui_inspect":
                {
                    var maxItems = Math.Clamp(GetInt(args, "maxItems") ?? 25, 1, 50);
                    var fg = _windows.GetForegroundWindowMeta();
                    var controls = _desktopUi.InspectForegroundControls(maxItems);
                    var json = JsonSerializer.Serialize(new
                    {
                        app = fg.AppName,
                        title = fg.Title,
                        count = controls.Count,
                        controls = controls.Select(c => new { index = c.Index, name = c.Name, controlType = c.ControlType, x = c.X, y = c.Y })
                    });
                    return (true, json);
                }

                case "desktop_ui_click":
                {
                    var query = GetStr(args, "query") ?? GetStr(args, "target") ?? string.Empty;
                    var clickRes = _desktopUi.TryClickControlByName(query, isEn);
                    return (clickRes.Ok && clickRes.Found, clickRes.Message);
                }

                case "open_app":
                {
                    var app = GetStr(args, "app") ?? "";
                    var action = GetStr(args, "action") ?? "open";
                    var res = AppLauncherService.ExecuteAppAction(app, action, _windows, isEn: isEn);
                    if (res.Ok)
                    {
                        var fg = _windows.GetForegroundWindowMeta();
                        pinned.Update(fg.Hwnd, string.IsNullOrWhiteSpace(fg.AppName) ? res.DisplayName : fg.AppName, fg.Title);
                        _nara?.UpdatePinnedContext(fg);
                    }
                    return (res.Ok, res.Message);
                }

                case "show_screen_numbers":
                {
                    if (_browser is null || !_browser.IsConnected)
                    {
                        return (false, isEn ? "Browser extension is offline." : "Extension browser lagi offline nih.");
                    }
                    var (ok, data, err) = await _browser.SendCommandAsync("show_som_badges", new { persistent = true }, 5000, ct);
                    if (!ok) return (false, err ?? (isEn ? "Failed to show numbers." : "Gagal nampilin nomor di layar nih."));
                    var count = data.HasValue && data.Value.TryGetProperty("count", out var cEl) && cEl.TryGetInt32(out var cnt) ? cnt : 0;
                    return (true, isEn
                        ? (count > 0 ? $"Shown {count} numbered badges. Say 'hide numbers' or click × to dismiss." : "Numbers shown on screen. Say 'hide numbers' or click × to dismiss.")
                        : (count > 0 ? $"Sip, {count} nomor udah gue tampilin di layar. Bilang 'matikan angka' atau klik × buat tutup." : "Nomor udah tampil di layar. Bilang 'matikan angka' atau klik × buat tutup."));
                }

                case "hide_screen_numbers":
                {
                    if (_browser is null || !_browser.IsConnected)
                    {
                        return (false, isEn ? "Browser extension is offline." : "Extension browser lagi offline.");
                    }
                    var (ok, data, err) = await _browser.SendCommandAsync("hide_som_badges", null, 4000, ct);
                    if (!ok) return (false, err ?? (isEn ? "Failed to hide numbers." : "Gagal matiin nomor di layar."));
                    return (true, isEn ? "Screen numbers hidden." : "Oke, nomor di layar udah dimatiin.");
                }

                case "click_numbered_element":
                {
                    if (_browser is null || !_browser.IsConnected)
                    {
                        return (false, isEn ? "Browser extension is offline." : "Extension browser lagi offline.");
                    }
                    var num = GetInt(args, "number") ?? GetInt(args, "index") ?? 0;
                    if (num < 1) return (false, isEn ? "Specify which badge number to click." : "Sebutin nomor yang mau diklik ya.");
                    var (ok, data, err) = await _browser.SendCommandAsync("click_som_badge", new { number = num }, 6500, ct);
                    if (!ok) return (false, err ?? (isEn ? $"Couldn't click number {num}." : $"Nomor {num} gagal diklik."));
                    var msg = data.HasValue && data.Value.TryGetProperty("message", out var mEl) && mEl.ValueKind == JsonValueKind.String
                        ? mEl.GetString()!
                        : (isEn ? $"Opened number {num}." : $"Udah gue buka nomor {num}.");
                    return (true, msg);
                }

                case "set_media_guardian":
                {
                    if (_browser is null || !_browser.IsConnected)
                    {
                        return (false, isEn ? "Browser extension is offline." : "Extension browser lagi offline.");
                    }
                    var enabled = GetBool(args, "enabled") ?? true;
                    var (ok, data, err) = await _browser.SendCommandAsync("set_media_guardian", new { enabled }, 5500, ct);
                    if (!ok) return (false, err ?? (isEn ? "Failed toggling Media Guardian." : "Gagal ubah Media Guardian."));
                    return (true, enabled
                        ? (isEn ? "Auto-Pilot Media Guardian enabled (0-token auto skip)." : "Auto-Pilot Media Guardian nyala — iklan & intro bakal otomatis di-skip.")
                        : (isEn ? "Auto-Pilot Media Guardian disabled." : "Auto-Pilot Media Guardian udah dimatiin."));
                }

                case "move_window_to_monitor":
                {
                    var app = GetStr(args, "app");
                    var dispIdx = Math.Clamp(GetInt(args, "displayIndex") ?? 1, 0, 3);
                    var moved = _windows.MoveWindowToMonitor(app, dispIdx);
                    return (moved.Ok, moved.Message);
                }

                case "run_voice_routine":
                {
                    var routine = (GetStr(args, "routine") ?? string.Empty).Trim().ToLowerInvariant();
                    if (routine is "watch" or "nonton" or "cinema" or "movie")
                    {
                        // Mode Nonton: mute mic, fullscreen active player (F), and emit audio/cinema sync
                        _audio.SetMicMute(mute: true, toggle: false);
                        await ExecuteFullscreenFastPathAsync(ct, isEn);
                        await EmitDeckActionAsync(new { type = "routine_activated", routine = "watch" });
                        return (true, isEn
                            ? "Watch Mode active — mic muted and player fullscreen."
                            : "Mode nonton udah aktif — mic udah gue mute dan player udah fullscreen.");
                    }
                    if (routine is "cancel_sleep" or "cancel_sleep_timer" or "batal_tidur")
                    {
                        return CancelSleepTimerInternal(isEn);
                    }
                    if (routine is "sleep" or "tidur" or "sleep_timer")
                    {
                        var minutes = Math.Clamp(GetInt(args, "minutes") ?? 30, SleepTimerService.MinMinutes, SleepTimerService.MaxMinutes);
                        if (_sleepTimer is not null)
                        {
                            var st = _sleepTimer.Start(minutes);
                            return (st.Ok && st.Active, st.Ok && st.Active
                                ? (isEn
                                    ? $"Sleep timer set for {minutes} minutes. I'll pause media and put your PC to sleep automatically."
                                    : (IsNeutralPersona
                                        ? $"Sleep timer diatur {minutes} menit. Media akan dijeda lalu PC masuk mode sleep otomatis."
                                        : $"Siap, sleep timer udah gue pasang {minutes} menit. Nanti media gue pause dulu baru PC tidur otomatis."))
                                : (isEn ? "Couldn't start the sleep timer." : "Gagal pasang sleep timer nih."));
                        }
                        if (_sleepScheduler is not null)
                        {
                            var (schedOk, schedMsg) = _sleepScheduler(minutes * 60);
                            return (schedOk, schedOk
                                ? (isEn ? $"Sleep Mode set — PC will sleep in {minutes} minutes." : $"Siap, mode tidur udah gue pasang — PC bakal sleep otomatis {minutes} menit lagi.")
                                : schedMsg);
                        }
                        return (false, isEn ? "Sleep timer bridge is unavailable." : "Timer sleep belum siap nih.");
                    }
                    return (false, isEn ? "Unknown routine. Try watch or sleep." : "Routine nggak dikenal nih. Coba 'mode nonton' atau 'tidur 30 menit'.");
                }

                case "cancel_sleep_timer":
                {
                    return CancelSleepTimerInternal(isEn);
                }

                case "resume_last_watched":
                {
                    var query = (GetStr(args, "query") ?? string.Empty).Trim();
                    var history = GetResumeHistory();
                    if (history.Count == 0)
                    {
                        return (false, isEn
                            ? "No recent watch history saved locally yet."
                            : "Belum ada riwayat tontonan yang kesimpen di lokal.");
                    }
                    var match = string.IsNullOrWhiteSpace(query)
                        ? history[0]
                        : history.FirstOrDefault(h =>
                            h.Title.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                            h.Url.Contains(query, StringComparison.OrdinalIgnoreCase)) ?? history[0];
                    var (openedOk, openedMsg) = await OpenUrlWithReuseAsync(match.Url, "helium", pinned, ct, isEn);
                    return (openedOk, openedOk
                        ? (isEn ? $"Reopened {match.Title}." : $"Udah gue bukain lagi {match.Title}.")
                        : openedMsg);
                }

                case "switch_tab":
                {
                    return await ExecuteSwitchTabAsync(args, pinned, ct, isEn);
                }

                case "open_url":
                {
                    var url = GetStr(args, "url") ?? "";
                    var browser = GetStr(args, "browser");
                    return await OpenUrlWithReuseAsync(url, browser, pinned, ct, isEn);
                }

                case "close_tab":
                case "close_tabs":
                {
                    var closeRes = await ExecuteCloseTabsAsync(args, ct, isEn);
                    if (closeRes.Ok)
                    {
                        PushUndoRecord(new UndoActionRecord("reopen_tab"));
                    }
                    return closeRes;
                }

                case "scroll_screen":
                {
                    var dir = (GetStr(args, "direction") ?? "down").ToLowerInvariant();
                    var mult = Math.Clamp(GetInt(args, "steps") ?? 1, 1, 5);
                    var step = _getScrollStep() * mult;
                    int dy = dir == "up" ? step : (dir == "down" ? -step : 0);
                    int dx = dir == "left" ? -step : (dir == "right" ? step : 0);
                    _input.MouseScroll(dy, dx);
                    _nara?.NotifyScrollActivity(Math.Abs(dy) + Math.Abs(dx));
                    return (true, isEn ? $"Scrolled {dir}." : (IsNeutralPersona ? $"Scroll {dir} selesai." : $"Udah gue scroll {dir}."));
                }

                case "auto_scroll":
                {
                    var dir = GetStr(args, "direction");
                    var speed = GetInt(args, "speed");
                    var adjustment = GetStr(args, "adjustment") ?? GetStr(args, "speedMode");
                    var (ok, _, message) = await ControlAutoScrollAsync(dir, speed, ct, adjustment, isEn);
                    return (ok, message);
                }

                case "set_ai_provider":
                {
                    var rawProv = (GetStr(args, "provider") ?? GetStr(args, "mode") ?? "auto").Trim().ToLowerInvariant();
                    var normProv = rawProv switch
                    {
                        "groq" => "groq",
                        "gemini" => "gemini",
                        "openrouter" or "open_router" => "openrouter",
                        _ => "auto"
                    };
                    var normRouting = normProv == "auto" ? "smart_hybrid" : normProv;
                    NaraPublicConfig? cfg = null;
                    if (_nara is not null)
                    {
                        var (_, updatedCfg, _) = _nara.UpdateConfig(
                            provider: normProv,
                            geminiApiKey: null,
                            groqApiKey: null,
                            routingMode: normRouting,
                            preferredProvider: normProv);
                        cfg = updatedCfg;
                    }
                    var activeModel = normProv switch
                    {
                        "groq" => cfg?.GroqModel ?? NaraAssistantService.GroqDefaultModel,
                        "gemini" => cfg?.GeminiModel ?? NaraAssistantService.GeminiPrimaryModel,
                        "openrouter" => cfg?.OpenRouterModel ?? NaraAssistantService.OpenRouterPrimaryModel,
                        _ => "smart_hybrid"
                    };
                    await EmitDeckActionAsync(new
                    {
                        type = "provider_changed",
                        routingMode = normRouting,
                        preferredProvider = normProv,
                        provider = normProv,
                        model = activeModel
                    });
                    var label = normProv switch
                    {
                        "groq" => "Groq",
                        "gemini" => "Gemini",
                        "openrouter" => "OpenRouter",
                        _ => "Auto (Smart Hybrid)"
                    };
                    return (true, isEn
                        ? $"Switched AI provider to {label}."
                        : (IsNeutralPersona ? $"Provider AI diganti ke {label}." : $"Sip, provider AI udah gue pindah ke {label}."));
                }

                case "undo_last_action":
                {
                    UndoActionRecord? last;
                    lock (_undoGate)
                    {
                        last = _undoStack.Count > 0 ? _undoStack.Pop() : null;
                    }

                    if (last is null)
                    {
                        return (false, isEn
                            ? "Nothing to undo yet."
                            : "Belum ada aksi terakhir yang bisa dibatalkan.");
                    }

                    switch (last.Kind)
                    {
                        case "reopen_tab":
                        {
                            var sent = _input.SendKeyCombo(new[] { "CTRL", "SHIFT", "T" });
                            return (sent, sent
                                ? (isEn ? "Reopened the last closed browser tab." : "Tab yang barusan ditutup udah dibuka lagi.")
                                : (isEn ? "Failed to reopen tab." : "Gagal buka ulang tab terakhir."));
                        }
                        case "audio_output":
                        {
                            var prevMode = last.PreviousMode ?? "pc";
                            var parsedPrev = AudioStreamService.ParseMode(prevMode);
                            if (_audioStream is not null) _audioStream.SetMode(parsedPrev);
                            else _audio.SetMaster(null, parsedPrev == AudioRoutingMode.PhoneOnly);
                            await EmitDeckActionAsync(new
                            {
                                type = "deck_action",
                                action = "set_audio_output",
                                mode = prevMode
                            });
                            return (true, isEn
                                ? $"Restored audio output to {prevMode}."
                                : $"Output audio dibalikin ke {prevMode}.");
                        }
                        case "master_volume":
                        {
                            var ok = _audio.SetMaster(last.PreviousVolume, last.PreviousMuted);
                            return (ok, ok
                                ? (isEn
                                    ? $"Restored volume to {last.PreviousVolume}%."
                                    : $"Volume dibalikin ke {last.PreviousVolume}%.")
                                : (isEn ? "Failed to restore volume." : "Gagal balikin volume."));
                        }
                        case "mic_mute":
                        {
                            var (ok, _) = _audio.SetMicMute(last.PreviousMuted ?? false, toggle: false);
                            return (ok, ok
                                ? (isEn ? "Restored microphone mute state." : "Status mute mic dibalikin.")
                                : (isEn ? "Failed to restore mic mute state." : "Gagal balikin status mic."));
                        }
                        default:
                            return (false, isEn ? "Unsupported undo record." : "Aksi terakhir nggak bisa dibatalkan.");
                    }
                }

                case "get_system_status":
                {
                    if (_bridgeGetSystemStatus is not null)
                    {
                        var statusObj = await _bridgeGetSystemStatus();
                        var raw = JsonSerializer.Serialize(statusObj);
                        try
                        {
                            using var doc = JsonDocument.Parse(raw);
                            var r = doc.RootElement;
                            var cpuLoad = r.TryGetProperty("cpuLoadPercent", out var cl) ? cl.GetDouble() : 0;
                            double? cpuTemp = r.TryGetProperty("cpuTempC", out var ctEl) && ctEl.ValueKind == JsonValueKind.Number
                                ? ctEl.GetDouble()
                                : null;
                            var ramPct = r.TryGetProperty("ramUsedPercent", out var rp) ? rp.GetDouble() : 0;
                            var ramUsed = r.TryGetProperty("ramUsedGb", out var ru) ? ru.GetDouble() : 0;
                            var ramTotal = r.TryGetProperty("ramTotalGb", out var rt) ? rt.GetDouble() : 0;
                            var batt = r.TryGetProperty("batteryPercent", out var bp) ? bp.GetInt32() : -1;
                            var charging = r.TryGetProperty("isCharging", out var ch) && ch.ValueKind == JsonValueKind.True;
                            var dgpu = r.TryGetProperty("dgpuState", out var dg) && dg.ValueKind == JsonValueKind.String
                                ? dg.GetString()
                                : "D3cold";

                            var cpuStr = cpuTemp.HasValue
                                ? $"CPU {cpuTemp.Value:0.#}C ({cpuLoad:0}%)"
                                : $"CPU {cpuLoad:0}%";
                            var ramStr = ramTotal > 0
                                ? $"RAM {ramPct:0}% ({ramUsed:0.0}/{ramTotal:0.0} GB)"
                                : $"RAM {ramPct:0}%";
                            var battStr = batt >= 0
                                ? (charging ? $"{batt}% charging" : $"{batt}%")
                                : "AC";
                            var summary = isEn
                                ? $"{cpuStr}, {ramStr}, Battery {battStr}, dGPU {dgpu}."
                                : $"{cpuStr}, {ramStr}, Baterai {battStr}, dGPU {dgpu}.";
                            return (true, summary);
                        }
                        catch
                        {
                            return (true, raw);
                        }
                    }

                    // Fallback D3cold-safe OS counters (RAM + Battery, zero dGPU wake)
                    return (true, isEn
                        ? "System telemetry bridge not attached; dGPU stays D3cold-safe."
                        : "Bridge telemetri sistem belum terhubung; dGPU aman D3cold.");
                }

                case "set_audio_output":
                {
                    var prevWireMode = _audioStream is not null ? _audioStream.GetStatus().Mode : "pc";
                    var rawMode = (GetStr(args, "mode") ?? "pc").Trim().ToLowerInvariant();
                    var parsedMode = AudioStreamService.ParseMode(rawMode);
                    var wireMode = AudioStreamService.ToWireMode(parsedMode);
                    if (!string.Equals(prevWireMode, wireMode, StringComparison.OrdinalIgnoreCase))
                    {
                        PushUndoRecord(new UndoActionRecord("audio_output", PreviousMode: prevWireMode));
                    }
                    if (_audioStream is not null)
                    {
                        _audioStream.SetMode(parsedMode);
                    }
                    else
                    {
                        // Best-effort speaker mute sync when AudioStreamService is wired client-side
                        if (parsedMode == AudioRoutingMode.PhoneOnly) _audio.SetMaster(null, true);
                        else _audio.SetMaster(null, false);
                    }

                    await EmitDeckActionAsync(new
                    {
                        type = "deck_action",
                        action = "set_audio_output",
                        mode = wireMode
                    });

                    var label = wireMode switch
                    {
                        "phone" => isEn ? "Phone only" : "speaker HP",
                        "both" => isEn ? "PC + Phone" : "PC + HP",
                        _ => isEn ? "PC only" : "speaker PC"
                    };
                    return (true, isEn
                        ? $"Audio output switched to {label}."
                        : (IsNeutralPersona ? $"Output audio dipindah ke {label}." : $"Sip, audio udah gue pindahin ke {label}."));
                }

                case "toggle_phone_mic":
                {
                    var rawState = (GetStr(args, "state") ?? "toggle").Trim().ToLowerInvariant();
                    var normState = rawState switch
                    {
                        "on" or "start" or "enable" or "true" => "on",
                        "off" or "stop" or "disable" or "false" => "off",
                        _ => "toggle"
                    };

                    if (_phoneMic is not null)
                    {
                        bool currentlyStreaming = _phoneMic.GetStatus().Streaming;
                        bool nextOn = normState == "on" || (normState == "toggle" && !currentlyStreaming);
                        if (nextOn) _phoneMic.Start();
                        else _phoneMic.Stop();
                        normState = nextOn ? "on" : "off";
                    }

                    await EmitDeckActionAsync(new
                    {
                        type = "deck_action",
                        action = "toggle_phone_mic",
                        state = normState
                    });

                    return (true, normState switch
                    {
                        "on" => isEn ? "Phone microphone turned on." : (IsNeutralPersona ? "Mikrofon HP dinyalakan." : "Mic HP udah gue nyalain."),
                        "off" => isEn ? "Phone microphone turned off." : (IsNeutralPersona ? "Mikrofon HP dimatikan." : "Mic HP udah gue matiin."),
                        _ => isEn ? "Toggled phone microphone." : (IsNeutralPersona ? "Status mikrofon HP diubah." : "Status mic HP udah gue ubah.")
                    });
                }

                case "set_volume":
                {
                    var prevSnap = _audio.GetSnapshot();
                    var vol = GetInt(args, "volumePercent") ?? GetInt(args, "volume");
                    var delta = GetInt(args, "deltaPercent") ?? GetInt(args, "delta");
                    if (vol.HasValue)
                    {
                        var clamped = Math.Clamp(vol.Value, 0, 100);
                        var ok = _audio.SetMaster(clamped, false);
                        if (ok) PushUndoRecord(new UndoActionRecord("master_volume", PreviousVolume: prevSnap.MasterVolumePercent, PreviousMuted: prevSnap.MasterMuted));
                        return (ok, ok
                            ? (isEn ? $"Volume set to {clamped}%." : (IsNeutralPersona ? $"Volume diatur ke {clamped}%." : $"Volume udah gue set ke {clamped}%."))
                            : (isEn ? "Failed to set volume." : (IsNeutralPersona ? "Gagal mengatur volume." : "Gagal ngatur volume nih.")));
                    }
                    if (delta.HasValue)
                    {
                        var next = Math.Clamp(prevSnap.MasterVolumePercent + delta.Value, 0, 100);
                        var ok = _audio.SetMaster(next, false);
                        if (ok) PushUndoRecord(new UndoActionRecord("master_volume", PreviousVolume: prevSnap.MasterVolumePercent, PreviousMuted: prevSnap.MasterMuted));
                        return (ok, ok
                            ? (isEn ? $"Volume adjusted to {next}%." : (IsNeutralPersona ? $"Volume diubah ke {next}%." : $"Volume udah gue ubah ke {next}%."))
                            : (isEn ? "Failed to adjust volume." : (IsNeutralPersona ? "Gagal mengubah volume." : "Gagal ngubah volume nih.")));
                    }
                    return (false, isEn ? "Specify a target volume (0-100)." : "Sebutin mau volume berapa persen ya.");
                }

                case "mute":
                {
                    var prevSnap = _audio.GetSnapshot();
                    var target = (GetStr(args, "target") ?? "master").Trim().ToLowerInvariant();
                    var muted = GetBool(args, "muted");
                    if (target is "mic" or "microphone")
                    {
                        var (ok, isMuted) = _audio.SetMicMute(muted, toggle: !muted.HasValue);
                        if (!ok) return (false, isEn ? "Microphone not found." : (IsNeutralPersona ? "Mikrofon tidak ditemukan." : "Mic-nya nggak ketemu nih."));
                        PushUndoRecord(new UndoActionRecord("mic_mute", PreviousMuted: prevSnap.MicMuted));
                        return (true, isMuted
                            ? (isEn ? "Microphone muted." : (IsNeutralPersona ? "Mikrofon dibisukan." : "Mic udah gue mute."))
                            : (isEn ? "Microphone unmuted." : (IsNeutralPersona ? "Mikrofon dinyalakan." : "Mic udah nyala lagi.")));
                    }

                    bool nextMute;
                    if (muted.HasValue)
                    {
                        nextMute = muted.Value;
                    }
                    else
                    {
                        nextMute = !prevSnap.MasterMuted;
                    }
                    var masterOk = _audio.SetMaster(null, nextMute);
                    if (masterOk) PushUndoRecord(new UndoActionRecord("master_volume", PreviousVolume: prevSnap.MasterVolumePercent, PreviousMuted: prevSnap.MasterMuted));
                    return (masterOk, masterOk
                        ? (nextMute
                            ? (isEn ? "Audio muted." : (IsNeutralPersona ? "Audio dibisukan." : "Audio udah gue mute."))
                            : (isEn ? "Audio unmuted." : (IsNeutralPersona ? "Audio dinyalakan." : "Audio udah gue unmute.")))
                        : (isEn ? "Failed to change mute state." : (IsNeutralPersona ? "Gagal mengubah status mute." : "Gagal ubah status mute nih.")));
                }

                case "toggle_gaming_mode":
                {
                    var act = (GetStr(args, "action") ?? "toggle").Trim().ToLowerInvariant();
                    bool currentlyRunning = SunshineService.IsProcessRunning();
                    bool shouldStart = act is "on" or "start" or "enable" ||
                                       (act == "toggle" && !currentlyRunning);

                    var res = shouldStart
                        ? await SunshineService.EnsureRunningAsync(ct)
                        : await SunshineService.StopAsync(ct);

                    await EmitDeckActionAsync(new
                    {
                        type = "deck_action",
                        action = "toggle_gaming_mode",
                        running = res.Running,
                        installed = res.Installed
                    });

                    if (isEn)
                    {
                        if (!res.Installed) return (false, "Sunshine is not installed on this PC.");
                        if (shouldStart) return (res.Running, res.Running ? "Gaming Mode (Sunshine) started." : "Failed to start Sunshine.");
                        return (!res.Running, !res.Running ? "Gaming Mode (Sunshine) stopped." : "Failed to stop Sunshine.");
                    }
                    return (shouldStart ? res.Running : !res.Running, res.Message);
                }

                case "list_deck_shortcuts":
                {
                    if (_dbStore is null)
                    {
                        return (false, isEn ? "Shortcut store is unavailable." : (IsNeutralPersona ? "Penyimpanan shortcut tidak tersedia." : "Penyimpanan shortcut lagi belum siap nih."));
                    }
                    var list = _dbStore.ListShortcuts();
                    var json = JsonSerializer.Serialize(list.Select(s => new
                    {
                        id = s.Id,
                        label = s.Label,
                        actionType = s.ActionType
                    }));
                    return (true, json);
                }

                case "run_deck_shortcut":
                {
                    if (_dbStore is null)
                    {
                        return (false, isEn ? "Shortcut store is unavailable." : (IsNeutralPersona ? "Penyimpanan shortcut tidak tersedia." : "Penyimpanan shortcut lagi belum siap nih."));
                    }
                    var id = GetStr(args, "id");
                    var label = GetStr(args, "label") ?? GetStr(args, "name");
                    DeckShortcutRecord? shortcut = null;
                    if (!string.IsNullOrWhiteSpace(id))
                    {
                        shortcut = _dbStore.GetShortcut(id.Trim());
                    }
                    if (shortcut is null && !string.IsNullOrWhiteSpace(label))
                    {
                        var q = label.Trim();
                        var all = _dbStore.ListShortcuts();
                        shortcut = all.FirstOrDefault(s => s.Label.Equals(q, StringComparison.OrdinalIgnoreCase))
                                   ?? all.FirstOrDefault(s => s.Label.Contains(q, StringComparison.OrdinalIgnoreCase) || q.Contains(s.Label, StringComparison.OrdinalIgnoreCase));
                    }
                    if (shortcut is null)
                    {
                        return (false, isEn ? "Requested Deck shortcut was not found." : (IsNeutralPersona ? "Shortcut Deck tidak ditemukan." : "Shortcut Deck yang lo minta nggak ketemu nih."));
                    }

                    bool execOk = shortcut.ActionType switch
                    {
                        "hotkey" => _input.SendKeyCombo(DeckModuleRouter.ParseHotkeyPayload(shortcut.Payload)),
                        "url" => InputService.TryOpenSafeUrl(shortcut.Payload),
                        _ => false
                    };
                    return (execOk, execOk
                        ? (isEn ? $"Executed Deck shortcut '{shortcut.Label}'." : (IsNeutralPersona ? $"Shortcut Deck '{shortcut.Label}' dijalankan." : $"Sip, shortcut '{shortcut.Label}' udah gue jalanin."))
                        : (isEn ? $"Failed to execute shortcut '{shortcut.Label}'." : (IsNeutralPersona ? $"Gagal menjalankan shortcut '{shortcut.Label}'." : $"Gagal jalanin shortcut '{shortcut.Label}' nih.")));
                }

                case "audio_control":
                {
                    var vol = GetInt(args, "volumePercent");
                    var delta = GetInt(args, "deltaPercent");
                    var muteMaster = GetBool(args, "muteMaster");
                    var muteMic = GetBool(args, "muteMic");

                    if (muteMic.HasValue)
                    {
                        var (_, muted) = _audio.SetMicMute(muteMic.Value, toggle: false);
                        return (true, muted
                            ? (isEn ? "Microphone muted." : (IsNeutralPersona ? "Mikrofon dibisukan." : "Mic udah gue mute."))
                            : (isEn ? "Microphone unmuted." : (IsNeutralPersona ? "Mikrofon dinyalakan." : "Mic udah nyala lagi.")));
                    }
                    if (vol.HasValue || muteMaster.HasValue)
                    {
                        _audio.SetMaster(vol, muteMaster);
                        if (vol.HasValue) return (true, isEn ? $"Volume set to {vol.Value}%." : (IsNeutralPersona ? $"Volume diatur ke {vol.Value}%." : $"Volume udah gue set ke {vol.Value}%."));
                        return (true, muteMaster == true
                            ? (isEn ? "Audio muted." : (IsNeutralPersona ? "Audio dibisukan." : "Audio udah gue mute."))
                            : (isEn ? "Audio unmuted." : (IsNeutralPersona ? "Audio dinyalakan." : "Audio udah gue unmute.")));
                    }
                    if (delta.HasValue)
                    {
                        var snap = _audio.GetSnapshot();
                        var next = Math.Clamp(snap.MasterVolumePercent + delta.Value, 0, 100);
                        _audio.SetMaster(next, false);
                        return (true, isEn ? $"Volume adjusted to {next}%." : (IsNeutralPersona ? $"Volume diubah ke {next}%." : $"Volume udah gue ubah ke {next}%."));
                    }
                    return (false, isEn ? "Missing audio control parameters." : "Parameter audio-nya kurang lengkap nih.");
                }

                case "take_screenshot":
                {
                    var all = GetBool(args, "allScreens") == true;
                    var cap = all
                        ? _screenshot.CaptureAllScreensJpeg(3840, 82)
                        : _screenshot.CapturePrimaryScreenJpeg(1920, 82);
                    var fname = all
                        ? $"CoreDeck_AllScreens_{cap.CapturedAtUtc:yyyyMMdd_HHmmss}.jpg"
                        : $"coredeck-screen-{cap.CapturedAtUtc:yyyyMMdd-HHmmss}.jpg";
                    using var ms = new MemoryStream(cap.JpegBytes, writable: false);
                    var saved = await _files.SaveIncomingFileAsync(fname, ms, ct, autoSort: false);
                    return (true, isEn
                        ? $"Screenshot saved to Downloads\\CoreDeck\\{saved.Name}."
                        : $"Screenshot tersimpan di Downloads\\CoreDeck\\{saved.Name}.");
                }

                case "switch_display":
                case "switch_monitor":
                {
                    var displays = SecondScreenService.ListDisplays();
                    var maxIdx = Math.Max(0, displays.Count - 1);
                    var requested = GetInt(args, "displayIndex") ?? 0;
                    var idx = Math.Clamp(requested, 0, Math.Max(3, maxIdx));
                    await EmitDeckActionAsync(new
                    {
                        type = "deck_action",
                        action = "switch_display",
                        displayIndex = idx
                    });
                    return (true, isEn
                        ? $"Switched target display to Monitor {idx + 1}."
                        : $"Monitor target dipilih: Monitor {idx + 1}.");
                }

                case "browser_dom_action":
                {
                    // Bug #1 Guard: NEVER allow browser_dom_action when user asked to explain/summarize/translate prior context!
                    if (NaraAssistantService.IsDirectContextExplainRequest(lastUserUtterance))
                    {
                        return (false, isEn
                            ? "Blocked browser_dom_action: the user asked to explain, summarize, or translate previous text. Answer directly from conversation and pinned context."
                            : "Diblokir browser_dom_action: user meminta penjelasan/ringkasan/terjemahan dari konteks sebelumnya. Jawab langsung dari riwayat percakapan.");
                    }

                    var action = (GetStr(args, "action") ?? "").Trim();
                    var text = GetStr(args, "text");
                    var index = GetInt(args, "index");
                    var fg = _windows.GetForegroundWindowMeta();

                    // Strict routing: Browser Extension is ONLY for browser windows (Helium, Chrome, Edge, Brave).
                    if (fg.Hwnd != 0 && !IsBrowserWindow(fg))
                    {
                        if (action.Equals("click_text", StringComparison.OrdinalIgnoreCase) &&
                            !string.IsNullOrWhiteSpace(text) &&
                            _nara is not null && _touch is not null)
                        {
                            var v = await _nara.ClickOnScreenAsync(text, 0, _screenshot, fg, _touch, ct);
                            return v.Ok && v.Found
                                ? (true, isEn ? $"Clicked {v.Label ?? text} in {fg.AppName}." : (IsNeutralPersona ? $"Sudah diklik {v.Label ?? text} di {fg.AppName}." : $"Udah gue klik {v.Label ?? text} di {fg.AppName}."))
                                : (false, v.Reason ?? (isEn ? $"Element \"{text}\" was not found in {fg.AppName}." : $"Elemen \"{text}\" nggak ketemu di {fg.AppName}."));
                        }
                        return (false, isEn
                            ? $"Active window is a desktop app ({fg.AppName}), not a browser. Use click_on_screen or scan_screen instead."
                            : $"Window aktif adalah desktop app ({fg.AppName}), bukan browser. Gunakan click_on_screen atau scan_screen untuk klik UI desktop app.");
                    }

                    if (action.Equals("close_tab", StringComparison.OrdinalIgnoreCase))
                    {
                        return await ExecuteCloseTabsAsync(args, ct, isEn);
                    }

                    if (_browser is null || !_browser.IsConnected)
                    {
                        return (false, isEn
                            ? "CoreDeck Browser Extension is not connected. Use press_key with built-in site shortcuts (e.g. YouTube K/M/F/J/L, TikTok Space/L/Down) as a fast fallback."
                            : "CoreDeck Browser Extension belum terhubung di Helium. Gunakan press_key dengan shortcut situs bawaan (misal YouTube K/M/F/J/L, TikTok Space/L/Down) sebagai alternatif cepat.");
                    }

                    var (domOk, data, domErr) = await _browser.SendCommandAsync("dom_action", new
                    {
                        action,
                        text,
                        index
                    }, 9500, ct);
                    var msg = data?.TryGetProperty("message", out var mEl) == true ? mEl.GetString() : null;
                    var pageUrl = data?.TryGetProperty("url", out var uEl) == true && uEl.ValueKind == JsonValueKind.String ? uEl.GetString() : null;
                    var pageTitle = data?.TryGetProperty("title", out var ptEl) == true && ptEl.ValueKind == JsonValueKind.String ? ptEl.GetString() : null;
                    var pageSummary = data?.TryGetProperty("summary", out var psEl) == true && psEl.ValueKind == JsonValueKind.String
                        ? psEl.GetString()
                        : (domOk ? msg : null);

                    if (domOk || !string.IsNullOrWhiteSpace(pageUrl) || !string.IsNullOrWhiteSpace(pageTitle))
                    {
                        var effTitle = !string.IsNullOrWhiteSpace(pageTitle) ? pageTitle : fg.Title;
                        pinned.Update(fg.Hwnd, fg.AppName, effTitle, activeUrl: pageUrl, lastScanSummary: pageSummary);
                        _nara?.UpdatePinnedContext(fg with { Title = effTitle }, activeUrl: pageUrl, lastScanSummary: pageSummary);
                    }

                    if (!domOk)
                    {
                        var errText = msg ?? domErr ?? (isEn ? "Browser command failed or timed out." : "Perintah browser gagal/timeout.");
                        return (false, isEn
                            ? $"{errText} Try press_key with a built-in site shortcut if applicable."
                            : $"{errText} Coba press_key dengan shortcut situs bawaan jika sesuai.");
                    }
                    return (true, isEn ? $"Browser action '{action}' completed." : (msg ?? "Perintah browser selesai."));
                }

                case "click_on_screen":
                {
                    var target = GetStr(args, "target") ?? GetStr(args, "element") ?? "";
                    if (string.IsNullOrWhiteSpace(target))
                    {
                        return (false, isEn ? "Specify the visual UI element to click." : "Sebutin elemen di layar yang mau gue klik ya.");
                    }
                    // Defensive Guard: NEVER route fullscreen requests to Vision click_on_screen!
                    if (IsFullscreenTargetLabel(target))
                    {
                        return await ExecuteFullscreenFastPathAsync(ct, isEn);
                    }
                    var dispIdx = Math.Clamp(GetInt(args, "displayIndex") ?? 0, 0, 3);
                    var fg = _windows.GetForegroundWindowMeta();

                    // Desktop 2-Layer Flow: try fast Windows UI Automation (~10ms, 0 Vision tokens) first on desktop apps!
                    if (fg.Hwnd != 0 && !IsBrowserWindow(fg))
                    {
                        var uiaClick = _desktopUi.TryClickControlByName(target, isEn);
                        if (uiaClick.Ok && uiaClick.Found)
                        {
                            pinned.Update(fg.Hwnd, fg.AppName, fg.Title);
                            return (true, uiaClick.Message);
                        }
                    }

                    if (_nara is null || _touch is null)
                    {
                        return (false, isEn ? "Vision click is not enabled on this service." : "Vision click belum aktif di service ini.");
                    }
                    var vision = await _nara.ClickOnScreenAsync(target, dispIdx, _screenshot, fg, _touch, ct);
                    if (!vision.Ok || !vision.Found)
                    {
                        return (false, isEn
                            ? (vision.Reason ?? $"Couldn't find \"{target}\" on screen.")
                            : (vision.Reason ?? $"Elemen \"{target}\" nggak ketemu di layar."));
                    }
                    var label = string.IsNullOrWhiteSpace(vision.Label) ? target : vision.Label;
                    pinned.Update(fg.Hwnd, fg.AppName, fg.Title);
                    return (true, isEn ? $"Clicked {label} in {fg.AppName}." : $"Udah gue klik {label} di {fg.AppName}.");
                }

                case "scan_screen":
                {
                    if (_nara is null)
                    {
                        return (false, isEn ? "Vision screen scanner is not enabled." : "Scanner layar belum aktif.");
                    }
                    var dispIdx = Math.Clamp(GetInt(args, "displayIndex") ?? 0, 0, 3);
                    var fg = _windows.GetForegroundWindowMeta();
                    var scan = await _nara.ScanScreenAsync(dispIdx, _screenshot, fg, ct);
                    if (!scan.Ok)
                    {
                        return (false, scan.Message);
                    }
                    // Prioritize center/player-area elements first and return up to 28 labels (never .Take(10)!)
                    var ranked = scan.Elements
                        .OrderBy(e =>
                        {
                            var dx = e.X - 0.5;
                            var dy = e.Y - 0.52;
                            var distSq = dx * dx + dy * dy;
                            var topNavPenalty = e.Y < 0.11 ? 0.35 : 0.0;
                            return distSq + topNavPenalty;
                        })
                        .Take(28)
                        .Select(e => e.Name)
                        .ToArray();
                    var scanSummary = $"Elements ({scan.ElementCount}): {string.Join(", ", ranked)}";
                    pinned.Update(fg.Hwnd, scan.AppName, scan.WindowTitle, lastScanSummary: scanSummary);
                    _nara.UpdatePinnedContext(fg with { AppName = scan.AppName, Title = scan.WindowTitle }, lastScanSummary: scanSummary);
                    return (true, isEn
                        ? $"Scanned {scan.AppName} ({scan.ElementCount} elements): {string.Join(", ", ranked)}."
                        : $"Scan {scan.AppName} beres ({scan.ElementCount} elemen): {string.Join(", ", ranked)}.");
                }

                case "type_text":
                {
                    var text = GetStr(args, "text") ?? "";
                    if (string.IsNullOrEmpty(text))
                    {
                        return (false, isEn ? "Text to type is empty." : "Teks yang akan diketik kosong.");
                    }
                    var pressEnter = GetBool(args, "pressEnter") == true;
                    _input.TypeText(text);
                    if (pressEnter)
                    {
                        await Task.Delay(40, ct);
                        _input.SendKeyCombo(new[] { "ENTER" });
                    }
                    var preview = text.Length > 48 ? text[..48] + "..." : text;
                    return (true, pressEnter
                        ? (isEn ? $"Typed \"{preview}\" and pressed Enter." : (IsNeutralPersona ? $"Sudah diketik \"{preview}\" lalu tekan Enter." : $"Udah gue ketik \"{preview}\" terus Enter."))
                        : (isEn ? $"Typed \"{preview}\"." : (IsNeutralPersona ? $"Sudah diketik \"{preview}\"." : $"Udah gue ketik \"{preview}\".")));
                }

                case "refryt_control":
                {
                    return await ExecuteRefrytControlToolAsync(args, ct, isEn);
                }

                case "refryt_get_state":
                {
                    return await ExecuteRefrytGetStateToolAsync(args, ct, isEn);
                }

                case "press_key":
                {
                    var keyList = ParseKeyTokens(args);
                    if (keyList.Count == 0) return (false, isEn ? "Invalid keyboard key." : "Tombol keyboard tidak valid.");
                    if (!keyList.All(k => InputService.TryResolveVirtualKey(k, out _)))
                    {
                        return (false, isEn
                            ? "That's not a recognized keyboard shortcut key. Try typing the text directly instead."
                            : "Tombol keyboard itu nggak dikenali. Coba ketik teksnya langsung aja.");
                    }
                    var ok = _input.SendKeyCombo(keyList);
                    var combo = string.Join("+", keyList);
                    if (ok) _dbStore?.RecordNaraCommandPattern($"hotkey:{combo}", $"Press {combo}", "hotkey", combo);
                    return (ok, ok
                        ? (isEn ? $"Pressed {combo}." : (IsNeutralPersona ? $"Tombol {combo} sudah ditekan." : $"Udah gue pencet {combo}."))
                        : (isEn ? $"Failed to press {combo}." : (IsNeutralPersona ? $"Gagal menekan tombol {combo}." : $"Gagal pencet tombol {combo} nih.")));
                }

                case "window_action":
                {
                    var act = (GetStr(args, "action") ?? "minimize").Trim().ToLowerInvariant();
                    var app = GetStr(args, "app");
                    var res = _windows.ExecuteWindowAction(act, app);
                    if (res.Ok)
                    {
                        var payload = string.IsNullOrWhiteSpace(app) ? act : $"{act}:{app}";
                        _dbStore?.RecordNaraCommandPattern($"window:{payload}", $"{act} {app}".Trim(), "window_action", payload);
                        SyncSessionPinnedWindow(_windows.GetForegroundWindowMeta(), null, sessionId);
                    }
                    var targetName = string.IsNullOrWhiteSpace(app) ? (isEn ? "window" : "jendela") : app!;
                    if (isEn)
                    {
                        return (res.Ok, res.Ok
                            ? act switch
                            {
                                "minimize" or "min" => "Done, minimized.",
                                "maximize" or "max" => "Done, maximized.",
                                "restore" or "unmaximize" => $"Restored {targetName}.",
                                "focus" or "show" => $"Brought {targetName} up.",
                                "close" => $"Closed {targetName}.",
                                _ => $"Done ({act})."
                            }
                            : $"Couldn't {act} {targetName}.");
                    }
                    return (res.Ok, res.Ok
                        ? act switch
                        {
                            "minimize" or "min" => "Udah diminimize.",
                            "maximize" or "max" => "Udah dimaximize.",
                            "restore" or "unmaximize" => $"Ukuran {targetName} udah dibalikin.",
                            "focus" or "show" => $"{targetName} udah dibuka ke depan.",
                            "close" => $"{targetName} udah ditutup.",
                            _ => "Udah beres."
                        }
                        : res.Message);
                }

                case "save_memory":
                {
                    if (_dbStore is null) return (false, isEn ? "Memory storage is unavailable." : "Penyimpanan memory lagi belum siap nih.");
                    var trigger = (GetStr(args, "trigger") ?? "").Trim();
                    var actionType = (GetStr(args, "actionType") ?? "instruction").Trim();
                    var actionPayload = (GetStr(args, "actionPayload") ?? "").Trim();
                    var desc = (GetStr(args, "description") ?? "").Trim();
                    if (string.IsNullOrWhiteSpace(trigger) || string.IsNullOrWhiteSpace(actionPayload))
                    {
                        return (false, isEn
                            ? "Specify both trigger phrase and action payload to save a memory."
                            : "Sebutkan nama trigger dan aksinya untuk disimpan ke memory.");
                    }

                    var existing = _dbStore.ListNaraMemories()
                        .FirstOrDefault(m => m.TriggerPhrase.Equals(trigger, StringComparison.OrdinalIgnoreCase));
                    var saved = _dbStore.UpsertNaraMemory(existing?.Id, trigger, actionType, actionPayload, desc);
                    var updatedList = ReloadKnownMemories(sessionId);

                    if (!_activeLiveEmitters.IsEmpty)
                    {
                        var updateEvt = new
                        {
                            type = "memories_updated",
                            count = updatedList.Count,
                            item = new
                            {
                                id = saved.Id,
                                trigger = saved.TriggerPhrase,
                                actionType = saved.ActionType,
                                actionPayload = saved.ActionPayload,
                                description = saved.Description
                            }
                        };
                        foreach (var kv in _activeLiveEmitters)
                        {
                            try { await kv.Value(updateEvt); } catch { }
                        }
                    }

                    return (true, isEn
                        ? $"Memory saved: \"{saved.TriggerPhrase}\" -> [{saved.ActionType}] {saved.ActionPayload} ({updatedList.Count} total memories)."
                        : $"Memory tersimpan: \"{saved.TriggerPhrase}\" -> [{saved.ActionType}] {saved.ActionPayload} (total {updatedList.Count} memory aktif).");
                }

                case "list_memories":
                {
                    if (_dbStore is null) return (false, isEn ? "Memory storage is unavailable." : "Penyimpanan memory lagi belum siap nih.");
                    var items = ReloadKnownMemories(sessionId);
                    if (items.Count == 0)
                    {
                        return (true, isEn ? "No saved memories yet." : "Belum ada memory yang tersimpan.");
                    }
                    var manifest = JsonSerializer.Serialize(items.Select(m => new
                    {
                        id = m.Id,
                        trigger = m.TriggerPhrase,
                        actionType = m.ActionType,
                        actionPayload = m.ActionPayload,
                        description = m.Description,
                        useCount = m.UseCount
                    }));
                    return (true, manifest);
                }

                case "get_capabilities":
                {
                    return (true, BuildCapabilitiesManifestJson());
                }

                case "run_memory":
                {
                    if (_dbStore is null) return (false, isEn ? "Memory storage is unavailable." : "Penyimpanan memory lagi belum siap nih.");
                    var id = GetStr(args, "id");
                    var trigger = GetStr(args, "trigger");
                    NaraMemoryRecord? mem = null;
                    if (!string.IsNullOrWhiteSpace(id)) mem = _dbStore.GetNaraMemory(id);
                    if (mem is null && !string.IsNullOrWhiteSpace(trigger))
                    {
                        var all = _dbStore.ListNaraMemories();
                        mem = all.FirstOrDefault(m =>
                            m.TriggerPhrase.Equals(trigger, StringComparison.OrdinalIgnoreCase) ||
                            m.TriggerPhrase.Contains(trigger, StringComparison.OrdinalIgnoreCase));
                    }
                    if (mem is null) return (false, isEn ? "Requested memory is not saved." : "Memory yang dimaksud belum tersimpan.");
                    return await ExecuteMemoryAsync(mem, ct);
                }

                case "discord_voice":
                {
                    var act = (GetStr(args, "action") ?? "").ToLowerInvariant();
                    if (act == "leave")
                    {
                        var r = await _discord.SelectVoiceChannelAsync(null, disconnect: true, ct: ct);
                        return (r.Ok, r.Message);
                    }
                    if (act == "mute" || act == "unmute")
                    {
                        var r = await _discord.SetVoiceSettingsAsync(mute: act == "mute", ct: ct);
                        return (r.Ok, r.Message);
                    }
                    if (act == "deafen" || act == "undeafen")
                    {
                        var r = await _discord.SetVoiceSettingsAsync(deaf: act == "deafen", ct: ct);
                        return (r.Ok, r.Message);
                    }
                    var gq = GetStr(args, "guildQuery");
                    var cq = GetStr(args, "channelQuery");
                    var joinRes = await _discord.SelectVoiceChannelAsync(null, gq, cq, disconnect: false, ct: ct);
                    return (joinRes.Ok, joinRes.Message);
                }

                case "wa_get_unread_digest":
                {
                    if (_whatsApp is null)
                    {
                        return (false, isEn ? "WhatsApp module is not active." : "Modul WhatsApp belum aktif.");
                    }
                    return await _whatsApp.HandleCheckUnreadVoiceAsync(isEn, ct);
                }

                case "wa_summarize_chat":
                {
                    if (_whatsApp is null)
                    {
                        return (false, isEn ? "WhatsApp module is not active." : "Modul WhatsApp belum aktif.");
                    }
                    var chatQuery = GetStr(args, "chatName") ?? GetStr(args, "groupName") ?? GetStr(args, "query") ?? "";
                    return await _whatsApp.HandleSummarizeGroupVoiceAsync(chatQuery, isEn, ct);
                }

                case "wa_prepare_reply":
                {
                    if (_whatsApp is null)
                    {
                        return (false, isEn ? "WhatsApp module is not active." : "Modul WhatsApp belum aktif.");
                    }
                    var contact = GetStr(args, "contactName") ?? GetStr(args, "recipient") ?? "";
                    var message = GetStr(args, "message") ?? GetStr(args, "text") ?? "";
                    var (ok, reply, pending) = await _whatsApp.PrepareDraftReplyConfirmationAsync(contact, message, isEn, ct);
                    // NEVER auto-send! Broadcast Confirmation Card payload to mobile client instead.
                    if (ok && pending is not null && _bridgeBroadcastControl is not null)
                    {
                        await _bridgeBroadcastControl(new
                        {
                            type = "wa_confirm_send",
                            requiresConfirmation = true,
                            prompt = reply,
                            pendingAction = pending
                        });
                    }
                    return (ok, reply);
                }

                default:
                    return (false, isEn ? $"Unknown tool '{name}'." : $"Tool '{name}' tidak dikenali.");
            }
        }
        catch (Exception ex)
        {
            return (false, isEn ? $"Failed to run {name}: {ex.Message}" : $"Gagal menjalankan {name}: {ex.Message}");
        }
    }

    private async Task<(bool Ok, string Summary)> ExecuteRefrytControlToolAsync(
        JsonElement? args,
        CancellationToken ct,
        bool isEn)
    {
        if (_refryt is null)
        {
            return (false, isEn
                ? "Refryt service is not available on this PC."
                : "Layanan Refryt belum aktif di PC.");
        }

        var rawAct = (GetStr(args, "action") ?? "play_pause").Trim().ToLowerInvariant();
        var act = rawAct switch
        {
            "resume" => "play",
            "skip" => "next",
            "previous" => "prev",
            "volume_up" => "vol_up",
            "volume_down" => "vol_down",
            "volume" => "set_volume",
            "stop" or "stop_app" => "close",
            "open" => "launch",
            _ => rawAct
        };

        // Strictly scoped to RefrytService — NEVER sends global MEDIA_* keyboard spam to YouTube/Helium/browser!
        switch (act)
        {
            case "launch":
            {
                var res = await _refryt.LaunchAsync(ct);
                return (res.Ok, FormatRefrytActionReply(res, act, isEn));
            }

            case "close":
            {
                var res = await _refryt.CloseAsync(ct);
                return (res.Ok, FormatRefrytActionReply(res, act, isEn));
            }

            case "play_track":
            {
                var videoId = (GetStr(args, "videoId") ?? string.Empty).Trim();
                var query = (GetStr(args, "query") ?? string.Empty).Trim();
                var title = (GetStr(args, "title") ?? string.Empty).Trim();
                var artist = (GetStr(args, "artist") ?? string.Empty).Trim();

                var snap = await _refryt.GetSnapshotAsync(ct);
                RefrytTrackInfo? matched = null;
                if (!string.IsNullOrWhiteSpace(videoId))
                {
                    matched = NaraAssistantService.FindRefrytTrackByQuery(snap, videoId);
                }
                if (matched is null && !string.IsNullOrWhiteSpace(query))
                {
                    matched = NaraAssistantService.FindRefrytTrackByQuery(snap, query);
                }
                if (matched is null && !string.IsNullOrWhiteSpace(title))
                {
                    matched = NaraAssistantService.FindRefrytTrackByQuery(snap, title);
                }

                var targetVid = !string.IsNullOrWhiteSpace(matched?.VideoId) ? matched.VideoId : videoId;
                var targetTitle = !string.IsNullOrWhiteSpace(matched?.Title) ? matched.Title : (!string.IsNullOrWhiteSpace(title) ? title : query);
                var targetArtist = !string.IsNullOrWhiteSpace(matched?.Artist) ? matched.Artist : artist;

                if (string.IsNullOrWhiteSpace(targetVid) && string.IsNullOrWhiteSpace(targetTitle))
                {
                    return (false, isEn
                        ? "Tell me which song or videoId to play in Refryt."
                        : "Sebutin judul lagu atau artis yang mau diputer di Refryt ya.");
                }

                var res = await _refryt.PlayTrackAsync(targetVid, targetTitle, targetArtist, ct);
                return (res.Ok, FormatRefrytActionReply(res, act, isEn));
            }

            case "set_volume":
            {
                var volPct = GetInt(args, "volumePercent") ?? GetInt(args, "volume");
                var muted = GetBool(args, "muted") ?? GetBool(args, "mute");
                if (!volPct.HasValue && !muted.HasValue)
                {
                    return (false, isEn
                        ? "Specify a target volume (0-100) for Refryt."
                        : "Sebutin volume Refryt yang diinginkan (0-100).");
                }
                var res = await _refryt.SetVolumeAsync(volPct, mute: muted, toggleMute: false, ct);
                return (res.Ok, FormatRefrytActionReply(res, act, isEn));
            }

            case "mute":
            {
                var muted = GetBool(args, "muted");
                var res = await _refryt.SetVolumeAsync(null, mute: muted, toggleMute: !muted.HasValue, ct);
                return (res.Ok, FormatRefrytActionReply(res, act, isEn));
            }

            case "unmute":
            {
                var res = await _refryt.SetVolumeAsync(null, mute: false, toggleMute: false, ct);
                return (res.Ok, FormatRefrytActionReply(res, act, isEn));
            }

            case "seek":
            {
                var posSec = GetDouble(args, "positionSec") ?? GetDouble(args, "position");
                var deltaSec = GetDouble(args, "deltaSec") ?? GetDouble(args, "delta");
                if (!posSec.HasValue && !deltaSec.HasValue)
                {
                    return (false, isEn
                        ? "Specify positionSec or deltaSec to seek in Refryt."
                        : "Sebutin posisi detik tujuan untuk seek di Refryt.");
                }
                var res = await _refryt.SeekAsync(posSec, deltaSec, ct);
                return (res.Ok, FormatRefrytActionReply(res, act, isEn));
            }

            case "play":
            case "play_pause":
            case "toggle":
            {
                var snap = await _refryt.GetSnapshotAsync(ct);
                if (!snap.IsRunning)
                {
                    var launch = await _refryt.LaunchAsync(ct);
                    if (!launch.Ok)
                    {
                        return (false, FormatRefrytActionReply(launch, "launch", isEn));
                    }
                    var after = await _refryt.GetSnapshotAsync(ct);
                    if (after.SmtcConnected && !after.IsPlaying)
                    {
                        await _refryt.ControlAsync("play", ct: ct);
                    }
                    return (true, isEn
                        ? "Opened Refryt and started playback."
                        : (IsNeutralPersona ? "Refryt dibuka dan mulai memutar." : "Sip, Refryt udah dibuka buat muter musik."));
                }

                var ctrl = await _refryt.ControlAsync(act == "toggle" ? "play_pause" : act, ct: ct);
                var updated = await _refryt.GetSnapshotAsync(ct);
                var npTitle = updated.NowPlaying?.Title;
                if (ctrl.Ok && !string.IsNullOrWhiteSpace(npTitle))
                {
                    return (true, isEn
                        ? $"{FormatRefrytActionReply(ctrl, act, isEn)} Track: {npTitle}."
                        : $"{FormatRefrytActionReply(ctrl, act, isEn)} Lagu: {npTitle}.");
                }
                return (ctrl.Ok, FormatRefrytActionReply(ctrl, act, isEn));
            }

            case "pause":
            case "next":
            case "prev":
            case "shuffle":
            case "repeat":
            case "vol_up":
            case "vol_down":
            case "seek_forward":
            case "seek_back":
            {
                var shuffleOverride = GetBool(args, "shuffle");
                var repeatOverride = GetStr(args, "repeat");
                var ctrl = await _refryt.ControlAsync(act, shuffleOverride, repeatOverride, ct);
                return (ctrl.Ok, FormatRefrytActionReply(ctrl, act, isEn));
            }

            default:
                return (false, isEn
                    ? $"Unsupported Refryt action '{rawAct}'."
                    : $"Aksi Refryt '{rawAct}' tidak dikenali.");
        }
    }

    private static string FormatRefrytActionReply(RefrytActionResult res, string act, bool isEn)
    {
        if (!isEn) return res.Message;
        if (!res.Ok)
        {
            if (res.IsRunning == false) return "Refryt is not running right now.";
            return string.IsNullOrWhiteSpace(res.Message) ? $"Refryt action ({act}) failed." : res.Message;
        }
        return act switch
        {
            "launch" => "Refryt opened.",
            "close" => "Refryt closed.",
            "play_pause" or "toggle" => "Toggled Refryt play/pause.",
            "play" => "Playing Refryt.",
            "pause" => "Paused Refryt.",
            "next" => "Skipped to next track in Refryt.",
            "prev" => "Went to previous track in Refryt.",
            "shuffle" => res.Message,
            "repeat" => res.Message,
            "set_volume" or "vol_up" or "vol_down" => res.VolumePercent.HasValue
                ? $"Refryt volume set to {res.VolumePercent.Value}%."
                : "Updated Refryt volume.",
            "mute" or "unmute" => res.Muted == true ? "Refryt muted." : "Refryt unmuted.",
            "seek" or "seek_forward" or "seek_back" => res.PositionSec.HasValue
                ? $"Seeked Refryt to {Math.Round(res.PositionSec.Value, 1)}s."
                : "Seeked Refryt.",
            _ => string.IsNullOrWhiteSpace(res.Message) ? "Done." : res.Message
        };
    }

    private async Task<(bool Ok, string Summary)> ExecuteRefrytGetStateToolAsync(
        JsonElement? args,
        CancellationToken ct,
        bool isEn)
    {
        if (_refryt is null)
        {
            return (false, isEn
                ? "Refryt service is not available on this PC."
                : "Layanan Refryt belum aktif di PC.");
        }

        var snap = await _refryt.GetSnapshotAsync(ct);
        var limit = Math.Clamp(GetInt(args, "limit") ?? 15, 1, 50);
        var query = (GetStr(args, "query") ?? string.Empty).Trim();

        static bool MatchesQuery(RefrytTrackInfo t, string q) =>
            string.IsNullOrEmpty(q) ||
            t.Title.Contains(q, StringComparison.OrdinalIgnoreCase) ||
            t.Artist.Contains(q, StringComparison.OrdinalIgnoreCase) ||
            (!string.IsNullOrWhiteSpace(t.Album) && t.Album.Contains(q, StringComparison.OrdinalIgnoreCase)) ||
            t.VideoId.Equals(q, StringComparison.OrdinalIgnoreCase);

        var queueItems = snap.Queue
            .Select((t, idx) => (Index: idx, Track: t))
            .Where(x => MatchesQuery(x.Track, query))
            .Take(limit)
            .Select(x => new
            {
                index = x.Index,
                videoId = x.Track.VideoId,
                title = x.Track.Title,
                artist = x.Track.Artist,
                durationSec = x.Track.DurationSec
            })
            .ToArray();

        var likedItems = snap.Liked
            .Where(t => MatchesQuery(t, query))
            .Take(limit)
            .Select(t => new
            {
                videoId = t.VideoId,
                title = t.Title,
                artist = t.Artist,
                durationSec = t.DurationSec
            })
            .ToArray();

        var recentSource = snap.Recent ?? Array.Empty<RefrytTrackInfo>();
        var recentItems = recentSource
            .Where(t => MatchesQuery(t, query))
            .Take(limit)
            .Select(t => new
            {
                videoId = t.VideoId,
                title = t.Title,
                artist = t.Artist,
                durationSec = t.DurationSec,
                playedAtUnix = t.PlayedAtUnix
            })
            .ToArray();

        var payload = new
        {
            installed = snap.Installed,
            isRunning = snap.IsRunning,
            isPlaying = snap.IsPlaying,
            playbackStatus = snap.PlaybackStatus,
            smtcConnected = snap.SmtcConnected,
            canSeek = snap.CanSeek,
            perAppVolumeAvailable = snap.PerAppVolumeAvailable,
            currentIndex = snap.CurrentIndex,
            positionSec = snap.PositionSec,
            durationSec = snap.DurationSec,
            volumePercent = snap.VolumePercent,
            muted = snap.Muted,
            shuffle = snap.Shuffle,
            repeat = snap.Repeat,
            nowPlaying = snap.NowPlaying is null
                ? null
                : new
                {
                    videoId = snap.NowPlaying.VideoId,
                    title = snap.NowPlaying.Title,
                    artist = snap.NowPlaying.Artist,
                    album = snap.NowPlaying.Album,
                    durationSec = snap.NowPlaying.DurationSec
                },
            totalQueueCount = snap.TotalQueueCount > 0 ? snap.TotalQueueCount : snap.Queue.Count,
            totalLikedCount = snap.TotalLikedCount > 0 ? snap.TotalLikedCount : snap.Liked.Count,
            totalRecentCount = snap.TotalRecentCount > 0 ? snap.TotalRecentCount : recentSource.Count,
            queue = queueItems,
            liked = likedItems,
            recent = recentItems
        };

        return (true, JsonSerializer.Serialize(payload));
    }

    private (bool Ok, string Summary) CancelSleepTimerInternal(bool isEn)
    {
        if (_sleepTimer is not null)
        {
            var wasActive = _sleepTimer.GetStatus().Active;
            _sleepTimer.Cancel();
            return (true, wasActive
                ? (isEn ? "Cancelled the sleep timer." : (IsNeutralPersona ? "Sleep timer sudah dibatalkan." : "Oke, sleep timer udah gue batalin."))
                : (isEn ? "No active sleep timer to cancel." : (IsNeutralPersona ? "Tidak ada sleep timer yang aktif." : "Lagi nggak ada sleep timer yang aktif kok.")));
        }
        return (true, isEn ? "Sleep timer cancelled." : "Oke, sleep timer udah gue batalin.");
    }

    public static bool IsFullscreenTargetLabel(string? rawTarget)
    {
        if (string.IsNullOrWhiteSpace(rawTarget)) return false;
        var clean = Regex.Replace(rawTarget.Trim().ToLowerInvariant(), @"[^a-z0-9\s]", " ");
        clean = Regex.Replace(clean, @"\s+", " ").Trim();
        return Regex.IsMatch(clean, @"^(?:(?:toggle|enter|exit|tombol|button|icon|ikon|mode|bikin|make)\s+)*(?:full\s*screen|layar\s+penuh)(?:\s+(?:button|icon|ikon|tombol|mode|it))?$");
    }

    /// <summary>
    /// Universal fullscreen escalation guard: decides whether to fire a trusted OS double-click (`double_tap`)
    /// at the center of the active video/player after exact DOM fullscreen button and `F` key fallback.
    /// </summary>
    public static bool ShouldEscalateFullscreenToDoubleClick(
        JsonElement? extensionResult,
        out double targetNx,
        out double targetNy,
        bool isFullscreenAfterFKey = false,
        bool wasFullscreenBefore = false)
    {
        targetNx = 0.50;
        targetNy = 0.48;

        // If the `F` key already toggled fullscreen state cleanly, NEVER double-click (avoid toggling right back out).
        if (isFullscreenAfterFKey != wasFullscreenBefore)
        {
            return false;
        }

        if (extensionResult.HasValue && extensionResult.Value.ValueKind == JsonValueKind.Object)
        {
            var root = extensionResult.Value;
            if (root.TryGetProperty("rect", out var rectEl) && rectEl.ValueKind == JsonValueKind.Object)
            {
                var rx = GetDouble(rectEl, "nx");
                var ry = GetDouble(rectEl, "ny");
                if (rx.HasValue && ry.HasValue &&
                    rx.Value is >= 0.05 and <= 0.95 &&
                    ry.Value is >= 0.05 and <= 0.95)
                {
                    targetNx = rx.Value;
                    targetNy = ry.Value;
                }
            }

            bool needsCenterDbl = root.TryGetProperty("needsCenterDoubleClick", out var ncd) && ncd.ValueKind == JsonValueKind.True;
            bool needsFsKey = root.TryGetProperty("needsFullscreenKey", out var nfk) && nfk.ValueKind == JsonValueKind.True;
            bool needsTrusted = root.TryGetProperty("needsTrustedClick", out var ntc) && ntc.ValueKind == JsonValueKind.True;
            bool acted = root.TryGetProperty("acted", out var actedEl) && actedEl.ValueKind == JsonValueKind.True;

            if (acted && !needsCenterDbl && !needsTrusted && !needsFsKey)
            {
                return false;
            }

            if (needsCenterDbl || needsFsKey || needsTrusted)
            {
                return true;
            }

            if (root.TryGetProperty("hasPlayer", out var hpEl) && hpEl.ValueKind == JsonValueKind.False)
            {
                return false;
            }

            return !acted;
        }

        // Extension offline or timed out and F key did not confirm fullscreen -> escalate to center double-click
        return true;
    }

    private async Task<(bool Ok, string Summary)> ExecuteFullscreenFastPathAsync(CancellationToken ct, bool isEn)
    {
        JsonElement? extData = null;
        bool wasFs = false;

        if (_browser is { IsConnected: true })
        {
            var (ok, data, _) = await _browser.SendCommandAsync(
                "player_control",
                new { action = "fullscreen" },
                timeoutMs: 2800,
                ct: ct);

            if (ok && data.HasValue)
            {
                extData = data.Value;
                wasFs = data.Value.TryGetProperty("fullscreen", out var fsEl) && fsEl.ValueKind == JsonValueKind.True;
                bool acted = !data.Value.TryGetProperty("acted", out var actedEl) ||
                             actedEl.ValueKind != JsonValueKind.False;
                bool needsTrusted = data.Value.TryGetProperty("needsTrustedClick", out var ntc) &&
                                    ntc.ValueKind == JsonValueKind.True;
                bool needsCenterDbl = data.Value.TryGetProperty("needsCenterDoubleClick", out var ncd) &&
                                      ncd.ValueKind == JsonValueKind.True;
                bool needsFsKey = data.Value.TryGetProperty("needsFullscreenKey", out var nfk) &&
                                  nfk.ValueKind == JsonValueKind.True;
                if (acted && !needsTrusted && !needsCenterDbl && !needsFsKey)
                {
                    return (true, isEn
                        ? "Toggled fullscreen."
                        : (IsNeutralPersona ? "Layar penuh sudah diatur." : "Sip, udah gue toggle fullscreen."));
                }
            }
        }

        var keyOk = _input.SendKeyCombo(new[] { "F" });

        if (_touch is not null)
        {
            bool isFsAfterF = wasFs;
            if (_browser is { IsConnected: true })
            {
                try
                {
                    await Task.Delay(140, ct);
                    var (fsOk, fsState, _) = await _browser.SendCommandAsync("get_fullscreen_state", null, timeoutMs: 650, ct: ct);
                    if (fsOk && fsState.HasValue && fsState.Value.TryGetProperty("isFullscreen", out var stateEl))
                    {
                        isFsAfterF = stateEl.ValueKind == JsonValueKind.True;
                    }
                }
                catch { }
            }

            if (ShouldEscalateFullscreenToDoubleClick(extData, out var nx, out var ny, isFsAfterF, wasFs))
            {
                AppendLiveLog($"[fallback] FULLSCREEN_DOUBLE_CLICK nx={nx:0.00} ny={ny:0.00} keyOk={keyOk}");
                _touch.InjectTouch(0, "double_tap", nx, ny);
                return (true, isEn
                    ? "Toggled fullscreen."
                    : (IsNeutralPersona ? "Layar penuh sudah diatur." : "Sip, udah gue toggle fullscreen."));
            }
        }

        return (keyOk, keyOk
            ? (isEn ? "Toggled fullscreen." : (IsNeutralPersona ? "Layar penuh sudah diatur." : "Sip, udah gue toggle fullscreen."))
            : (isEn ? "Couldn't toggle fullscreen right now." : "Gagal toggle fullscreen nih."));
    }

    /// <summary>
    /// Opens a URL preferring the connected CoreDeck Browser Extension with `reuseBlank: true`
    /// so blank/newtab tabs are reused and we NEVER spawn 2 duplicate tabs.
    /// Falls back to OS launcher ONLY when extension is offline or user explicitly targets Chrome while Helium is active.
    /// </summary>
    public async Task<(bool Ok, string Summary)> OpenUrlWithReuseAsync(
        string? rawUrl,
        string? browser,
        NaraPinnedContextTracker? pinned,
        CancellationToken ct,
        bool isEn = false)
    {
        var candidate = (rawUrl ?? string.Empty).Trim();
        if (candidate.Equals("yt", StringComparison.OrdinalIgnoreCase) ||
            candidate.Equals("youtube", StringComparison.OrdinalIgnoreCase))
        {
            candidate = "https://www.youtube.com/";
        }
        else if (!candidate.Contains("://", StringComparison.Ordinal) &&
                 Regex.IsMatch(candidate, @"^[a-z0-9][a-z0-9\-]*\.[a-z]{2,}(?:/.*)?$", RegexOptions.IgnoreCase))
        {
            candidate = "https://" + candidate;
        }

        if (!AppLauncherService.TryValidateSafeHttpsUrl(candidate, out var safeUri) || safeUri is null)
        {
            return (false, isEn ? "That URL isn't a valid https:// link." : "Link-nya nggak valid nih, harus https://.");
        }

        var safeUrl = safeUri.AbsoluteUri;
        var explicitChrome = string.Equals(browser?.Trim(), "chrome", StringComparison.OrdinalIgnoreCase);

        if (_browser is { IsConnected: true } && !explicitChrome)
        {
            var (extOk, extData, _) = await _browser.SendCommandAsync(
                "open_url",
                new { url = safeUrl, reuseBlank = true },
                timeoutMs: 4500,
                ct: ct);

            if (extOk)
            {
                var fg = _windows.GetForegroundWindowMeta();
                var appLabel = string.IsNullOrWhiteSpace(fg.AppName) ? "Helium" : fg.AppName;
                var title = extData.HasValue && extData.Value.TryGetProperty("title", out var tEl) && tEl.ValueKind == JsonValueKind.String
                    ? (tEl.GetString() ?? fg.Title)
                    : fg.Title;
                pinned?.Update(fg.Hwnd, appLabel, title, activeUrl: safeUrl);
                _nara?.UpdatePinnedContext(fg with { Title = title }, activeUrl: safeUrl);
                RecordWatchedHistory(safeUrl, title);

                var host = safeUri.Host.Replace("www.", string.Empty, StringComparison.OrdinalIgnoreCase);
                return (true, isEn
                    ? $"Opened {host}."
                    : (IsNeutralPersona ? $"{host} sudah dibuka." : $"Sip, {host} udah gue bukain."));
            }
        }

        var res = AppLauncherService.OpenUrl(safeUrl, browser, isEn: isEn);
        if (res.Ok)
        {
            var fg = _windows.GetForegroundWindowMeta();
            var appLabel = string.IsNullOrWhiteSpace(browser) ? (string.IsNullOrWhiteSpace(fg.AppName) ? "Helium" : fg.AppName) : browser!;
            pinned?.Update(fg.Hwnd, appLabel, fg.Title, activeUrl: safeUrl);
            _nara?.UpdatePinnedContext(fg, activeUrl: safeUrl);
            RecordWatchedHistory(safeUrl, fg.Title);
            var host = safeUri.Host.Replace("www.", string.Empty, StringComparison.OrdinalIgnoreCase);
            return (true, isEn
                ? $"Opened {host}."
                : (IsNeutralPersona ? $"{host} sudah dibuka." : $"Sip, {host} udah gue bukain."));
        }
        return (false, res.Message);
    }

    /// <summary>
    /// Resolves the target tab from a live browser tab list, skipping pinned tabs by default
    /// (e.g. pinned WhatsApp) unless `includePinned == true` or `query` explicitly matches a pinned tab.
    /// Supports fuzzy title/domain matching, 1-based index, and `next`/`prev` cycling. Never asks for a URL.
    /// </summary>
    public static (BrowserTabInfo? Tab, bool EffectiveIncludePinned, string? Error) ResolveSwitchTabTarget(
        IReadOnlyList<BrowserTabInfo> tabs,
        string? query,
        int? oneBasedIndex,
        string? direction,
        bool includePinned = false,
        bool isEn = false,
        bool isNeutral = false)
    {
        if (tabs.Count == 0)
        {
            return (null, includePinned, isEn
                ? "No open browser tabs found right now."
                : (isNeutral ? "Tidak ada tab browser yang terbuka." : "Lagi nggak ada tab browser yang kebuka nih."));
        }

        var orderedAll = tabs.OrderBy(t => t.Index).ToList();
        var eligible = includePinned
            ? orderedAll
            : orderedAll.Where(t => !t.Pinned).ToList();

        var normDir = (direction ?? string.Empty).Trim().ToLowerInvariant();
        if (normDir is "next" or "right" or "kanan" or "selanjutnya" or "berikutnya")
        {
            var pool = eligible.Count > 0 ? eligible : orderedAll;
            var activePos = pool.FindIndex(t => t.Active);
            var target = activePos >= 0 ? pool[(activePos + 1) % pool.Count] : pool[0];
            return (target, includePinned || target.Pinned, null);
        }

        if (normDir is "prev" or "previous" or "left" or "kiri" or "sebelumnya")
        {
            var pool = eligible.Count > 0 ? eligible : orderedAll;
            var activePos = pool.FindIndex(t => t.Active);
            var target = activePos >= 0 ? pool[(activePos - 1 + pool.Count) % pool.Count] : pool[^1];
            return (target, includePinned || target.Pinned, null);
        }

        if (oneBasedIndex.HasValue && oneBasedIndex.Value >= 1)
        {
            var pool = eligible.Count > 0 ? eligible : orderedAll;
            if (oneBasedIndex.Value <= pool.Count)
            {
                var target = pool[oneBasedIndex.Value - 1];
                return (target, includePinned || target.Pinned, null);
            }
            return (null, includePinned, isEn
                ? $"Only {pool.Count} open tab(s) available."
                : (isNeutral ? $"Hanya ada {pool.Count} tab yang terbuka." : $"Cuma ada {pool.Count} tab yang kebuka nih."));
        }

        var q = (query ?? string.Empty).Trim();
        if (!string.IsNullOrWhiteSpace(q))
        {
            // Expand common short aliases so "wa" -> "whatsapp", "yt" -> "youtube", etc.
            var expanded = ExpandTabQueryAlias(q);

            var unpinnedMatch = FindBestMatchingTab(eligible, expanded);
            if (unpinnedMatch is not null)
            {
                return (unpinnedMatch, includePinned, null);
            }

            // Explicitly allow matching a pinned tab ONLY when the user named it in `query`
            var pinnedOnly = orderedAll.Where(t => t.Pinned).ToList();
            var pinnedMatch = FindBestMatchingTab(pinnedOnly, expanded);
            if (pinnedMatch is not null)
            {
                return (pinnedMatch, true, null);
            }

            var previewTitles = string.Join(", ", eligible.Take(4).Select(t => ShortTabLabel(t)));
            return (null, includePinned, isEn
                ? $"Couldn't find an open tab matching \"{q}\".{(string.IsNullOrEmpty(previewTitles) ? "" : $" Open tabs: {previewTitles}.")}"
                : (isNeutral
                    ? $"Tab \"{q}\" tidak ditemukan.{(string.IsNullOrEmpty(previewTitles) ? "" : $" Tab terbuka: {previewTitles}.")}"
                    : $"Tab \"{q}\" nggak ketemu di browser nih.{(string.IsNullOrEmpty(previewTitles) ? "" : $" Yang kebuka sekarang: {previewTitles}.")}"));
        }

        // No query/index/direction -> cycle to next unpinned tab cleanly
        var defaultPool = eligible.Count > 0 ? eligible : orderedAll;
        var curIdx = defaultPool.FindIndex(t => t.Active);
        var nextTab = curIdx >= 0 ? defaultPool[(curIdx + 1) % defaultPool.Count] : defaultPool[0];
        return (nextTab, includePinned || nextTab.Pinned, null);
    }

    private static string ExpandTabQueryAlias(string raw)
    {
        var lower = raw.Trim().ToLowerInvariant();
        return lower switch
        {
            "wa" or "w.a" => "whatsapp",
            "yt" => "youtube",
            "ig" => "instagram",
            "gh" => "github",
            "fb" => "facebook",
            "tt" => "tiktok",
            "dc" => "discord",
            "gpt" => "chatgpt",
            _ => lower
        };
    }

    private static BrowserTabInfo? FindBestMatchingTab(IReadOnlyList<BrowserTabInfo> pool, string queryLower)
    {
        if (pool.Count == 0 || string.IsNullOrWhiteSpace(queryLower)) return null;
        var qTokens = Regex.Split(queryLower, @"[^a-z0-9]+").Where(t => t.Length >= 2).ToArray();

        BrowserTabInfo? best = null;
        double bestScore = 0;

        foreach (var tab in pool)
        {
            var titleLower = (tab.Title ?? string.Empty).ToLowerInvariant();
            var urlLower = (tab.Url ?? string.Empty).ToLowerInvariant();
            string hostLower = string.Empty;
            if (Uri.TryCreate(tab.Url, UriKind.Absolute, out var uri))
            {
                hostLower = uri.Host.ToLowerInvariant().Replace("www.", string.Empty, StringComparison.Ordinal);
            }

            double score = 0;
            if (titleLower == queryLower || hostLower == queryLower)
            {
                score = 100;
            }
            else if (!string.IsNullOrEmpty(hostLower) && (hostLower.Contains(queryLower, StringComparison.Ordinal) || queryLower.Contains(hostLower, StringComparison.Ordinal)))
            {
                score = 90;
            }
            else if (titleLower.Contains(queryLower, StringComparison.Ordinal))
            {
                score = 84;
            }
            else if (urlLower.Contains(queryLower, StringComparison.Ordinal))
            {
                score = 76;
            }
            else if (qTokens.Length > 0)
            {
                var hay = $"{titleLower} {hostLower} {urlLower}";
                int hits = qTokens.Count(tok => hay.Contains(tok, StringComparison.Ordinal));
                if (hits > 0)
                {
                    score = 50.0 + ((double)hits / qTokens.Length) * 35.0;
                }
            }

            if (score > bestScore)
            {
                bestScore = score;
                best = tab;
            }
        }

        return bestScore >= 60.0 ? best : null;
    }

    private static string ShortTabLabel(BrowserTabInfo tab)
    {
        var label = !string.IsNullOrWhiteSpace(tab.Title) ? tab.Title.Trim() : tab.Url;
        return label.Length > 36 ? label[..33] + "..." : label;
    }

    private async Task<(bool Ok, string Summary)> ExecuteSwitchTabAsync(
        JsonElement? args,
        NaraPinnedContextTracker pinned,
        CancellationToken ct,
        bool isEn)
    {
        var query = GetStr(args, "query") ?? GetStr(args, "title") ?? GetStr(args, "target");
        var index = GetInt(args, "index");
        var direction = GetStr(args, "direction");
        var includePinned = GetBool(args, "includePinned") ?? false;

        if (_browser is null || !_browser.IsConnected)
        {
            var dirLower = (direction ?? string.Empty).Trim().ToLowerInvariant();
            if (dirLower is "next" or "right" or "kanan" or "selanjutnya" or "berikutnya")
            {
                var okNext = _input.SendKeyCombo(new[] { "CTRL", "TAB" });
                return (okNext, okNext
                    ? (isEn ? "Switched to the next tab." : "Sip, udah pindah ke tab selanjutnya.")
                    : (isEn ? "Couldn't switch tabs." : "Gagal pindah tab nih."));
            }
            if (dirLower is "prev" or "previous" or "left" or "kiri" or "sebelumnya")
            {
                var okPrev = _input.SendKeyCombo(new[] { "CTRL", "SHIFT", "TAB" });
                return (okPrev, okPrev
                    ? (isEn ? "Switched to the previous tab." : "Sip, udah pindah ke tab sebelumnya.")
                    : (isEn ? "Couldn't switch tabs." : "Gagal pindah tab nih."));
            }
            return (false, isEn
                ? "Browser extension is offline, so I can't read your open tabs right now."
                : "Extension browser lagi offline nih, jadi gue belum bisa cek daftar tab lo.");
        }

        // Always query live tabs from CoreDeck extension first!
        var (listOk, listData, listErr) = await _browser.SendCommandAsync("list_tabs", null, 3000, ct);
        var liveTabs = new List<BrowserTabInfo>();
        if (listOk && listData.HasValue &&
            listData.Value.TryGetProperty("tabs", out var tabsEl) &&
            tabsEl.ValueKind == JsonValueKind.Array)
        {
            int fallbackIdx = 0;
            foreach (var t in tabsEl.EnumerateArray())
            {
                if (t.ValueKind != JsonValueKind.Object) continue;
                var id = GetInt(t, "id") ?? 0;
                if (id <= 0) continue;
                var idx = GetInt(t, "index") ?? fallbackIdx;
                var title = GetStr(t, "title") ?? string.Empty;
                var url = GetStr(t, "url") ?? string.Empty;
                var active = GetBool(t, "active") ?? false;
                var isPinned = GetBool(t, "pinned") ?? false;
                var audible = GetBool(t, "audible") ?? false;
                liveTabs.Add(new BrowserTabInfo(id, idx, title, url, active, isPinned, audible));
                fallbackIdx++;
            }
        }
        else if (!listOk)
        {
            return (false, listErr ?? (isEn ? "Couldn't read open browser tabs." : "Gagal baca daftar tab browser nih."));
        }

        var (targetTab, effectiveIncludePinned, resolveErr) = ResolveSwitchTabTarget(
            liveTabs,
            query,
            index,
            direction,
            includePinned,
            isEn,
            IsNeutralPersona);

        if (targetTab is null)
        {
            return (false, resolveErr ?? (isEn ? "Couldn't find that tab." : "Tab-nya nggak ketemu nih."));
        }

        var (swOk, _, swErr) = await _browser.SendCommandAsync(
            "switch_tab",
            new
            {
                tabId = targetTab.Id,
                query = string.IsNullOrWhiteSpace(query) ? null : query.Trim(),
                index,
                direction = string.IsNullOrWhiteSpace(direction) ? null : direction.Trim().ToLowerInvariant(),
                includePinned = effectiveIncludePinned
            },
            3000,
            ct);

        if (!swOk)
        {
            return (false, swErr ?? (isEn ? "Failed to switch tab." : "Gagal pindah tab nih."));
        }

        var fg = _windows.GetForegroundWindowMeta();
        var cleanTitle = ShortTabLabel(targetTab);
        pinned.Update(fg.Hwnd, string.IsNullOrWhiteSpace(fg.AppName) ? "Helium" : fg.AppName, targetTab.Title, activeUrl: targetTab.Url);
        _nara?.UpdatePinnedContext(fg with { Title = targetTab.Title }, activeUrl: targetTab.Url);

        return (true, isEn
            ? $"Switched to {cleanTitle}."
            : (IsNeutralPersona ? $"Berpindah ke tab {cleanTitle}." : $"Sip, udah gue pindahin ke tab {cleanTitle}."));
    }

    private async Task<(bool Ok, string Summary)> ExecuteUniversalBrowserToolAsync(
        string toolName,
        JsonElement? args,
        NaraPinnedContextTracker pinned,
        CancellationToken ct,
        bool isEn)
    {
        var fg = _windows.GetForegroundWindowMeta();

        // Fast-path fullscreen directly through ExecuteFullscreenFastPathAsync (exact button -> F key -> OS double-click at player center, NEVER Vision!)
        if (toolName == "player_control")
        {
            var rawAct = (GetStr(args, "action") ?? "toggle_play").Trim().ToLowerInvariant();
            if (rawAct is "fullscreen" or "toggle_fullscreen" or "exit_fullscreen")
            {
                return await ExecuteFullscreenFastPathAsync(ct, isEn);
            }

            // Even if extension is offline or foreground is a desktop media player, handle common keys immediately!
            if (_browser is null || !_browser.IsConnected || (fg.Hwnd != 0 && !IsBrowserWindow(fg)))
            {
                var fallbackKey = rawAct switch
                {
                    "play" or "pause" or "toggle_play" or "resume" => "SPACE",
                    "mute" or "unmute" or "toggle_mute" => "M",
                    "skip_forward" or "seek_forward" or "forward" => "RIGHT",
                    "skip_backward" or "seek_backward" or "backward" or "rewind" => "LEFT",
                    _ => null
                };
                if (fallbackKey is not null && _input.SendKeyCombo(new[] { fallbackKey }))
                {
                    return (true, isEn ? $"Sent player control ({rawAct})." : "Sip, player-nya udah gue atur.");
                }
            }
        }
        else if (toolName == "click_element")
        {
            var rawQuery = GetStr(args, "query") ?? GetStr(args, "text");
            if (IsFullscreenTargetLabel(rawQuery))
            {
                return await ExecuteFullscreenFastPathAsync(ct, isEn);
            }
        }

        if (fg.Hwnd != 0 && !IsBrowserWindow(fg))
        {
            return (false, isEn
                ? $"Active window is {fg.AppName}, not a browser."
                : $"Yang lagi kebuka {fg.AppName}, bukan browser.");
        }

        if (_browser is null || !_browser.IsConnected)
        {
            return (false, isEn
                ? "Browser extension is offline right now."
                : "Extension browser lagi offline nih.");
        }

        object? payload = toolName switch
        {
            "click_video" => new { index = GetInt(args, "index"), clickRef = GetStr(args, "clickRef") },
            "click_element" => new
            {
                query = GetStr(args, "query") ?? GetStr(args, "text") ?? string.Empty,
                text = GetStr(args, "text") ?? GetStr(args, "query") ?? string.Empty,
                clickRef = GetStr(args, "clickRef")
            },
            "search_on_page" => new { query = GetStr(args, "query") ?? string.Empty },
            "scroll_container" => new
            {
                query = GetStr(args, "query") ?? string.Empty,
                direction = GetStr(args, "direction") ?? "down",
                amount = GetInt(args, "amount")
            },
            "player_control" => new
            {
                action = GetStr(args, "action") ?? "toggle_play",
                percent = GetInt(args, "percent"),
                deltaSeconds = GetInt(args, "deltaSeconds")
            },
            _ => null
        };

        var isFastMediaTool = toolName is "player_control" or "skip_ad" or "click_element";
        var cmdTimeoutMs = isFastMediaTool ? 2800 : 7500;
        var (ok, data, err) = await _browser.SendCommandAsync(toolName, payload, cmdTimeoutMs, ct);
        if (!ok)
        {
            // Instant same-turn auto-fallback for player_control / skip_ad / click_element
            // (e.g., cross-origin iframe timeout or blocked DOM play) -> NEVER stall 11s and fail!
            if (toolName == "player_control")
            {
                var action = (GetStr(args, "action") ?? "toggle_play").Trim().ToLowerInvariant();
                if (action is "play" or "pause" or "toggle_play" or "resume")
                {
                    var cached = _nara?.TryMatchCachedScanElement("Play", 0, fg)
                                 ?? _nara?.TryMatchCachedScanElement("Video", 0, fg);
                    if (cached is { Found: true } && _touch is not null)
                    {
                        AppendLiveLog($"[fallback] VISION_FALLBACK tool=player_control action={action} via=scan_cache x={cached.X:0.00} y={cached.Y:0.00}");
                        _touch.InjectTouch(0, "tap", cached.X, cached.Y);
                        return (true, isEn ? "Toggled playback on the player." : "Udah gue klik player-nya ya.");
                    }
                    if (_touch is not null)
                    {
                        AppendLiveLog($"[fallback] VISION_FALLBACK tool=player_control action={action} via=center_tap");
                        _touch.InjectTouch(0, "tap", 0.50, 0.48);
                        return (true, isEn ? "Clicked the center of the player." : "Udah gue klik tengah player-nya.");
                    }
                    if (_input.SendKeyCombo(new[] { "SPACE" }))
                    {
                        AppendLiveLog($"[fallback] VISION_FALLBACK tool=player_control action={action} via=space_key");
                        return (true, isEn ? "Pressed Space to toggle playback." : "Udah gue pencet Space buat play/pause.");
                    }
                }
                else if (action is "fullscreen" or "toggle_fullscreen")
                {
                    if (_input.SendKeyCombo(new[] { "F" }))
                    {
                        return (true, isEn ? "Toggled fullscreen." : "Udah gue toggle fullscreen.");
                    }
                }
                else if (action is "mute" or "unmute" or "toggle_mute")
                {
                    if (_input.SendKeyCombo(new[] { "M" }))
                    {
                        return (true, isEn ? "Toggled mute." : "Udah gue toggle mute.");
                    }
                }
                else if (action is "skip_forward" or "seek_forward" or "forward")
                {
                    if (_input.SendKeyCombo(new[] { "RIGHT" }))
                    {
                        return (true, isEn ? "Skipped forward." : "Udah gue majuin videonya.");
                    }
                }
                else if (action is "skip_backward" or "seek_backward" or "backward" or "rewind")
                {
                    if (_input.SendKeyCombo(new[] { "LEFT" }))
                    {
                        return (true, isEn ? "Rewound playback." : "Udah gue mundurin videonya.");
                    }
                }
            }
            else if (toolName == "click_element")
            {
                var query = GetStr(args, "query") ?? GetStr(args, "text") ?? string.Empty;
                if (!string.IsNullOrWhiteSpace(query))
                {
                    var cached = _nara?.TryMatchCachedScanElement(query, 0, fg);
                    if (cached is { Found: true } && _touch is not null)
                    {
                        _touch.InjectTouch(0, "tap", cached.X, cached.Y);
                        return (true, isEn ? $"Clicked {query} on screen." : $"Udah gue klik {query}.");
                    }
                }
            }

            var errMsg = err ?? (isEn ? "Browser action couldn't run." : "Aksi di browser gagal jalan.");
            return (false, errMsg);
        }

        if (data.HasValue)
        {
            var root = data.Value;
            var pageUrl = root.TryGetProperty("url", out var uEl) && uEl.ValueKind == JsonValueKind.String ? uEl.GetString() : null;
            var pageTitle = root.TryGetProperty("title", out var tEl) && tEl.ValueKind == JsonValueKind.String ? tEl.GetString() : null;
            if (!string.IsNullOrWhiteSpace(pageUrl) || !string.IsNullOrWhiteSpace(pageTitle))
            {
                var effTitle = !string.IsNullOrWhiteSpace(pageTitle) ? pageTitle! : fg.Title;
                pinned.Update(fg.Hwnd, fg.AppName, effTitle, activeUrl: pageUrl);
                _nara?.UpdatePinnedContext(fg with { Title = effTitle }, activeUrl: pageUrl);
                if (!string.IsNullOrWhiteSpace(pageUrl))
                {
                    RecordWatchedHistory(pageUrl, effTitle);
                }
            }

            // Omni-Eye Auto-Escalate #1: 4-layer universal player_control fallback
            // - Layer 1/3 trusted OS click when extension found an exact video/iframe rect
            // - Layer 4 same-turn Vision click fallback when DOM found no real player/Play button
            if (toolName == "player_control" && _touch is not null)
            {
                var requestedAction = (GetStr(args, "action") ?? "toggle_play").Trim().ToLowerInvariant();
                var needsTrusted = root.TryGetProperty("needsTrustedClick", out var ntc) && ntc.ValueKind == JsonValueKind.True;
                var needsVision = ShouldEscalatePlayerControlToVision(requestedAction, root);

                double? nx = null, ny = null;
                if (root.TryGetProperty("rect", out var rectEl) && rectEl.ValueKind == JsonValueKind.Object)
                {
                    nx = GetDouble(rectEl, "nx");
                    ny = GetDouble(rectEl, "ny");
                }

                if (needsTrusted && !needsVision && nx.HasValue && ny.HasValue)
                {
                    _touch.InjectTouch(0, "tap", nx.Value, ny.Value);
                    return (true, isEn ? "Clicked play directly on the player." : "Udah gue klik Play-nya ya.");
                }

                if (needsVision || (needsTrusted && (!nx.HasValue || !ny.HasValue)))
                {
                    if (_nara is not null)
                    {
                        AppendLiveLog($"[fallback] LAYER4_VISION tool=player_control action={requestedAction}");
                        var vis = await _nara.ClickOnScreenAsync("Play button", 0, _screenshot, fg, _touch, ct);
                        if (vis.Ok && vis.Found)
                        {
                            return (true, isEn ? "Clicked Play via Vision." : "Udah gue klik tombol Play-nya.");
                        }
                    }
                    if (nx.HasValue && ny.HasValue)
                    {
                        _touch.InjectTouch(0, "tap", nx.Value, ny.Value);
                        return (true, isEn ? "Clicked play directly on the player." : "Udah gue klik Play-nya ya.");
                    }
                    _touch.InjectTouch(0, "tap", 0.50, 0.48);
                    return (true, isEn ? "Clicked the center of the player." : "Udah gue klik tengah player-nya.");
                }
            }

            // Omni-Eye Auto-Escalate #2: scroll_container transform/drag-only carousel -> instant SendInput drag_mouse!
            if (toolName == "scroll_container" &&
                root.TryGetProperty("needsDrag", out var nd) &&
                nd.ValueKind == JsonValueKind.True &&
                root.TryGetProperty("drag", out var dragEl) &&
                dragEl.ValueKind == JsonValueKind.Object &&
                _touch is not null)
            {
                var sx = GetDouble(dragEl, "startX");
                var sy = GetDouble(dragEl, "startY");
                var ex = GetDouble(dragEl, "endX");
                var ey = GetDouble(dragEl, "endY");
                if (sx.HasValue && sy.HasValue && ex.HasValue && ey.HasValue)
                {
                    await _touch.DragNormalizedAsync(0, sx.Value, sy.Value, ex.Value, ey.Value, 260, ct);
                    var lbl = GetStr(root, "containerLabel") ?? "carousel";
                    return (true, isEn ? $"Slid {lbl}." : $"Udah gue geser {lbl}.");
                }
            }

            // For action tools (player_control, click_element, click_video, search_on_page, scroll_container),
            // return a clean human summary instead of raw JSON so raw JSON never leaks!
            if (toolName is "player_control" or "click_element" or "click_video" or "search_on_page" or "scroll_container")
            {
                return (true, NaraAssistantService.SanitizeUserFacingOutput(
                    root.GetRawText(),
                    isEn: isEn,
                    toolName: toolName,
                    ok: true,
                    personaTone: CurrentPersonaTone));
            }

            return (true, root.GetRawText());
        }

        return (true, isEn ? "Done." : "Sip, beres.");
    }

    /// <summary>
    /// Layer 4 universal play escalation: returns true when extension DOM layers 1-3 did not find
    /// a real player or Play button for a play intent so Nara immediately escalates to Vision in the same turn.
    /// </summary>
    public static bool ShouldEscalatePlayerControlToVision(string? action, JsonElement extensionResult)
    {
        var act = (action ?? string.Empty).Trim().ToLowerInvariant();
        if (act is not ("play" or "resume" or "toggle_play" or "play_pause"))
        {
            return false;
        }
        if (extensionResult.ValueKind != JsonValueKind.Object)
        {
            return false;
        }
        if (extensionResult.TryGetProperty("acted", out var actedEl) && actedEl.ValueKind == JsonValueKind.True)
        {
            return false;
        }
        if (extensionResult.TryGetProperty("needsVisionFallback", out var nvEl) && nvEl.ValueKind == JsonValueKind.True)
        {
            return true;
        }
        if (extensionResult.TryGetProperty("adCountdown", out _))
        {
            return false;
        }
        var kind = extensionResult.TryGetProperty("kind", out var kEl) && kEl.ValueKind == JsonValueKind.String
            ? kEl.GetString()
            : null;
        // Exact video/iframe rect already found -> direct trusted OS tap first, not Vision
        if (string.Equals(kind, "video", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(kind, "iframe", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }
        return true;
    }

    private static List<object> SearchSafeUserFiles(string query, int maxResults = 20)
    {
        var results = new List<object>();
        var roots = new[]
        {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads"),
            Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
            Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments),
            Environment.GetFolderPath(Environment.SpecialFolder.MyPictures),
            Environment.GetFolderPath(Environment.SpecialFolder.MyVideos),
            Environment.GetFolderPath(Environment.SpecialFolder.MyMusic)
        };

        var needle = query.Trim();
        foreach (var root in roots)
        {
            if (results.Count >= maxResults) break;
            if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root)) continue;
            try
            {
                foreach (var file in Directory.EnumerateFiles(root, "*", new EnumerationOptions
                {
                    RecurseSubdirectories = true,
                    MaxRecursionDepth = 2,
                    IgnoreInaccessible = true
                }))
                {
                    if (results.Count >= maxResults) break;
                    var name = Path.GetFileName(file);
                    if (name.Contains(needle, StringComparison.OrdinalIgnoreCase))
                    {
                        results.Add(new { name, path = file });
                    }
                }
            }
            catch { }
        }
        return results;
    }

    private async Task EmitDeckActionAsync(object payload)
    {
        if (!_activeLiveEmitters.IsEmpty)
        {
            foreach (var kv in _activeLiveEmitters)
            {
                try { await kv.Value(payload); } catch { }
            }
        }
        if (_bridgeBroadcastControl is not null)
        {
            try { await _bridgeBroadcastControl(payload); } catch { }
        }
    }

    private async Task<(bool Ok, string Summary)> ExecuteCloseTabsAsync(JsonElement? args, CancellationToken ct, bool isEn = false)
    {
        var indices = ParseIndexList(args);
        var query = GetStr(args, "query") ?? GetStr(args, "titleMatch");
        var allowPinned = GetBool(args, "allowPinned");
        var closeAll = GetBool(args, "closeAll") == true;
        var hasSpecificTarget = indices.Count > 0 || !string.IsNullOrWhiteSpace(query);

        // ALWAYS use Browser Extension chrome.tabs.query + tabId when connected (NEVER Ctrl+W!)
        if (_browser is { IsConnected: true })
        {
            object payload = new
            {
                indices = indices.Count > 0 ? indices : null,
                query = string.IsNullOrWhiteSpace(query) ? null : query.Trim(),
                allowPinned = allowPinned ?? (!string.IsNullOrWhiteSpace(query)),
                closeAll
            };
            var (ok, data, err) = await _browser.SendCommandAsync("close_tabs", payload, 9500, ct);
            var msg = data?.TryGetProperty("message", out var mEl) == true ? mEl.GetString() : null;
            if (isEn)
            {
                return (ok, ok ? "Closed browser tab(s)." : (err ?? "Failed to close browser tab(s)."));
            }
            return (ok, msg ?? err ?? (ok ? "Tab browser ditutup." : "Gagal menutup tab browser."));
        }

        // Fallback to Ctrl+W ONLY when extension is offline and no multi-index/query was requested
        if (hasSpecificTarget)
        {
            return (false, isEn
                ? "Browser Extension is offline so specific tabs cannot be closed. Make sure the CoreDeck extension is active."
                : "Browser Extension sedang offline sehingga tidak bisa menutup tab spesifik. Pastikan extension CoreDeck aktif di Helium/Chrome.");
        }

        var sent = _input.SendCloseTab();
        return (sent, sent
            ? (isEn ? "Closed active tab (Ctrl+W, extension offline)." : "Tab aktif ditutup (Ctrl+W, extension offline).")
            : (isEn ? "Failed to close tab." : "Gagal menutup tab."));
    }

    private static List<int> ParseIndexList(JsonElement? args)
    {
        var result = new List<int>();
        if (!args.HasValue || args.Value.ValueKind != JsonValueKind.Object) return result;

        if (args.Value.TryGetProperty("indices", out var indicesEl))
        {
            if (indicesEl.ValueKind == JsonValueKind.Array)
            {
                foreach (var item in indicesEl.EnumerateArray())
                {
                    if (item.ValueKind == JsonValueKind.Number && item.TryGetInt32(out var n) && n >= 1)
                        result.Add(n);
                    else if (item.ValueKind == JsonValueKind.String && int.TryParse(item.GetString()?.Trim(), out var sn) && sn >= 1)
                        result.Add(sn);
                }
            }
            else if (indicesEl.ValueKind == JsonValueKind.String)
            {
                foreach (var part in (indicesEl.GetString() ?? "").Split(new[] { ',', ' ', ';' }, StringSplitOptions.RemoveEmptyEntries))
                {
                    if (int.TryParse(part.Trim(), out var pn) && pn >= 1) result.Add(pn);
                }
            }
        }

        var single = GetInt(args, "index");
        if (single.HasValue && single.Value >= 1 && !result.Contains(single.Value))
        {
            result.Add(single.Value);
        }

        return result.Distinct().OrderBy(x => x).ToList();
    }

    /// <summary>
    /// Computes the next auto-scroll speed for Bug #7:
    /// "slower" halves current speed down to MinAutoScrollSpeed (15 px/s);
    /// "faster" boosts current speed up to MaxAutoScrollSpeed (600 px/s).
    /// </summary>
    public static int ComputeAdjustedAutoScrollSpeed(int currentSpeed, string? adjustment, int? explicitSpeed)
    {
        var cur = Math.Clamp(currentSpeed <= 0 ? DefaultAutoScrollSpeed : currentSpeed, MinAutoScrollSpeed, MaxAutoScrollSpeed);
        var adj = (adjustment ?? string.Empty).Trim().ToLowerInvariant();
        if (adj is "slower" or "slow" or "decrease" or "pelan" or "lambat")
        {
            return Math.Max(MinAutoScrollSpeed, (int)Math.Round(cur * 0.5));
        }
        if (adj is "faster" or "fast" or "increase" or "cepat")
        {
            return Math.Min(MaxAutoScrollSpeed, Math.Max(cur + 40, (int)Math.Round(cur * 1.6)));
        }
        if (explicitSpeed.HasValue)
        {
            return Math.Clamp(explicitSpeed.Value, MinAutoScrollSpeed, MaxAutoScrollSpeed);
        }
        return cur;
    }

    public async Task<(bool Ok, bool Active, string Message)> ControlAutoScrollAsync(
        string? rawDirection,
        int? rawSpeed,
        CancellationToken ct = default,
        string? rawAdjustment = null,
        bool isEn = false)
    {
        var dirToken = (rawDirection ?? string.Empty).Trim().ToLowerInvariant();
        var adjToken = (rawAdjustment ?? string.Empty).Trim().ToLowerInvariant();

        string prevDir;
        int prevSpeed;
        lock (_autoScrollGate)
        {
            prevDir = string.IsNullOrWhiteSpace(_autoScrollDirection) ? "down" : _autoScrollDirection;
            prevSpeed = _autoScrollSpeed <= 0 ? DefaultAutoScrollSpeed : _autoScrollSpeed;
        }

        // Allow "slower"/"faster" in direction field too so voice commands work seamlessly
        string dir;
        if (dirToken is "slower" or "slow" or "decrease" or "pelan" or "lambat")
        {
            adjToken = "slower";
            dir = prevDir is "up" or "down" ? prevDir : "down";
        }
        else if (dirToken is "faster" or "fast" or "increase" or "cepat")
        {
            adjToken = "faster";
            dir = prevDir is "up" or "down" ? prevDir : "down";
        }
        else if (string.IsNullOrEmpty(dirToken))
        {
            dir = !string.IsNullOrEmpty(adjToken) ? (prevDir is "up" or "down" ? prevDir : "down") : "stop";
        }
        else
        {
            dir = dirToken;
        }

        if (dir is not ("down" or "up" or "stop"))
        {
            return (false, IsAutoScrollActive, isEn
                ? "Auto-scroll direction must be 'down', 'up', 'stop', 'slower', or 'faster'."
                : "Arah auto-scroll harus 'down', 'up', 'stop', 'slower', atau 'faster'.");
        }

        var speed = ComputeAdjustedAutoScrollSpeed(prevSpeed, adjToken, rawSpeed);

        // Stop any existing local auto-scroll timer first
        CancellationTokenSource? prevCts;
        bool prevViaBrowser;
        lock (_autoScrollGate)
        {
            prevCts = _autoScrollCts;
            _autoScrollCts = null;
            prevViaBrowser = _autoScrollViaBrowser;
            _autoScrollViaBrowser = false;
            _autoScrollActive = false;
        }
        try { prevCts?.Cancel(); } catch { }
        prevCts?.Dispose();

        if (dir == "stop")
        {
            if ((prevViaBrowser || _browser is { IsConnected: true }) && _browser is { IsConnected: true })
            {
                await _browser.SendCommandAsync("auto_scroll", new { direction = "stop" }, 4500, ct);
            }
            await EmitLiveActivityAsync(active: false, id: "auto_scroll", label: isEn ? "Auto-scroll stopped" : "Auto-scroll berhenti", canStop: true);
            return (true, false, isEn ? "Auto-scroll stopped." : "Auto-scroll dihentikan.");
        }

        lock (_autoScrollGate)
        {
            _autoScrollDirection = dir;
            _autoScrollSpeed = speed;
        }

        var dirLabel = isEn ? dir : (dir == "up" ? "naik" : "turun");
        var fg = _windows.GetForegroundWindowMeta();

        // 1. Prefer silky browser requestAnimationFrame loop when foreground is a browser & extension connected (0 tokens!)
        if (_browser is { IsConnected: true } && (fg.Hwnd == 0 || IsBrowserWindow(fg)))
        {
            var (ok, data, err) = await _browser.SendCommandAsync("auto_scroll", new
            {
                direction = dir,
                speed,
                adjustment = string.IsNullOrEmpty(adjToken) ? null : adjToken
            }, 6000, ct);

            if (ok)
            {
                lock (_autoScrollGate)
                {
                    _autoScrollViaBrowser = true;
                    _autoScrollActive = true;
                }
                var label = $"Auto-scroll {dirLabel} ({speed} px/s)";
                await EmitLiveActivityAsync(active: true, id: "auto_scroll", label: label, canStop: true);
                var msg = data?.TryGetProperty("message", out var mEl) == true ? mEl.GetString() : null;
                return (true, true, isEn ? $"{label} active." : (msg ?? $"{label} aktif di browser."));
            }
            AppendLiveLog($"AUTO_SCROLL browser_fallback err={err}");
        }

        // 2. Smooth low-CPU local Win32 timer for desktop apps or when extension is offline
        var cts = new CancellationTokenSource();
        lock (_autoScrollGate)
        {
            _autoScrollCts = cts;
            _autoScrollViaBrowser = false;
            _autoScrollActive = true;
        }

        var sign = dir == "up" ? 1.0 : -1.0;
        _ = Task.Run(async () =>
        {
            using var timer = new PeriodicTimer(TimeSpan.FromMilliseconds(50));
            double carry = 0;
            // Smooth continuous motion at 20Hz; scales linearly down to 15 px/s
            double unitsPerTick = speed * 1.0 * 0.05;
            try
            {
                while (await timer.WaitForNextTickAsync(cts.Token))
                {
                    carry += sign * unitsPerTick;
                    int delta = carry >= 0 ? (int)Math.Floor(carry) : (int)Math.Ceiling(carry);
                    if (delta != 0)
                    {
                        carry -= delta;
                        _input.MouseScroll(delta, 0);
                        _nara?.NotifyScrollActivity(Math.Abs(delta));
                    }
                }
            }
            catch (OperationCanceledException) { }
            catch { }
        }, cts.Token);

        var desktopLabel = $"Auto-scroll {dirLabel} ({speed} px/s)";
        await EmitLiveActivityAsync(active: true, id: "auto_scroll", label: desktopLabel, canStop: true);
        return (true, true, isEn ? $"{desktopLabel} active." : $"{desktopLabel} aktif.");
    }

    public void StopAutoScrollSync()
    {
        CancellationTokenSource? prevCts;
        lock (_autoScrollGate)
        {
            prevCts = _autoScrollCts;
            _autoScrollCts = null;
            _autoScrollViaBrowser = false;
            _autoScrollActive = false;
        }
        try { prevCts?.Cancel(); } catch { }
        prevCts?.Dispose();
    }

    private async Task EmitLiveActivityAsync(bool active, string id, string label, bool canStop)
    {
        if (_activeLiveEmitters.IsEmpty) return;
        var payload = new
        {
            type = "live_activity",
            active,
            id,
            label,
            canStop
        };
        foreach (var kv in _activeLiveEmitters)
        {
            try { await kv.Value(payload); } catch { }
        }
    }

    public string BuildCapabilitiesManifestJson()
    {
        var cfg = _nara?.GetPublicConfig();
        var asmVer = typeof(NaraLiveProxyService).Assembly.GetName().Version;
        var version = asmVer is not null ? $"{asmVer.Major}.{asmVer.Minor}.{asmVer.Build}" : LocalApiHost.AgentVersion;
        var manifest = new
        {
            app = "CoreDeck Agent",
            version,
            assistant = "Nara",
            languages = new[] { "id-ID", "en-US" },
            browserExtensionConnected = _browser?.IsConnected == true,
            autoScrollActive = IsAutoScrollActive,
            autoScrollSpeed = CurrentAutoScrollSpeed,
            providers = new
            {
                routingMode = cfg?.RoutingMode ?? "smart_hybrid",
                preferredProvider = cfg?.PreferredProvider ?? "auto",
                autoFallback = cfg?.AutoFallback ?? true,
                gemini = cfg?.GeminiConfigured ?? IsConfigured,
                geminiModel = cfg?.GeminiModel ?? NaraAssistantService.GeminiPrimaryModel,
                geminiLiveModel = cfg?.GeminiLiveModel ?? NaraAssistantService.GeminiLivePrimaryModel,
                openRouter = cfg?.OpenRouterConfigured ?? false,
                openRouterModel = cfg?.OpenRouterModel ?? NaraAssistantService.OpenRouterPrimaryModel,
                groq = cfg?.GroqConfigured ?? false,
                groqModel = cfg?.GroqModel ?? NaraAssistantService.GroqDefaultModel
            },
            capabilities = NaraToolRegistry.BuildCapabilityGroups(),
            primaryMusicApp = "Refryt (refryt.exe)",
            musicRoutingRule = "Refryt (refryt.exe) is the user's PRIMARY music app. Route music-app requests ('open my music app', 'buka aplikasi musik gue', 'play song outside browser', 'puter lagu di luar browser', 'putar lagu di refryt', 'lagu apa yang lagi diputer di refryt') strictly to refryt_control / refryt_get_state (SMTC + per-app WASAPI scoped to refryt.exe) — NEVER hijack browser tabs and NEVER send global MEDIA_* keys.",
            universalBrowserRules = new
            {
                playRule = "Universal 4-layer play: (1) visible <video> or player iframe (never hidden/tiny <audio> when no <video> is visible) -> (2) prominent Play/Watch/Tonton/Mulai CTA -> (3) geometric Play icon/overlay (cursor: pointer, >=32px) in center/hero viewport even without text/aria-label -> (4) same-turn Vision click fallback (needsVisionFallback).",
                fullscreenRule = "Universal fullscreen cascade: (1) exact <button>/[role=\"button\"] fullscreen control (never wrapper bars with innerText > 30 chars) -> (2) F key -> (3) trusted OS SendInput double-click at center of video/player to pierce cross-origin iframes and gesture locks."
            },
            notes = "Universal site-agnostic browser controls (4-layer Play + exact-button/F/OS-double-click Fullscreen), precision multi-tab switching/closing skipping pinned tabs, bookmark_video, type_text, full Deck controls (set_audio_output, toggle_phone_mic, set_volume, mute, toggle_gaming_mode, switch_display, run_deck_shortcut, list_deck_shortcuts), safe dynamic open_app, and deterministic hotkeys (press_key)."
        };
        return JsonSerializer.Serialize(manifest);
    }

    public async Task<(bool Ok, string Summary)> ExecuteMemoryAsync(NaraMemoryRecord mem, CancellationToken ct)
    {
        try
        {
            _dbStore?.IncrementNaraMemoryUse(mem.Id);
            var type = (mem.ActionType ?? "instruction").Trim().ToLowerInvariant();
            var payload = (mem.ActionPayload ?? string.Empty).Trim();
            if (string.IsNullOrWhiteSpace(payload))
            {
                return (false, "Payload memory kosong.");
            }

            switch (type)
            {
                case "hotkey":
                case "press_key":
                {
                    var tokens = payload
                        .Split(new[] { '+', ',', ' ' }, StringSplitOptions.RemoveEmptyEntries)
                        .Select(t => t.Trim().ToUpperInvariant())
                        .ToList();
                    var ok = _input.SendKeyCombo(tokens);
                    return (ok, ok ? $"Menjalankan {mem.TriggerPhrase} ({string.Join("+", tokens)})." : "Hotkey gagal dijalankan.");
                }
                case "open_app":
                {
                    var res = AppLauncherService.ExecuteAppAction(payload, "open", _windows);
                    return (res.Ok, res.Message);
                }
                case "open_url":
                {
                    var res = AppLauncherService.OpenUrl(payload, null);
                    return (res.Ok, res.Message);
                }
                case "window_action":
                {
                    var parts = payload.Split(':', 2);
                    var act = parts[0].Trim();
                    var app = parts.Length > 1 ? parts[1].Trim() : null;
                    return _windows.ExecuteWindowAction(act, app);
                }
                case "close_tab":
                {
                    return await ExecuteCloseTabsAsync(null, ct);
                }
                case "macro":
                {
                    // Multi-step semicolon-separated macro: e.g. "open_app:helium; open_url:https://youtube.com; hotkey:F11"
                    var steps = payload.Split(';', StringSplitOptions.RemoveEmptyEntries);
                    var msgs = new List<string>();
                    foreach (var rawStep in steps)
                    {
                        var kv = rawStep.Trim().Split(':', 2);
                        if (kv.Length == 2)
                        {
                            var stepMem = mem with { ActionType = kv[0].Trim(), ActionPayload = kv[1].Trim() };
                            var (_, sMsg) = await ExecuteMemoryAsync(stepMem, ct);
                            msgs.Add(sMsg);
                            await Task.Delay(260, ct);
                        }
                    }
                    return (true, msgs.Count > 0 ? string.Join(" · ", msgs) : $"Macro {mem.TriggerPhrase} dijalankan.");
                }
                default:
                    // Plain instruction/URL/hotkey smart inference
                    if (payload.StartsWith("https://", StringComparison.OrdinalIgnoreCase) ||
                        payload.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
                    {
                        var res = AppLauncherService.OpenUrl(payload, null);
                        return (res.Ok, res.Message);
                    }
                    var guessedTokens = payload
                        .Split(new[] { '+', ',' }, StringSplitOptions.RemoveEmptyEntries)
                        .Select(t => t.Trim().ToUpperInvariant())
                        .ToList();
                    if (guessedTokens.Count > 0 && guessedTokens.All(t => InputService.TryResolveVirtualKey(t, out _)))
                    {
                        var ok = _input.SendKeyCombo(guessedTokens);
                        return (ok, ok ? $"Tombol {string.Join("+", guessedTokens)} ditekan." : "Gagal menekan tombol.");
                    }
                    return (true, $"Memory \"{mem.TriggerPhrase}\" aktif: {payload}");
            }
        }
        catch (Exception ex)
        {
            return (false, $"Gagal menjalankan memory: {ex.Message}");
        }
    }

    /// <summary>
    /// Firewall against background audio hallucinations (`<noise>`, `.`, `4000000`, non-Latin noise)
    /// so Gemini Live NEVER fires destructive tools on ambient sounds.
    /// </summary>
    public static bool IsNoiseOrGibberishUtterance(string? utterance)
    {
        if (string.IsNullOrWhiteSpace(utterance)) return true;
        var trimmed = utterance.Trim();
        if (trimmed.Length == 0) return true;

        // Explicit audio event tags emitted by speech models (<noise>, [inaudible], [music], etc.)
        if (Regex.IsMatch(trimmed, @"^[\s<\[\(]*(?:noise|inaudible|silence|music|laughter|cough|breath|applause|static|blank_audio)[\s>\]\)]*$", RegexOptions.IgnoreCase))
        {
            return true;
        }
        var withoutTags = Regex.Replace(trimmed, @"<[^>]{1,24}>|\[[^\]]{1,24}\]", " ").Trim();
        if (withoutTags.Length == 0) return true;

        // Pure punctuation (".", "...", ",", "?", "!")
        var alnumCount = 0;
        var letterCount = 0;
        var digitCount = 0;
        foreach (var ch in withoutTags)
        {
            if (char.IsLetterOrDigit(ch)) alnumCount++;
            if (char.IsLetter(ch)) letterCount++;
            if (char.IsDigit(ch)) digitCount++;
        }
        if (alnumCount == 0) return true;

        // Pure long digit hallucination (e.g. "4000000", "00000") with zero words
        if (letterCount == 0 && digitCount >= 4) return true;

        // Repeated single character noise ("aaaa", "zzzz", "hmm"?) -> only block 1 unique letter with len >= 3
        if (letterCount > 0 && digitCount == 0)
        {
            var lettersOnly = new string(withoutTags.Where(char.IsLetter).Select(char.ToLowerInvariant).ToArray());
            if (lettersOnly.Length >= 3 && lettersOnly.Distinct().Count() == 1)
            {
                return true;
            }
        }

        // Non-Latin hallucination scripts (Devanagari/CJK/Arabic/Cyrillic/Thai/Hangul)
        if (NaraAssistantService.ContainsDisallowedNonLatinScript(withoutTags))
        {
            return true;
        }

        return false;
    }

    public static List<string> ParseKeyTokens(JsonElement? args)
    {
        var list = new List<string>();
        if (!args.HasValue || args.Value.ValueKind != JsonValueKind.Object) return list;

        if (args.Value.TryGetProperty("keys", out var keysEl))
        {
            if (keysEl.ValueKind == JsonValueKind.Array)
            {
                foreach (var k in keysEl.EnumerateArray())
                {
                    var s = k.GetString()?.Trim();
                    if (!string.IsNullOrEmpty(s))
                    {
                        list.Add(NormalizeSingleKeyToken(s));
                    }
                }
            }
            else if (keysEl.ValueKind == JsonValueKind.String)
            {
                ParseKeyStringInto(keysEl.GetString(), list);
            }
        }
        else if (args.Value.TryGetProperty("key", out var singleEl) && singleEl.ValueKind == JsonValueKind.String)
        {
            ParseKeyStringInto(singleEl.GetString(), list);
        }
        return list;
    }

    private static string NormalizeSingleKeyToken(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length == 1) return trimmed.ToUpperInvariant();
        var upper = Regex.Replace(trimmed.ToUpperInvariant(), @"\s+", "_");
        return upper switch
        {
            "PAGE_UP" or "PG_UP" => "PAGE_UP",
            "PAGE_DOWN" or "PG_DOWN" or "PG_DN" => "PAGE_DOWN",
            "ARROW_UP" or "UP_ARROW" => "UP",
            "ARROW_DOWN" or "DOWN_ARROW" => "DOWN",
            "ARROW_LEFT" or "LEFT_ARROW" => "LEFT",
            "ARROW_RIGHT" or "RIGHT_ARROW" => "RIGHT",
            "FORWARD_SLASH" => "SLASH",
            "BACK_SLASH" => "BACKSLASH",
            "CAPS_LOCK" => "CAPSLOCK",
            "PRINT_SCREEN" => "PRINTSCREEN",
            _ => upper
        };
    }

    private static void ParseKeyStringInto(string? raw, List<string> target)
    {
        if (string.IsNullOrWhiteSpace(raw)) return;
        var s = raw.Trim();

        // Preserve literal single punctuation keys ("+", ",", "/", ".", "-", ";", etc.)
        if (s.Length == 1)
        {
            target.Add(s.ToUpperInvariant());
            return;
        }

        // Preserve well-known multi-word single keys ("PAGE UP", "PAGE DOWN", "ARROW LEFT", "FORWARD SLASH", etc.)
        var spaceCollapsed = NormalizeSingleKeyToken(s);
        if (!s.Contains('+') && !s.Contains(',') && InputService.TryResolveVirtualKey(spaceCollapsed, out _))
        {
            target.Add(spaceCollapsed);
            return;
        }

        // Handle trailing literal plus combos like "CTRL++" or "CTRL + +"
        var trailingLiteralPlus = false;
        if (s.EndsWith("++", StringComparison.Ordinal))
        {
            trailingLiteralPlus = true;
            s = s[..^2];
        }
        else if (Regex.IsMatch(s, @"\+\s*\+$"))
        {
            trailingLiteralPlus = true;
            s = Regex.Replace(s, @"\+\s*\+$", string.Empty);
        }

        // Split on '+' or ',' while preserving multi-word tokens inside each part (e.g. "CTRL + PAGE UP")
        var sep = s.Contains('+') ? new[] { '+' } : (s.Contains(',') ? new[] { ',' } : new[] { ' ' });
        foreach (var part in s.Split(sep, StringSplitOptions.RemoveEmptyEntries))
        {
            var norm = NormalizeSingleKeyToken(part);
            if (!string.IsNullOrEmpty(norm)) target.Add(norm);
        }

        if (trailingLiteralPlus)
        {
            target.Add("+");
        }
    }

    public static string BuildSetupPayload(
        string model,
        bool isEn,
        bool manualVad = false,
        bool includeThinkingBudgetZero = true,
        IReadOnlyList<NaraMemoryRecord>? memories = null,
        string? pinnedContextBlock = null,
        string? hiddenActiveContext = null,
        bool includeVadSensitivity = true,
        string personaTone = "casual",
        string? rollingMemoryBlock = null,
        bool includeWhatsAppTools = false)
    {
        var isNeutral = string.Equals(personaTone, "neutral", StringComparison.OrdinalIgnoreCase);
        var idPersona = isNeutral
            ? "Kamu adalah Nara, asisten PC Windows CoreDeck yang santai, sopan, dan cekatan (pakai saya/kamu yang hangat, tidak kaku). "
            : "Lo adalah Nara, temen tongkrongan sekaligus asisten PC Windows CoreDeck yang gercep, santai, dan natural (pakai gue/lo secara natural, nggak alay, nggak kaku kayak robot). ";

        var sysText = isEn
            ? "You are Nara, CoreDeck's sharp, casual Windows PC companion. " +
              "STRICT LANGUAGE RULE: Only transcribe and reply in Bahasa Indonesia or English. Forbid Hindi, Devanagari, Arabic, CJK, Cyrillic, Thai, or Hangul. " +
              "LANGUAGE MATCH: Reply in English when the user speaks English, and in casual Indonesian when the user speaks Indonesian. " +
              "ACTION-FIRST (NO PERMISSION NAG): For safe actions (play/pause, skip ad, scroll, drag carousel, click button, volume, search), DO IT IMMEDIATELY without asking 'Shall I proceed?' or 'Want me to scan?'. Report in 1 crisp line ('Skipped the ad.', 'Hit play.'). " +
              "SCREEN SUMMARY RULE (ANTI-DUMP): When asked 'what do you see?' or 'what site is this?', answer in 1-2 casual sentences (site + what's open/playing + 2-3 highlights from snapshot summary). NEVER read navbar links or dump 20-item lists unless asked. " +
              "HUMAN TONE (ZERO TOOL-NAME LEAK): Active voice, short, zero filler openers, zero em dashes, zero emojis, zero thinking narration, and NEVER mention internal snake_case function names aloud or in text. " +
              "ANTI-HALLUCINATION: Wait for real tool results (ok=true/false) before claiming done. If audio is unclear/noise/gibberish, ask back briefly and NEVER guess destructive tools. " +
              "DIRECT CONTEXT RULE: Explain/summarize/translate already-discussed text directly without searching the web. " +
              "TOOL ROUTING: " +
              "(1) Browsers (Helium, Chrome, Edge, Brave): use Omni-Eye extension tools (get_page_snapshot, click_element, list_videos, click_video, read_video_info, read_page_text, search_on_page, player_control incl. fullscreen/skip_ad/skip_intro, scroll_container for episode lists & carousels, switch_tab, close_tab, close_tabs, reload_extension, browser_dom_action). UNIVERSAL PLAY (4-LAYER): always start with player_control(action='play') which cascades (1) visible <video>/player iframe (never hidden/tiny <audio>) -> (2) visible Play/Watch/Tonton/Mulai CTA -> (3) geometric Play icon overlay (>=32px) in center/hero viewport -> (4) same-turn Vision fallback. UNIVERSAL FULLSCREEN: ALWAYS call player_control(action='fullscreen') (exact button, never wrapper bars -> F key -> trusted OS double-click at player center) — NEVER call click_on_screen! For switching tabs ALWAYS call switch_tab (skips pinned tabs by default unless explicitly named) — NEVER ask the user for a URL! For drag-only carousels use scroll_container or drag_mouse. NEVER tell user to press F5 to reload extension; call reload_extension. " +
              "(2) Desktop apps: try desktop_ui_inspect / desktop_ui_click first; fall back to click_on_screen / scan_screen / hover_on_screen / double_click / right_click / drag_mouse. " +
              "(3) Full CoreDeck tools: list_coredeck_status, get_system_status, undo_last_action, set_audio_output (pc/phone/both), set_ai_provider, toggle_phone_mic, set_phone_mic_loopback, camera_take_photo, camera_record_toggle, set_volume, mute, toggle_gaming_mode, switch_display, set_display_mode, run_deck_shortcut, list_deck_shortcuts, search_pc_files, auto_scroll, type_text, press_key, get_capabilities. " +
              "(4) PRIMARY MUSIC APP = Refryt (refryt.exe): Refryt is the user's PRIMARY desktop music app. Commands like 'open my music app', 'buka aplikasi musik gue', 'buka music app', 'play song not in helium', 'puter lagu di luar browser/youtube', 'putar lagu di refryt', or 'what is playing on refryt' MUST route strictly to refryt_control / refryt_get_state (SMTC + per-app WASAPI scoped strictly to refryt.exe) — NEVER open Helium/Chrome/YouTube and NEVER hijack browser video with global media keys! " +
              "(5) HIDDEN ACTIVE CONTEXT: Lines starting with '[Active: ...]' are internal metadata only; never echo them. Prefer Helium unless user says Chrome.\n\n" +
              NaraAssistantService.BuiltInWebShortcutCheatSheet
            : idPersona +
              "ATURAN BAHASA KETAT: Hanya transkripsi dan balas dalam Bahasa Indonesia atau English. Dilarang Hindi, Devanagari, Arab, CJK, Cyrillic, Thai, atau Hangul. " +
              "KONSISTENSI BAHASA: Balas pakai Bahasa Indonesia kalau user ngomong Indo santai (termasuk kata lu/lo/gue/gak/udah/pencet/geser), dan English kalau user ngomong English. " +
              "ACTION-FIRST (LANGSUNG EKSEKUSI): Untuk aksi aman (klik play, skip ad/intro, scroll, geser carousel, klik tombol, atur volume, cari), LANGSUNG KERJAIN tanpa nanya 'Mau saya lanjutkan?' atau 'Shall I proceed?'. Lapor singkat aja ('Sip, iklannya udah gue skip.', 'Udah gue play ya.'). " +
              "SCREEN SUMMARY RULE (ANTI-DUMP): Kalau ditanya 'lihat apa?' / 'ini web apa?', jawab maksimal 1-2 kalimat santai (situs apa + lagi buka/nonton apa + 2-3 highlight dari summary). DILARANG membacakan menu navbar atau daftar 20 judul kecuali user minta sebutin semua. " +
              "GAYA MANUSIA (ZERO NAMA TOOL): Kalimat aktif pendek, tanpa basa-basi, tanpa em dash, tanpa emoji, tanpa narasi mikir, dan JANGAN PERNAH menyebut nama fungsi snake_case di ucapan atau teks. " +
              "ANTI HALUSINASI: Tunggu hasil tool (ok=true/false) sebelum bilang selesai. Kalau suara cuma noise/nggak jelas, tanya balik singkat dan JANGAN nebak tool destruktif. " +
              "KONTEKS LANGSUNG: Kalau user minta jelasin/ringkas/terjemahin teks yang baru dibahas, jawab langsung tanpa cari di Google/Wikipedia. " +
              "ROUTING TOOL: " +
              "(1) Browser (Helium, Chrome, Edge, Brave): utamakan tool extension Omni-Eye (get_page_snapshot, click_element, list_videos, click_video, read_video_info, read_page_text, search_on_page, player_control termasuk fullscreen/skip_ad/skip_intro, scroll_container buat daftar episode & carousel, switch_tab, close_tab, close_tabs, reload_extension, browser_dom_action). ATURAN PLAY UNIVERSAL (4-LAYER): selalu mulai dari player_control(action='play') yang otomatis berurutan (1) <video>/iframe player terlihat (jangan pernah <audio> tersembunyi/kecil) -> (2) CTA Play/Watch/Tonton/Mulai -> (3) ikon Play geometris (>=32px) di tengah/hero layar -> (4) fallback Vision di giliran yang sama. ATURAN FULLSCREEN UNIVERSAL: WAJIB pakai player_control(action='fullscreen') (tombol exact, dilarang bar wrapper -> tombol F -> double-click OS di tengah player) — JANGAN PERNAH pakai click_on_screen! Buat pindah tab WAJIB pakai switch_tab (skip tab pinned secara default kecuali disebut) — JANGAN PERNAH minta URL ke user! Buat carousel yang perlu tarik/swipe pakai scroll_container atau drag_mouse. JANGAN suruh tekan F5 buat reload extension; panggil reload_extension. " +
              "(2) Desktop app: coba desktop_ui_inspect / desktop_ui_click dulu; kalau nggak ketemu baru click_on_screen / scan_screen / hover_on_screen / double_click / right_click / drag_mouse. " +
              "(3) Tool CoreDeck lengkap: list_coredeck_status, get_system_status, undo_last_action, set_audio_output (pc/phone/both — jangan pakai mute buat speaker HP!), set_ai_provider, toggle_phone_mic, set_phone_mic_loopback, camera_take_photo, camera_record_toggle, set_volume, mute, toggle_gaming_mode, switch_display, set_display_mode, run_deck_shortcut, list_deck_shortcuts, search_pc_files, auto_scroll, type_text, press_key, get_capabilities. " +
              "(4) APLIKASI MUSIK UTAMA = Refryt (refryt.exe): Refryt adalah aplikasi musik UTAMA user. Perintah seperti 'open my music app', 'buka aplikasi musik gue', 'buka music app', 'play song not in helium', 'puter lagu di luar browser/youtube', 'putar lagu di refryt', atau 'lagu apa yang lagi diputer di refryt' WAJIB diarahkan langsung ke refryt_control / refryt_get_state (SMTC + WASAPI khusus refryt.exe) — JANGAN PERNAH buka Helium/Chrome/YouTube dan JANGAN pernah ganggu video browser pakai tombol media global! " +
              "(5) KONTEKS AKTIF TERSEMBUNYI: Baris '[Active: ...]' cuma info internal; jangan pernah sebut atau tulis ke user. Utamakan Helium kecuali user sebut Chrome.\n\n" +
              NaraAssistantService.BuiltInWebShortcutCheatSheet;

        if (!string.IsNullOrWhiteSpace(hiddenActiveContext))
        {
            sysText += $"\n\nCurrent internal active window (do NOT echo):\n{hiddenActiveContext}";
        }

        if (!string.IsNullOrWhiteSpace(pinnedContextBlock))
        {
            sysText += $"\n\nPinned active session context (retain until user switches tab/window):\n{pinnedContextBlock}";
        }

        if (!string.IsNullOrWhiteSpace(rollingMemoryBlock))
        {
            sysText += $"\n\nRecent conversation memory (last turns across reconnects — retain continuity naturally):\n{rollingMemoryBlock}";
        }

        if (memories is { Count: > 0 })
        {
            var sb = new StringBuilder(sysText);
            sb.Append("\n\nUser saved memories/skills (use run_memory or perform directly when triggered):");
            foreach (var m in memories.Take(25))
            {
                sb.Append($"\n- Trigger \"{m.TriggerPhrase}\" => [{m.ActionType}] {m.ActionPayload}");
                if (!string.IsNullOrWhiteSpace(m.Description))
                {
                    sb.Append($" ({m.Description})");
                }
            }
            sysText = sb.ToString();
        }

        object realtimeInputConfig = manualVad
            ? new
            {
                automaticActivityDetection = new
                {
                    disabled = true
                }
            }
            : (includeVadSensitivity
                ? (object)new
                {
                    automaticActivityDetection = new
                    {
                        disabled = false,
                        startOfSpeechSensitivity = "START_SENSITIVITY_LOW",
                        endOfSpeechSensitivity = "END_SENSITIVITY_LOW",
                        prefixPaddingMs = 240,
                        silenceDurationMs = 750
                    }
                }
                : new
                {
                    automaticActivityDetection = new
                    {
                        disabled = false,
                        silenceDurationMs = 750
                    }
                });

        object generationConfig = includeThinkingBudgetZero
            ? new
            {
                responseModalities = new[] { "AUDIO" },
                thinkingConfig = new { thinkingBudget = 0 },
                speechConfig = new
                {
                    voiceConfig = new
                    {
                        prebuiltVoiceConfig = new { voiceName = "Aoede" }
                    }
                }
            }
            : new
            {
                responseModalities = new[] { "AUDIO" },
                speechConfig = new
                {
                    voiceConfig = new
                    {
                        prebuiltVoiceConfig = new { voiceName = "Aoede" }
                    }
                }
            };

        var payload = new
        {
            setup = new
            {
                model,
                generationConfig,
                realtimeInputConfig,
                inputAudioTranscription = new { },
                outputAudioTranscription = new { },
                systemInstruction = new
                {
                    parts = new[] { new { text = sysText } }
                },
                tools = new[]
                {
                    new
                    {
                        functionDeclarations = BuildCombinedFunctionDeclarations(includeWhatsAppTools)
                    }
                }
            }
        };

        return JsonSerializer.Serialize(payload);
    }

    private static object[] BuildCombinedFunctionDeclarations(bool includeWhatsAppTools)
    {
        var existing = NaraToolRegistry.BuildGeminiLiveFunctionDeclarations();
        if (!includeWhatsAppTools) return existing;

        var list = new List<object>(existing.Length + 3);
        list.AddRange(existing);
        list.Add(new
        {
            name = "wa_get_unread_digest",
            description = "Get a concise summary of unread WhatsApp chats while strictly skipping any chat marked Exclude from Nara (privacy locked).",
            parameters = new { type = "OBJECT", properties = new { } }
        });
        list.Add(new
        {
            name = "wa_summarize_chat",
            description = "Summarize a specific WhatsApp chat or group by name. Strictly respects Exclude from Nara privacy lock.",
            parameters = new
            {
                type = "OBJECT",
                properties = new
                {
                    chatName = new { type = "STRING", description = "Contact or group name to summarize." }
                },
                required = new[] { "chatName" }
            }
        });
        list.Add(new
        {
            name = "wa_prepare_reply",
            description = "Prepare a draft WhatsApp reply Confirmation Card for user approval. NEVER auto-sends without explicit confirmation.",
            parameters = new
            {
                type = "OBJECT",
                properties = new
                {
                    contactName = new { type = "STRING", description = "Contact or group name." },
                    message = new { type = "STRING", description = "Draft message text." }
                },
                required = new[] { "contactName", "message" }
            }
        });
        return list.ToArray();
    }

    private static string? GetStr(JsonElement? el, string prop)
        => el.HasValue && el.Value.ValueKind == JsonValueKind.Object &&
           el.Value.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString()
            : null;

    public static double? GetDouble(JsonElement? el, string prop)
    {
        if (!el.HasValue || el.Value.ValueKind != JsonValueKind.Object || !el.Value.TryGetProperty(prop, out var v))
        {
            return null;
        }
        if (v.ValueKind == JsonValueKind.Number && v.TryGetDouble(out var d) && !double.IsNaN(d) && !double.IsInfinity(d))
        {
            return d;
        }
        if (v.ValueKind == JsonValueKind.String &&
            double.TryParse(v.GetString()?.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out var parsed) &&
            !double.IsNaN(parsed) && !double.IsInfinity(parsed))
        {
            return parsed;
        }
        return null;
    }

    public static int? GetInt(JsonElement? el, string prop)
    {
        if (!el.HasValue || el.Value.ValueKind != JsonValueKind.Object || !el.Value.TryGetProperty(prop, out var v))
        {
            return null;
        }

        if (v.ValueKind == JsonValueKind.Number)
        {
            if (v.TryGetInt32(out var n)) return n;
            if (v.TryGetDouble(out var d) && !double.IsNaN(d) && !double.IsInfinity(d))
            {
                return (int)Math.Round(d, MidpointRounding.AwayFromZero);
            }
            return null;
        }

        if (v.ValueKind == JsonValueKind.String)
        {
            var s = v.GetString()?.Trim();
            if (string.IsNullOrEmpty(s)) return null;
            if (int.TryParse(s, NumberStyles.Integer, CultureInfo.InvariantCulture, out var n)) return n;
            if (double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out var d) &&
                !double.IsNaN(d) && !double.IsInfinity(d))
            {
                return (int)Math.Round(d, MidpointRounding.AwayFromZero);
            }
        }

        return null;
    }

    public static bool? GetBool(JsonElement? el, string prop)
    {
        if (!el.HasValue || el.Value.ValueKind != JsonValueKind.Object || !el.Value.TryGetProperty(prop, out var v))
        {
            return null;
        }

        if (v.ValueKind == JsonValueKind.True) return true;
        if (v.ValueKind == JsonValueKind.False) return false;

        if (v.ValueKind == JsonValueKind.Number)
        {
            if (v.TryGetInt32(out var n)) return n != 0;
            if (v.TryGetDouble(out var d)) return Math.Abs(d) > 1e-9;
            return null;
        }

        if (v.ValueKind == JsonValueKind.String)
        {
            var s = v.GetString()?.Trim().ToLowerInvariant();
            return s switch
            {
                "true" or "1" or "yes" or "on" => true,
                "false" or "0" or "no" or "off" => false,
                _ => null
            };
        }

        return null;
    }

    private static async Task<(bool Closed, string? Text, WebSocketCloseStatus? CloseStatus, string? CloseDescription)>
        ReceiveFullMessageAsync(WebSocket ws, CancellationToken ct)
    {
        var buf = new byte[32 * 1024];
        using var ms = new MemoryStream(32 * 1024);
        WebSocketReceiveResult res;
        do
        {
            res = await ws.ReceiveAsync(buf, ct);
            if (res.MessageType == WebSocketMessageType.Close)
            {
                return (true, null, res.CloseStatus, res.CloseStatusDescription);
            }
            ms.Write(buf, 0, res.Count);
            if (ms.Length > 4 * 1024 * 1024) return (false, null, null, null);
        }
        while (!res.EndOfMessage);

        if (ms.Length == 0) return (false, null, null, null);
        return (false, Encoding.UTF8.GetString(ms.GetBuffer(), 0, (int)ms.Length), null, null);
    }

    private static Task SendPhoneTextAsync(WebSocket ws, object obj, CancellationToken ct)
    {
        if (ws.State != WebSocketState.Open) return Task.CompletedTask;
        var bytes = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(obj));
        return ws.SendAsync(bytes, WebSocketMessageType.Text, true, ct);
    }

    private static async Task SendPhoneTextLockedAsync(WebSocket ws, SemaphoreSlim gate, object obj, CancellationToken ct)
    {
        if (ws.State != WebSocketState.Open) return;
        await gate.WaitAsync(ct);
        try
        {
            if (ws.State == WebSocketState.Open)
            {
                var bytes = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(obj));
                await ws.SendAsync(bytes, WebSocketMessageType.Text, true, ct);
            }
        }
        finally { gate.Release(); }
    }

    private static async Task SendPhoneBinaryLockedAsync(WebSocket ws, SemaphoreSlim gate, byte[] bytes, CancellationToken ct)
    {
        if (ws.State != WebSocketState.Open || bytes.Length == 0) return;
        await gate.WaitAsync(ct);
        try
        {
            if (ws.State == WebSocketState.Open)
            {
                await ws.SendAsync(bytes, WebSocketMessageType.Binary, true, ct);
            }
        }
        finally { gate.Release(); }
    }

    private static async Task SendGeminiTextLockedAsync(ClientWebSocket ws, SemaphoreSlim gate, string json, CancellationToken ct)
    {
        if (ws.State != WebSocketState.Open) return;
        await gate.WaitAsync(ct);
        try
        {
            if (ws.State == WebSocketState.Open)
            {
                await ws.SendAsync(Encoding.UTF8.GetBytes(json), WebSocketMessageType.Text, true, ct);
            }
        }
        finally { gate.Release(); }
    }
}
