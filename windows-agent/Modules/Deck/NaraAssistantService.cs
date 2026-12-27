using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net.Http;
using System.Net.WebSockets;
using System.Security;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record NaraOllamaIntentResult(
    bool Ok,
    string Intent,
    string? Target,
    string? SecondaryTarget,
    int? NumberValue,
    string? Reply,
    string? Provider);

/// <summary>
/// Free, on-demand backend for Nara Voice Assistant:
/// 1. Microsoft Edge Neural TTS (`en-US-AvaMultilingualNeural`, natural ID + EN, zero API key)
///    with lightweight in-memory phrase cache.
/// 2. Silent on-demand Ollama local LLM fallback (`qwen2.5:3b` on http://127.0.0.1:11434) with
///    short `keep_alive` so RAM/GPU stay completely clean when idle.
/// </summary>
public sealed class NaraAssistantService
{
    public const string DefaultIndonesianVoice = "en-US-AvaMultilingualNeural";
    public const string DefaultEnglishVoice = "en-US-AvaMultilingualNeural";
    public const string DefaultOllamaModel = "qwen2.5:3b";
    public const string OllamaBaseUrl = "http://127.0.0.1:11434";

    private static readonly HttpClient OllamaHttp = new() { Timeout = TimeSpan.FromSeconds(35) };
    private static readonly HttpClient PingHttp = new() { Timeout = TimeSpan.FromMilliseconds(1200) };

    public static string OllamaLogPath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "CoreDeck",
        "logs",
        "nara_ollama.log");

    private static void AppendOllamaLog(string line)
    {
        try
        {
            var path = OllamaLogPath;
            var dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            if (File.Exists(path) && new FileInfo(path).Length > 128 * 1024)
            {
                File.WriteAllText(path, string.Empty);
            }
            File.AppendAllText(path, $"[{DateTimeOffset.Now:HH:mm:ss.fff}] {line}{Environment.NewLine}");
        }
        catch { }
    }

    private static readonly HashSet<string> AllowedIntents = new(StringComparer.OrdinalIgnoreCase)
    {
        "muteMic", "unmuteMic", "toggleMic",
        "setVolume", "volumeUp", "volumeDown",
        "lockPc", "sleepPc", "shutdownPc", "restartPc",
        "screenshot", "screenshotAll", "applyProfile",
        "mediaPlayPause", "mediaNext", "mediaPrev",
        "switchMonitor",
        "openApp", "focusApp", "closeApp",
        "webSearch",
        "discordSearchGuild", "discordJoinVoice", "discordLeaveVoice",
        "reply", "chat", "unknown"
    };

    private readonly ConcurrentDictionary<string, byte[]> _ttsCache = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim _ollamaStartLock = new(1, 1);

    public static string ResolveVoiceForLocale(string? locale)
    {
        var clean = (locale ?? string.Empty).Trim().ToLowerInvariant();
        return clean.StartsWith("en") ? DefaultEnglishVoice : DefaultIndonesianVoice;
    }

    private const string EdgeTrustedClientToken = "6A5AA1D4EAFF4E9FB37E23D68491D6F4";
    private const string EdgeSecMsGecVersion = "1-130.0.2849.68";

    public async Task<(bool Ok, byte[] AudioBytes, string Voice, string? Error)> SynthesizeNeuralTtsAsync(
        string? rawText,
        string? locale,
        CancellationToken ct = default)
    {
        var text = (rawText ?? string.Empty).Trim();
        var voice = ResolveVoiceForLocale(locale);
        if (string.IsNullOrWhiteSpace(text))
        {
            return (false, Array.Empty<byte>(), voice, "Teks kosong.");
        }
        if (text.Length > 320) text = text[..320];

        var cacheKey = $"{voice}|{text}";
        if (_ttsCache.TryGetValue(cacheKey, out var cached) && cached.Length > 0)
        {
            return (true, cached, voice, null);
        }

        // 1. Primary: Pure C# native Microsoft Edge Neural TTS WebSocket (zero Python/API key needed!)
        try
        {
            var nativeMp3 = await SynthesizeViaNativeEdgeWebSocketAsync(voice, text, ct);
            if (nativeMp3.Length >= 128)
            {
                if (_ttsCache.Count >= 32) _ttsCache.Clear();
                _ttsCache[cacheKey] = nativeMp3;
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

            if (_ttsCache.Count >= 32) _ttsCache.Clear();
            _ttsCache[cacheKey] = bytes;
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
        ws.Options.SetRequestHeader("Origin", "chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold");
        ws.Options.SetRequestHeader("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0");
        ws.Options.SetRequestHeader("Pragma", "no-cache");
        ws.Options.SetRequestHeader("Cache-Control", "no-cache");

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(TimeSpan.FromSeconds(8));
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
            $"<voice name='{voice}'><prosody pitch='+0Hz' rate='+4%' volume='+0%'>{escapedText}</prosody></voice></speak>";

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

    public async Task<NaraOllamaIntentResult> ResolveIntentWithOllamaAsync(
        string? rawTranscript,
        string? locale,
        CancellationToken ct = default)
    {
        var transcript = (rawTranscript ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(transcript) || transcript.Length > 300)
        {
            return new NaraOllamaIntentResult(false, "unknown", null, null, null, null, "ollama");
        }

        var isEn = (locale ?? "id_ID").Trim().ToLowerInvariant().StartsWith("en");

        try
        {
            AppendOllamaLog($"RESOLVE start transcript=\"{transcript}\" locale={locale}");
            var ready = await EnsureOllamaRunningOnDemandAsync(ct);
            AppendOllamaLog($"RESOLVE ollama_ready={ready}");
            if (!ready)
            {
                return new NaraOllamaIntentResult(false, "unknown", null, null, null, null, "ollama_offline");
            }

            var systemPrompt = BuildIntentSystemPrompt(isEn);
            var reqBody = JsonSerializer.Serialize(new
            {
                model = DefaultOllamaModel,
                stream = false,
                format = "json",
                keep_alive = "2m",
                options = new
                {
                    temperature = 0.25,
                    num_predict = 180
                },
                messages = new object[]
                {
                    new { role = "system", content = systemPrompt },
                    new { role = "user", content = transcript }
                }
            });

            using var content = new StringContent(reqBody, Encoding.UTF8, "application/json");
            using var resp = await OllamaHttp.PostAsync($"{OllamaBaseUrl}/api/chat", content, ct);
            var rawJson = await resp.Content.ReadAsStringAsync(ct);
            AppendOllamaLog($"RESOLVE http={(int)resp.StatusCode} bodyLen={rawJson.Length}");
            if (!resp.IsSuccessStatusCode)
            {
                AppendOllamaLog($"RESOLVE http_error body={rawJson}");
                return new NaraOllamaIntentResult(false, "unknown", null, null, null, null, "ollama_http_error");
            }

            using var doc = JsonDocument.Parse(rawJson);
            string? modelContent = null;
            if (doc.RootElement.TryGetProperty("message", out var msgEl) &&
                msgEl.TryGetProperty("content", out var cntEl))
            {
                modelContent = cntEl.GetString();
            }

            AppendOllamaLog($"RESOLVE model_json={modelContent}");
            var parsed = ParseOllamaModelJson(modelContent);
            AppendOllamaLog($"RESOLVE parsed ok={parsed.Ok} intent={parsed.Intent} target={parsed.Target} secondary={parsed.SecondaryTarget} num={parsed.NumberValue} reply={parsed.Reply}");
            return parsed;
        }
        catch (Exception ex)
        {
            AppendOllamaLog($"RESOLVE exception={ex.GetType().Name}: {ex.Message}");
            return new NaraOllamaIntentResult(false, "unknown", null, null, null, null, "ollama_error");
        }
    }

    public static NaraOllamaIntentResult ParseOllamaModelJson(string? modelJson)
    {
        if (string.IsNullOrWhiteSpace(modelJson))
        {
            return new NaraOllamaIntentResult(false, "unknown", null, null, null, null, "ollama");
        }

        try
        {
            var trimmed = modelJson.Trim();
            // Strip optional markdown code fences if model emits them
            if (trimmed.StartsWith("```"))
            {
                var firstNewline = trimmed.IndexOf('\n');
                var lastFence = trimmed.LastIndexOf("```", StringComparison.Ordinal);
                if (firstNewline > 0 && lastFence > firstNewline)
                {
                    trimmed = trimmed[(firstNewline + 1)..lastFence].Trim();
                }
            }

            using var doc = JsonDocument.Parse(trimmed);
            var root = doc.RootElement;

            var intentRaw = root.TryGetProperty("intent", out var iEl) ? (iEl.GetString() ?? "unknown").Trim() : "unknown";
            var matchedIntent = AllowedIntents.FirstOrDefault(a => string.Equals(a, intentRaw, StringComparison.OrdinalIgnoreCase))
                                ?? "unknown";

            string? target = root.TryGetProperty("target", out var tEl) && tEl.ValueKind == JsonValueKind.String
                ? tEl.GetString()?.Trim()
                : null;
            string? secondary = root.TryGetProperty("secondaryTarget", out var sEl) && sEl.ValueKind == JsonValueKind.String
                ? sEl.GetString()?.Trim()
                : null;
            int? num = null;
            if (root.TryGetProperty("numberValue", out var nEl))
            {
                if (nEl.ValueKind == JsonValueKind.Number && nEl.TryGetInt32(out var iv)) num = iv;
                else if (nEl.ValueKind == JsonValueKind.String && int.TryParse(nEl.GetString(), out var pv)) num = pv;
            }
            string? reply = root.TryGetProperty("reply", out var rEl) && rEl.ValueKind == JsonValueKind.String
                ? rEl.GetString()?.Trim()
                : null;
            if (reply is not null && reply.Length > 320) reply = reply[..320];

            if (string.Equals(matchedIntent, "chat", StringComparison.OrdinalIgnoreCase))
            {
                matchedIntent = "reply";
            }
            else if (string.Equals(matchedIntent, "unknown", StringComparison.OrdinalIgnoreCase) &&
                     !string.IsNullOrWhiteSpace(reply))
            {
                matchedIntent = "reply";
            }

            // Extra safety: validate whitelisted apps & profiles
            if (matchedIntent is "openApp" or "focusApp" or "closeApp")
            {
                var app = AppLauncherService.ResolveWhitelistedApp(target);
                if (app is null)
                {
                    return new NaraOllamaIntentResult(false, "unknown", null, null, null, reply, "ollama");
                }
                target = app.Id;
            }
            else if (matchedIntent == "applyProfile")
            {
                target = (target ?? "").ToLowerInvariant() switch
                {
                    "gaming" or "game" => "gaming",
                    "watch" or "nonton" => "watch",
                    _ => "work"
                };
            }
            else if (matchedIntent == "webSearch")
            {
                target = (target ?? "google").ToLowerInvariant() is "youtube" or "yt" ? "youtube" : "google";
                if (string.IsNullOrWhiteSpace(secondary))
                {
                    return new NaraOllamaIntentResult(false, "unknown", null, null, null, reply, "ollama");
                }
            }

            var ok = !string.Equals(matchedIntent, "unknown", StringComparison.OrdinalIgnoreCase);
            return new NaraOllamaIntentResult(ok, matchedIntent, target, secondary, num, reply, "ollama:qwen2.5:3b");
        }
        catch
        {
            return new NaraOllamaIntentResult(false, "unknown", null, null, null, null, "ollama_parse_error");
        }
    }

    private static string BuildIntentSystemPrompt(bool isEnglish)
    {
        var defaultLang = isEnglish ? "English" : "casual polite Indonesian";
        return $$"""
            You are Nara, a friendly, concise, natural AI voice assistant inside CoreDeck for Windows.
            Map the user's utterance strictly into ONE JSON object with keys:
            {"intent": string, "target": string|null, "secondaryTarget": string|null, "numberValue": int|null, "reply": string|null}

            Allowed "intent" values ONLY:
            - muteMic, unmuteMic, toggleMic
            - setVolume (numberValue: 0..100), volumeUp, volumeDown
            - lockPc, sleepPc, shutdownPc, restartPc
            - screenshot (primary screen only)
            - screenshotAll (capture all monitors / virtual desktop, e.g. "screenshot semua", "ss semua", "screenshot all screens")
            - applyProfile (target: "gaming"|"work"|"watch")
            - mediaPlayPause, mediaNext, mediaPrev
            - switchMonitor (numberValue: 0 for Mon 1, 1 for Mon 2)
            - openApp, focusApp, closeApp (target ONLY: "chrome"|"discord"|"spotify"|"vscode"|"antigravity"|"explorer"|"settings"|"obs")
            - webSearch (target: "google"|"youtube", secondaryTarget: search query)
            - discordSearchGuild (target: server name)
            - discordJoinVoice (target: server name or null, secondaryTarget: voice channel name)
            - discordLeaveVoice
            - reply (for ANY general question, greeting, chat, or capability question like "apa aja yang bisa kamu lakuin?" / "what can you do?". Write a natural, concise 1-2 sentence answer in "reply" matching the user's language, defaulting to {{defaultLang}}. CoreDeck capabilities you can mention: kontrol audio/mic, lock/sleep/shutdown PC, buka/tutup app, screenshot 1 atau semua layar, kontrol media, pindah monitor, cari web, dan Discord voice.)
            - unknown (ONLY if the transcript is empty gibberish)

            Prefer "reply" over "unknown" whenever the user asks a normal question or chats with Nara.
            Output ONLY valid JSON. Never include shell commands or unsafe paths.
            """;
    }

    private async Task<bool> EnsureOllamaRunningOnDemandAsync(CancellationToken ct)
    {
        if (await IsOllamaReachableAsync(ct)) return true;

        await _ollamaStartLock.WaitAsync(ct);
        try
        {
            if (await IsOllamaReachableAsync(ct)) return true;

            var ollamaExe = FindOllamaExecutable();
            AppendOllamaLog($"START_ONDEMAND exe={ollamaExe ?? "(null)"}");
            if (ollamaExe is null) return false;

            try
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = ollamaExe,
                    Arguments = "serve",
                    WorkingDirectory = Path.GetDirectoryName(ollamaExe) ?? string.Empty,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    WindowStyle = ProcessWindowStyle.Hidden
                });
            }
            catch (Exception ex)
            {
                AppendOllamaLog($"START_ONDEMAND failed={ex.Message}");
                return false;
            }

            // Wait up to 10s (25 x 400ms) for cold-start ollama serve to bind 127.0.0.1:11434
            for (int i = 0; i < 25; i++)
            {
                await Task.Delay(400, ct);
                if (await IsOllamaReachableAsync(ct))
                {
                    AppendOllamaLog($"START_ONDEMAND ready_after_ms={(i + 1) * 400}");
                    return true;
                }
            }
            AppendOllamaLog("START_ONDEMAND timeout_waiting_for_port_11434");
            return false;
        }
        finally
        {
            _ollamaStartLock.Release();
        }
    }

    private static async Task<bool> IsOllamaReachableAsync(CancellationToken ct)
    {
        try
        {
            using var resp = await PingHttp.GetAsync($"{OllamaBaseUrl}/api/tags", ct);
            return resp.IsSuccessStatusCode;
        }
        catch
        {
            return false;
        }
    }

    private static string? FindOllamaExecutable()
    {
        var candidates = new List<string>
        {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "Ollama", "ollama.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "AppData", "Local", "Programs", "Ollama", "ollama.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Ollama", "ollama.exe")
        };

        var localAppEnv = Environment.GetEnvironmentVariable("LOCALAPPDATA");
        if (!string.IsNullOrWhiteSpace(localAppEnv))
        {
            candidates.Insert(0, Path.Combine(localAppEnv, "Programs", "Ollama", "ollama.exe"));
        }

        foreach (var c in candidates)
        {
            if (!string.IsNullOrWhiteSpace(c) && File.Exists(c)) return c;
        }

        var pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
        foreach (var dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            var cand = Path.Combine(dir.Trim(), "ollama.exe");
            if (File.Exists(cand)) return cand;
        }
        return null;
    }

    private static async Task<bool> RunEdgeTtsProcessAsync(string voice, string text, string outputMp3, CancellationToken ct)
    {
        // Try `python -m edge_tts` first (uses ArgumentList -> zero shell injection!)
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
                psi.ArgumentList.Add("--rate=+4%");
                psi.ArgumentList.Add("--text");
                psi.ArgumentList.Add(text);
                psi.ArgumentList.Add("--write-media");
                psi.ArgumentList.Add(outputMp3);

                using var proc = Process.Start(psi);
                if (proc is null) continue;

                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeoutCts.CancelAfter(TimeSpan.FromSeconds(10));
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
}
