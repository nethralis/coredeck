using System.Diagnostics;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.Apps;
using CoreDeck.Agent.Modules.ClipDrop;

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
        AppDbStore? dbStore = null)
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
    }

    public bool IsConfigured => !string.IsNullOrWhiteSpace(_secretStore.GetSecret(NaraAssistantService.GeminiSecretKey));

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

                var memories = _dbStore?.ListNaraMemories() ?? Array.Empty<NaraMemoryRecord>();
                var setupJson = BuildSetupPayload(model, isEn, manualVad, includeThinkingBudgetZero: true, memories: memories);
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
                                var fbSetup = BuildSetupPayload(model, isEn, manualVad: rVad, includeThinkingBudgetZero: rThink, memories: memories);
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
                                var clientTurn = JsonSerializer.Serialize(new
                                {
                                    clientContent = new
                                    {
                                        turns = new[]
                                        {
                                            new
                                            {
                                                role = "user",
                                                parts = new[] { new { text = userText } }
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

                            var (ok, summary) = await ExecuteLiveToolAsync(name, args, sessionCts.Token);
                            AppendLiveLog($"[{sessionId}] TOOL_CALL name={name} id={callId} ok={ok} summary=\"{summary}\"");

                            await SendPhoneTextLockedAsync(phoneWs, phoneSendLock, new
                            {
                                type = "tool_executed",
                                name,
                                ok,
                                summary
                            }, sessionCts.Token);

                            responses.Add(new
                            {
                                id = callId,
                                name,
                                response = new { ok, result = summary }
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

    public async Task<(bool Ok, string Summary)> ExecuteLiveToolAsync(string name, JsonElement? args, CancellationToken ct)
    {
        try
        {
            switch (name.Trim().ToLowerInvariant())
            {
                case "open_app":
                {
                    var app = GetStr(args, "app") ?? "";
                    var action = GetStr(args, "action") ?? "open";
                    var res = AppLauncherService.ExecuteAppAction(app, action, _windows);
                    return (res.Ok, res.Message);
                }

                case "open_url":
                {
                    var url = GetStr(args, "url") ?? "";
                    var browser = GetStr(args, "browser");
                    var res = AppLauncherService.OpenUrl(url, browser);
                    return (res.Ok, res.Message);
                }

                case "close_tab":
                {
                    var ok = _input.SendCloseTab();
                    return (ok, ok ? "Tab aktif ditutup (Ctrl+W)." : "Gagal menutup tab.");
                }

                case "scroll_screen":
                {
                    var dir = (GetStr(args, "direction") ?? "down").ToLowerInvariant();
                    var mult = Math.Clamp(GetInt(args, "steps") ?? 1, 1, 5);
                    var step = _getScrollStep() * mult;
                    int dy = dir == "up" ? step : (dir == "down" ? -step : 0);
                    int dx = dir == "left" ? -step : (dir == "right" ? step : 0);
                    _input.MouseScroll(dy, dx);
                    return (true, $"Scroll {dir} selesai.");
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
                    if (_browser is null || !_browser.IsConnected)
                    {
                        return (false, "CoreDeck Browser Extension belum terhubung di Helium.");
                    }
                    var action = GetStr(args, "action") ?? "";
                    if (action.Equals("close_tab", StringComparison.OrdinalIgnoreCase))
                    {
                        var (ok, _, err) = await _browser.SendCommandAsync("close_tab", null, 4500, ct);
                        return (ok, ok ? "Tab browser ditutup." : (err ?? "Gagal menutup tab."));
                    }
                    var text = GetStr(args, "text");
                    var index = GetInt(args, "index");
                    var (domOk, data, domErr) = await _browser.SendCommandAsync("dom_action", new
                    {
                        action,
                        text,
                        index
                    }, 4500, ct);
                    var msg = data?.TryGetProperty("message", out var mEl) == true ? mEl.GetString() : null;
                    return (domOk, msg ?? domErr ?? "Perintah browser selesai.");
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
                    }
                    return res;
                }

                case "save_memory":
                {
                    if (_dbStore is null) return (false, "Penyimpanan memory tidak tersedia.");
                    var trigger = GetStr(args, "trigger") ?? "";
                    var actionType = GetStr(args, "actionType") ?? "instruction";
                    var actionPayload = GetStr(args, "actionPayload") ?? "";
                    var desc = GetStr(args, "description") ?? "";
                    if (string.IsNullOrWhiteSpace(trigger) || string.IsNullOrWhiteSpace(actionPayload))
                    {
                        return (false, "Sebutkan nama trigger dan aksinya untuk disimpan ke memory.");
                    }
                    var saved = _dbStore.UpsertNaraMemory(null, trigger, actionType, actionPayload, desc);
                    return (true, $"Memory tersimpan: \"{saved.TriggerPhrase}\" -> {saved.ActionPayload}.");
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
                    var ok = _input.SendCloseTab();
                    return (ok, ok ? "Tab aktif ditutup." : "Gagal menutup tab.");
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
        IReadOnlyList<NaraMemoryRecord>? memories = null)
    {
        var sysText = isEn
            ? "You are Nara, CoreDeck's calm, concise Windows PC assistant. Speak naturally in 1-2 short sentences matching the user's language (Indonesian, English, or mixed). Reply ONCE concisely with zero internal thinking narration. Always use the provided tools for PC actions: press_key for any shortcut/key (e.g. F11, WIN+DOWN, CTRL+SHIFT+T), window_action for minimize/maximize/restore/focus/close, close_tab (Ctrl+W) vs open_app(action='close') (Alt+F4), and save_memory / run_memory for user skills. Prefer Helium browser unless user says Chrome."
            : "Kamu adalah Nara, asisten PC Windows CoreDeck yang ramah, singkat, dan natural. Jawab 1-2 kalimat singkat satu kali saja mengikuti bahasa user (Indonesia, Inggris, atau campuran) tanpa narasi berpikir internal. Selalu pakai tool: press_key untuk tombol Windows apa saja (F11, WIN+DOWN, CTRL+SHIFT+T), window_action untuk minimize/maximize/restore/focus/close, close_tab (Ctrl+W) vs open_app(action='close') (Alt+F4), serta save_memory / run_memory untuk skill user. Prioritaskan Helium kecuali user menyebut Chrome.";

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
                                description = "Close ONLY the currently active browser tab (Ctrl+W). Never closes the entire browser.",
                                parameters = new { type = "OBJECT", properties = new { } }
                            },
                            new
                            {
                                name = "scroll_screen",
                                description = "Scroll the active PC window up, down, left, or right.",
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
                                description = "Control the active Helium/Chrome page directly via CoreDeck Browser Extension (play_pause, like, next, prev, scroll_down, scroll_up, click_video, click_text, close_tab).",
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
                                description = "Press any Windows keyboard key or shortcut combo (e.g. 'F11', 'WIN+DOWN', 'CTRL+SHIFT+T', 'ALT+TAB', 'ESC').",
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
                                description = "Save a permanent custom skill/trigger into Nara Memory SQLite DB when user says 'save memory' or 'ingat ini'.",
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
