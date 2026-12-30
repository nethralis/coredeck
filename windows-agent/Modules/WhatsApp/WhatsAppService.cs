using System.Collections.Concurrent;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;

namespace CoreDeck.Agent.Modules.WhatsApp;

/// <summary>
/// Thread-safe C#-layer token-bucket rate limiter mirroring the sidecar anti-ban limits:
/// max 15 sends / minute (0.25/sec refill) with burst strictly <= 5.
/// </summary>
public sealed class WaSendRateLimiter
{
    public const int MaxSendsPerMinute = 15;
    public const int MaxBurst = 5;
    public const int MaxForwardTargets = 5;
    public static readonly TimeSpan MaxEditWindow = TimeSpan.FromMinutes(15);

    private readonly object _gate = new();
    private readonly Func<DateTimeOffset> _clock;
    private double _tokens = MaxBurst;
    private DateTimeOffset _lastRefill;

    public WaSendRateLimiter(Func<DateTimeOffset>? clock = null)
    {
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        _lastRefill = _clock();
    }

    public bool TryConsume(int cost, out double retryAfterSeconds)
    {
        if (cost <= 0) cost = 1;
        lock (_gate)
        {
            var now = _clock();
            if (now > _lastRefill)
            {
                var elapsed = (now - _lastRefill).TotalSeconds;
                _tokens = Math.Min(MaxBurst, _tokens + elapsed * (MaxSendsPerMinute / 60.0));
                _lastRefill = now;
            }

            if (_tokens >= cost)
            {
                _tokens -= cost;
                retryAfterSeconds = 0;
                return true;
            }

            retryAfterSeconds = Math.Ceiling((cost - _tokens) / (MaxSendsPerMinute / 60.0));
            return false;
        }
    }

    public static bool CanEditMessage(long sentUnixSeconds, DateTimeOffset nowUtc)
    {
        if (sentUnixSeconds <= 0) return false;
        var sentAt = DateTimeOffset.FromUnixTimeSeconds(sentUnixSeconds);
        return nowUtc <= sentAt || (nowUtc - sentAt) <= MaxEditWindow;
    }
}

/// <summary>
/// CoreDeck WhatsApp business service combining:
/// - Anti-ban guardrails (15 sends/min, burst <= 5, max-5 forward cap, 15-min edit window, zero auto-reply)
/// - Per-chat Privacy Lock (`excludeFromNara`) persisted in AppDbStore & enforced BEFORE every LLM call
/// - ClipDrop PC file attach (via FileBrowserService / FileTransferService)
/// - Nara AI Superpowers (1-Tap Ringkas Chat, Daily Unread Digest + TTS, 3 Smart Reply drafts, Voice Note Transcription)
/// - Nara Voice Command Handlers (unread digest, group summary, draft reply with mandatory Confirmation Card)
/// </summary>
public sealed class WhatsAppService : IDisposable
{
    private const string PrivacyPrefPrefix = "wa_exclude_nara:";
    public const long MaxPcAttachBytes = 64L * 1024 * 1024; // 64 MB safe limit

    private readonly IWhatsAppTransport _transport;
    private readonly AppDbStore? _dbStore;
    private readonly NaraAssistantService? _nara;
    private readonly FileBrowserService? _fileBrowser;
    private readonly FileTransferService? _fileTransfer;
    private readonly WaSendRateLimiter _rateLimiter;
    private readonly Func<DateTimeOffset> _clock;
    private readonly Func<string, string, CancellationToken, Task<string?>>? _aiGeneratorOverride;
    private readonly Func<byte[], string, string?, CancellationToken, Task<NaraSttResult>>? _transcriberOverride;
    private readonly ConcurrentDictionary<string, bool> _privacyCache = new(StringComparer.OrdinalIgnoreCase);

    public event Action<WaSidecarEvent>? EventReceived;

    public WhatsAppService(
        IWhatsAppTransport transport,
        AppDbStore? dbStore = null,
        NaraAssistantService? nara = null,
        FileBrowserService? fileBrowser = null,
        FileTransferService? fileTransfer = null,
        Func<DateTimeOffset>? clock = null,
        Func<string, string, CancellationToken, Task<string?>>? aiGeneratorOverride = null,
        Func<byte[], string, string?, CancellationToken, Task<NaraSttResult>>? transcriberOverride = null)
    {
        _transport = transport;
        _dbStore = dbStore;
        _nara = nara;
        _fileBrowser = fileBrowser;
        _fileTransfer = fileTransfer;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        _rateLimiter = new WaSendRateLimiter(_clock);
        _aiGeneratorOverride = aiGeneratorOverride;
        _transcriberOverride = transcriberOverride;

        _transport.EventReceived += OnTransportEvent;
    }

    private void OnTransportEvent(WaSidecarEvent ev)
    {
        EventReceived?.Invoke(ev);
    }

    // --- Privacy Lock (`excludeFromNara`) ---

    public bool IsExcludedFromNara(string chatJid, bool? sidecarFlag = null)
    {
        if (sidecarFlag == true) return true;
        if (string.IsNullOrWhiteSpace(chatJid)) return false;
        var key = chatJid.Trim();
        if (_privacyCache.TryGetValue(key, out var cached))
        {
            return cached;
        }
        if (_dbStore is not null)
        {
            var raw = _dbStore.GetPref(PrivacyPrefPrefix + key);
            var excluded = string.Equals(raw, "1", StringComparison.Ordinal) ||
                           string.Equals(raw, "true", StringComparison.OrdinalIgnoreCase);
            _privacyCache[key] = excluded;
            return excluded;
        }
        return false;
    }

    public async Task<(bool Ok, WaChatDto? Chat, string? Error)> SetExcludeFromNaraAsync(
        string chatJid,
        bool excluded,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(chatJid))
        {
            return (false, null, "chat_jid_required");
        }
        var key = chatJid.Trim();
        _privacyCache[key] = excluded;
        _dbStore?.SetPref(PrivacyPrefPrefix + key, excluded ? "1" : "0");

        var res = await _transport.PatchChatFlagsAsync(key, excludeFromNara: excluded, ct: ct);
        return res;
    }

    // --- Status & Pairing ---

    public Task<WaStatusSnapshot> GetStatusAsync(CancellationToken ct = default) => _transport.GetStatusAsync(ct);
    public Task<WaPairQrResult> StartQrPairingAsync(CancellationToken ct = default) => _transport.StartQrPairingAsync(ct);
    public Task<WaPairCodeResult> RequestPairingCodeAsync(string phoneNumber, CancellationToken ct = default) => _transport.RequestPairingCodeAsync(phoneNumber, ct);
    public Task<(bool Ok, string? Error)> LogoutAsync(CancellationToken ct = default) => _transport.LogoutAsync(ct);

    // --- Metadata Sync, Lazy Avatar Cache, Stickers & Offline Export Import ---

    public Task<WaSyncMetadataResult> SyncMetadataAsync(CancellationToken ct = default)
        => _transport.SyncMetadataAsync(ct);

    public Task<WaAvatarResult> GetAvatarAsync(string jid, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(jid))
        {
            return Task.FromResult(new WaAvatarResult(false, Array.Empty<byte>(), "image/jpeg", "jid_required", 400));
        }
        return _transport.GetAvatarAsync(jid.Trim(), ct);
    }

    public Task<WaStickersListResult> ListStickersAsync(CancellationToken ct = default)
        => _transport.ListStickersAsync(ct);

    public Task<WaMediaDownloadResult> GetStickerFileAsync(string stickerId, CancellationToken ct = default)
        => _transport.GetStickerFileAsync(stickerId, ct);

    public Task<WaStickerFavoriteResult> SetStickerFavoriteAsync(string stickerId, bool favorite, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(stickerId))
        {
            return Task.FromResult(new WaStickerFavoriteResult(false, null, "sticker_id_required"));
        }
        return _transport.SetStickerFavoriteAsync(stickerId.Trim(), favorite, ct);
    }

    public async Task<WaSendResult> SendStickerAsync(
        string chatJid,
        string? stickerId,
        byte[]? data,
        string? mimeType = "image/webp",
        bool animated = false,
        string? replyToId = null,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(chatJid) || (string.IsNullOrWhiteSpace(stickerId) && (data is null || data.Length == 0)))
        {
            return new WaSendResult(false, null, 0, "sticker_id_or_data_required", 400);
        }
        if (!_rateLimiter.TryConsume(1, out var retrySec))
        {
            return new WaSendResult(false, null, 0, $"rate_limited: retry after {retrySec:0}s (max 15 sends/min)", 429);
        }
        return await _transport.SendStickerAsync(chatJid, stickerId, data, mimeType, animated, replyToId, ct);
    }

    public async Task<WaImportExportResult> ImportExportAsync(
        string fileName,
        byte[] data,
        string? chatName = null,
        string? jid = null,
        CancellationToken ct = default)
    {
        if (data is null || data.Length == 0)
        {
            return new WaImportExportResult(false, 0, 0, string.Empty, string.Empty, "empty_export_file", 400);
        }
        if (data.Length > MaxPcAttachBytes)
        {
            return new WaImportExportResult(false, 0, 0, string.Empty, string.Empty, "export_file_too_large", 413);
        }
        return await _transport.ImportExportAsync(string.IsNullOrWhiteSpace(fileName) ? "chat.txt" : fileName, data, chatName, jid, ct);
    }

    // --- Chats, Search, Messages ---

    public async Task<IReadOnlyList<WaChatDto>> ListChatsAsync(string filter = "all", int limit = 50, int offset = 0, CancellationToken ct = default)
    {
        var chats = await _transport.ListChatsAsync(filter, limit, offset, ct);
        return chats
            .Select(c => c with { ExcludeFromNara = IsExcludedFromNara(c.Jid, c.ExcludeFromNara) })
            .OrderByDescending(c => c.Pinned)
            .ThenByDescending(c => c.PinnedAt)
            .ThenByDescending(c => c.LastMessageTs)
            .ToList();
    }

    public async Task<WaSearchResultDto> SearchAsync(string query, int limit = 30, CancellationToken ct = default)
    {
        var res = await _transport.SearchAsync(query, limit, ct);
        var chats = res.Chats.Select(c => c with { ExcludeFromNara = IsExcludedFromNara(c.Jid, c.ExcludeFromNara) }).ToList();
        return res with { Chats = chats };
    }

    public Task<IReadOnlyList<WaMessageDto>> GetMessagesAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default)
        => _transport.GetMessagesAsync(chatJid, beforeTs, limit, ct);

    public Task<WaMessagesPageDto> GetMessagesWithPinnedAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default)
        => _transport.GetMessagesWithPinnedAsync(chatJid, beforeTs, limit, ct);

    public Task<(bool Ok, string? Error)> RequestBackfillAsync(string chatJid, CancellationToken ct = default)
        => _transport.RequestBackfillAsync(chatJid, ct);

    // --- Human-Driven Messaging with Anti-Ban Guardrails ---

    public async Task<WaSendResult> SendTextAsync(string chatJid, string text, string? quotedId = null, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(chatJid) || string.IsNullOrWhiteSpace(text))
        {
            return new WaSendResult(false, null, 0, "empty_message", 400);
        }
        if (!_rateLimiter.TryConsume(1, out var retrySec))
        {
            return new WaSendResult(false, null, 0, $"rate_limited: retry after {retrySec:0}s (max 15 sends/min)", 429);
        }
        return await _transport.SendTextAsync(chatJid, text, quotedId, ct);
    }

    public async Task<WaSendResult> SendMediaAsync(
        string chatJid,
        byte[] bytes,
        string mediaType,
        string mimeType,
        string fileName,
        string? caption = null,
        bool ptt = false,
        int durationSec = 0,
        string? quotedId = null,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(chatJid) || bytes is null || bytes.Length == 0)
        {
            return new WaSendResult(false, null, 0, "empty_media", 400);
        }
        if (!_rateLimiter.TryConsume(1, out var retrySec))
        {
            return new WaSendResult(false, null, 0, $"rate_limited: retry after {retrySec:0}s (max 15 sends/min)", 429);
        }
        return await _transport.SendMediaAsync(chatJid, bytes, mediaType, mimeType, fileName, caption, ptt, durationSec, quotedId, ct);
    }

    /// <summary>
    /// Attaches a local PC file safely using FileBrowserService (whitelisted roots) or FileTransferService (ClipDrop folder).
    /// </summary>
    public async Task<WaSendResult> SendPcFileAsync(
        string chatJid,
        string? root,
        string? relativePath,
        string? clipDropFileName,
        string? caption = null,
        string? quotedId = null,
        CancellationToken ct = default)
    {
        string? fullPath = null;
        if (!string.IsNullOrWhiteSpace(clipDropFileName) && _fileTransfer is not null)
        {
            fullPath = _fileTransfer.ResolveExistingFilePath(clipDropFileName);
        }
        else if (!string.IsNullOrWhiteSpace(root) && !string.IsNullOrWhiteSpace(relativePath) && _fileBrowser is not null)
        {
            fullPath = _fileBrowser.ResolveSafePath(root, relativePath, out _);
        }

        if (string.IsNullOrWhiteSpace(fullPath) || !File.Exists(fullPath) || FileBrowserService.IsBlockedSystemPath(fullPath))
        {
            return new WaSendResult(false, null, 0, "pc_file_not_found_or_blocked", 404);
        }

        var fi = new FileInfo(fullPath);
        if (fi.Length <= 0 || fi.Length > MaxPcAttachBytes)
        {
            return new WaSendResult(false, null, 0, "pc_file_too_large", 413);
        }

        var bytes = await File.ReadAllBytesAsync(fullPath, ct);
        var mime = FileBrowserService.GetMimeType(fullPath);
        var mediaType = mime.StartsWith("image/", StringComparison.OrdinalIgnoreCase)
            ? "image"
            : (mime.StartsWith("audio/", StringComparison.OrdinalIgnoreCase) ? "audio" : "document");

        return await SendMediaAsync(chatJid, bytes, mediaType, mime, fi.Name, caption, ptt: false, durationSec: 0, quotedId: quotedId, ct: ct);
    }

    public Task<(bool Ok, string? Error)> ReactAsync(string messageId, string chatJid, string emoji, CancellationToken ct = default)
        => _transport.ReactAsync(messageId, chatJid, emoji, ct);

    public async Task<(bool Ok, string? Error, int StatusCode)> EditMessageAsync(
        string messageId,
        string chatJid,
        string newText,
        long? knownSentTimestamp = null,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(newText))
        {
            return (false, "empty_text", 400);
        }
        if (knownSentTimestamp.HasValue && !WaSendRateLimiter.CanEditMessage(knownSentTimestamp.Value, _clock()))
        {
            return (false, "edit_window_expired", 400);
        }
        return await _transport.EditMessageAsync(messageId, chatJid, newText, ct);
    }

    public Task<(bool Ok, string? Error)> DeleteMessageAsync(string messageId, string chatJid, bool forEveryone, CancellationToken ct = default)
        => _transport.DeleteMessageAsync(messageId, chatJid, forEveryone, ct);

    public async Task<(bool Ok, int ForwardedCount, string? Error, int StatusCode)> ForwardMessageAsync(
        string messageId,
        string chatJid,
        IReadOnlyList<string> targetJids,
        CancellationToken ct = default)
    {
        var clean = (targetJids ?? Array.Empty<string>())
            .Where(t => !string.IsNullOrWhiteSpace(t))
            .Select(t => t.Trim())
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToList();

        if (clean.Count == 0)
        {
            return (false, 0, "no_forward_targets", 400);
        }
        if (clean.Count > WaSendRateLimiter.MaxForwardTargets)
        {
            return (false, 0, $"forward_limit_exceeded: max {WaSendRateLimiter.MaxForwardTargets} chats", 400);
        }
        if (!_rateLimiter.TryConsume(clean.Count, out var retrySec))
        {
            return (false, 0, $"rate_limited: retry after {retrySec:0}s", 429);
        }
        return await _transport.ForwardMessageAsync(messageId, chatJid, clean, ct);
    }

    public Task<(bool Ok, string? Error)> StarMessageAsync(string messageId, string chatJid, bool starred, CancellationToken ct = default)
        => _transport.StarMessageAsync(messageId, chatJid, starred, ct);

    public async Task<(bool Ok, WaChatDto? Chat, string? Error)> PatchChatFlagsAsync(
        string chatJid,
        bool? pinned = null,
        bool? muted = null,
        bool? archived = null,
        bool? excludeFromNara = null,
        int? unreadCount = null,
        CancellationToken ct = default)
    {
        if (excludeFromNara.HasValue)
        {
            _privacyCache[chatJid.Trim()] = excludeFromNara.Value;
            _dbStore?.SetPref(PrivacyPrefPrefix + chatJid.Trim(), excludeFromNara.Value ? "1" : "0");
        }
        return await _transport.PatchChatFlagsAsync(chatJid, pinned, muted, archived, excludeFromNara, unreadCount, ct);
    }

    public Task<(bool Ok, string? Error)> MarkReadAsync(string chatJid, CancellationToken ct = default)
        => _transport.MarkReadAsync(chatJid, ct);

    public Task<(bool Ok, string? Error)> SendTypingAsync(string chatJid, bool typing, CancellationToken ct = default)
        => _transport.SendTypingAsync(chatJid, typing, ct);

    public Task<WaMediaDownloadResult> DownloadMediaAsync(string messageId, string? chatJid = null, CancellationToken ct = default)
        => _transport.DownloadMediaAsync(messageId, chatJid, ct);

    // --- Nara AI Superpowers (Strict `excludeFromNara` Privacy Lock Enforcement) ---

    private async Task<WaChatDto?> FindChatMetadataAsync(string chatJid, CancellationToken ct)
    {
        var all = await ListChatsAsync("all", 200, 0, ct);
        var hit = all.FirstOrDefault(c => string.Equals(c.Jid, chatJid, StringComparison.OrdinalIgnoreCase));
        if (hit is not null) return hit;
        var archived = await ListChatsAsync("archived", 100, 0, ct);
        return archived.FirstOrDefault(c => string.Equals(c.Jid, chatJid, StringComparison.OrdinalIgnoreCase));
    }

    private async Task<string?> CallNaraLlmAsync(string systemPrompt, string userPrompt, CancellationToken ct)
    {
        if (_aiGeneratorOverride is not null)
        {
            return await _aiGeneratorOverride(systemPrompt, userPrompt, ct);
        }
        if (_nara is not null)
        {
            return await _nara.GenerateStructuredAiTextAsync(systemPrompt, userPrompt, ct);
        }
        return null;
    }

    public async Task<WaSummarizeResult> SummarizeChatAsync(string chatJid, int messageLimit = 40, CancellationToken ct = default)
    {
        var chat = await FindChatMetadataAsync(chatJid, ct);
        var chatName = chat?.DisplayName ?? chatJid;

        // STRICT PRIVACY LOCK: block BEFORE reading messages for LLM or invoking any AI provider!
        if (IsExcludedFromNara(chatJid, chat?.ExcludeFromNara))
        {
            return new WaSummarizeResult(
                Ok: false,
                ChatJid: chatJid,
                ChatName: chatName,
                Summary: string.Empty,
                ActionItems: Array.Empty<string>(),
                Links: Array.Empty<string>(),
                Error: "privacy_locked: Chat ini dikunci dari Nara AI (Exclude from Nara aktif).",
                StatusCode: 403);
        }

        var msgs = await _transport.GetMessagesAsync(chatJid, 0, Math.Clamp(messageLimit, 5, 100), ct);
        var usable = msgs.Where(m => !m.DeletedForEveryone && !m.DeletedForMe).ToList();
        if (usable.Count == 0)
        {
            return new WaSummarizeResult(true, chatJid, chatName, "Belum ada pesan untuk diringkas.", Array.Empty<string>(), Array.Empty<string>(), null, 200);
        }

        var transcript = BuildTranscriptBlock(usable);
        var extractedLinks = ExtractUrls(transcript);

        const string sysPrompt =
            "Kamu adalah Nara, asisten personal CoreDeck. Ringkas percakapan WhatsApp berikut dalam Bahasa Indonesia yang jelas dan ringkas. " +
            "Kembalikan HANYA JSON valid: {\"summary\":\"...\",\"actionItems\":[\"...\"],\"links\":[\"...\"]}. Jangan tambah markdown fence.";
        var raw = await CallNaraLlmAsync(sysPrompt, $"Chat: {chatName}\n\n{transcript}", ct);

        if (!string.IsNullOrWhiteSpace(raw) && TryParseSummaryJson(raw, out var summary, out var actionItems, out var aiLinks))
        {
            var mergedLinks = aiLinks.Concat(extractedLinks).Distinct(StringComparer.OrdinalIgnoreCase).Take(10).ToList();
            return new WaSummarizeResult(true, chatJid, chatName, summary, actionItems, mergedLinks, null, 200);
        }

        // Graceful deterministic fallback if AI key unconfigured/offline
        var fallbackSummary = BuildFallbackSummary(chatName, usable);
        return new WaSummarizeResult(true, chatJid, chatName, fallbackSummary, Array.Empty<string>(), extractedLinks, null, 200);
    }

    public async Task<WaUnreadDigestResult> GetUnreadDigestAsync(CancellationToken ct = default)
    {
        var unreadChats = await ListChatsAsync("unread", 50, 0, ct);
        var skippedPrivacy = 0;
        var eligible = new List<WaChatDto>();
        foreach (var c in unreadChats)
        {
            if (IsExcludedFromNara(c.Jid, c.ExcludeFromNara))
            {
                skippedPrivacy++;
                continue;
            }
            eligible.Add(c);
        }

        if (eligible.Count == 0)
        {
            var spokenEmpty = skippedPrivacy > 0
                ? $"Tidak ada pesan belum dibaca yang bisa diringkas. {skippedPrivacy} chat dilewati karena Privacy Lock aktif."
                : "Semua chat WhatsApp sudah terbaca.";
            return new WaUnreadDigestResult(true, unreadChats.Count, skippedPrivacy, Array.Empty<WaUnreadDigestItem>(), spokenEmpty, spokenEmpty, null);
        }

        var items = new List<WaUnreadDigestItem>();
        var promptBuilder = new StringBuilder();
        foreach (var chat in eligible.Take(12))
        {
            var msgs = await _transport.GetMessagesAsync(chat.Jid, 0, Math.Clamp(chat.UnreadCount + 3, 5, 15), ct);
            var recent = msgs.Where(m => !m.DeletedForEveryone && !m.DeletedForMe).TakeLast(Math.Max(1, Math.Min(chat.UnreadCount, 10))).ToList();
            var preview = recent.LastOrDefault()?.Body;
            if (string.IsNullOrWhiteSpace(preview)) preview = chat.LastMessagePreview;
            items.Add(new WaUnreadDigestItem(chat.Jid, chat.DisplayName, chat.UnreadCount, preview ?? string.Empty));
            promptBuilder.AppendLine($"### {chat.DisplayName} ({chat.UnreadCount} unread):");
            promptBuilder.AppendLine(BuildTranscriptBlock(recent));
            promptBuilder.AppendLine();
        }

        const string sysPrompt =
            "Kamu adalah Nara, asisten personal CoreDeck. Buat Daily Digest singkat untuk semua chat WhatsApp yang belum dibaca. " +
            "Kembalikan HANYA JSON valid: {\"summary\":\"...\",\"spokenText\":\"...\",\"items\":[{\"chatName\":\"...\",\"summary\":\"...\"}]}. " +
            "spokenText harus natural untuk dibacakan TTS dalam 2-4 kalimat singkat.";
        var raw = await CallNaraLlmAsync(sysPrompt, promptBuilder.ToString(), ct);

        if (!string.IsNullOrWhiteSpace(raw) && TryParseDigestJson(raw, items, out var aiSummary, out var aiSpoken, out var enrichedItems))
        {
            return new WaUnreadDigestResult(true, unreadChats.Count, skippedPrivacy, enrichedItems, aiSummary, aiSpoken, null);
        }

        var names = string.Join(", ", items.Take(4).Select(i => $"{i.ChatName} ({i.UnreadCount})"));
        var summaryText = $"Ada {eligible.Count} chat belum dibaca: {names}.";
        if (skippedPrivacy > 0)
        {
            summaryText += $" ({skippedPrivacy} chat pribadi dilewati).";
        }
        return new WaUnreadDigestResult(true, unreadChats.Count, skippedPrivacy, items, summaryText, summaryText, null);
    }

    /// <summary>
    /// Generates 3 styled reply drafts (jaksel, ringkas, formal). STRICTLY NEVER sends any message!
    /// </summary>
    public async Task<WaSmartRepliesResult> GetSmartRepliesAsync(string chatJid, CancellationToken ct = default)
    {
        var chat = await FindChatMetadataAsync(chatJid, ct);
        if (IsExcludedFromNara(chatJid, chat?.ExcludeFromNara))
        {
            return new WaSmartRepliesResult(
                Ok: false,
                ChatJid: chatJid,
                Drafts: Array.Empty<WaSmartReplyDraft>(),
                Error: "privacy_locked: Chat ini dikunci dari Nara AI (Exclude from Nara aktif).",
                StatusCode: 403);
        }

        var msgs = await _transport.GetMessagesAsync(chatJid, 0, 12, ct);
        var recent = msgs.Where(m => !m.DeletedForEveryone && !m.DeletedForMe).TakeLast(8).ToList();
        var transcript = BuildTranscriptBlock(recent);

        const string sysPrompt =
            "Kamu adalah Nara, asisten CoreDeck. Buat 3 opsi draft balasan WhatsApp berdasarkan konteks terakhir: " +
            "1) jaksel (santai kasual), 2) ringkas (padat to the point), 3) formal (sopan profesional). " +
            "Kembalikan HANYA JSON valid: {\"jaksel\":\"...\",\"ringkas\":\"...\",\"formal\":\"...\"}.";
        var raw = await CallNaraLlmAsync(sysPrompt, transcript, ct);

        if (!string.IsNullOrWhiteSpace(raw) && TryParseSmartRepliesJson(raw, out var drafts))
        {
            return new WaSmartRepliesResult(true, chatJid, drafts, null, 200);
        }

        var fallbackDrafts = new List<WaSmartReplyDraft>
        {
            new("jaksel", "Jaksel", "Siap, noted banget ya. Gue cek dulu sebentar."),
            new("ringkas", "Ringkas", "Siap, diterima. Sebentar saya cek."),
            new("formal", "Formal", "Baik, terima kasih informasinya. Akan segera saya tindak lanjuti.")
        };
        return new WaSmartRepliesResult(true, chatJid, fallbackDrafts, null, 200);
    }

    public async Task<WaTranscribeResult> TranscribeVoiceNoteAsync(string messageId, string chatJid, CancellationToken ct = default)
    {
        var chat = await FindChatMetadataAsync(chatJid, ct);
        if (IsExcludedFromNara(chatJid, chat?.ExcludeFromNara))
        {
            return new WaTranscribeResult(
                Ok: false,
                MessageId: messageId,
                Text: string.Empty,
                Provider: "blocked",
                Error: "privacy_locked: Chat ini dikunci dari Nara AI (Exclude from Nara aktif).",
                StatusCode: 403);
        }

        var media = await _transport.DownloadMediaAsync(messageId, chatJid, ct);
        if (!media.Ok || media.Bytes.Length == 0)
        {
            return new WaTranscribeResult(false, messageId, string.Empty, "none", media.Error ?? "media_download_failed", 404);
        }

        NaraSttResult stt;
        if (_transcriberOverride is not null)
        {
            stt = await _transcriberOverride(media.Bytes, media.ContentType, "id_ID", ct);
        }
        else if (_nara is not null)
        {
            stt = await _nara.TranscribeVoiceAudioAsync(media.Bytes, media.ContentType, "id_ID", ct);
        }
        else
        {
            return new WaTranscribeResult(false, messageId, string.Empty, "unconfigured", "nara_unavailable", 503);
        }

        if (!stt.Ok)
        {
            return new WaTranscribeResult(false, messageId, string.Empty, stt.Provider, stt.Error ?? "transcription_failed", 502);
        }
        return new WaTranscribeResult(true, messageId, stt.Text, stt.Provider, null, 200);
    }

    // --- Nara Voice Intent Handlers ---

    public async Task<(bool Ok, string Reply)> HandleCheckUnreadVoiceAsync(bool isEn, CancellationToken ct = default)
    {
        var digest = await GetUnreadDigestAsync(ct);
        if (!digest.Ok)
        {
            return (false, isEn ? "Could not check WhatsApp right now." : "Belum bisa cek WhatsApp sekarang.");
        }
        return (true, string.IsNullOrWhiteSpace(digest.SpokenText) ? digest.Summary : digest.SpokenText);
    }

    public async Task<(bool Ok, string Reply)> HandleSummarizeGroupVoiceAsync(string chatQuery, bool isEn, CancellationToken ct = default)
    {
        var match = await ResolveChatByQueryAsync(chatQuery, preferGroup: true, ct);
        if (match is null)
        {
            return (false, isEn
                ? $"Could not find WhatsApp chat '{chatQuery}'."
                : $"Grup atau chat '{chatQuery}' tidak ditemukan di WhatsApp.");
        }

        var sum = await SummarizeChatAsync(match.Jid, 35, ct);
        if (!sum.Ok)
        {
            return (false, sum.StatusCode == 403
                ? (isEn ? $"'{match.DisplayName}' is locked from Nara AI." : $"Chat '{match.DisplayName}' dikunci dari Nara AI.")
                : (sum.Error ?? "Gagal meringkas chat."));
        }
        return (true, $"Ringkasan {match.DisplayName}: {sum.Summary}");
    }

    /// <summary>
    /// Prepares a WhatsApp reply Confirmation Card for Nara. STRICTLY NEVER sends any message!
    /// </summary>
    public async Task<(bool Ok, string Reply, WaPendingSendAction? PendingAction)> PrepareDraftReplyConfirmationAsync(
        string contactQuery,
        string messageText,
        bool isEn,
        CancellationToken ct = default)
    {
        var cleanMsg = (messageText ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(contactQuery) || string.IsNullOrWhiteSpace(cleanMsg))
        {
            return (false, isEn ? "Tell me who to reply to and the message." : "Sebutkan nama kontak dan isi pesannya ya.", null);
        }

        var match = await ResolveChatByQueryAsync(contactQuery, preferGroup: false, ct);
        if (match is null)
        {
            return (false, isEn
                ? $"Could not find contact '{contactQuery}' in WhatsApp."
                : $"Kontak '{contactQuery}' belum ditemukan di WhatsApp.", null);
        }

        var action = new WaPendingSendAction(
            Type: "wa_send",
            Jid: match.Jid,
            ContactName: string.IsNullOrWhiteSpace(match.DisplayName) ? match.Phone : match.DisplayName,
            Text: cleanMsg);

        var prompt = isEn
            ? $"Ready to send to {action.ContactName}: \"{cleanMsg}\". Please confirm on screen."
            : $"Draft siap dikirim ke {action.ContactName}: \"{cleanMsg}\". Konfirmasi dulu di layar sebelum dikirim.";
        return (true, prompt, action);
    }

    private async Task<WaChatDto?> ResolveChatByQueryAsync(string query, bool preferGroup, CancellationToken ct)
    {
        var q = (query ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(q)) return null;

        var chats = await ListChatsAsync("all", 200, 0, ct);
        WaChatDto? Pick(IEnumerable<WaChatDto> list)
        {
            var exact = list.FirstOrDefault(c =>
                string.Equals(c.DisplayName, q, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(c.Jid, q, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(c.Phone, q, StringComparison.OrdinalIgnoreCase));
            if (exact is not null) return exact;

            return list.FirstOrDefault(c =>
                c.DisplayName.Contains(q, StringComparison.OrdinalIgnoreCase) ||
                c.Phone.Contains(q, StringComparison.OrdinalIgnoreCase));
        }

        if (preferGroup)
        {
            var groupHit = Pick(chats.Where(c => c.IsGroup));
            if (groupHit is not null) return groupHit;
        }
        return Pick(chats);
    }

    // --- Helpers ---

    private static string BuildTranscriptBlock(IReadOnlyList<WaMessageDto> messages)
    {
        var sb = new StringBuilder();
        foreach (var m in messages)
        {
            var who = m.FromMe ? "Saya" : (string.IsNullOrWhiteSpace(m.SenderName) ? m.SenderJid : m.SenderName);
            var content = !string.IsNullOrWhiteSpace(m.Body) ? m.Body : (!string.IsNullOrWhiteSpace(m.Caption) ? m.Caption : $"[{m.MsgType}]");
            sb.AppendLine($"{who}: {content}");
        }
        return sb.ToString();
    }

    private static List<string> ExtractUrls(string text)
    {
        var matches = Regex.Matches(text, @"https?://[^\s<>""')]+", RegexOptions.IgnoreCase);
        return matches.Select(m => m.Value.TrimEnd('.', ',', ';')).Distinct(StringComparer.OrdinalIgnoreCase).Take(10).ToList();
    }

    private static string BuildFallbackSummary(string chatName, IReadOnlyList<WaMessageDto> messages)
    {
        var last = messages.TakeLast(3).Select(m =>
        {
            var who = m.FromMe ? "Saya" : (string.IsNullOrWhiteSpace(m.SenderName) ? "Kontak" : m.SenderName);
            var body = !string.IsNullOrWhiteSpace(m.Body) ? m.Body : (!string.IsNullOrWhiteSpace(m.Caption) ? m.Caption : $"[{m.MsgType}]");
            return $"{who}: {body}";
        });
        return $"Pesan terbaru di {chatName} ({messages.Count} pesan): " + string.Join(" | ", last);
    }

    private static string StripCodeFences(string raw)
    {
        var t = raw.Trim();
        if (t.StartsWith("```"))
        {
            var firstNl = t.IndexOf('\n');
            if (firstNl > 0) t = t[(firstNl + 1)..];
            var lastFence = t.LastIndexOf("```", StringComparison.Ordinal);
            if (lastFence > 0) t = t[..lastFence];
        }
        return t.Trim();
    }

    private static bool TryParseSummaryJson(string raw, out string summary, out List<string> actionItems, out List<string> links)
    {
        summary = string.Empty;
        actionItems = new List<string>();
        links = new List<string>();
        try
        {
            using var doc = JsonDocument.Parse(StripCodeFences(raw));
            var r = doc.RootElement;
            if (r.TryGetProperty("summary", out var s) && s.ValueKind == JsonValueKind.String)
                summary = s.GetString()?.Trim() ?? string.Empty;
            if (r.TryGetProperty("actionItems", out var ai) && ai.ValueKind == JsonValueKind.Array)
                actionItems = ai.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!.Trim()).Where(x => x.Length > 0).ToList();
            if (r.TryGetProperty("links", out var ln) && ln.ValueKind == JsonValueKind.Array)
                links = ln.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!.Trim()).Where(x => x.Length > 0).ToList();
            return !string.IsNullOrWhiteSpace(summary);
        }
        catch
        {
            return false;
        }
    }

    private static bool TryParseDigestJson(
        string raw,
        List<WaUnreadDigestItem> baseItems,
        out string summary,
        out string spokenText,
        out List<WaUnreadDigestItem> enrichedItems)
    {
        summary = string.Empty;
        spokenText = string.Empty;
        enrichedItems = baseItems;
        try
        {
            using var doc = JsonDocument.Parse(StripCodeFences(raw));
            var r = doc.RootElement;
            if (r.TryGetProperty("summary", out var s) && s.ValueKind == JsonValueKind.String)
                summary = s.GetString()?.Trim() ?? string.Empty;
            if (r.TryGetProperty("spokenText", out var sp) && sp.ValueKind == JsonValueKind.String)
                spokenText = sp.GetString()?.Trim() ?? summary;
            if (r.TryGetProperty("items", out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                foreach (var el in arr.EnumerateArray())
                {
                    var name = el.TryGetProperty("chatName", out var n) ? n.GetString() : null;
                    var sum = el.TryGetProperty("summary", out var sm) ? sm.GetString() : null;
                    if (!string.IsNullOrWhiteSpace(name) && !string.IsNullOrWhiteSpace(sum))
                        map[name.Trim()] = sum.Trim();
                }
                enrichedItems = baseItems.Select(i => map.TryGetValue(i.ChatName, out var s2) ? i with { Summary = s2 } : i).ToList();
            }
            return !string.IsNullOrWhiteSpace(summary);
        }
        catch
        {
            return false;
        }
    }

    private static bool TryParseSmartRepliesJson(string raw, out List<WaSmartReplyDraft> drafts)
    {
        drafts = new List<WaSmartReplyDraft>();
        try
        {
            using var doc = JsonDocument.Parse(StripCodeFences(raw));
            var r = doc.RootElement;
            if (r.TryGetProperty("jaksel", out var j) && j.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(j.GetString()))
                drafts.Add(new WaSmartReplyDraft("jaksel", "Jaksel", j.GetString()!.Trim()));
            if (r.TryGetProperty("ringkas", out var rk) && rk.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(rk.GetString()))
                drafts.Add(new WaSmartReplyDraft("ringkas", "Ringkas", rk.GetString()!.Trim()));
            if (r.TryGetProperty("formal", out var f) && f.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(f.GetString()))
                drafts.Add(new WaSmartReplyDraft("formal", "Formal", f.GetString()!.Trim()));
            return drafts.Count > 0;
        }
        catch
        {
            return false;
        }
    }

    public void Dispose()
    {
        _transport.EventReceived -= OnTransportEvent;
        _transport.Dispose();
    }
}
