using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.WhatsApp;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase8V0231WaBackendTests
{
    private sealed class FakeV0231Transport : IWhatsAppTransport
    {
        public event Action<WaSidecarEvent>? EventReceived;

        public List<WaChatDto> Chats { get; } = new();
        public Dictionary<string, List<WaMessageDto>> MessagesByChat { get; } = new(StringComparer.OrdinalIgnoreCase);
        public Dictionary<string, WaPinnedMessageDto> PinnedByChat { get; } = new(StringComparer.OrdinalIgnoreCase);
        public Dictionary<string, byte[]> Avatars { get; } = new(StringComparer.OrdinalIgnoreCase);
        public List<WaStickerDto> Stickers { get; } = new();
        public Dictionary<string, byte[]> StickerBytes { get; } = new(StringComparer.OrdinalIgnoreCase);
        public int SendStickerCalls { get; private set; }
        public int SyncCalls { get; private set; }
        public List<(string FileName, int ByteLength, string? ChatName, string? Jid)> Imports { get; } = new();

        public void TriggerEvent(WaSidecarEvent ev) => EventReceived?.Invoke(ev);

        public Task<WaStatusSnapshot> GetStatusAsync(CancellationToken ct = default)
            => Task.FromResult(new WaStatusSnapshot(true, true, true, "628000@s.whatsapp.net", "111@lid", "628000", "Me", null, null));

        public Task<WaPairQrResult> StartQrPairingAsync(CancellationToken ct = default)
            => Task.FromResult(new WaPairQrResult(true, "qr", "qr_ready", null));

        public Task<WaPairCodeResult> RequestPairingCodeAsync(string phoneNumber, CancellationToken ct = default)
            => Task.FromResult(new WaPairCodeResult(true, "1234-5678", null));

        public Task<(bool Ok, string? Error)> LogoutAsync(CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<WaSyncMetadataResult> SyncMetadataAsync(CancellationToken ct = default)
        {
            SyncCalls++;
            return Task.FromResult(new WaSyncMetadataResult(true, 4, 2, 1));
        }

        public Task<WaAvatarResult> GetAvatarAsync(string jid, CancellationToken ct = default)
        {
            if (Avatars.TryGetValue(jid, out var bytes))
            {
                return Task.FromResult(new WaAvatarResult(true, bytes, "image/jpeg", null, 200));
            }
            return Task.FromResult(new WaAvatarResult(false, Array.Empty<byte>(), "image/jpeg", "avatar_not_found", 404));
        }

        public Task<WaStickersListResult> ListStickersAsync(CancellationToken ct = default)
        {
            var recent = Stickers.OrderByDescending(s => s.LastUsedTs).ToList();
            var fav = Stickers.Where(s => s.Favorite).OrderByDescending(s => s.LastUsedTs).ToList();
            return Task.FromResult(new WaStickersListResult(true, recent, fav));
        }

        public Task<WaMediaDownloadResult> GetStickerFileAsync(string stickerId, CancellationToken ct = default)
        {
            if (StickerBytes.TryGetValue(stickerId, out var bytes))
            {
                return Task.FromResult(new WaMediaDownloadResult(true, bytes, "image/webp", $"{stickerId}.webp", null));
            }
            return Task.FromResult(new WaMediaDownloadResult(false, Array.Empty<byte>(), "image/webp", "", "sticker_not_found"));
        }

        public Task<WaStickerFavoriteResult> SetStickerFavoriteAsync(string stickerId, bool favorite, CancellationToken ct = default)
        {
            var resolvedId = stickerId;
            var idx = Stickers.FindIndex(s => s.Id == resolvedId);
            if (idx < 0)
            {
                // Resolve WhatsApp message.id -> StickerId (matching Go store.ResolveStickerID)
                var msg = MessagesByChat.Values.SelectMany(x => x).FirstOrDefault(m => m.Id == stickerId);
                if (msg is not null && !string.IsNullOrWhiteSpace(msg.StickerId))
                {
                    idx = Stickers.FindIndex(s => s.Id == msg.StickerId);
                }
            }
            if (idx < 0)
            {
                return Task.FromResult(new WaStickerFavoriteResult(false, null, "sticker_not_found"));
            }
            Stickers[idx] = Stickers[idx] with { Favorite = favorite };
            return Task.FromResult(new WaStickerFavoriteResult(true, Stickers[idx]));
        }

        public Task<WaSendResult> SendStickerAsync(string chatJid, string? stickerId, byte[]? data, string? mimeType, bool animated, string? replyToId = null, CancellationToken ct = default)
        {
            SendStickerCalls++;
            return Task.FromResult(new WaSendResult(true, $"stk-msg-{SendStickerCalls}", DateTimeOffset.UtcNow.ToUnixTimeSeconds(), null, 200));
        }

        public Task<WaImportExportResult> ImportExportAsync(string fileName, byte[] data, string? chatName = null, string? jid = null, CancellationToken ct = default)
        {
            Imports.Add((fileName, data.Length, chatName, jid));
            var targetJid = string.IsNullOrWhiteSpace(jid) ? "import-abc123@import.local" : jid;
            var name = string.IsNullOrWhiteSpace(chatName) ? "Sinta" : chatName;
            return Task.FromResult(new WaImportExportResult(true, 12, 3, targetJid, name, null, 200));
        }

        public Task<IReadOnlyList<WaChatDto>> ListChatsAsync(string filter = "all", int limit = 50, int offset = 0, CancellationToken ct = default)
            => Task.FromResult<IReadOnlyList<WaChatDto>>(Chats.Skip(offset).Take(limit).ToList());

        public Task<WaSearchResultDto> SearchAsync(string query, int limit = 30, CancellationToken ct = default)
            => Task.FromResult(new WaSearchResultDto(query, Array.Empty<WaChatDto>(), Array.Empty<WaMessageDto>()));

        public Task<IReadOnlyList<WaMessageDto>> GetMessagesAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default)
            => Task.FromResult<IReadOnlyList<WaMessageDto>>(MessagesByChat.TryGetValue(chatJid, out var l) ? l : Array.Empty<WaMessageDto>());

        public Task<WaMessagesPageDto> GetMessagesWithPinnedAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default)
        {
            var msgs = MessagesByChat.TryGetValue(chatJid, out var l) ? (IReadOnlyList<WaMessageDto>)l : Array.Empty<WaMessageDto>();
            PinnedByChat.TryGetValue(chatJid, out var pinned);
            return Task.FromResult(new WaMessagesPageDto(msgs, pinned));
        }

        public Task<(bool Ok, string? Error)> RequestBackfillAsync(string chatJid, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<WaSendResult> SendTextAsync(string chatJid, string text, string? quotedId = null, CancellationToken ct = default)
            => Task.FromResult(new WaSendResult(true, "txt-1", DateTimeOffset.UtcNow.ToUnixTimeSeconds(), null, 200));

        public Task<WaSendResult> SendMediaAsync(string chatJid, byte[] bytes, string mediaType, string mimeType, string fileName, string? caption = null, bool ptt = false, int durationSec = 0, string? quotedId = null, CancellationToken ct = default)
            => Task.FromResult(new WaSendResult(true, "med-1", DateTimeOffset.UtcNow.ToUnixTimeSeconds(), null, 200));

        public Task<(bool Ok, string? Error)> ReactAsync(string messageId, string chatJid, string emoji, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<(bool Ok, string? Error, int StatusCode)> EditMessageAsync(string messageId, string chatJid, string newText, CancellationToken ct = default)
            => Task.FromResult<(bool, string?, int)>((true, null, 200));

        public Task<(bool Ok, string? Error)> DeleteMessageAsync(string messageId, string chatJid, bool forEveryone, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<(bool Ok, int ForwardedCount, string? Error, int StatusCode)> ForwardMessageAsync(string messageId, string chatJid, IReadOnlyList<string> targetJids, CancellationToken ct = default)
            => Task.FromResult<(bool, int, string?, int)>((true, targetJids.Count, null, 200));

        public Task<(bool Ok, string? Error)> StarMessageAsync(string messageId, string chatJid, bool starred, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<(bool Ok, WaChatDto? Chat, string? Error)> PatchChatFlagsAsync(string chatJid, bool? pinned = null, bool? muted = null, bool? archived = null, bool? excludeFromNara = null, int? unreadCount = null, CancellationToken ct = default)
            => Task.FromResult<(bool, WaChatDto?, string?)>((true, null, null));

        public Task<(bool Ok, string? Error)> MarkReadAsync(string chatJid, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<(bool Ok, string? Error)> SendTypingAsync(string chatJid, bool typing, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<WaMediaDownloadResult> DownloadMediaAsync(string messageId, string? chatJid = null, CancellationToken ct = default)
            => Task.FromResult(new WaMediaDownloadResult(false, Array.Empty<byte>(), "application/octet-stream", "", "not_found"));

        public void Dispose() { }
    }

    private static int PickFreePort()
    {
        using var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        return ((IPEndPoint)l.LocalEndpoint).Port;
    }

    [Fact]
    public async Task ListChats_EnforcesPinnedFirstOrder_AndSyncMetadataWorks()
    {
        var transport = new FakeV0231Transport();
        transport.Chats.Add(new WaChatDto("unpinned@s.whatsapp.net", "", "6281", "Terbaru", false, 0, false, false, false, false, 5000, "Halo", 5000, PinnedAt: 0));
        transport.Chats.Add(new WaChatDto("pin-old@s.whatsapp.net", "", "6282", "Pin Lama", false, 0, true, false, false, false, 1000, "Hi", 1000, PinnedAt: 100));
        transport.Chats.Add(new WaChatDto("pin-new@s.whatsapp.net", "", "6283", "Pin Baru", false, 0, true, false, false, false, 500, "Yo", 500, PinnedAt: 250));

        using var svc = new WhatsAppService(transport);
        var sync = await svc.SyncMetadataAsync();
        Assert.True(sync.Ok);
        Assert.Equal(4, sync.UpdatedContacts);
        Assert.Equal(2, sync.UpdatedGroups);
        Assert.Equal(1, sync.UpdatedPinned);
        Assert.Equal(1, transport.SyncCalls);

        var ordered = await svc.ListChatsAsync();
        Assert.Equal(3, ordered.Count);
        Assert.Equal("pin-new@s.whatsapp.net", ordered[0].Jid);
        Assert.Equal("pin-old@s.whatsapp.net", ordered[1].Jid);
        Assert.Equal("unpinned@s.whatsapp.net", ordered[2].Jid);
    }

    [Fact]
    public async Task SendSticker_EnforcesAntiBanRateLimiterBurst5And15PerMinute()
    {
        var now = new DateTimeOffset(2026, 12, 30, 14, 0, 0, TimeSpan.Zero);
        var transport = new FakeV0231Transport();
        using var svc = new WhatsAppService(transport, clock: () => now);

        // Rejects empty stickerId + empty data
        var bad = await svc.SendStickerAsync("628111@s.whatsapp.net", null, null);
        Assert.False(bad.Ok);
        Assert.Equal(400, bad.StatusCode);

        // 5 burst sticker sends succeed
        for (int i = 0; i < WaSendRateLimiter.MaxBurst; i++)
        {
            var r = await svc.SendStickerAsync("628111@s.whatsapp.net", "stk_1", null);
            Assert.True(r.Ok);
            Assert.Equal(200, r.StatusCode);
        }

        // 6th immediate send MUST return 429 rate_limited without touching transport!
        var blocked = await svc.SendStickerAsync("628111@s.whatsapp.net", "stk_1", null);
        Assert.False(blocked.Ok);
        Assert.Equal(429, blocked.StatusCode);
        Assert.Contains("rate_limited", blocked.Error);
        Assert.Equal(5, transport.SendStickerCalls);

        // Refills 1 token after 4 seconds (15/min)
        now = now.AddSeconds(4);
        var okAgain = await svc.SendStickerAsync("628111@s.whatsapp.net", "stk_1", null);
        Assert.True(okAgain.Ok);
        Assert.Equal(6, transport.SendStickerCalls);
    }

    [Fact]
    public async Task ImportedChat_RespectsExcludeFromNaraPrivacyLock()
    {
        var tempDb = Path.Combine(Path.GetTempPath(), $"coredeck_wa_v0231_{Guid.NewGuid():N}.db");
        try
        {
            var db = new AppDbStore(tempDb);
            var transport = new FakeV0231Transport();
            var llmCalls = 0;
            using var svc = new WhatsAppService(
                transport,
                dbStore: db,
                aiGeneratorOverride: (_, _, _) =>
                {
                    llmCalls++;
                    return Task.FromResult<string?>("""{"summary":"Should not run"}""");
                });

            var imported = await svc.ImportExportAsync("WhatsApp Chat with Rahasia.txt", Encoding.UTF8.GetBytes("30/12/25, 10.00 - Rahasia: PIN ATM 123456\n"), "Rahasia");
            Assert.True(imported.Ok);
            Assert.Equal(12, imported.ImportedCount);
            Assert.Equal(3, imported.SkippedDuplicates);

            // Enable Privacy Lock on imported chat -> Summarize & SmartReplies MUST return 403 with 0 LLM calls!
            await svc.SetExcludeFromNaraAsync(imported.ChatJid, true);
            var sum = await svc.SummarizeChatAsync(imported.ChatJid);
            Assert.False(sum.Ok);
            Assert.Equal(403, sum.StatusCode);
            Assert.Equal(0, llmCalls);

            var sr = await svc.GetSmartRepliesAsync(imported.ChatJid);
            Assert.False(sr.Ok);
            Assert.Equal(403, sr.StatusCode);
            Assert.Equal(0, llmCalls);
        }
        finally
        {
            try { File.Delete(tempDb); } catch { }
            try { File.Delete(tempDb + "-wal"); } catch { }
            try { File.Delete(tempDb + "-shm"); } catch { }
        }
    }

    [Fact]
    public async Task Router_ExposesAllV0231EndpointsWithExactContracts()
    {
        var transport = new FakeV0231Transport();
        var fakeJpeg = new byte[] { 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10 };
        var fakeWebp = Encoding.ASCII.GetBytes("RIFF\x10\x00\x00\x00WEBPVP8 \x04\x00\x00\x00test");
        transport.Avatars["628111@s.whatsapp.net"] = fakeJpeg;
        transport.Stickers.Add(new WaStickerDto("stk_1", "sha1", "image/webp", false, false, 1700000100));
        transport.StickerBytes["stk_1"] = fakeWebp;
        transport.MessagesByChat["628111@s.whatsapp.net"] = new List<WaMessageDto>
        {
            new("m1", "628111@s.whatsapp.net", "628111@s.whatsapp.net", "lid1@lid", "Budi", false, 1700000100, "text", "Alamat baru", "", "", "", "", "", "", 0, 0, "", "read", false, false, 0, false, false, new Dictionary<string, string>()),
            new("m-stk-1", "628111@s.whatsapp.net", "628111@s.whatsapp.net", "lid1@lid", "Budi", false, 1700000200, "sticker", "", "", "", "", "", "image/webp", "m-stk-1.webp", 4096, 0, "stickers/sha1.webp", "read", false, false, 0, false, false, new Dictionary<string, string>(), StickerId: "stk_1")
        };
        transport.PinnedByChat["628111@s.whatsapp.net"] = new WaPinnedMessageDto("m1", "Alamat baru");

        var port = PickFreePort();
        var builder = WebApplication.CreateBuilder();
        builder.WebHost.UseUrls($"http://127.0.0.1:{port}");
        var app = builder.Build();
        using var service = new WhatsAppService(transport);
        using var router = new WhatsAppModuleRouter(service);
        router.MapEndpoints(app);
        await app.StartAsync();

        try
        {
            using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

            // 1. POST /api/v1/whatsapp/sync-metadata
            var syncResp = await http.PostAsync("/api/v1/whatsapp/sync-metadata", new StringContent("{}", Encoding.UTF8, "application/json"));
            Assert.Equal(HttpStatusCode.OK, syncResp.StatusCode);
            using (var doc = JsonDocument.Parse(await syncResp.Content.ReadAsStringAsync()))
            {
                Assert.True(doc.RootElement.GetProperty("ok").GetBoolean());
                Assert.Equal(4, doc.RootElement.GetProperty("updatedContacts").GetInt32());
                Assert.Equal(2, doc.RootElement.GetProperty("updatedGroups").GetInt32());
                Assert.Equal(1, doc.RootElement.GetProperty("updatedPinned").GetInt32());
            }

            // 2. GET /api/v1/whatsapp/avatar?jid=... (200 image/jpeg + 404 miss)
            var avOk = await http.GetAsync("/api/v1/whatsapp/avatar?jid=628111@s.whatsapp.net");
            Assert.Equal(HttpStatusCode.OK, avOk.StatusCode);
            Assert.Equal("image/jpeg", avOk.Content.Headers.ContentType?.MediaType);
            Assert.Equal(fakeJpeg, await avOk.Content.ReadAsByteArrayAsync());

            var avMiss = await http.GetAsync("/api/v1/whatsapp/avatar?jid=unknown@s.whatsapp.net");
            Assert.Equal(HttpStatusCode.NotFound, avMiss.StatusCode);

            // 3. Stickers list, favorite toggle, file fetch, send-sticker
            var favResp = await http.PostAsync("/api/v1/whatsapp/stickers/favorite",
                new StringContent("""{"id":"stk_1","favorite":true}""", Encoding.UTF8, "application/json"));
            Assert.Equal(HttpStatusCode.OK, favResp.StatusCode);

            var stkListResp = await http.GetAsync("/api/v1/whatsapp/stickers");
            Assert.Equal(HttpStatusCode.OK, stkListResp.StatusCode);
            using (var doc = JsonDocument.Parse(await stkListResp.Content.ReadAsStringAsync()))
            {
                Assert.True(doc.RootElement.GetProperty("ok").GetBoolean());
                Assert.Equal(1, doc.RootElement.GetProperty("recent").GetArrayLength());
                Assert.Equal(1, doc.RootElement.GetProperty("favorite").GetArrayLength());
            }

            var stkFileResp = await http.GetAsync("/api/v1/whatsapp/stickers/stk_1/file");
            Assert.Equal(HttpStatusCode.OK, stkFileResp.StatusCode);
            Assert.Equal("image/webp", stkFileResp.Content.Headers.ContentType?.MediaType);
            Assert.Equal(fakeWebp, await stkFileResp.Content.ReadAsByteArrayAsync());

            var sendStkResp = await http.PostAsync("/api/v1/whatsapp/chats/628111@s.whatsapp.net/send-sticker",
                new StringContent("""{"stickerId":"stk_1"}""", Encoding.UTF8, "application/json"));
            Assert.Equal(HttpStatusCode.OK, sendStkResp.StatusCode);

            // 4. POST /api/v1/whatsapp/import-export (JSON + multipart)
            var b64 = Convert.ToBase64String(Encoding.UTF8.GetBytes("30/12/25, 10.00 - Sinta: Halo\n"));
            var impJson = await http.PostAsync("/api/v1/whatsapp/import-export",
                new StringContent(JsonSerializer.Serialize(new { fileName = "Sinta.txt", dataBase64 = b64 }), Encoding.UTF8, "application/json"));
            Assert.Equal(HttpStatusCode.OK, impJson.StatusCode);
            using (var doc = JsonDocument.Parse(await impJson.Content.ReadAsStringAsync()))
            {
                Assert.True(doc.RootElement.GetProperty("ok").GetBoolean());
                Assert.Equal(12, doc.RootElement.GetProperty("importedCount").GetInt32());
                Assert.Equal(3, doc.RootElement.GetProperty("skippedDuplicates").GetInt32());
            }

            using var mp = new MultipartFormDataContent();
            var fileContent = new ByteArrayContent(Encoding.UTF8.GetBytes("30/12/25, 10.00 - Sinta: Halo\n"));
            fileContent.Headers.ContentType = new MediaTypeHeaderValue("text/plain");
            mp.Add(fileContent, "file", "WhatsApp Chat with Sinta.txt");
            var impMp = await http.PostAsync("/api/v1/whatsapp/import-export", mp);
            Assert.Equal(HttpStatusCode.OK, impMp.StatusCode);
            Assert.Equal(2, transport.Imports.Count);

            // 5. GET /api/v1/whatsapp/chats/{jid}/messages exposes pinnedMessage + stickerId on sticker messages
            var msgResp = await http.GetAsync("/api/v1/whatsapp/chats/628111@s.whatsapp.net/messages");
            Assert.Equal(HttpStatusCode.OK, msgResp.StatusCode);
            using (var doc = JsonDocument.Parse(await msgResp.Content.ReadAsStringAsync()))
            {
                Assert.True(doc.RootElement.GetProperty("ok").GetBoolean());
                var msgs = doc.RootElement.GetProperty("messages");
                Assert.Equal(2, msgs.GetArrayLength());
                Assert.Equal("stk_1", msgs[1].GetProperty("stickerId").GetString());
                var pm = doc.RootElement.GetProperty("pinnedMessage");
                Assert.Equal("m1", pm.GetProperty("id").GetString());
                Assert.Equal("Alamat baru", pm.GetProperty("text").GetString());
            }

            // 6. POST /api/v1/whatsapp/stickers/favorite also succeeds when given WhatsApp message ID
            var favByMsg = await http.PostAsync("/api/v1/whatsapp/stickers/favorite",
                new StringContent("""{"id":"m-stk-1","favorite":false}""", Encoding.UTF8, "application/json"));
            Assert.Equal(HttpStatusCode.OK, favByMsg.StatusCode);
            using (var doc = JsonDocument.Parse(await favByMsg.Content.ReadAsStringAsync()))
            {
                Assert.True(doc.RootElement.GetProperty("ok").GetBoolean());
                Assert.Equal("stk_1", doc.RootElement.GetProperty("sticker").GetProperty("id").GetString());
                Assert.False(doc.RootElement.GetProperty("sticker").GetProperty("favorite").GetBoolean());
            }
        }
        finally
        {
            await app.StopAsync();
            await app.DisposeAsync();
        }
    }
}
