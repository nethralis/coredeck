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
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Media;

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
    IReadOnlyList<NaraActionStep> Actions);

public sealed record NaraPublicConfig(
    string Provider,
    bool GeminiConfigured,
    string? GeminiKeyHint,
    bool GroqConfigured,
    string? GroqKeyHint,
    string TtsVoice,
    bool OpenRouterConfigured = false,
    string? OpenRouterKeyHint = null);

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
    string? Detail);

public sealed record NaraUsageSnapshot(
    bool Ok,
    IReadOnlyList<NaraProviderUsage> Providers);

/// <summary>
/// Cloud-powered, zero-local-VRAM backend for Nara Assistant:
/// 1. Microsoft Edge Neural TTS (`en-US-AvaMultilingualNeural`, natural ID + EN, zero API key)
///    with fast native C# WebSocket streaming, emoji/markdown sanitization, and phrase caching.
/// 2. Google Gemini Flash primary (`gemini-3.8-flash` -> `gemini-3.5-flash-lite` -> `gemini-flash-latest`)
///    + optional Groq (`llama-3.3-70b-versatile`) with API keys stored strictly in Windows DPAPI.
/// </summary>
public sealed class NaraAssistantService
{
    public const string DefaultIndonesianVoice = "en-US-AvaMultilingualNeural";
    public const string DefaultEnglishVoice = "en-US-AvaMultilingualNeural";

    public const string GeminiPrimaryModel = "gemini-3.8-flash";
    public const string GeminiFallbackModel = "gemini-3.5-flash-lite";
    public const string GeminiLatestFallbackModel = "gemini-flash-latest";
    public const string OpenRouterPrimaryModel = "google/gemini-2.0-flash-exp:free";
    public const string OpenRouterFallbackModel = "meta-llama/llama-3.3-70b-instruct:free";
    public const string GroqDefaultModel = "llama-3.3-70b-versatile";

    public const string GeminiSecretKey = "nara.gemini_api_key";
    public const string OpenRouterSecretKey = "nara.openrouter_api_key";
    public const string GroqSecretKey = "nara.groq_api_key";
    public const string ProviderSecretKey = "nara.provider";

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

    private static readonly HashSet<string> AllowedIntents = new(StringComparer.OrdinalIgnoreCase)
    {
        "muteMic", "unmuteMic", "toggleMic",
        "setVolume", "volumeUp", "volumeDown",
        "lockPc", "sleepPc", "shutdownPc", "restartPc",
        "screenshot", "screenshotAll", "applyProfile",
        "mediaPlayPause", "mediaNext", "mediaPrev",
        "switchMonitor",
        "openApp", "focusApp", "closeApp", "closeTab",
        "clickOnScreen", "scanScreen",
        "scrollUp", "scrollDown", "scrollLeft", "scrollRight",
        "scrollSensitivityUp", "scrollSensitivityDown",
        "webSearch", "openUrl",
        "discordSearchGuild", "discordJoinVoice", "discordLeaveVoice",
        "reply", "chat", "unknown"
    };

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
            if (File.Exists(path) && new FileInfo(path).Length > 128 * 1024)
            {
                File.WriteAllText(path, string.Empty);
            }
            var safe = SanitizeLogText(line);
            File.AppendAllText(path, $"[{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss.fff}] {safe}{Environment.NewLine}");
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

    public NaraPublicConfig GetPublicConfig()
    {
        var provider = NormalizeProvider(_secretStore.GetSecret(ProviderSecretKey));
        var geminiKey = _secretStore.GetSecret(GeminiSecretKey);
        var openRouterKey = _secretStore.GetSecret(OpenRouterSecretKey);
        var groqKey = _secretStore.GetSecret(GroqSecretKey);

        return new NaraPublicConfig(
            Provider: provider,
            GeminiConfigured: !string.IsNullOrWhiteSpace(geminiKey),
            GeminiKeyHint: DpapiSecretStore.MaskApiKeyHint(geminiKey),
            GroqConfigured: !string.IsNullOrWhiteSpace(groqKey),
            GroqKeyHint: DpapiSecretStore.MaskApiKeyHint(groqKey),
            TtsVoice: DefaultIndonesianVoice,
            OpenRouterConfigured: !string.IsNullOrWhiteSpace(openRouterKey),
            OpenRouterKeyHint: DpapiSecretStore.MaskApiKeyHint(openRouterKey));
    }

    public (bool Ok, NaraPublicConfig Config, string? Error) UpdateConfig(
        string? provider,
        string? geminiApiKey,
        string? groqApiKey,
        string? openRouterApiKey = null)
    {
        // Validate any newly supplied non-empty keys before persisting anything.
        if (geminiApiKey is not null && geminiApiKey.Length > 0 && !IsValidGeminiApiKey(geminiApiKey))
        {
            return (false, GetPublicConfig(), "Format Gemini API key tidak valid (harus diawali AQ... atau AIza...).");
        }

        if (openRouterApiKey is not null && openRouterApiKey.Length > 0 && !IsValidOpenRouterApiKey(openRouterApiKey))
        {
            return (false, GetPublicConfig(), "Format OpenRouter API key tidak valid (harus diawali sk-or-...).");
        }

        if (groqApiKey is not null && groqApiKey.Length > 0 && !IsValidGroqApiKey(groqApiKey))
        {
            return (false, GetPublicConfig(), "Format Groq API key tidak valid (harus diawali gsk_...).");
        }

        if (provider is not null)
        {
            _secretStore.SetSecret(ProviderSecretKey, NormalizeProvider(provider));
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
        AppendAiLog($"CONFIG updated provider={updated.Provider} gemini={updated.GeminiConfigured} openrouter={updated.OpenRouterConfigured} groq={updated.GroqConfigured}");
        return (true, updated, null);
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

    public async Task<NaraResolveResult> ResolveIntentAsync(
        string? rawTranscript,
        string? locale,
        IReadOnlyList<NaraHistoryTurn>? history = null,
        CancellationToken ct = default)
    {
        var transcript = (rawTranscript ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(transcript) || transcript.Length > 600)
        {
            return new NaraResolveResult(false, "unknown", null, null, null, null, "invalid_input", Array.Empty<NaraActionStep>());
        }

        var isEn = (locale ?? "id_ID").Trim().ToLowerInvariant().StartsWith("en");
        var providerPref = NormalizeProvider(_secretStore.GetSecret(ProviderSecretKey));
        var geminiKey = _secretStore.GetSecret(GeminiSecretKey);
        var openRouterKey = _secretStore.GetSecret(OpenRouterSecretKey);
        var groqKey = _secretStore.GetSecret(GroqSecretKey);
        var hasGemini = !string.IsNullOrWhiteSpace(geminiKey);
        var hasOpenRouter = !string.IsNullOrWhiteSpace(openRouterKey);
        var hasGroq = !string.IsNullOrWhiteSpace(groqKey);

        if (!hasGemini && !hasOpenRouter && !hasGroq)
        {
            AppendAiLog($"RESOLVE unconfigured locale={locale} len={transcript.Length}");
            return new NaraResolveResult(false, "unknown", null, null, null, null, "unconfigured", Array.Empty<NaraActionStep>());
        }

        var cleanHistory = NormalizeHistory(history);
        var pinnedBlock = _pinnedContext.FormatPinnedPromptBlock();
        var systemPrompt = BuildIntentSystemPrompt(isEn, pinnedBlock);

        AppendAiLog($"RESOLVE start pref={providerPref} hasGemini={hasGemini} hasOpenRouter={hasOpenRouter} hasGroq={hasGroq} hist={cleanHistory.Count} locale={locale}");

        // Decide ordered provider attempts:
        // - "groq": Groq first (fallback to OpenRouter/Gemini only if Groq not configured)
        // - "openrouter": OpenRouter first (fallback only if OpenRouter not configured)
        // - "gemini": Gemini only
        // - "auto": Gemini primary -> OpenRouter free-tier fallback -> Groq fallback
        var attempts = new List<string>(3);
        if (providerPref == "groq")
        {
            if (hasGroq) attempts.Add("groq");
            else if (hasOpenRouter) attempts.Add("openrouter");
            else if (hasGemini) attempts.Add("gemini");
        }
        else if (providerPref == "openrouter")
        {
            if (hasOpenRouter) attempts.Add("openrouter");
            else if (hasGemini) attempts.Add("gemini");
            else if (hasGroq) attempts.Add("groq");
        }
        else if (providerPref == "gemini")
        {
            if (hasGemini) attempts.Add("gemini");
        }
        else
        {
            if (hasGemini) attempts.Add("gemini");
            if (hasOpenRouter) attempts.Add("openrouter");
            if (hasGroq) attempts.Add("groq");
        }

        NaraResolveResult? lastFailure = null;
        foreach (var provider in attempts)
        {
            NaraResolveResult res = provider switch
            {
                "gemini" => await CallGeminiWithFallbackAsync(geminiKey!, systemPrompt, cleanHistory, transcript, isEn, ct),
                "openrouter" => await CallOpenRouterWithFallbackAsync(openRouterKey!, systemPrompt, cleanHistory, transcript, ct),
                _ => await CallGroqAsync(groqKey!, systemPrompt, cleanHistory, transcript, ct)
            };

            if (res.Ok)
            {
                AppendAiLog($"RESOLVE ok provider={res.Provider} intent={res.Intent} actions={res.Actions.Count}");
                return res;
            }
            lastFailure = res;
        }

        if (lastFailure is not null && string.IsNullOrWhiteSpace(lastFailure.Reply))
        {
            var p = lastFailure.Provider ?? string.Empty;
            if (p.Contains("timeout", StringComparison.OrdinalIgnoreCase) ||
                p.Contains("http_503", StringComparison.OrdinalIgnoreCase) ||
                p.Contains("http_429", StringComparison.OrdinalIgnoreCase) ||
                p.Contains("http_500", StringComparison.OrdinalIgnoreCase))
            {
                return lastFailure with
                {
                    Reply = isEn
                        ? "AI server is busy or timed out. Please try again shortly."
                        : "Server AI sedang sibuk atau timeout, coba lagi sebentar."
                };
            }
        }

        return lastFailure ?? new NaraResolveResult(
            false,
            "unknown",
            null,
            null,
            null,
            isEn ? "AI server is busy or timed out." : "Server AI sedang sibuk atau timeout.",
            "ai_error",
            Array.Empty<NaraActionStep>());
    }

    private async Task<NaraResolveResult> CallGeminiWithFallbackAsync(
        string apiKey,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        bool isEn,
        CancellationToken ct)
    {
        var modelChain = new (string Model, int TimeoutSec)[]
        {
            (GeminiPrimaryModel, 6),
            (GeminiFallbackModel, 10),
            (GeminiLatestFallbackModel, 10),
        };

        var now = DateTimeOffset.UtcNow;
        var ordered = modelChain
            .Where(m => !_modelCooldownUntil.TryGetValue(m.Model, out var until) || until <= now)
            .ToList();
        if (ordered.Count == 0) ordered.AddRange(modelChain);

        NaraResolveResult? lastResult = null;
        for (int i = 0; i < ordered.Count; i++)
        {
            var (model, timeoutSec) = ordered[i];
            // Always pass thinkingBudget: 0 for razor-fast text/intent replies; retry without it only if HTTP 400 rejects thinkingConfig.
            var attempt = await CallGeminiModelAsync(model, apiKey, systemPrompt, history, transcript, includeZeroThinkingBudget: true, timeoutSec, ct);
            if (!attempt.Result.Ok && attempt.StatusCode == 400)
            {
                attempt = await CallGeminiModelAsync(model, apiKey, systemPrompt, history, transcript, includeZeroThinkingBudget: false, timeoutSec, ct);
            }
            if (attempt.Result.Ok)
            {
                _modelCooldownUntil.TryRemove(model, out _);
                return attempt.Result;
            }

            lastResult = attempt.Result;
            if (!attempt.ShouldFallbackModel || i + 1 >= ordered.Count)
            {
                break;
            }

            // Short cooldown (15s for 503/timeout/429, 60s for 404) so Nara NEVER gets stuck on gemini-flash-latest!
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
            Array.Empty<NaraActionStep>());
    }

    private async Task<(NaraResolveResult Result, bool ShouldFallbackModel, int StatusCode)> CallGeminiModelAsync(
        string model,
        string apiKey,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        bool includeZeroThinkingBudget,
        int attemptTimeoutSec,
        CancellationToken ct)
    {
        var providerTag = $"gemini:{model}";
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
                    maxOutputTokens = 512,
                    responseMimeType = "application/json",
                    thinkingConfig = new { thinkingBudget = 0 }
                }
                : new
                {
                    temperature = 0.2,
                    maxOutputTokens = 512,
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
                                  (resp.StatusCode == HttpStatusCode.BadRequest &&
                                   (rawJson.Contains("model", StringComparison.OrdinalIgnoreCase) ||
                                    rawJson.Contains("thinkingConfig", StringComparison.OrdinalIgnoreCase) ||
                                    rawJson.Contains("not found", StringComparison.OrdinalIgnoreCase)));
                return (
                    new NaraResolveResult(false, "unknown", null, null, null, null, $"{providerTag}:http_{status}", Array.Empty<NaraActionStep>()),
                    modelError,
                    status);
            }

            RecordGeminiUsageFromJson(rawJson);
            var modelText = ExtractGeminiText(rawJson);
            var parsed = ParseAiModelJson(modelText, providerTag);
            return (parsed, false, status);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            AppendAiLog($"GEMINI timeout model={model} after={attemptTimeoutSec}s");
            return (
                new NaraResolveResult(false, "unknown", null, null, null, null, $"{providerTag}:timeout", Array.Empty<NaraActionStep>()),
                true,
                408);
        }
        catch (Exception ex)
        {
            AppendAiLog($"GEMINI exception model={model} type={ex.GetType().Name} msg={ex.Message}");
            return (
                new NaraResolveResult(false, "unknown", null, null, null, null, $"{providerTag}:error", Array.Empty<NaraActionStep>()),
                false,
                0);
        }
    }

    private async Task<NaraResolveResult> CallOpenRouterWithFallbackAsync(
        string apiKey,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        CancellationToken ct)
    {
        var models = new[] { OpenRouterPrimaryModel, OpenRouterFallbackModel };
        NaraResolveResult? lastFailure = null;
        foreach (var model in models)
        {
            var (res, shouldFallback) = await CallOpenRouterModelAsync(model, apiKey, systemPrompt, history, transcript, useJsonFormat: true, ct);
            if (res.Ok) return res;
            lastFailure = res;
            if (!shouldFallback) break;
        }
        return lastFailure ?? new NaraResolveResult(false, "unknown", null, null, null, null, "openrouter:error", Array.Empty<NaraActionStep>());
    }

    private async Task<(NaraResolveResult Result, bool ShouldFallback)> CallOpenRouterModelAsync(
        string model,
        string apiKey,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        bool useJsonFormat,
        CancellationToken ct)
    {
        var providerTag = $"openrouter:{model}";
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
                    max_tokens = 512,
                    response_format = new { type = "json_object" },
                    messages
                }
                : new
                {
                    model,
                    temperature = 0.2,
                    max_tokens = 512,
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
                    return await CallOpenRouterModelAsync(model, apiKey, systemPrompt, history, transcript, useJsonFormat: false, ct);
                }
                bool canFallback = resp.StatusCode is HttpStatusCode.NotFound
                    or HttpStatusCode.TooManyRequests
                    or HttpStatusCode.ServiceUnavailable
                    or HttpStatusCode.InternalServerError
                    or HttpStatusCode.BadGateway;
                return (new NaraResolveResult(false, "unknown", null, null, null, null, $"{providerTag}:http_{status}", Array.Empty<NaraActionStep>()), canFallback);
            }

            var tokens = ExtractOpenAiTotalTokens(rawJson);
            lock (_usageGate)
            {
                _openRouterLocalRequests++;
                _openRouterLocalTokens += tokens;
            }

            var modelText = ExtractGroqText(rawJson);
            return (ParseAiModelJson(modelText, providerTag), false);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            AppendAiLog($"OPENROUTER timeout model={model}");
            return (new NaraResolveResult(false, "unknown", null, null, null, null, $"{providerTag}:timeout", Array.Empty<NaraActionStep>()), true);
        }
        catch (Exception ex)
        {
            AppendAiLog($"OPENROUTER exception model={model} type={ex.GetType().Name} msg={ex.Message}");
            return (new NaraResolveResult(false, "unknown", null, null, null, null, $"{providerTag}:error", Array.Empty<NaraActionStep>()), false);
        }
    }

    private async Task<NaraResolveResult> CallGroqAsync(
        string apiKey,
        string systemPrompt,
        IReadOnlyList<NaraHistoryTurn> history,
        string transcript,
        CancellationToken ct)
    {
        var providerTag = $"groq:{GroqDefaultModel}";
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

            var payload = new
            {
                model = GroqDefaultModel,
                temperature = 0.2,
                max_tokens = 512,
                response_format = new { type = "json_object" },
                messages
            };

            using var req = new HttpRequestMessage(HttpMethod.Post, GroqChatCompletionsUrl)
            {
                Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
            };
            req.Headers.Add("Authorization", $"Bearer {apiKey}");

            using var resp = await _http.SendAsync(req, ct);
            var rawJson = await resp.Content.ReadAsStringAsync(ct);
            var status = (int)resp.StatusCode;

            var tokensUsed = resp.IsSuccessStatusCode ? ExtractOpenAiTotalTokens(rawJson) : 0;
            RecordGroqRateLimitHeaders(resp.Headers, tokensUsed);

            if (!resp.IsSuccessStatusCode)
            {
                var snippet = rawJson.Length > 240 ? rawJson[..240] : rawJson;
                AppendAiLog($"GROQ http_error status={status} body={snippet}");
                return new NaraResolveResult(false, "unknown", null, null, null, null, $"{providerTag}:http_{status}", Array.Empty<NaraActionStep>());
            }

            var modelText = ExtractGroqText(rawJson);
            return ParseAiModelJson(modelText, providerTag);
        }
        catch (Exception ex)
        {
            AppendAiLog($"GROQ exception type={ex.GetType().Name} msg={ex.Message}");
            return new NaraResolveResult(false, "unknown", null, null, null, null, $"{providerTag}:error", Array.Empty<NaraActionStep>());
        }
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

        const int maxTurns = 16;
        var result = new List<NaraHistoryTurn>(Math.Min(history.Count, maxTurns));
        var start = Math.Max(0, history.Count - maxTurns);
        for (int i = start; i < history.Count; i++)
        {
            var h = history[i];
            var text = (h.Text ?? string.Empty).Trim();
            if (string.IsNullOrWhiteSpace(text)) continue;
            if (text.Length > 500) text = text[..500];
            var role = string.Equals(h.Role, "assistant", StringComparison.OrdinalIgnoreCase) ||
                       string.Equals(h.Role, "model", StringComparison.OrdinalIgnoreCase)
                ? "assistant"
                : "user";
            result.Add(new NaraHistoryTurn(role, text));
        }
        return result;
    }

    /// <summary>
    /// Parses & strictly validates single-step or multi-step (`actions[]`) JSON output from Gemini / Groq.
    /// Rejects non-whitelisted apps, clamps numeric fields, and keeps top-level fields populated for
    /// 100% backward compatibility.
    /// </summary>
    public static NaraResolveResult ParseAiModelJson(string? modelJson, string provider = "gemini:gemini-2.5-flash")
    {
        if (string.IsNullOrWhiteSpace(modelJson))
        {
            return new NaraResolveResult(false, "unknown", null, null, null, null, provider, Array.Empty<NaraActionStep>());
        }

        try
        {
            var trimmed = modelJson.Trim();
            if (trimmed.StartsWith("```", StringComparison.Ordinal))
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
            if (root.ValueKind != JsonValueKind.Object)
            {
                return new NaraResolveResult(false, "unknown", null, null, null, null, $"{provider}:parse_error", Array.Empty<NaraActionStep>());
            }

            string? reply = root.TryGetProperty("reply", out var rEl) && rEl.ValueKind == JsonValueKind.String
                ? rEl.GetString()?.Trim()
                : null;
            if (reply is not null && reply.Length > 360) reply = reply[..360];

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
                            Provider: provider,
                            Actions: Array.Empty<NaraActionStep>());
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
                    Provider: provider,
                    Actions: validatedActions);
            }

            // If a conversational reply was provided with no valid tool action, treat as reply ONLY
            // when the model didn't attempt a disallowed app/command (avoid turning rejected app into ok=true).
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
                return new NaraResolveResult(true, "reply", null, null, null, reply, provider, Array.Empty<NaraActionStep>());
            }

            return new NaraResolveResult(false, "unknown", null, null, null, reply, provider, Array.Empty<NaraActionStep>());
        }
        catch
        {
            return new NaraResolveResult(false, "unknown", null, null, null, null, $"{provider}:parse_error", Array.Empty<NaraActionStep>());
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
            var app = AppLauncherService.ResolveWhitelistedApp(target);
            if (app is null) return null;
            target = app.Id;
        }
        else if (matchedIntent == "closeTab")
        {
            target = null;
            secondary = null;
            num = null;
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
        else if (matchedIntent == "switchMonitor")
        {
            num = Math.Clamp(num ?? 0, 0, 3);
        }

        return new NaraActionStep(matchedIntent, target, secondary, num);
    }

    public static string BuildIntentSystemPrompt(bool isEnglish, string? pinnedContextBlock = null)
    {
        var defaultLang = isEnglish ? "concise, natural English" : "natural casual Indonesian (friendly, relaxed, mixed ID/EN ok)";
        var pinnedSection = string.IsNullOrWhiteSpace(pinnedContextBlock)
            ? string.Empty
            : $"\n            Pinned session context (keep using this across turns while user stays on this page/window):\n            {pinnedContextBlock}\n";
        return $$"""
            You are Nara, a friendly, concise AI assistant inside CoreDeck for Windows.
            STRICT LANGUAGE RULE: You MUST ONLY understand, transcribe, and respond in Bahasa Indonesia or English.
            NEVER output Hindi, Devanagari, Arabic, CJK, Cyrillic, or any other language/script under any circumstance.
            LANGUAGE CONSISTENCY: If the user speaks English, reply strictly in English. If the user speaks Bahasa Indonesia (including casual Indonesian/Jaksel), reply strictly in Bahasa Indonesia.

            {{BuiltInWebShortcutCheatSheet}}{{pinnedSection}}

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

            Allowed "intent" values ONLY:
            - muteMic, unmuteMic, toggleMic
            - setVolume (numberValue: 0..100), volumeUp, volumeDown
            - lockPc, sleepPc, shutdownPc, restartPc
            - screenshot (primary screen only)
            - screenshotAll (all monitors / virtual desktop, e.g. "screenshot semua", "ss semua layar", "screenshot all screens")
            - applyProfile (target: "gaming"|"work"|"watch")
            - mediaPlayPause, mediaNext, mediaPrev
            - switchMonitor (numberValue: 0 for Monitor 1, 1 for Monitor 2)
            - openApp, focusApp, closeApp (target ONLY: "helium"|"chrome"|"discord"|"spotify"|"vscode"|"antigravity"|"explorer"|"settings"|"obs")
              CRITICAL: "helium" (Helium Browser) and "chrome" (Google Chrome) are STRICTLY DIFFERENT apps. Never substitute "chrome" when user says "helium"!
            - closeTab (closes ONLY the active browser/editor tab via Ctrl+W, e.g. "tutup tab", "close tab", "tutup tab ini" — NEVER use closeApp for closing a tab!)
            - scanScreen (universal screen scan to map and cache clickable UI elements on the current app window, e.g. "scan", "scan layar", "pindai layar"; numberValue: optional monitor index 0..3, default 0)
            - clickOnScreen (target: clear visual description of the element/button/icon/video thumbnail on the PC screen to locate and click, e.g. "the second video", "like button", "heart icon", "comment button", "down arrow", "Subscribe button", "Skip Ads button", "Search bar"; numberValue: optional monitor index 0 for Monitor 1, 1 for Monitor 2, default 0. ALWAYS use clickOnScreen — NEVER mediaPlayPause — when user asks to click/play a specific video, thumbnail, icon, button, or link on screen!)
            - scrollUp, scrollDown, scrollLeft, scrollRight (instant mouse wheel scroll on PC; optional numberValue: multiplier 1..5, default 1)
            - scrollSensitivityUp ("kurang jauh", "naikin sensitivitas scroll", "scroll lebih jauh")
            - scrollSensitivityDown ("kecepetan", "kejauhan", "turunin sensitivitas scroll", "scroll kurang pelan")
            - webSearch (target: "google"|"youtube", secondaryTarget: search query, or "" to open YouTube/Google homepage directly)
            - openUrl (target: ANY valid "https://..." website URL like "https://github.com", "https://tiktok.com", "https://reddit.com"; secondaryTarget: optional "chrome" ONLY if user explicitly says "di Chrome", otherwise null so it opens in Helium)
            - discordSearchGuild (target: server name)
            - discordJoinVoice (target: server name or null, secondaryTarget: voice channel name)
            - discordLeaveVoice
            - reply (for general questions, greetings, chat, explanations, or capability questions. Put a natural 1-2 sentence answer in "reply" matching the user's language, defaulting to {{defaultLang}}. Set "actions": [].)
            - unknown (ONLY if transcript is pure gibberish)

            Context memory & multi-step rules:
            - ALWAYS use the full conversation history (including recent "[Aksi: ...]" entries showing what app or page was just opened/scanned) to understand follow-up requests like "tutup itu", "video kedua", "klik like", "scroll lagi", or "cari yang lain".
            - When the user asks for multiple actions in one sentence (e.g. "buka Helium terus cari lofi di YouTube terus tutup tab"), put EVERY step in order inside "actions", set top-level "intent"/"target"/"secondaryTarget"/"numberValue" to the first step, and write a brief natural 1-sentence confirmation in "reply".
            - Never include emojis or markdown asterisks/bullets in "reply" so voice TTS reads smoothly.
            - Never invent shell commands, file paths, or non-whitelisted apps.
            - Output ONLY raw valid JSON.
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
            bool windowChanged =
                (cache.Hwnd != 0 && currentWindow.Hwnd != 0 && cache.Hwnd != currentWindow.Hwnd) ||
                !string.Equals(cache.ProcessName, currentWindow.ProcessName, StringComparison.OrdinalIgnoreCase);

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

                if (cand.Contains(cleanQuery, StringComparison.Ordinal) ||
                    cleanQuery.Contains(cand, StringComparison.Ordinal))
                {
                    elScore = Math.Max(elScore, 78.0);
                }

                var candTokens = cand.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                if (queryTokens.Length > 0 && candTokens.Length > 0)
                {
                    int overlap = 0;
                    foreach (var qt in queryTokens)
                    {
                        if (candTokens.Any(ct => ct == qt || ct.Contains(qt, StringComparison.Ordinal) || qt.Contains(ct, StringComparison.Ordinal)))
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
        // Prioritize gemini-3.8-flash for ALL Vision requests (generous timeout so it stays accurate
        // and only falls back to gemini-3.5-flash-lite / gemini-flash-latest on HTTP error, 429, or timeout).
        var chain = new (string Model, int TimeoutSec)[]
        {
            (GeminiPrimaryModel, 18),
            (GeminiFallbackModel, 18),
            (GeminiLatestFallbackModel, 16),
        };

        var now = DateTimeOffset.UtcNow;
        var ordered = chain
            .Where(m => !_visionCooldownUntil.TryGetValue(m.Model, out var until) || until <= now)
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
                    if (resp.StatusCode is HttpStatusCode.NotFound or HttpStatusCode.TooManyRequests or HttpStatusCode.ServiceUnavailable or HttpStatusCode.InternalServerError)
                    {
                        _visionCooldownUntil[model] = DateTimeOffset.UtcNow.AddMinutes(5);
                        continue;
                    }
                    break;
                }

                RecordGeminiUsageFromJson(rawJson);
                var modelText = ExtractGeminiText(rawJson);
                var elements = ParseScanElementsJson(modelText);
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

    public static IReadOnlyList<NaraScannedElement> ParseScanElementsJson(string? modelJson)
    {
        if (string.IsNullOrWhiteSpace(modelJson)) return Array.Empty<NaraScannedElement>();

        try
        {
            var trimmed = StripCodeFences(modelJson);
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

                if (!TryReadNormalizedCoord(item, out var x, out var y)) continue;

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
            "- x and y MUST be normalized floating-point numbers strictly between 0.0 and 1.0 relative to the FULL screenshot size.\n" +
            "- (0.0, 0.0) is top-left corner of the screenshot, (0.5, 0.5) is exact center, (1.0, 1.0) is bottom-right corner.\n" +
            "- Compute x = center_pixel_x / " + capture.Width + " and y = center_pixel_y / " + capture.Height + ".\n" +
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
                    generationConfig = new
                    {
                        temperature = 0.1,
                        maxOutputTokens = 256,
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
                    AppendAiLog($"VISION http_error model={model} status={status} body={snippet}");
                    lastFailure = new NaraVisionClickResult(false, false, 0, 0, null, $"Gemini Vision HTTP {status}", $"{providerTag}:http_{status}");
                    if (resp.StatusCode is HttpStatusCode.NotFound or HttpStatusCode.TooManyRequests or HttpStatusCode.ServiceUnavailable or HttpStatusCode.InternalServerError)
                    {
                        _visionCooldownUntil[model] = DateTimeOffset.UtcNow.AddMinutes(5);
                        continue;
                    }
                    break;
                }

                RecordGeminiUsageFromJson(rawJson);
                var modelText = ExtractGeminiText(rawJson);
                var parsed = ParseVisionClickJson(modelText, providerTag);
                if (!parsed.Found)
                {
                    var rawLog = modelText ?? rawJson;
                    if (rawLog.Length > 400) rawLog = rawLog[..400];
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

        return lastFailure ?? new NaraVisionClickResult(false, false, 0, 0, null, "Elemen tidak ditemukan di layar.", "vision:error");
    }

    public static NaraVisionClickResult ParseVisionClickJson(string? modelJson, string provider = "gemini-vision")
    {
        if (string.IsNullOrWhiteSpace(modelJson))
        {
            return new NaraVisionClickResult(false, false, 0, 0, null, "Respon Vision kosong.", provider);
        }

        try
        {
            var trimmed = StripCodeFences(modelJson);
            using var doc = JsonDocument.Parse(trimmed);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return new NaraVisionClickResult(false, false, 0, 0, null, "Format respon Vision tidak valid.", provider);
            }

            var found = root.TryGetProperty("found", out var fEl) && fEl.ValueKind == JsonValueKind.True;
            string? label = root.TryGetProperty("label", out var lEl) && lEl.ValueKind == JsonValueKind.String
                ? lEl.GetString()?.Trim()
                : null;
            string? reason = root.TryGetProperty("reason", out var rEl) && rEl.ValueKind == JsonValueKind.String
                ? rEl.GetString()?.Trim()
                : null;

            if (!found || !TryReadNormalizedCoord(root, out var clampedX, out var clampedY))
            {
                return new NaraVisionClickResult(false, false, 0, 0, label, reason ?? "Elemen tidak terlihat di layar.", provider);
            }

            return new NaraVisionClickResult(true, true, clampedX, clampedY, label, null, provider);
        }
        catch
        {
            return new NaraVisionClickResult(false, false, 0, 0, null, "Gagal membaca koordinat Vision.", provider);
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

    private static bool TryReadNormalizedCoord(JsonElement obj, out double normX, out double normY)
    {
        normX = 0;
        normY = 0;
        if (!obj.TryGetProperty("x", out var xEl) || xEl.ValueKind != JsonValueKind.Number || !xEl.TryGetDouble(out var x))
            return false;
        if (!obj.TryGetProperty("y", out var yEl) || yEl.ValueKind != JsonValueKind.Number || !yEl.TryGetDouble(out var y))
            return false;
        if (double.IsNaN(x) || double.IsNaN(y) || double.IsInfinity(x) || double.IsInfinity(y))
            return false;

        // Tolerate accidental 0..1000 Gemini box_2d normalized scale
        if (x > 1.0 && x <= 1000.0 && y > 1.0 && y <= 1000.0)
        {
            x /= 1000.0;
            y /= 1000.0;
        }
        else if (x > 1.0 || y > 1.0 || x < 0.0 || y < 0.0)
        {
            // Reject wildly out-of-range pixel values unless within [0..1]
            if (x > 1.05 || y > 1.05 || x < -0.05 || y < -0.05) return false;
        }

        normX = Math.Clamp(x, 0.0, 1.0);
        normY = Math.Clamp(y, 0.0, 1.0);
        return true;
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
                Detail: "Gemini API key belum diatur");
        }

        double rpdPct = (double)dailyReqs / GeminiEstimatedRpdLimit * 100.0;
        double rpmPct = (double)rpmCount / GeminiEstimatedRpmLimit * 100.0;
        double usedPct = Math.Round(Math.Clamp(Math.Max(rpdPct, rpmPct), 0.0, 100.0), 1);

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
            Detail: detail);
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
                Detail: "OpenRouter API key belum diatur");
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

                double usedPct;
                string limitLabel;
                string remainingLabel;
                string detail;

                if (limit.HasValue && limit.Value > 0)
                {
                    var rem = limitRem ?? Math.Max(0, limit.Value - (usage ?? 0));
                    var spent = usage ?? Math.Max(0, limit.Value - rem);
                    usedPct = Math.Round(Math.Clamp(spent / limit.Value * 100.0, 0.0, 100.0), 1);
                    limitLabel = $"${limit.Value:0.####}";
                    remainingLabel = $"${rem:0.####} tersisa";
                    detail = $"OpenRouter credit: ${spent:0.####} / ${limit.Value:0.####}{(isFreeTier ? " (Free Tier)" : "")}";
                }
                else
                {
                    usedPct = Math.Round(Math.Clamp((double)localReqs / OpenRouterEstimatedFreeRpd * 100.0, 0.0, 100.0), 1);
                    var remReqs = Math.Max(0, OpenRouterEstimatedFreeRpd - localReqs);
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
                    Detail: detail);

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

        var fallbackPct = Math.Round(Math.Clamp((double)localReqs / OpenRouterEstimatedFreeRpd * 100.0, 0.0, 100.0), 1);
        return new NaraProviderUsage(
            Provider: "openrouter",
            Configured: true,
            UsedPercent: fallbackPct,
            TokensUsed: localTokens,
            RequestsUsed: localReqs,
            LimitLabel: $"Free tier ({OpenRouterEstimatedFreeRpd} RPD est.)",
            RemainingLabel: $"{Math.Max(0, OpenRouterEstimatedFreeRpd - localReqs)} req lokal tersisa",
            ResetAtUtc: nextUtcMidnight.ToString("O"),
            ResetInSeconds: midnightResetSec,
            Detail: $"Tracking lokal ({localReqs} req, {localTokens} tok)");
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
                Detail: "Groq API key belum diatur");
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

        double? reqPct = (limitReq.HasValue && limitReq.Value > 0 && remReq.HasValue)
            ? Math.Clamp((double)(limitReq.Value - remReq.Value) / limitReq.Value * 100.0, 0.0, 100.0)
            : null;
        double? tokPct = (limitTok.HasValue && limitTok.Value > 0 && remTok.HasValue)
            ? Math.Clamp((double)(limitTok.Value - remTok.Value) / limitTok.Value * 100.0, 0.0, 100.0)
            : null;

        double? usedPct = (reqPct, tokPct) switch
        {
            (double r, double t) => Math.Round(Math.Max(r, t), 1),
            (double r, null) => Math.Round(r, 1),
            (null, double t) => Math.Round(t, 1),
            _ => 0.0
        };

        // Pick whichever reset timestamp is soonest (and still in the future), or whichever was captured
        DateTimeOffset? chosenReset = null;
        if (resetTokAt.HasValue && resetReqAt.HasValue)
        {
            chosenReset = (tokPct ?? 0) >= (reqPct ?? 0) ? resetTokAt : resetReqAt;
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
            Detail: detail);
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
