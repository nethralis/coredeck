using System.Text.Json;
using CoreDeck.Agent.Core.Security;
using CoreDeck.Agent.Core.Storage;
using CoreDeck.Agent.Modules.ClipDrop;
using CoreDeck.Agent.Modules.Deck;
using CoreDeck.Agent.Modules.WhatsApp;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class Phase8V0230WhatsAppTests
{
    private sealed class MockWhatsAppTransport : IWhatsAppTransport
    {
        public event Action<WaSidecarEvent>? EventReceived;

        public List<WaChatDto> Chats { get; } = new();
        public Dictionary<string, List<WaMessageDto>> MessagesByChat { get; } = new(StringComparer.OrdinalIgnoreCase);
        public List<(string Jid, string Text, string? QuotedId)> SentTexts { get; } = new();
        public List<(string Jid, string FileName, string MediaType, byte[] Bytes)> SentMedia { get; } = new();
        public List<(string MsgId, IReadOnlyList<string> Targets)> Forwarded { get; } = new();
        public int MarkReadCalls { get; private set; }
        public int DownloadMediaCalls { get; private set; }
        public byte[] FakeVoiceBytes { get; set; } = new byte[] { 0x4f, 0x67, 0x67, 0x53, 0x00, 0x02, 0x01, 0x02 };

        public void Emit(WaSidecarEvent ev) => EventReceived?.Invoke(ev);

        public Task<WaStatusSnapshot> GetStatusAsync(CancellationToken ct = default)
            => Task.FromResult(new WaStatusSnapshot(true, true, true, "628000@s.whatsapp.net", "111@lid", "628000", "User", null, null));

        public Task<WaPairQrResult> StartQrPairingAsync(CancellationToken ct = default)
            => Task.FromResult(new WaPairQrResult(true, "mock-qr-string", "qr_ready", null));

        public Task<WaPairCodeResult> RequestPairingCodeAsync(string phoneNumber, CancellationToken ct = default)
            => Task.FromResult(new WaPairCodeResult(true, "ABCD-1234", null));

        public Task<(bool Ok, string? Error)> LogoutAsync(CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<WaSyncMetadataResult> SyncMetadataAsync(CancellationToken ct = default)
            => Task.FromResult(new WaSyncMetadataResult(true, 0, 0, 0));

        public Task<WaAvatarResult> GetAvatarAsync(string jid, CancellationToken ct = default)
            => Task.FromResult(new WaAvatarResult(false, Array.Empty<byte>(), "image/jpeg", "avatar_not_found", 404));

        public Task<WaStickersListResult> ListStickersAsync(CancellationToken ct = default)
            => Task.FromResult(new WaStickersListResult(true, Array.Empty<WaStickerDto>(), Array.Empty<WaStickerDto>()));

        public Task<WaMediaDownloadResult> GetStickerFileAsync(string stickerId, CancellationToken ct = default)
            => Task.FromResult(new WaMediaDownloadResult(false, Array.Empty<byte>(), "image/webp", "", "sticker_not_found"));

        public Task<WaStickerFavoriteResult> SetStickerFavoriteAsync(string stickerId, bool favorite, CancellationToken ct = default)
            => Task.FromResult(new WaStickerFavoriteResult(true, new WaStickerDto(stickerId, "hash", "image/webp", false, favorite, 1700000000)));

        public Task<WaSendResult> SendStickerAsync(string chatJid, string? stickerId, byte[]? data, string? mimeType, bool animated, string? replyToId = null, CancellationToken ct = default)
            => Task.FromResult(new WaSendResult(true, "stk-1", DateTimeOffset.UtcNow.ToUnixTimeSeconds(), null, 200));

        public Task<WaImportExportResult> ImportExportAsync(string fileName, byte[] data, string? chatName = null, string? jid = null, CancellationToken ct = default)
            => Task.FromResult(new WaImportExportResult(true, 0, 0, jid ?? "import@import.local", chatName ?? "Imported"));

        public Task<WaMessagesPageDto> GetMessagesWithPinnedAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default)
        {
            var msgs = MessagesByChat.TryGetValue(chatJid, out var list) ? list.TakeLast(limit).ToList() : new List<WaMessageDto>();
            return Task.FromResult(new WaMessagesPageDto(msgs, null));
        }

        public Task<IReadOnlyList<WaChatDto>> ListChatsAsync(string filter = "all", int limit = 50, int offset = 0, CancellationToken ct = default)
        {
            IEnumerable<WaChatDto> q = Chats;
            q = filter.ToLowerInvariant() switch
            {
                "unread" => q.Where(c => !c.Archived && c.UnreadCount > 0),
                "groups" => q.Where(c => !c.Archived && c.IsGroup),
                "pinned" => q.Where(c => !c.Archived && c.Pinned),
                "archived" => q.Where(c => c.Archived),
                _ => q.Where(c => !c.Archived)
            };
            return Task.FromResult<IReadOnlyList<WaChatDto>>(q.Skip(offset).Take(limit).ToList());
        }

        public Task<WaSearchResultDto> SearchAsync(string query, int limit = 30, CancellationToken ct = default)
            => Task.FromResult(new WaSearchResultDto(query, Chats.Where(c => c.DisplayName.Contains(query, StringComparison.OrdinalIgnoreCase)).ToList(), Array.Empty<WaMessageDto>()));

        public Task<IReadOnlyList<WaMessageDto>> GetMessagesAsync(string chatJid, long beforeTs = 0, int limit = 50, CancellationToken ct = default)
        {
            if (MessagesByChat.TryGetValue(chatJid, out var list))
            {
                return Task.FromResult<IReadOnlyList<WaMessageDto>>(list.TakeLast(limit).ToList());
            }
            return Task.FromResult<IReadOnlyList<WaMessageDto>>(Array.Empty<WaMessageDto>());
        }

        public Task<(bool Ok, string? Error)> RequestBackfillAsync(string chatJid, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<WaSendResult> SendTextAsync(string chatJid, string text, string? quotedId = null, CancellationToken ct = default)
        {
            SentTexts.Add((chatJid, text, quotedId));
            return Task.FromResult(new WaSendResult(true, $"sent-{SentTexts.Count}", DateTimeOffset.UtcNow.ToUnixTimeSeconds(), null, 200));
        }

        public Task<WaSendResult> SendMediaAsync(string chatJid, byte[] bytes, string mediaType, string mimeType, string fileName, string? caption = null, bool ptt = false, int durationSec = 0, string? quotedId = null, CancellationToken ct = default)
        {
            SentMedia.Add((chatJid, fileName, mediaType, bytes));
            return Task.FromResult(new WaSendResult(true, $"media-{SentMedia.Count}", DateTimeOffset.UtcNow.ToUnixTimeSeconds(), null, 200));
        }

        public Task<(bool Ok, string? Error)> ReactAsync(string messageId, string chatJid, string emoji, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<(bool Ok, string? Error, int StatusCode)> EditMessageAsync(string messageId, string chatJid, string newText, CancellationToken ct = default)
            => Task.FromResult<(bool, string?, int)>((true, null, 200));

        public Task<(bool Ok, string? Error)> DeleteMessageAsync(string messageId, string chatJid, bool forEveryone, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<(bool Ok, int ForwardedCount, string? Error, int StatusCode)> ForwardMessageAsync(string messageId, string chatJid, IReadOnlyList<string> targetJids, CancellationToken ct = default)
        {
            Forwarded.Add((messageId, targetJids));
            return Task.FromResult<(bool, int, string?, int)>((true, targetJids.Count, null, 200));
        }

        public Task<(bool Ok, string? Error)> StarMessageAsync(string messageId, string chatJid, bool starred, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<(bool Ok, WaChatDto? Chat, string? Error)> PatchChatFlagsAsync(string chatJid, bool? pinned = null, bool? muted = null, bool? archived = null, bool? excludeFromNara = null, int? unreadCount = null, CancellationToken ct = default)
        {
            var idx = Chats.FindIndex(c => c.Jid == chatJid);
            if (idx >= 0)
            {
                var c = Chats[idx];
                Chats[idx] = c with
                {
                    Pinned = pinned ?? c.Pinned,
                    Muted = muted ?? c.Muted,
                    Archived = archived ?? c.Archived,
                    ExcludeFromNara = excludeFromNara ?? c.ExcludeFromNara,
                    UnreadCount = unreadCount ?? c.UnreadCount
                };
                return Task.FromResult<(bool, WaChatDto?, string?)>((true, Chats[idx], null));
            }
            return Task.FromResult<(bool, WaChatDto?, string?)>((true, null, null));
        }

        public Task<(bool Ok, string? Error)> MarkReadAsync(string chatJid, CancellationToken ct = default)
        {
            MarkReadCalls++;
            return Task.FromResult<(bool, string?)>((true, null));
        }

        public Task<(bool Ok, string? Error)> SendTypingAsync(string chatJid, bool typing, CancellationToken ct = default)
            => Task.FromResult<(bool, string?)>((true, null));

        public Task<WaMediaDownloadResult> DownloadMediaAsync(string messageId, string? chatJid = null, CancellationToken ct = default)
        {
            DownloadMediaCalls++;
            return Task.FromResult(new WaMediaDownloadResult(true, FakeVoiceBytes, "audio/ogg", "vn.ogg", null));
        }

        public void Dispose() { }
    }

    private static WaChatDto MakeChat(string jid, string name, bool isGroup = false, int unread = 0, bool excludeFromNara = false) =>
        new(jid, "lid-" + jid, "628111", name, isGroup, unread, false, false, false, excludeFromNara, 1700000100, "Halo", 1700000100);

    private static WaMessageDto MakeMsg(string id, string chatJid, string sender, string body, bool fromMe = false, long ts = 1700000100, string type = "text") =>
        new(id, chatJid, chatJid, "", sender, fromMe, ts, type, body, "", "", "", "", "", "", 0, 0, "", "read", false, false, 0, false, false, new Dictionary<string, string>());

    [Fact]
    public async Task RateLimiter_EnforcesBurst5And15PerMinute_AndForwardMax5()
    {
        var now = new DateTimeOffset(2026, 12, 30, 10, 0, 0, TimeSpan.Zero);
        var transport = new MockWhatsAppTransport();
        using var svc = new WhatsAppService(transport, clock: () => now);

        // 5 burst sends succeed
        for (int i = 0; i < 5; i++)
        {
            var r = await svc.SendTextAsync("628111@s.whatsapp.net", $"pesan {i}");
            Assert.True(r.Ok);
            Assert.Equal(200, r.StatusCode);
        }

        // 6th immediate send MUST return 429 rate_limited without touching transport
        var blocked = await svc.SendTextAsync("628111@s.whatsapp.net", "spam");
        Assert.False(blocked.Ok);
        Assert.Equal(429, blocked.StatusCode);
        Assert.Contains("rate_limited", blocked.Error);
        Assert.Equal(5, transport.SentTexts.Count);

        // Advance 4s -> 1 token refills (15/min = 1/4s)
        now = now.AddSeconds(4);
        var refilled = await svc.SendTextAsync("628111@s.whatsapp.net", "ok lagi");
        Assert.True(refilled.Ok);

        // Forward to 6 chats MUST be rejected (max 5)
        now = now.AddMinutes(1);
        var fwdTooMany = await svc.ForwardMessageAsync("m1", "628111@s.whatsapp.net", new[]
        {
            "1@s.whatsapp.net", "2@s.whatsapp.net", "3@s.whatsapp.net", "4@s.whatsapp.net", "5@s.whatsapp.net", "6@s.whatsapp.net"
        });
        Assert.False(fwdTooMany.Ok);
        Assert.Equal(400, fwdTooMany.StatusCode);
        Assert.Contains("forward_limit_exceeded", fwdTooMany.Error);
        Assert.Empty(transport.Forwarded);

        // Forward to 5 chats succeeds
        var fwdOk = await svc.ForwardMessageAsync("m1", "628111@s.whatsapp.net", new[]
        {
            "1@s.whatsapp.net", "2@s.whatsapp.net", "3@s.whatsapp.net", "4@s.whatsapp.net", "5@s.whatsapp.net"
        });
        Assert.True(fwdOk.Ok);
        Assert.Equal(5, fwdOk.ForwardedCount);
    }

    [Fact]
    public async Task EditMessage_Enforces15MinuteWindow()
    {
        var now = new DateTimeOffset(2026, 12, 30, 12, 0, 0, TimeSpan.Zero);
        var transport = new MockWhatsAppTransport();
        using var svc = new WhatsAppService(transport, clock: () => now);

        var expired = await svc.EditMessageAsync("m1", "628111@s.whatsapp.net", "edit", knownSentTimestamp: now.AddMinutes(-16).ToUnixTimeSeconds());
        Assert.False(expired.Ok);
        Assert.Equal(400, expired.StatusCode);
        Assert.Equal("edit_window_expired", expired.Error);

        var allowed = await svc.EditMessageAsync("m2", "628111@s.whatsapp.net", "edit", knownSentTimestamp: now.AddMinutes(-10).ToUnixTimeSeconds());
        Assert.True(allowed.Ok);
        Assert.Equal(200, allowed.StatusCode);
    }

    [Fact]
    public async Task PrivacyLock_ExcludeFromNara_BlocksAllLlmCalls_AndPersistsInAppDbStore()
    {
        var tempDb = Path.Combine(Path.GetTempPath(), $"coredeck_wa_test_{Guid.NewGuid():N}.db");
        try
        {
            var db = new AppDbStore(tempDb);
            var transport = new MockWhatsAppTransport();
            var privateJid = "6289999@s.whatsapp.net";
            var publicJid = "6281111@s.whatsapp.net";
            transport.Chats.Add(MakeChat(privateJid, "Dokter Pribadi", unread: 3));
            transport.Chats.Add(MakeChat(publicJid, "Tim Kantor", isGroup: true, unread: 2));
            transport.MessagesByChat[privateJid] = new List<WaMessageDto> { MakeMsg("p1", privateJid, "Dokter", "Hasil lab rahasia") };
            transport.MessagesByChat[publicJid] = new List<WaMessageDto> { MakeMsg("k1", publicJid, "Raka", "Meeting jam 14:00 link https://meet.example.com/abc") };

            var llmCallCount = 0;
            var sttCallCount = 0;
            using var svc = new WhatsAppService(
                transport,
                dbStore: db,
                aiGeneratorOverride: (sys, user, ct) =>
                {
                    llmCallCount++;
                    Assert.DoesNotContain("Hasil lab rahasia", user);
                    if (sys.Contains("Daily Digest"))
                        return Task.FromResult<string?>("""{"summary":"Tim Kantor bahas meeting jam 14:00.","spokenText":"Ada 1 grup belum dibaca, Tim Kantor bahas meeting jam 2 siang.","items":[{"chatName":"Tim Kantor","summary":"Meeting jam 14:00"}]}""");
                    if (sys.Contains("3 opsi draft"))
                        return Task.FromResult<string?>("""{"jaksel":"Siap gas jam 2 ya!","ringkas":"Oke, hadir jam 14:00.","formal":"Baik, saya akan hadir pukul 14.00 WIB."}""");
                    return Task.FromResult<string?>("""{"summary":"Meeting pukul 14:00.","actionItems":["Join meeting 14:00"],"links":["https://meet.example.com/abc"]}""");
                },
                transcriberOverride: (bytes, mime, loc, ct) =>
                {
                    sttCallCount++;
                    return Task.FromResult(new NaraSttResult(true, "Halo ini voice note", "id", 10, "groq", "whisper", false));
                });

            // Enable Privacy Lock on privateJid
            var lockRes = await svc.SetExcludeFromNaraAsync(privateJid, true);
            Assert.True(lockRes.Ok);
            Assert.True(svc.IsExcludedFromNara(privateJid));

            // 1. Summarize blocked with 403 and ZERO LLM calls
            var sumLocked = await svc.SummarizeChatAsync(privateJid);
            Assert.False(sumLocked.Ok);
            Assert.Equal(403, sumLocked.StatusCode);
            Assert.Contains("privacy_locked", sumLocked.Error);
            Assert.Equal(0, llmCallCount);

            // 2. Smart Replies blocked with 403 and ZERO LLM calls
            var srLocked = await svc.GetSmartRepliesAsync(privateJid);
            Assert.False(srLocked.Ok);
            Assert.Equal(403, srLocked.StatusCode);
            Assert.Equal(0, llmCallCount);

            // 3. Transcribe Voice Note blocked with 403 and ZERO STT/download calls
            var trLocked = await svc.TranscribeVoiceNoteAsync("p1", privateJid);
            Assert.False(trLocked.Ok);
            Assert.Equal(403, trLocked.StatusCode);
            Assert.Equal(0, sttCallCount);
            Assert.Equal(0, transport.DownloadMediaCalls);

            // 4. Daily Unread Digest skips private chat cleanly (never sends private text to LLM!)
            var digest = await svc.GetUnreadDigestAsync();
            Assert.True(digest.Ok);
            Assert.Equal(1, digest.SkippedPrivacyCount);
            Assert.Single(digest.Items);
            Assert.Equal(publicJid, digest.Items[0].ChatJid);
            Assert.Equal(1, llmCallCount);

            // 5. Public chat summarize + smart replies + transcribe work and NEVER send messages!
            var sumOk = await svc.SummarizeChatAsync(publicJid);
            Assert.True(sumOk.Ok);
            Assert.Single(sumOk.ActionItems);
            Assert.Contains("https://meet.example.com/abc", sumOk.Links);

            var srOk = await svc.GetSmartRepliesAsync(publicJid);
            Assert.True(srOk.Ok);
            Assert.Equal(3, srOk.Drafts.Count);
            Assert.Empty(transport.SentTexts); // Smart replies NEVER auto-send!

            var trOk = await svc.TranscribeVoiceNoteAsync("k1", publicJid);
            Assert.True(trOk.Ok);
            Assert.Equal("Halo ini voice note", trOk.Text);
            Assert.Equal(1, sttCallCount);

            // Verify persistence across new service instance reading same AppDbStore
            using var svc2 = new WhatsAppService(new MockWhatsAppTransport(), dbStore: new AppDbStore(tempDb));
            Assert.True(svc2.IsExcludedFromNara(privateJid));
        }
        finally
        {
            try { File.Delete(tempDb); } catch { }
            try { File.Delete(tempDb + "-wal"); } catch { }
            try { File.Delete(tempDb + "-shm"); } catch { }
        }
    }

    [Fact]
    public async Task NaraVoiceIntents_DraftReplyReturnsConfirmationCard_NeverAutoSends()
    {
        var transport = new MockWhatsAppTransport();
        transport.Chats.Add(MakeChat("628777@s.whatsapp.net", "Budi", unread: 1));
        transport.Chats.Add(MakeChat("12036301@g.us", "Tim Dev", isGroup: true, unread: 3));
        transport.MessagesByChat["12036301@g.us"] = new List<WaMessageDto>
        {
            MakeMsg("g1", "12036301@g.us", "Andi", "Release v0.23.0 malam ini ya")
        };

        using var waSvc = new WhatsAppService(
            transport,
            aiGeneratorOverride: (_, _, _) => Task.FromResult<string?>(
                """{"summary":"Release v0.23.0 malam ini.","actionItems":["Test build"],"links":[]}"""));

        var nara = new NaraAssistantService(new DpapiSecretStore());
        nara.AttachWhatsAppService(waSvc);

        // 1. "bales Budi bilang gue otw 10 menit lagi" -> MUST return Confirmation Card, NEVER auto-send!
        var replyRes = await nara.ResolveIntentAsync("bales Budi bilang gue otw 10 menit lagi", "id_ID");
        Assert.True(replyRes.Ok);
        Assert.Equal("waSendDraft", replyRes.Intent);
        Assert.True(replyRes.RequiresConfirmation);
        var pending = Assert.IsType<WaPendingSendAction>(replyRes.PendingAction);
        Assert.Equal("wa_send", pending.Type);
        Assert.Equal("628777@s.whatsapp.net", pending.Jid);
        Assert.Equal("Budi", pending.ContactName);
        Assert.Equal("gue otw 10 menit lagi", pending.Text);
        Assert.Empty(transport.SentTexts); // CRITICAL: NEVER auto-sent!

        // 2. "ringkas grup Tim Dev" -> summarizes group
        var groupRes = await nara.ResolveIntentAsync("ringkas grup Tim Dev", "id_ID");
        Assert.True(groupRes.Ok);
        Assert.Equal("waSummarizeChat", groupRes.Intent);
        Assert.Contains("Release v0.23.0", groupRes.Reply);

        // 3. "cek WA yang belum dibaca" -> returns unread digest
        var unreadRes = await nara.ResolveIntentAsync("cek WA yang belum dibaca", "id_ID");
        Assert.True(unreadRes.Ok);
        Assert.Equal("waUnreadDigest", unreadRes.Intent);
        Assert.False(string.IsNullOrWhiteSpace(unreadRes.Reply));
    }

    [Fact]
    public async Task ClipDropPcFileAttach_AllowsSafeFile_BlocksTraversalAndSystemPaths()
    {
        var tempRoot = Path.Combine(Path.GetTempPath(), $"coredeck_wa_files_{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempRoot);
        var safeFile = Path.Combine(tempRoot, "invoice.txt");
        await File.WriteAllTextAsync(safeFile, "Hello CoreDeck ClipDrop");

        try
        {
            var browser = new FileBrowserService(new Dictionary<string, (string Label, string FullPath)>
            {
                ["docs"] = ("Docs", tempRoot)
            });
            var transport = new MockWhatsAppTransport();
            using var svc = new WhatsAppService(transport, fileBrowser: browser);

            // Safe PC file attaches cleanly
            var ok = await svc.SendPcFileAsync("628111@s.whatsapp.net", "docs", "invoice.txt", null, "Ini filenya");
            Assert.True(ok.Ok);
            Assert.Single(transport.SentMedia);
            Assert.Equal("invoice.txt", transport.SentMedia[0].FileName);

            // Path traversal blocked
            var blocked = await svc.SendPcFileAsync("628111@s.whatsapp.net", "docs", @"..\..\Windows\System32\drivers\etc\hosts", null, null);
            Assert.False(blocked.Ok);
            Assert.Equal(404, blocked.StatusCode);
            Assert.Single(transport.SentMedia);
        }
        finally
        {
            try { Directory.Delete(tempRoot, recursive: true); } catch { }
        }
    }
}
