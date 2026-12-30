using System.Text.Json;
using CoreDeck.Agent.Core.Network;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace CoreDeck.Agent.Modules.WhatsApp;

public sealed record WaPairCodeRequest(string? Phone);
public sealed record WaSendTextRequest(string? Text, string? QuotedId);
public sealed record WaSendMediaRequest(
    string? DataBase64,
    string? MediaType,
    string? MimeType,
    string? FileName,
    string? Caption,
    bool Ptt = false,
    int DurationSec = 0,
    string? QuotedId = null);
public sealed record WaAttachPcFileRequest(
    string? Root,
    string? Path,
    string? ClipDropFileName,
    string? Caption,
    string? QuotedId = null);
public sealed record WaReactRequest(string? ChatJid, string? Emoji);
public sealed record WaEditRequest(string? ChatJid, string? Text, long? SentTimestamp = null);
public sealed record WaDeleteRequest(string? ChatJid, bool ForEveryone = false);
public sealed record WaForwardRequest(string? ChatJid, List<string>? TargetJids);
public sealed record WaStarRequest(string? ChatJid, bool Starred);
public sealed record WaChatFlagsRequest(
    bool? Pinned,
    bool? Muted,
    bool? Archived,
    bool? ExcludeFromNara,
    int? UnreadCount);
public sealed record WaTypingRequest(bool Typing);
public sealed record WaTranscribeRequest(string? ChatJid);
public sealed record WaStickerFavoriteRequest(string? Id, bool Favorite);
public sealed record WaSendStickerRequest(
    string? StickerId,
    string? DataBase64,
    string? MimeType,
    bool Animated = false,
    string? ReplyToId = null);
public sealed record WaImportExportRequest(
    string? FileName,
    string? DataBase64,
    string? ChatName = null,
    string? Jid = null);

/// <summary>
/// Maps `/api/v1/whatsapp/*` endpoints onto CoreDeck's LocalApiHost and bridges live sidecar
/// WebSocket events (`qr`, `paired`, `message`, `receipt`, `presence`, `chat_updated`, etc.)
/// to mobile clients via `LocalApiHost.BroadcastState`.
/// </summary>
public sealed class WhatsAppModuleRouter : IDisposable
{
    private readonly WhatsAppService _service;
    private LocalApiHost? _apiHost;

    public WhatsAppModuleRouter(WhatsAppService service)
    {
        _service = service;
        _service.EventReceived += OnSidecarEvent;
    }

    public WhatsAppService Service => _service;

    public void AttachApiHost(LocalApiHost apiHost)
    {
        _apiHost = apiHost;
    }

    private void OnSidecarEvent(WaSidecarEvent ev)
    {
        try
        {
            var payload = JsonSerializer.Serialize(new
            {
                type = "wa_event",
                eventType = ev.Type,
                data = ev.Payload
            });
            _apiHost?.BroadcastState(payload);
        }
        catch { }
    }

    public void MapEndpoints(WebApplication app)
    {
        // --- Status & Pairing ---
        app.MapGet("/api/v1/whatsapp/status", async (CancellationToken ct) =>
        {
            var status = await _service.GetStatusAsync(ct);
            return Results.Ok(new { ok = true, status });
        });

        app.MapPost("/api/v1/whatsapp/pair/qr", async (CancellationToken ct) =>
        {
            var res = await _service.StartQrPairingAsync(ct);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        app.MapPost("/api/v1/whatsapp/pair/code", async (WaPairCodeRequest req, CancellationToken ct) =>
        {
            if (string.IsNullOrWhiteSpace(req.Phone))
            {
                return Results.BadRequest(new { ok = false, error = "phone_required" });
            }
            var res = await _service.RequestPairingCodeAsync(req.Phone.Trim(), ct);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        app.MapPost("/api/v1/whatsapp/logout", async (CancellationToken ct) =>
        {
            var (ok, err) = await _service.LogoutAsync(ct);
            return ok ? Results.Ok(new { ok = true }) : Results.BadRequest(new { ok = false, error = err });
        });

        // --- Metadata Sync (Contacts, Groups, LID->PN, Native Pinned) ---
        app.MapPost("/api/v1/whatsapp/sync-metadata", async (CancellationToken ct) =>
        {
            var res = await _service.SyncMetadataAsync(ct);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        // --- Lazy Profile Picture / Avatar Cache (D3cold-safe, negative-cached) ---
        app.MapGet("/api/v1/whatsapp/avatar", async (string? jid, CancellationToken ct) =>
        {
            if (string.IsNullOrWhiteSpace(jid))
            {
                return Results.BadRequest(new { ok = false, error = "jid_required" });
            }
            var res = await _service.GetAvatarAsync(jid, ct);
            if (!res.Ok || res.Bytes.Length == 0)
            {
                return Results.NotFound(new { ok = false, error = res.Error ?? "avatar_not_found" });
            }
            return Results.File(res.Bytes, contentType: res.ContentType);
        });

        // --- Stickers (Recent, Favorite, WebP File, SendSticker) ---
        app.MapGet("/api/v1/whatsapp/stickers", async (CancellationToken ct) =>
        {
            var res = await _service.ListStickersAsync(ct);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        app.MapGet("/api/v1/whatsapp/stickers/{id}/file", async (string id, CancellationToken ct) =>
        {
            var media = await _service.GetStickerFileAsync(Uri.UnescapeDataString(id), ct);
            if (!media.Ok || media.Bytes.Length == 0)
            {
                return Results.NotFound(new { ok = false, error = media.Error ?? "sticker_not_found" });
            }
            return Results.File(media.Bytes, contentType: media.ContentType);
        });

        app.MapPost("/api/v1/whatsapp/stickers/favorite", async (WaStickerFavoriteRequest req, CancellationToken ct) =>
        {
            var res = await _service.SetStickerFavoriteAsync(req.Id ?? string.Empty, req.Favorite, ct);
            return res.Ok ? Results.Ok(res) : Results.BadRequest(res);
        });

        app.MapPost("/api/v1/whatsapp/chats/{jid}/send-sticker", async (string jid, WaSendStickerRequest req, CancellationToken ct) =>
        {
            byte[]? bytes = null;
            if (!string.IsNullOrWhiteSpace(req.DataBase64))
            {
                try
                {
                    bytes = Convert.FromBase64String(req.DataBase64);
                }
                catch
                {
                    return Results.BadRequest(new { ok = false, error = "invalid_base64" });
                }
            }
            var res = await _service.SendStickerAsync(
                Uri.UnescapeDataString(jid),
                req.StickerId,
                bytes,
                req.MimeType,
                req.Animated,
                req.ReplyToId,
                ct);
            return Results.Json(res, statusCode: res.StatusCode);
        });

        // --- Offline/Local WhatsApp Export Import (.txt / .zip via JSON or multipart) ---
        app.MapPost("/api/v1/whatsapp/import-export", async (HttpRequest httpReq, CancellationToken ct) =>
        {
            string fileName;
            byte[] bytes;
            string? chatName;
            string? jid;

            if (httpReq.HasFormContentType)
            {
                var form = await httpReq.ReadFormAsync(ct);
                var file = form.Files.GetFile("file") ?? form.Files.FirstOrDefault();
                if (file is null || file.Length <= 0)
                {
                    return Results.BadRequest(new { ok = false, error = "file_required" });
                }
                fileName = file.FileName;
                chatName = form["chatName"].FirstOrDefault();
                jid = form["jid"].FirstOrDefault();
                using var ms = new MemoryStream();
                await file.CopyToAsync(ms, ct);
                bytes = ms.ToArray();
            }
            else
            {
                WaImportExportRequest? req;
                try
                {
                    req = await JsonSerializer.DeserializeAsync<WaImportExportRequest>(
                        httpReq.Body,
                        new JsonSerializerOptions { PropertyNameCaseInsensitive = true },
                        ct);
                }
                catch
                {
                    return Results.BadRequest(new { ok = false, error = "invalid_json" });
                }
                if (req is null || string.IsNullOrWhiteSpace(req.DataBase64))
                {
                    return Results.BadRequest(new { ok = false, error = "data_base64_required" });
                }
                try
                {
                    bytes = Convert.FromBase64String(req.DataBase64);
                }
                catch
                {
                    return Results.BadRequest(new { ok = false, error = "invalid_base64" });
                }
                fileName = req.FileName ?? "chat.txt";
                chatName = req.ChatName;
                jid = req.Jid;
            }

            var res = await _service.ImportExportAsync(fileName, bytes, chatName, jid, ct);
            return Results.Json(res, statusCode: res.StatusCode);
        });

        // --- Chats & FTS5 Search ---
        app.MapGet("/api/v1/whatsapp/chats", async (string? filter, int? limit, int? offset, CancellationToken ct) =>
        {
            var chats = await _service.ListChatsAsync(filter ?? "all", limit ?? 50, offset ?? 0, ct);
            return Results.Ok(new { ok = true, chats });
        });

        app.MapGet("/api/v1/whatsapp/search", async (string? q, int? limit, CancellationToken ct) =>
        {
            var res = await _service.SearchAsync(q ?? string.Empty, limit ?? 30, ct);
            return Results.Ok(new { ok = true, query = res.Query, chats = res.Chats, messages = res.Messages });
        });

        // --- Chat Messages & Lazy History Backfill ---
        app.MapGet("/api/v1/whatsapp/chats/{jid}/messages", async (string jid, long? before, int? limit, CancellationToken ct) =>
        {
            var page = await _service.GetMessagesWithPinnedAsync(Uri.UnescapeDataString(jid), before ?? 0, limit ?? 50, ct);
            return Results.Ok(new { ok = true, messages = page.Messages, pinnedMessage = page.PinnedMessage });
        });

        app.MapPost("/api/v1/whatsapp/chats/{jid}/backfill", async (string jid, CancellationToken ct) =>
        {
            var (ok, err) = await _service.RequestBackfillAsync(Uri.UnescapeDataString(jid), ct);
            return ok ? Results.Ok(new { ok = true }) : Results.BadRequest(new { ok = false, error = err });
        });

        // --- Send Text / Media / PC File (ClipDrop) ---
        app.MapPost("/api/v1/whatsapp/chats/{jid}/send", async (string jid, WaSendTextRequest req, CancellationToken ct) =>
        {
            var res = await _service.SendTextAsync(Uri.UnescapeDataString(jid), req.Text ?? string.Empty, req.QuotedId, ct);
            return Results.Json(res, statusCode: res.StatusCode);
        });

        app.MapPost("/api/v1/whatsapp/chats/{jid}/send-media", async (string jid, WaSendMediaRequest req, CancellationToken ct) =>
        {
            if (string.IsNullOrWhiteSpace(req.DataBase64))
            {
                return Results.BadRequest(new { ok = false, error = "data_base64_required" });
            }
            byte[] bytes;
            try
            {
                bytes = Convert.FromBase64String(req.DataBase64);
            }
            catch
            {
                return Results.BadRequest(new { ok = false, error = "invalid_base64" });
            }
            var res = await _service.SendMediaAsync(
                Uri.UnescapeDataString(jid),
                bytes,
                req.MediaType ?? "document",
                req.MimeType ?? "application/octet-stream",
                req.FileName ?? "attachment.bin",
                req.Caption,
                req.Ptt,
                req.DurationSec,
                req.QuotedId,
                ct);
            return Results.Json(res, statusCode: res.StatusCode);
        });

        app.MapPost("/api/v1/whatsapp/chats/{jid}/attach-pc-file", async (string jid, WaAttachPcFileRequest req, CancellationToken ct) =>
        {
            var res = await _service.SendPcFileAsync(
                Uri.UnescapeDataString(jid),
                req.Root,
                req.Path,
                req.ClipDropFileName,
                req.Caption,
                req.QuotedId,
                ct);
            return Results.Json(res, statusCode: res.StatusCode);
        });

        // --- Chat Flags, Privacy Lock, Explicit Read Receipt & Typing ---
        app.MapPost("/api/v1/whatsapp/chats/{jid}/flags", async (string jid, WaChatFlagsRequest req, CancellationToken ct) =>
        {
            var (ok, chat, err) = await _service.PatchChatFlagsAsync(
                Uri.UnescapeDataString(jid),
                req.Pinned,
                req.Muted,
                req.Archived,
                req.ExcludeFromNara,
                req.UnreadCount,
                ct);
            return ok ? Results.Ok(new { ok = true, chat }) : Results.BadRequest(new { ok = false, error = err });
        });

        app.MapPost("/api/v1/whatsapp/chats/{jid}/read", async (string jid, CancellationToken ct) =>
        {
            var (ok, err) = await _service.MarkReadAsync(Uri.UnescapeDataString(jid), ct);
            return ok ? Results.Ok(new { ok = true }) : Results.BadRequest(new { ok = false, error = err });
        });

        app.MapPost("/api/v1/whatsapp/chats/{jid}/typing", async (string jid, WaTypingRequest req, CancellationToken ct) =>
        {
            var (ok, err) = await _service.SendTypingAsync(Uri.UnescapeDataString(jid), req.Typing, ct);
            return ok ? Results.Ok(new { ok = true }) : Results.BadRequest(new { ok = false, error = err });
        });

        // --- Message Actions (React, Edit 15m, Delete, Forward max 5, Star, Lazy Media Download) ---
        app.MapPost("/api/v1/whatsapp/messages/{id}/react", async (string id, WaReactRequest req, CancellationToken ct) =>
        {
            var (ok, err) = await _service.ReactAsync(Uri.UnescapeDataString(id), req.ChatJid ?? string.Empty, req.Emoji ?? string.Empty, ct);
            return ok ? Results.Ok(new { ok = true }) : Results.BadRequest(new { ok = false, error = err });
        });

        app.MapPost("/api/v1/whatsapp/messages/{id}/edit", async (string id, WaEditRequest req, CancellationToken ct) =>
        {
            var (ok, err, statusCode) = await _service.EditMessageAsync(
                Uri.UnescapeDataString(id),
                req.ChatJid ?? string.Empty,
                req.Text ?? string.Empty,
                req.SentTimestamp,
                ct);
            return Results.Json(new { ok, error = err }, statusCode: statusCode);
        });

        app.MapPost("/api/v1/whatsapp/messages/{id}/delete", async (string id, WaDeleteRequest req, CancellationToken ct) =>
        {
            var (ok, err) = await _service.DeleteMessageAsync(Uri.UnescapeDataString(id), req.ChatJid ?? string.Empty, req.ForEveryone, ct);
            return ok ? Results.Ok(new { ok = true }) : Results.BadRequest(new { ok = false, error = err });
        });

        app.MapPost("/api/v1/whatsapp/messages/{id}/forward", async (string id, WaForwardRequest req, CancellationToken ct) =>
        {
            var (ok, count, err, statusCode) = await _service.ForwardMessageAsync(
                Uri.UnescapeDataString(id),
                req.ChatJid ?? string.Empty,
                req.TargetJids ?? new List<string>(),
                ct);
            return Results.Json(new { ok, forwardedCount = count, error = err }, statusCode: statusCode);
        });

        app.MapPost("/api/v1/whatsapp/messages/{id}/star", async (string id, WaStarRequest req, CancellationToken ct) =>
        {
            var (ok, err) = await _service.StarMessageAsync(Uri.UnescapeDataString(id), req.ChatJid ?? string.Empty, req.Starred, ct);
            return ok ? Results.Ok(new { ok = true }) : Results.BadRequest(new { ok = false, error = err });
        });

        app.MapGet("/api/v1/whatsapp/messages/{id}/media", async (string id, string? chatJid, CancellationToken ct) =>
        {
            var media = await _service.DownloadMediaAsync(Uri.UnescapeDataString(id), chatJid, ct);
            if (!media.Ok || media.Bytes.Length == 0)
            {
                return Results.NotFound(new { ok = false, error = media.Error ?? "media_not_found" });
            }
            return Results.File(media.Bytes, contentType: media.ContentType, fileDownloadName: media.FileName, enableRangeProcessing: true);
        });

        // --- Nara AI Superpowers ---
        app.MapPost("/api/v1/whatsapp/chats/{jid}/summarize", async (string jid, int? limit, CancellationToken ct) =>
        {
            var res = await _service.SummarizeChatAsync(Uri.UnescapeDataString(jid), limit ?? 40, ct);
            return Results.Json(res, statusCode: res.StatusCode);
        });

        app.MapPost("/api/v1/whatsapp/digest/unread", async (CancellationToken ct) =>
        {
            var res = await _service.GetUnreadDigestAsync(ct);
            return Results.Ok(res);
        });

        app.MapPost("/api/v1/whatsapp/chats/{jid}/smart-replies", async (string jid, CancellationToken ct) =>
        {
            var res = await _service.GetSmartRepliesAsync(Uri.UnescapeDataString(jid), ct);
            return Results.Json(res, statusCode: res.StatusCode);
        });

        app.MapPost("/api/v1/whatsapp/messages/{id}/transcribe", async (string id, WaTranscribeRequest req, CancellationToken ct) =>
        {
            var res = await _service.TranscribeVoiceNoteAsync(Uri.UnescapeDataString(id), req.ChatJid ?? string.Empty, ct);
            return Results.Json(res, statusCode: res.StatusCode);
        });
    }

    public void Dispose()
    {
        _service.EventReceived -= OnSidecarEvent;
        _service.Dispose();
    }
}
