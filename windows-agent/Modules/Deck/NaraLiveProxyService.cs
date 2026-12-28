using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Media;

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
    private readonly ConcurrentDictionary<string, Func<object, Task>> _activeLiveEmitters = new();
    private readonly ConcurrentDictionary<string, NaraPinnedContextTracker> _sessionPinnedContexts = new();
    private readonly ConcurrentDictionary<string, IReadOnlyList<NaraMemoryRecord>> _sessionKnownMemories = new();
    private readonly NaraPinnedContextTracker _defaultPinnedContext = new();
    private volatile IReadOnlyList<NaraMemoryRecord> _lastKnownMemories = Array.Empty<NaraMemoryRecord>();
    private readonly object _autoScrollGate = new();
    private CancellationTokenSource? _autoScrollCts;
    private bool _autoScrollViaBrowser;
    private bool _autoScrollActive;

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
        TouchInputService? touch = null)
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
            var safe = message.Replace('\r', ' ').Replace('\n', ' ');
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
                var setupJson = BuildSetupPayload(model, isEn, manualVad, includeThinkingBudgetZero: true, memories: memories, pinnedContextBlock: initialPinnedBlock);
                await candidate.SendAsync(Encoding.UTF8.GetBytes(setupJson), WebSocketMessageType.Text, true, connectCts.Token);

                var firstMsg = await ReceiveFullMessageAsync(candidate, connectCts.Token);
                if (firstMsg.Closed)
                {
                    lastError = $"WS closed ({firstMsg.CloseStatus}): {firstMsg.CloseDescription}";
                    AppendLiveLog($"[{sessionId}] SETUP_CLOSED model={model} {lastError}");
                    candidate.Dispose();
                    // If thinkingConfig or manualVad caused InvalidPayloadData on a specific model, retry cleanly
                    if (firstMsg.CloseStatus == WebSocketCloseStatus.InvalidPayloadData)
                    {
                        var retryModes = new[] { (manualVad, false), (false, false) };
                        foreach (var (rVad, rThink) in retryModes)
                        {
                            var fallbackCandidate = new ClientWebSocket();
                            fallbackCandidate.Options.KeepAliveInterval = TimeSpan.FromSeconds(20);
                            try
                            {
                                using var fbCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                                fbCts.CancelAfter(TimeSpan.FromSeconds(6));
                                await fallbackCandidate.ConnectAsync(uri, fbCts.Token);
                                var fbSetup = BuildSetupPayload(model, isEn, manualVad: rVad, includeThinkingBudgetZero: rThink, memories: memories, pinnedContextBlock: initialPinnedBlock);
                                await fallbackCandidate.SendAsync(Encoding.UTF8.GetBytes(fbSetup), WebSocketMessageType.Text, true, fbCts.Token);
                                var fbMsg = await ReceiveFullMessageAsync(fallbackCandidate, fbCts.Token);
                                if (!fbMsg.Closed && !string.IsNullOrWhiteSpace(fbMsg.Text) &&
                                    fbMsg.Text.Contains("setupComplete", StringComparison.OrdinalIgnoreCase))
                                {
                                    geminiWs = fallbackCandidate;
                                    connectedModel = model;
                                    activeManualVad = rVad;
                                    _preferredModel = model;
                                    AppendLiveLog($"[{sessionId}] SETUP_COMPLETE_FALLBACK model={model} manualVad={rVad} thinkZero={rThink} ms={sw.ElapsedMilliseconds}");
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

        _activeLiveEmitters[sessionId] = payload =>
            SendPhoneTextLockedAsync(phoneWs, phoneSendLock, payload, CancellationToken.None);

        await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
        {
            type = "live_ready",
            sampleRate = 24000,
            channels = 1,
            model = connectedModel,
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
                            AppendLiveLog($"[{sessionId}] PHONE_REQUEST_CLOSE");
                            return;
                        }
                        if (string.Equals(msgType, "activity_start", StringComparison.OrdinalIgnoreCase))
                        {
                            if (activeManualVad)
                            {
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
                            AppendLiveLog($"[{sessionId}] ACTIVITY_END manualVad={activeManualVad}");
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
                                AppendLiveLog($"[{sessionId}] PHONE_TEXT len={userText.Length}");
                                SyncSessionPinnedWindow(_windows.GetForegroundWindowMeta(), null, sessionId);
                                var pinnedNote = GetPinnedTracker(sessionId).FormatPinnedPromptBlock();
                                var turnText = string.IsNullOrWhiteSpace(pinnedNote)
                                    ? userText
                                    : $"{pinnedNote}\n{userText}";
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
                            AppendLiveLog($"[{sessionId}] BARGE_IN_INTERRUPTED");
                            await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new { type = "interrupted" }, sessionCts.Token);
                        }

                        if (sc.TryGetProperty("inputTranscription", out var inTr) &&
                            inTr.TryGetProperty("text", out var inTxt) &&
                            !string.IsNullOrWhiteSpace(inTxt.GetString()))
                        {
                            var tr = inTxt.GetString()!;
                            AppendLiveLog($"[{sessionId}] INPUT_TRANSCRIPT \"{tr}\"");
                            await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                            {
                                type = "input_transcript",
                                text = tr
                            }, sessionCts.Token);
                        }

                        if (sc.TryGetProperty("outputTranscription", out var outTr) &&
                            outTr.TryGetProperty("text", out var outTxt) &&
                            !string.IsNullOrWhiteSpace(outTxt.GetString()))
                        {
                            var tr = outTxt.GetString()!;
                            AppendLiveLog($"[{sessionId}] OUTPUT_TRANSCRIPT \"{tr}\"");
                            await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                            {
                                type = "output_transcript",
                                text = tr
                            }, sessionCts.Token);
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
                                         !string.IsNullOrWhiteSpace(textPart.GetString()))
                                {
                                    var rawText = textPart.GetString()!;
                                    // Extra guard: never forward markdown-bold internal reasoning headers like "**Confirming ...**"
                                    if (rawText.TrimStart().StartsWith("**", StringComparison.Ordinal) &&
                                        rawText.Contains("\n\n", StringComparison.Ordinal))
                                    {
                                        continue;
                                    }
                                    await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                                    {
                                        type = "output_transcript",
                                        text = rawText
                                    }, sessionCts.Token);
                                }
                            }
                        }

                        if (sc.TryGetProperty("turnComplete", out var tcEl) && tcEl.ValueKind == JsonValueKind.True)
                        {
                            AppendLiveLog($"[{sessionId}] TURN_COMPLETE");
                            await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new { type = "turn_complete" }, sessionCts.Token);
                        }
                    }

                    if (root.TryGetProperty("toolCall", out var toolCall) &&
                        toolCall.TryGetProperty("functionCalls", out var fcs) &&
                        fcs.ValueKind == JsonValueKind.Array)
                    {
                        var responses = new List<object>();
                        foreach (var fc in fcs.EnumerateArray())
                        {
                            var callId = fc.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? "" : "";
                            var name = fc.TryGetProperty("name", out var nameEl) ? nameEl.GetString() ?? "" : "";
                            JsonElement? args = fc.TryGetProperty("args", out var argsEl) ? argsEl.Clone() : null;

                            var (ok, summary) = await ExecuteLiveToolAsync(name, args, sessionCts.Token, sessionId);
                            AppendLiveLog($"[{sessionId}] TOOL_CALL name={name} id={callId} ok={ok} summary=\"{summary}\"");

                            await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                            {
                                type = "tool_executed",
                                name,
                                ok,
                                summary
                            }, sessionCts.Token);

                            var pinnedBlock = GetPinnedTracker(sessionId).FormatPinnedPromptBlock();
                            object respPayload = string.Equals(name, "save_memory", StringComparison.OrdinalIgnoreCase) && ok
                                ? new
                                {
                                    ok,
                                    result = summary,
                                    pinnedContext = pinnedBlock,
                                    knownMemories = GetSessionKnownMemories(sessionId)
                                        .Take(25)
                                        .Select(m => new { id = m.Id, trigger = m.TriggerPhrase, actionType = m.ActionType, actionPayload = m.ActionPayload })
                                        .ToArray()
                                }
                                : (pinnedBlock is not null
                                    ? new { ok, result = summary, pinnedContext = pinnedBlock }
                                    : new { ok, result = summary });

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
        string? sessionId = null)
    {
        var pinned = GetPinnedTracker(sessionId);
        try
        {
            switch (name.Trim().ToLowerInvariant())
            {
                case "open_app":
                {
                    var app = GetStr(args, "app") ?? "";
                    var action = GetStr(args, "action") ?? "open";
                    var res = AppLauncherService.ExecuteAppAction(app, action, _windows);
                    if (res.Ok)
                    {
                        var fg = _windows.GetForegroundWindowMeta();
                        pinned.Update(fg.Hwnd, string.IsNullOrWhiteSpace(fg.AppName) ? res.DisplayName : fg.AppName, fg.Title);
                        _nara?.UpdatePinnedContext(fg);
                    }
                    return (res.Ok, res.Message);
                }

                case "open_url":
                {
                    var url = GetStr(args, "url") ?? "";
                    var browser = GetStr(args, "browser");
                    var res = AppLauncherService.OpenUrl(url, browser);
                    if (res.Ok)
                    {
                        var fg = _windows.GetForegroundWindowMeta();
                        var appLabel = string.IsNullOrWhiteSpace(browser) ? (string.IsNullOrWhiteSpace(fg.AppName) ? "Helium" : fg.AppName) : browser!;
                        pinned.Update(fg.Hwnd, appLabel, fg.Title, activeUrl: url);
                        _nara?.UpdatePinnedContext(fg, activeUrl: url);
                    }
                    return (res.Ok, res.Message);
                }

                case "close_tab":
                case "close_tabs":
                {
                    return await ExecuteCloseTabsAsync(args, ct);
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
                    return (true, $"Scroll {dir} selesai.");
                }

                case "auto_scroll":
                {
                    var dir = GetStr(args, "direction") ?? "down";
                    var speed = GetInt(args, "speed") ?? 110;
                    var (ok, _, message) = await ControlAutoScrollAsync(dir, speed, ct);
                    return (ok, message);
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
                        return (true, muted ? "Mikrofon dibisukan." : "Mikrofon dinyalakan.");
                    }
                    if (vol.HasValue || muteMaster.HasValue)
                    {
                        _audio.SetMaster(vol, muteMaster);
                        return (true, vol.HasValue ? $"Volume diatur ke {vol.Value}%." : (muteMaster == true ? "Audio dibisukan." : "Audio dinyalakan."));
                    }
                    if (delta.HasValue)
                    {
                        var snap = _audio.GetSnapshot();
                        var next = Math.Clamp(snap.MasterVolumePercent + delta.Value, 0, 100);
                        _audio.SetMaster(next, false);
                        return (true, $"Volume diubah ke {next}%.");
                    }
                    return (false, "Parameter audio tidak lengkap.");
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
                    return (true, $"Screenshot tersimpan di Downloads\\CoreDeck\\{saved.Name}.");
                }

                case "switch_monitor":
                {
                    var idx = Math.Clamp(GetInt(args, "displayIndex") ?? 0, 0, 3);
                    return (true, $"Monitor target dipilih: Monitor {idx + 1}.");
                }

                case "browser_dom_action":
                {
                    var action = (GetStr(args, "action") ?? "").Trim();
                    var text = GetStr(args, "text");
                    var index = GetInt(args, "index");
                    var fg = _windows.GetForegroundWindowMeta();

                    // Strict routing: Browser Extension is ONLY for browser windows (Helium, Chrome, Edge, Brave).
                    // If foreground is a desktop app (e.g. Antigravity, VS Code, Discord), route UI clicks via Vision!
                    if (fg.Hwnd != 0 && !IsBrowserWindow(fg))
                    {
                        if (action.Equals("click_text", StringComparison.OrdinalIgnoreCase) &&
                            !string.IsNullOrWhiteSpace(text) &&
                            _nara is not null && _touch is not null)
                        {
                            var v = await _nara.ClickOnScreenAsync(text, 0, _screenshot, fg, _touch, ct);
                            return v.Ok && v.Found
                                ? (true, $"Mengklik {v.Label ?? text} di {fg.AppName} via Vision.")
                                : (false, v.Reason ?? $"Elemen \"{text}\" tidak ditemukan di {fg.AppName}.");
                        }
                        return (false, $"Window aktif adalah desktop app ({fg.AppName}), bukan browser. Gunakan click_on_screen atau scan_screen untuk klik UI desktop app.");
                    }

                    if (action.Equals("close_tab", StringComparison.OrdinalIgnoreCase))
                    {
                        return await ExecuteCloseTabsAsync(args, ct);
                    }

                    if (_browser is null || !_browser.IsConnected)
                    {
                        return (false, "CoreDeck Browser Extension belum terhubung di Helium. Gunakan press_key dengan shortcut situs bawaan (misal YouTube K/M/F/J/L, TikTok Space/L/Down, Bilibili Space/M/F/W) sebagai alternatif cepat.");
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
                        var errText = msg ?? domErr ?? "Perintah browser gagal/timeout.";
                        return (false, $"{errText} Coba press_key dengan shortcut situs bawaan jika sesuai.");
                    }
                    return (true, msg ?? "Perintah browser selesai.");
                }

                case "click_on_screen":
                {
                    if (_nara is null || _touch is null)
                    {
                        return (false, "Vision click belum aktif di service ini.");
                    }
                    var target = GetStr(args, "target") ?? GetStr(args, "element") ?? "";
                    if (string.IsNullOrWhiteSpace(target))
                    {
                        return (false, "Sebutkan elemen visual di layar yang ingin diklik.");
                    }
                    var dispIdx = Math.Clamp(GetInt(args, "displayIndex") ?? 0, 0, 3);
                    var fg = _windows.GetForegroundWindowMeta();
                    var vision = await _nara.ClickOnScreenAsync(target, dispIdx, _screenshot, fg, _touch, ct);
                    if (!vision.Ok || !vision.Found)
                    {
                        return (false, (vision.Reason ?? $"Elemen \"{target}\" tidak ditemukan di layar.") + " Jika ini kontrol media/browser, coba press_key dengan shortcut bawaan.");
                    }
                    var label = string.IsNullOrWhiteSpace(vision.Label) ? target : vision.Label;
                    pinned.Update(fg.Hwnd, fg.AppName, fg.Title);
                    return (true, $"Mengklik {label} di {fg.AppName}.");
                }

                case "scan_screen":
                {
                    if (_nara is null)
                    {
                        return (false, "Vision screen scanner belum aktif.");
                    }
                    var dispIdx = Math.Clamp(GetInt(args, "displayIndex") ?? 0, 0, 3);
                    var fg = _windows.GetForegroundWindowMeta();
                    var scan = await _nara.ScanScreenAsync(dispIdx, _screenshot, fg, ct);
                    if (!scan.Ok)
                    {
                        return (false, $"{scan.Message} Gunakan press_key dengan shortcut situs/browser bawaan jika perlu.");
                    }
                    var names = scan.Elements.Take(10).Select(e => e.Name).ToArray();
                    var scanSummary = $"Elements ({scan.ElementCount}): {string.Join(", ", names)}";
                    pinned.Update(fg.Hwnd, scan.AppName, scan.WindowTitle, lastScanSummary: scanSummary);
                    _nara.UpdatePinnedContext(fg with { AppName = scan.AppName, Title = scan.WindowTitle }, lastScanSummary: scanSummary);
                    return (true, $"Scan {scan.AppName} selesai ({scan.ElementCount} elemen): {string.Join(", ", names)}.");
                }

                case "type_text":
                {
                    var text = GetStr(args, "text") ?? "";
                    if (string.IsNullOrEmpty(text))
                    {
                        return (false, "Teks yang akan diketik kosong.");
                    }
                    var pressEnter = GetBool(args, "pressEnter") == true;
                    _input.TypeText(text);
                    if (pressEnter)
                    {
                        await Task.Delay(40, ct);
                        _input.SendKeyCombo(new[] { "ENTER" });
                    }
                    var preview = text.Length > 48 ? text[..48] + "..." : text;
                    return (true, pressEnter ? $"Mengetik \"{preview}\" lalu tekan Enter." : $"Mengetik \"{preview}\".");
                }

                case "refryt_control":
                {
                    var act = (GetStr(args, "action") ?? "play_pause").ToLowerInvariant();
                    string key = act switch
                    {
                        "next" => "MEDIA_NEXT",
                        "prev" or "previous" => "MEDIA_PREV",
                        "vol_up" => "VOLUME_UP",
                        "vol_down" => "VOLUME_DOWN",
                        _ => "MEDIA_PLAY_PAUSE"
                    };
                    var ok = _input.SendKeyCombo(new[] { key });
                    var np = _refryt?.GetSnapshot().NowPlaying?.Title;
                    return (ok, np is not null ? $"Kontrol Refryt ({act}) dikirim. Sekarang: {np}." : $"Kontrol media ({act}) dikirim.");
                }

                case "press_key":
                {
                    var keyList = ParseKeyTokens(args);
                    if (keyList.Count == 0) return (false, "Tombol keyboard tidak valid.");
                    if (!keyList.All(k => InputService.TryResolveVirtualKey(k, out _)))
                    {
                        return (false, "Token bukan shortcut/tombol valid. Gunakan tool type_text untuk mengetik kata atau kalimat.");
                    }
                    var ok = _input.SendKeyCombo(keyList);
                    var combo = string.Join("+", keyList);
                    if (ok) _dbStore?.RecordNaraCommandPattern($"hotkey:{combo}", $"Tekan {combo}", "hotkey", combo);
                    return (ok, ok ? $"Tombol {combo} ditekan." : $"Gagal menekan tombol {combo}.");
                }

                case "window_action":
                {
                    var act = GetStr(args, "action") ?? "minimize";
                    var app = GetStr(args, "app");
                    var res = _windows.ExecuteWindowAction(act, app);
                    if (res.Ok)
                    {
                        var payload = string.IsNullOrWhiteSpace(app) ? act : $"{act}:{app}";
                        _dbStore?.RecordNaraCommandPattern($"window:{payload}", $"{act} {app}".Trim(), "window_action", payload);
                        SyncSessionPinnedWindow(_windows.GetForegroundWindowMeta(), null, sessionId);
                    }
                    return res;
                }

                case "save_memory":
                {
                    if (_dbStore is null) return (false, "Penyimpanan memory tidak tersedia.");
                    var trigger = (GetStr(args, "trigger") ?? "").Trim();
                    var actionType = (GetStr(args, "actionType") ?? "instruction").Trim();
                    var actionPayload = (GetStr(args, "actionPayload") ?? "").Trim();
                    var desc = (GetStr(args, "description") ?? "").Trim();
                    if (string.IsNullOrWhiteSpace(trigger) || string.IsNullOrWhiteSpace(actionPayload))
                    {
                        return (false, "Sebutkan nama trigger dan aksinya untuk disimpan ke memory.");
                    }

                    // Reuse existing id if the same trigger already exists so updating never creates duplicates.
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

                    return (true, $"Memory tersimpan: \"{saved.TriggerPhrase}\" -> [{saved.ActionType}] {saved.ActionPayload} (total {updatedList.Count} memory aktif).");
                }

                case "list_memories":
                {
                    if (_dbStore is null) return (false, "Penyimpanan memory tidak tersedia.");
                    var items = ReloadKnownMemories(sessionId);
                    if (items.Count == 0)
                    {
                        return (true, "Belum ada memory yang tersimpan.");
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
                    if (_dbStore is null) return (false, "Penyimpanan memory tidak tersedia.");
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
                    if (mem is null) return (false, "Memory yang dimaksud belum tersimpan.");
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

                default:
                    return (false, $"Tool '{name}' tidak dikenali.");
            }
        }
        catch (Exception ex)
        {
            return (false, $"Gagal menjalankan {name}: {ex.Message}");
        }
    }

    private async Task<(bool Ok, string Summary)> ExecuteCloseTabsAsync(JsonElement? args, CancellationToken ct)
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
            return (ok, msg ?? err ?? (ok ? "Tab browser ditutup." : "Gagal menutup tab browser."));
        }

        // Fallback to Ctrl+W ONLY when extension is offline and no multi-index/query was requested
        if (hasSpecificTarget)
        {
            return (false, "Browser Extension sedang offline sehingga tidak bisa menutup tab spesifik. Pastikan extension CoreDeck aktif di Helium/Chrome.");
        }

        var sent = _input.SendCloseTab();
        return (sent, sent ? "Tab aktif ditutup (Ctrl+W, extension offline)." : "Gagal menutup tab.");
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

    public async Task<(bool Ok, bool Active, string Message)> ControlAutoScrollAsync(
        string? rawDirection,
        int? rawSpeed,
        CancellationToken ct = default)
    {
        var dir = (rawDirection ?? "stop").Trim().ToLowerInvariant();
        if (dir is not ("down" or "up" or "stop"))
        {
            return (false, IsAutoScrollActive, "Arah auto-scroll harus 'down', 'up', atau 'stop'.");
        }

        var speed = Math.Clamp(rawSpeed ?? 110, 20, 600);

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
            await EmitLiveActivityAsync(active: false, id: "auto_scroll", label: "Auto-scroll berhenti", canStop: true);
            return (true, false, "Auto-scroll dihentikan.");
        }

        var dirLabel = dir == "up" ? "naik" : "turun";
        var fg = _windows.GetForegroundWindowMeta();

        // 1. Prefer silky browser requestAnimationFrame loop when foreground is a browser & extension connected (0 tokens!)
        if (_browser is { IsConnected: true } && (fg.Hwnd == 0 || IsBrowserWindow(fg)))
        {
            var (ok, data, err) = await _browser.SendCommandAsync("auto_scroll", new
            {
                direction = dir,
                speed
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
                return (true, true, msg ?? $"{label} aktif di browser.");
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
            // ~1.1 Win32 wheel units per pixel/sec -> smooth continuous motion at 20Hz
            double unitsPerTick = speed * 1.1 * 0.05;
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
        return (true, true, $"{desktopLabel} aktif.");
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
        var manifest = new
        {
            app = "CoreDeck Agent",
            version = LocalApiHost.AgentVersion,
            assistant = "Nara",
            languages = new[] { "id-ID", "en-US" },
            browserExtensionConnected = _browser?.IsConnected == true,
            autoScrollActive = IsAutoScrollActive,
            providers = new
            {
                active = cfg?.Provider ?? "auto",
                gemini = cfg?.GeminiConfigured ?? IsConfigured,
                openRouter = cfg?.OpenRouterConfigured ?? false,
                groq = cfg?.GroqConfigured ?? false
            },
            capabilities = new object[]
            {
                new { category = "apps_windows", tools = new[] { "open_app", "open_url", "window_action", "switch_monitor", "take_screenshot" } },
                new { category = "browser_extension", tools = new[] { "browser_dom_action", "close_tab", "close_tabs", "auto_scroll" }, notes = "Universal <video> play/pause/mute/volume, TikTok bookmark_video, precision multi-tab close skipping pinned tabs." },
                new { category = "desktop_vision", tools = new[] { "click_on_screen", "scan_screen" }, notes = "Vision click & screen scan for desktop apps like Antigravity, VS Code, Discord." },
                new { category = "input_scroll", tools = new[] { "type_text", "press_key", "scroll_screen", "auto_scroll" } },
                new { category = "audio_media_discord", tools = new[] { "audio_control", "refryt_control", "discord_voice" } },
                new { category = "memory", tools = new[] { "save_memory", "list_memories", "run_memory" } }
            }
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

    private static List<string> ParseKeyTokens(JsonElement? args)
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
                    if (!string.IsNullOrEmpty(s)) list.Add(s.ToUpperInvariant());
                }
            }
            else if (keysEl.ValueKind == JsonValueKind.String)
            {
                var raw = keysEl.GetString() ?? "";
                foreach (var part in raw.Split(new[] { '+', ',', ' ' }, StringSplitOptions.RemoveEmptyEntries))
                {
                    list.Add(part.Trim().ToUpperInvariant());
                }
            }
        }
        else if (args.Value.TryGetProperty("key", out var singleEl) && singleEl.ValueKind == JsonValueKind.String)
        {
            var raw = singleEl.GetString() ?? "";
            foreach (var part in raw.Split(new[] { '+', ',', ' ' }, StringSplitOptions.RemoveEmptyEntries))
            {
                list.Add(part.Trim().ToUpperInvariant());
            }
        }
        return list;
    }

    public static string BuildSetupPayload(
        string model,
        bool isEn,
        bool manualVad = false,
        bool includeThinkingBudgetZero = true,
        IReadOnlyList<NaraMemoryRecord>? memories = null,
        string? pinnedContextBlock = null)
    {
        var sysText = isEn
            ? "You are Nara, CoreDeck's calm, concise Windows PC assistant. " +
              "STRICT LANGUAGE RULE: ONLY transcribe and respond in Bahasa Indonesia or English. STRICTLY FORBID Hindi, Devanagari, Arabic, CJK, Cyrillic, or any other language/script. " +
              "LANGUAGE CONSISTENCY: If the user speaks English, reply strictly in English. If the user speaks Bahasa Indonesia, reply strictly in Bahasa Indonesia. " +
              "Reply ONCE concisely in 1-2 short sentences with zero internal thinking narration. " +
              "STRICT TOOL ROUTING RULES: " +
              "(1) browser_dom_action, close_tab, and close_tabs are ONLY for browser windows (Helium, Chrome, Edge, Brave). If the active foreground window is a desktop app (e.g. Antigravity, VS Code, Discord, Spotify, Explorer), NEVER call browser_dom_action — ALWAYS use click_on_screen or scan_screen (Vision) for UI clicks! " +
              "(2) ALWAYS use type_text to type any text, words, messages, or sentences (optionally pressEnter=true). NEVER misuse press_key for typing text — press_key is ONLY for single keys or shortcuts (F11, WIN+DOWN, CTRL+SHIFT+T, ALT+TAB, ESC). " +
              "(3) To bookmark or save a TikTok video, ALWAYS call browser_dom_action(action='bookmark_video') — NEVER press CTRL+D. " +
              "(4) For closing tabs, ALWAYS use close_tab / close_tabs (which uses Browser Extension tabId and protects pinned tabs like WhatsApp Web by default; use indices:[1,3] for multiple tabs or query:'WhatsApp' to close a named pinned tab). " +
              "(5) MEMORY TRUTH RULE: You are STRICTLY FORBIDDEN from claiming 'saved' or 'sudah tersimpan' BEFORE TOOL_CALL save_memory has executed and returned ok:true! Use list_memories to check saved memories and run_memory to run one. " +
              "(6) Use get_capabilities when user asks what you or CoreDeck can do (never dump source code). Use auto_scroll(direction='down'|'up'|'stop', speed=110) for hands-free smooth reading/scrolling. Prefer Helium browser unless user says Chrome.\n\n" +
              NaraAssistantService.BuiltInWebShortcutCheatSheet
            : "Kamu adalah Nara, asisten PC Windows CoreDeck yang ramah, singkat, dan natural. " +
              "ATURAN BAHASA KETAT: HANYA transkripsi dan balas dalam Bahasa Indonesia atau English. DILARANG KERAS memakai Hindi, Devanagari, Arab, CJK, atau aksara/bahasa lain. " +
              "KONSISTENSI BAHASA: Jika user bicara Bahasa Indonesia, balas dalam Bahasa Indonesia. Jika user bicara English, balas dalam English. " +
              "Jawab 1-2 kalimat singkat satu kali saja tanpa narasi berpikir internal. " +
              "ATURAN ROUTING TOOL KETAT: " +
              "(1) browser_dom_action, close_tab, dan close_tabs HANYA untuk jendela browser (Helium, Chrome, Edge, Brave). Jika aplikasi aktif di layar adalah desktop app (misal Antigravity, VS Code, Discord, Spotify, Explorer), JANGAN pakai browser_dom_action — SELALU gunakan click_on_screen atau scan_screen (Vision) untuk klik UI! " +
              "(2) SELALU gunakan type_text untuk mengetik teks/kata/kalimat (opsional pressEnter=true). JANGAN PERNAH menyalahgunakan press_key untuk mengetik kalimat — press_key HANYA untuk tombol/shortcut (F11, WIN+DOWN, CTRL+SHIFT+T, ALT+TAB, ESC). " +
              "(3) Untuk bookmark/simpan video TikTok, SELALU pakai browser_dom_action(action='bookmark_video') — JANGAN PERNAH tekan CTRL+D! " +
              "(4) Untuk menutup tab browser, SELALU pakai close_tab / close_tabs (memakai Browser Extension dan otomatis melindungi tab pinned seperti WhatsApp Web; pakai indices:[1,3] untuk banyak tab atau query:'WhatsApp' jika user memang menyebut nama tab pinned). " +
              "(5) ATURAN MEMORY KETAT: DILARANG KERAS bilang 'sudah tersimpan' atau 'saved' SEBELUM TOOL_CALL save_memory benar-benar dieksekusi dan mengembalikan ok:true! Pakai list_memories untuk cek daftar memory dan run_memory untuk menjalankannya. " +
              "(6) Pakai get_capabilities jika user bertanya apa saja fitur CoreDeck (jangan pernah dump source code). Pakai auto_scroll(direction='down'|'up'|'stop', speed=110) untuk scroll otomatis halus. Prioritaskan Helium kecuali user menyebut Chrome.\n\n" +
              NaraAssistantService.BuiltInWebShortcutCheatSheet;

        if (!string.IsNullOrWhiteSpace(pinnedContextBlock))
        {
            sysText += $"\n\nPinned active session context (retain until user switches tab/window):\n{pinnedContextBlock}";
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
            : new
            {
                automaticActivityDetection = new
                {
                    disabled = false,
                    silenceDurationMs = 1300
                }
            };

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
                        functionDeclarations = new object[]
                        {
                            new
                            {
                                name = "open_app",
                                description = "Open, focus, or close an entire Windows desktop application (e.g. helium, chrome, discord, spotify, refryt, vscode, obs, explorer, settings).",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        app = new { type = "STRING", description = "Application name such as helium, chrome, discord, spotify, vscode, obs." },
                                        action = new { type = "STRING", description = "open, focus, or close" }
                                    },
                                    required = new[] { "app" }
                                }
                            },
                            new
                            {
                                name = "open_url",
                                description = "Open an https URL on PC (defaults to Helium browser unless browser='chrome').",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        url = new { type = "STRING", description = "Full https:// URL to open." },
                                        browser = new { type = "STRING", description = "Optional: helium or chrome" }
                                    },
                                    required = new[] { "url" }
                                }
                            },
                            new
                            {
                                name = "close_tab",
                                description = "Close browser tab(s) via Browser Extension tabId (NEVER Ctrl+W when extension connected). Skips pinned tabs by default so pinned tabs like WhatsApp Web stay safe unless user names the tab in 'query'.",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        index = new { type = "INTEGER", description = "Optional 1-based index among unpinned tabs in the active window." },
                                        indices = new
                                        {
                                            type = "ARRAY",
                                            items = new { type = "INTEGER" },
                                            description = "Optional list of 1-based unpinned tab indices to close together (e.g. [1, 3])."
                                        },
                                        query = new { type = "STRING", description = "Optional tab title or URL keyword (allows closing a pinned tab when explicitly named)." },
                                        allowPinned = new { type = "BOOLEAN", description = "Default false for index/active tab, true when matching by query." }
                                    }
                                }
                            },
                            new
                            {
                                name = "close_tabs",
                                description = "Close one or multiple browser tabs precisely by 1-based unpinned indices (e.g. [1, 3]) or by title/URL query via Browser Extension. Pinned tabs are skipped by default unless explicitly named.",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        indices = new
                                        {
                                            type = "ARRAY",
                                            items = new { type = "INTEGER" },
                                            description = "1-based indices among unpinned tabs, e.g. [1, 3]."
                                        },
                                        query = new { type = "STRING", description = "Tab title or URL match (e.g. 'WhatsApp', 'YouTube')." },
                                        allowPinned = new { type = "BOOLEAN" },
                                        closeAll = new { type = "BOOLEAN", description = "Close all tabs matching query." }
                                    }
                                }
                            },
                            new
                            {
                                name = "scroll_screen",
                                description = "Scroll the active PC window up, down, left, or right in discrete steps.",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        direction = new { type = "STRING", description = "up, down, left, or right" },
                                        steps = new { type = "INTEGER", description = "Multiplier 1 to 5" }
                                    },
                                    required = new[] { "direction" }
                                }
                            },
                            new
                            {
                                name = "auto_scroll",
                                description = "Start or stop smooth continuous local auto-scroll (uses 0-token requestAnimationFrame in browser or low-CPU Win32 timer in desktop apps).",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        direction = new { type = "STRING", description = "down, up, or stop" },
                                        speed = new { type = "INTEGER", description = "Scroll speed in px/s (20-600, default 110)" }
                                    },
                                    required = new[] { "direction" }
                                }
                            },
                            new
                            {
                                name = "audio_control",
                                description = "Adjust PC master volume (0-100 or relative delta), mute/unmute master audio, or mute/unmute PC microphone.",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        volumePercent = new { type = "INTEGER" },
                                        deltaPercent = new { type = "INTEGER" },
                                        muteMaster = new { type = "BOOLEAN" },
                                        muteMic = new { type = "BOOLEAN" }
                                    }
                                }
                            },
                            new
                            {
                                name = "take_screenshot",
                                description = "Capture PC screenshot and save flat to Downloads\\CoreDeck.",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        allScreens = new { type = "BOOLEAN", description = "True to capture all monitors." }
                                    }
                                }
                            },
                            new
                            {
                                name = "switch_monitor",
                                description = "Switch target monitor index (0 = Monitor 1, 1 = Monitor 2).",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        displayIndex = new { type = "INTEGER" }
                                    },
                                    required = new[] { "displayIndex" }
                                }
                            },
                            new
                            {
                                name = "browser_dom_action",
                                description = "ONLY for active browser windows (Helium, Chrome, Edge, Brave). Control page & universal <video> players (YouTube, TikTok, Bilibili, anime players): play_pause, mute, unmute, toggle_mute, volume_up, volume_down, bookmark_video, save_video, like, next, prev, scroll_down, scroll_up, click_video, click_text, close_tab. NEVER use on desktop apps!",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        action = new { type = "STRING" },
                                        text = new { type = "STRING" },
                                        index = new { type = "INTEGER" }
                                    },
                                    required = new[] { "action" }
                                }
                            },
                            new
                            {
                                name = "click_on_screen",
                                description = "Use Vision to locate and click any visible UI element, icon, button, or link on the PC screen. REQUIRED for desktop apps (Antigravity, VS Code, Discord, Spotify, Explorer) or canvas/non-DOM UI.",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        target = new { type = "STRING", description = "Visual description of the button/icon/text to click." },
                                        displayIndex = new { type = "INTEGER", description = "Optional monitor index (0 = Monitor 1, 1 = Monitor 2)." }
                                    },
                                    required = new[] { "target" }
                                }
                            },
                            new
                            {
                                name = "scan_screen",
                                description = "Scan the active PC window with Vision to map & cache clickable UI elements (zero extra quota on subsequent clicks).",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        displayIndex = new { type = "INTEGER", description = "Optional monitor index (0 = Monitor 1, 1 = Monitor 2)." }
                                    }
                                }
                            },
                            new
                            {
                                name = "type_text",
                                description = "Type arbitrary text, words, messages, code, or search queries into the focused input field on PC. ALWAYS use this instead of press_key when typing text!",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        text = new { type = "STRING", description = "Exact text to type." },
                                        pressEnter = new { type = "BOOLEAN", description = "Optional: press Enter right after typing." }
                                    },
                                    required = new[] { "text" }
                                }
                            },
                            new
                            {
                                name = "refryt_control",
                                description = "Control Refryt music playback (play_pause, next, prev, vol_up, vol_down).",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        action = new { type = "STRING" }
                                    },
                                    required = new[] { "action" }
                                }
                            },
                            new
                            {
                                name = "press_key",
                                description = "Press ONLY single keyboard keys or shortcut combos (e.g. 'F11', 'WIN+DOWN', 'CTRL+SHIFT+T', 'ALT+TAB', 'ESC'). NEVER use to type words/sentences (use type_text) and NEVER use CTRL+D for TikTok bookmarks (use browser_dom_action bookmark_video).",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        keys = new { type = "STRING", description = "Key or combo separated by '+', e.g. 'F11' or 'CTRL+SHIFT+T'." }
                                    },
                                    required = new[] { "keys" }
                                }
                            },
                            new
                            {
                                name = "window_action",
                                description = "Minimize, maximize, restore, focus, or close the active window or a specific app window.",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        action = new { type = "STRING", description = "minimize, maximize, restore, focus, or close" },
                                        app = new { type = "STRING", description = "Optional app or window name; omit for current active window." }
                                    },
                                    required = new[] { "action" }
                                }
                            },
                            new
                            {
                                name = "save_memory",
                                description = "Save a permanent custom skill/trigger into Nara Memory SQLite DB when user says 'save memory' or 'ingat ini'. NEVER claim saved until this tool returns ok:true.",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        trigger = new { type = "STRING", description = "Trigger phrase user will say, e.g. 'mode fokus'." },
                                        actionType = new { type = "STRING", description = "hotkey, open_app, open_url, window_action, macro, or instruction" },
                                        actionPayload = new { type = "STRING", description = "Payload such as 'F11', 'helium', 'https://...', or 'open_app:helium; hotkey:F11'" },
                                        description = new { type = "STRING", description = "Short human-readable description" }
                                    },
                                    required = new[] { "trigger", "actionType", "actionPayload" }
                                }
                            },
                            new
                            {
                                name = "list_memories",
                                description = "List all permanent user memories/skills currently stored in Nara SQLite DB.",
                                parameters = new { type = "OBJECT", properties = new { } }
                            },
                            new
                            {
                                name = "run_memory",
                                description = "Execute a saved user memory/skill by trigger phrase or id.",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        id = new { type = "STRING" },
                                        trigger = new { type = "STRING" }
                                    }
                                }
                            },
                            new
                            {
                                name = "get_capabilities",
                                description = "Return a concise JSON manifest of CoreDeck's capabilities, tools, and active providers (never source code).",
                                parameters = new { type = "OBJECT", properties = new { } }
                            },
                            new
                            {
                                name = "discord_voice",
                                description = "Control Discord voice (join, leave, mute, unmute, deafen, undeafen).",
                                parameters = new
                                {
                                    type = "OBJECT",
                                    properties = new
                                    {
                                        action = new { type = "STRING" },
                                        guildQuery = new { type = "STRING" },
                                        channelQuery = new { type = "STRING" }
                                    },
                                    required = new[] { "action" }
                                }
                            }
                        }
                    }
                }
            }
        };

        return JsonSerializer.Serialize(payload);
    }

    private static string? GetStr(JsonElement? el, string prop)
        => el.HasValue && el.Value.ValueKind == JsonValueKind.Object &&
           el.Value.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString()
            : null;

    private static int? GetInt(JsonElement? el, string prop)
        => el.HasValue && el.Value.ValueKind == JsonValueKind.Object &&
           el.Value.TryGetProperty(prop, out var v) && v.TryGetInt32(out var n)
            ? n
            : null;

    private static bool? GetBool(JsonElement? el, string prop)
        => el.HasValue && el.Value.ValueKind == JsonValueKind.Object &&
           el.Value.TryGetProperty(prop, out var v) && (v.ValueKind == JsonValueKind.True || v.ValueKind == JsonValueKind.False)
            ? v.GetBoolean()
            : null;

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
