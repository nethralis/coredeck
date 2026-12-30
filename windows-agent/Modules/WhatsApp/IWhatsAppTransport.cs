using System.Text.Json;
using System.Text.Json.Serialization;

namespace CoreDeck.Agent.Modules.WhatsApp;

public sealed record WaStatusSnapshot(
    bool Running,
    bool Connected,
    bool Paired,
    string? Jid,
    string? Lid,
    string? Phone,
    string? PushName,
    string? PendingQr,
    string? LastError);

public sealed record WaChatDto(
    string Jid,
    string Lid,
    string Phone,
    string DisplayName,
    bool IsGroup,
    int UnreadCount,
    bool Pinned,
    bool Muted,
    bool Archived,
    bool ExcludeFromNara,
    long LastMessageTs,
    string LastMessagePreview,
    long UpdatedAt,
    long PinnedAt = 0,
    string PinnedMessageId = "",
    string PinnedMessageText = "");

public sealed record WaPinnedMessageDto(
    string Id,
    string Text);

public sealed record WaMessagesPageDto(
    IReadOnlyList<WaMessageDto> Messages,
    WaPinnedMessageDto? PinnedMessage);

public sealed record WaSyncMetadataResult(
    bool Ok,
    int UpdatedContacts,
    int UpdatedGroups,
    int UpdatedPinned,
    string? Error = null);

public sealed record WaAvatarResult(
    bool Ok,
    byte[] Bytes,
    string ContentType,
    string? Error = null,
    int StatusCode = 200);

public sealed record WaStickerDto(
    string Id,
    string Sha256,
    string MimeType,
    bool Animated,
    bool Favorite,
    long LastUsedTs);

public sealed record WaStickersListResult(
    bool Ok,
    IReadOnlyList<WaStickerDto> Recent,
    IReadOnlyList<WaStickerDto> Favorite,
    string? Error = null);

public sealed record WaStickerFavoriteResult(
    bool Ok,
    WaStickerDto? Sticker,
    string? Error = null);

public sealed record WaImportExportResult(
    bool Ok,
    int ImportedCount,
    int SkippedDuplicates,
    string ChatJid,
    string DisplayName,
    string? Error = null,
    int StatusCode = 200);

public sealed record WaMessageDto(
    string Id,
    string ChatJid,
    string SenderJid,
    string SenderLid,
    string SenderName,
    bool FromMe,
    long Timestamp,
    string MsgType,
    string Body,
    string Caption,
    string QuotedId,
    string QuotedBody,
    string QuotedSender,
    string MediaMime,
    string MediaFilename,
    long MediaSize,
    int MediaDurationSec,
    string MediaLocalPath,
    string Status,
    bool Starred,
    bool Edited,
    long EditedAt,
    bool DeletedForEveryone,
    bool DeletedForMe,
    Dictionary<string, string>? Reactions,
    [property: JsonPropertyName("stickerId")] string? StickerId = null);

public sealed record WaSearchResultDto(
    string Query,
    IReadOnlyList<WaChatDto> Chats,
    IReadOnlyList<WaMessageDto> Messages);

public sealed record WaSendResult(
    bool Ok,
    string? MessageId,
    long Timestamp,
    string? Error,
    int StatusCode = 200);

public sealed record WaPairCodeResult(
    bool Ok,
    string? Code,
    string? Error);

public sealed record WaPairQrResult(
    bool Ok,
    string? Qr,
    string? Status,
    string? Error);

public sealed record WaMediaDownloadResult(
    bool Ok,
    byte[] Bytes,
    string ContentType,
    string FileName,
    string? Error);

public sealed record WaSummarizeResult(
    bool Ok,
    string ChatJid,
    string ChatName,
    string Summary,
    IReadOnlyList<string> ActionItems,
    IReadOnlyList<string> Links,
    string? Error,
    int StatusCode = 200);

public sealed record WaUnreadDigestItem(
    string ChatJid,
    string ChatName,
    int UnreadCount,
    string Summary);

public sealed record WaUnreadDigestResult(
    bool Ok,
    int TotalUnreadChats,
    int SkippedPrivacyCount,
    IReadOnlyList<WaUnreadDigestItem> Items,
    string Summary,
    string SpokenText,
    string? Error);

public sealed record WaSmartReplyDraft(
    string Style,
    string Label,
    string Text);

public sealed record WaSmartRepliesResult(
    bool Ok,
    string ChatJid,
    IReadOnlyList<WaSmartReplyDraft> Drafts,
    string? Error,
    int StatusCode = 200);

public sealed record WaTranscribeResult(
    bool Ok,
    string MessageId,
    string Text,
    string Provider,
    string? Error,
    int StatusCode = 200);

public sealed record WaPendingSendAction(
    string Type,
    string Jid,
    string ContactName,
    string Text);

public sealed record WaSidecarEvent(
    string Type,
    JsonElement Payload);

/// <summary>
/// Clean abstraction over the Go whatsmeow sidecar (`coredeck-wa-bridge.exe`) so all C#
/// business logic, anti-ban rate limiting, privacy locks, and Nara AI flows can be unit-tested
/// with zero real WhatsApp network calls.
/// </summary>
public interface IWhatsAppTransport : IDisposable
{
    event Action<WaSidecarEvent>? EventReceived;

    Task<WaStatusSnapshot> GetStatusAsync(CancellationToken ct = default);
    Task<WaPairQrResult> StartQrPairingAsync(CancellationToken ct = default);
    Task<WaPairCodeResult> RequestPairingCodeAsync(string phoneNumber, CancellationToken ct = default);
    Task<(bool Ok, string? Error)> LogoutAsync(CancellationToken ct = default);

    Task<WaSyncMetadataResult> SyncMetadataAsync(CancellationToken ct = default);
    Task<WaAvatarResult> GetAvatarAsync(string jid, CancellationToken ct = default);

    Task<WaStickersListResult> ListStickersAsync(CancellationToken ct = default);
    Task<WaMediaDownloadResult> GetStickerFileAsync(string stickerId, CancellationToken ct = default);
    Task<WaStickerFavoriteResult> SetStickerFavoriteAsync(string stickerId, bool favorite, CancellationToken ct = default);
    Task<WaSendResult> SendStickerAsync(
        string chatJid,
        string? stickerId,
        byte[]? data,
        string? mimeType,
        bool animated,
        string? replyToId = null,
        CancellationToken ct = default);

    Task<WaImportExportResult> ImportExportAsync(
        string fileName,
        byte[] data,
        string? chatName = null,
        string? jid = null,
        CancellationToken ct = default);

    Task<IReadOnlyList<WaChatDto>> ListChatsAsync(string filter = "all", int limit = 50, int offset = 0, CancellationToken ct = default);
    Task<WaSearchResultDto> SearchAsync(string query, int limit = 30, CancellationToken ct = default);
    Task<IReadOnlyList<WaMessageDto>> GetMessagesAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default);
    Task<WaMessagesPageDto> GetMessagesWithPinnedAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default);
    Task<(bool Ok, string? Error)> RequestBackfillAsync(string chatJid, CancellationToken ct = default);

    Task<WaSendResult> SendTextAsync(string chatJid, string text, string? quotedId = null, CancellationToken ct = default);
    Task<WaSendResult> SendMediaAsync(
        string chatJid,
        byte[] bytes,
        string mediaType,
        string mimeType,
        string fileName,
        string? caption = null,
        bool ptt = false,
        int durationSec = 0,
        string? quotedId = null,
        CancellationToken ct = default);

    Task<(bool Ok, string? Error)> ReactAsync(string messageId, string chatJid, string emoji, CancellationToken ct = default);
    Task<(bool Ok, string? Error, int StatusCode)> EditMessageAsync(string messageId, string chatJid, string newText, CancellationToken ct = default);
    Task<(bool Ok, string? Error)> DeleteMessageAsync(string messageId, string chatJid, bool forEveryone, CancellationToken ct = default);
    Task<(bool Ok, int ForwardedCount, string? Error, int StatusCode)> ForwardMessageAsync(string messageId, string chatJid, IReadOnlyList<string> targetJids, CancellationToken ct = default);
    Task<(bool Ok, string? Error)> StarMessageAsync(string messageId, string chatJid, bool starred, CancellationToken ct = default);

    Task<(bool Ok, WaChatDto? Chat, string? Error)> PatchChatFlagsAsync(
        string chatJid,
        bool? pinned = null,
        bool? muted = null,
        bool? archived = null,
        bool? excludeFromNara = null,
        int? unreadCount = null,
        CancellationToken ct = default);

    Task<(bool Ok, string? Error)> MarkReadAsync(string chatJid, CancellationToken ct = default);
    Task<(bool Ok, string? Error)> SendTypingAsync(string chatJid, bool typing, CancellationToken ct = default);
    Task<WaMediaDownloadResult> DownloadMediaAsync(string messageId, string? chatJid = null, CancellationToken ct = default);
}
