package store

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestStoreWALAndLIDFirstAndFTS5(t *testing.T) {
	tmp := t.TempDir()
	ms, err := Open(filepath.Join(tmp, "wa-messages.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer ms.Close()

	mode, err := ms.JournalMode()
	if err != nil {
		t.Fatalf("journal mode: %v", err)
	}
	if mode != "wal" {
		t.Fatalf("expected WAL journal_mode, got %q", mode)
	}

	// Upsert LID-first chats
	if err := ms.UpsertChat(Chat{
		JID:           "6281234567890@s.whatsapp.net",
		LID:           "123456789012345@lid",
		Phone:         "6281234567890",
		DisplayName:   "Budi Santoso",
		UnreadCount:   2,
		Pinned:        true,
		LastMessageTS: 1700000100,
	}); err != nil {
		t.Fatalf("upsert chat 1: %v", err)
	}
	if err := ms.UpsertChat(Chat{
		JID:             "120363000111@g.us",
		DisplayName:     "Tim CoreDeck",
		IsGroup:         true,
		UnreadCount:     5,
		ExcludeFromNara: true,
		LastMessageTS:   1700000200,
	}); err != nil {
		t.Fatalf("upsert chat 2: %v", err)
	}

	// Verify LID & privacy fields persisted
	c1, err := ms.GetChat("6281234567890@s.whatsapp.net")
	if err != nil || c1 == nil {
		t.Fatalf("get chat 1: %v", err)
	}
	if c1.LID != "123456789012345@lid" || c1.Phone != "6281234567890" || !c1.Pinned {
		t.Fatalf("unexpected chat 1: %+v", c1)
	}

	// Verify filters
	groups, err := ms.ListChats("groups", 20, 0)
	if err != nil || len(groups) != 1 || !groups[0].ExcludeFromNara {
		t.Fatalf("expected 1 group with excludeFromNara=true, got %+v err=%v", groups, err)
	}
	pinned, err := ms.ListChats("pinned", 20, 0)
	if err != nil || len(pinned) != 1 || pinned[0].JID != c1.JID {
		t.Fatalf("expected 1 pinned chat, got %+v err=%v", pinned, err)
	}

	// Insert messages (including media message with empty media_local_path -> lazy!)
	if err := ms.UpsertMessage(Message{
		ID:         "msg-1",
		ChatJID:    c1.JID,
		SenderJID:  c1.JID,
		SenderLID:  c1.LID,
		SenderName: "Budi Santoso",
		Timestamp:  1700000100,
		MsgType:    "text",
		Body:       "Tolong kirim laporan keuangan Q4 besok pagi ya",
	}); err != nil {
		t.Fatalf("upsert msg 1: %v", err)
	}
	if err := ms.UpsertMessage(Message{
		ID:             "msg-2",
		ChatJID:        "120363000111@g.us",
		SenderJID:      c1.JID,
		SenderName:     "Budi Santoso",
		Timestamp:      1700000200,
		MsgType:        "image",
		Caption:        "Mockup dashboard coredeck terbaru",
		MediaMime:      "image/jpeg",
		MediaSize:      102400,
		MediaLocalPath: "", // lazy — NOT eagerly downloaded
	}); err != nil {
		t.Fatalf("upsert msg 2: %v", err)
	}

	// FTS5 search matches message body
	res, err := ms.SearchFTS("keuangan", 20)
	if err != nil {
		t.Fatalf("fts search: %v", err)
	}
	if len(res.Messages) != 1 || res.Messages[0].ID != "msg-1" {
		t.Fatalf("expected FTS hit msg-1, got %+v", res.Messages)
	}

	// FTS5 search matches caption & lazy mediaLocalPath remains empty
	res2, err := ms.SearchFTS("mockup", 20)
	if err != nil || len(res2.Messages) != 1 || res2.Messages[0].MediaLocalPath != "" {
		t.Fatalf("expected FTS hit msg-2 with empty lazy MediaLocalPath, got %+v err=%v", res2, err)
	}

	// Edit message updates FTS5 index via AFTER UPDATE trigger
	if err := ms.UpdateMessageEdit("msg-1", "Tolong kirim invoice proyek CoreDeck", 1700000150); err != nil {
		t.Fatalf("edit msg: %v", err)
	}
	res3, err := ms.SearchFTS("invoice", 20)
	if err != nil || len(res3.Messages) != 1 || !res3.Messages[0].Edited {
		t.Fatalf("expected edited FTS hit for invoice, got %+v err=%v", res3, err)
	}
}

func TestPinnedFirstSortingAndPinnedAtOrder(t *testing.T) {
	ms, err := Open(filepath.Join(t.TempDir(), "wa-messages.db"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer ms.Close()

	// Unpinned chat with very recent message
	_ = ms.UpsertChat(Chat{JID: "new@s.whatsapp.net", DisplayName: "Terbaru", LastMessageTS: 2000})
	// Pinned chat #1 (older pin, older message)
	_ = ms.UpsertChat(Chat{JID: "pin1@s.whatsapp.net", DisplayName: "Pin Pertama", Pinned: true, PinnedAt: 100, LastMessageTS: 500})
	// Pinned chat #2 (newer pin, oldest message)
	_ = ms.UpsertChat(Chat{JID: "pin2@s.whatsapp.net", DisplayName: "Pin Kedua", Pinned: true, PinnedAt: 200, LastMessageTS: 100})

	chats, err := ms.ListChats("all", 20, 0)
	if err != nil || len(chats) != 3 {
		t.Fatalf("expected 3 chats, got %+v err=%v", chats, err)
	}
	if chats[0].JID != "pin2@s.whatsapp.net" || chats[1].JID != "pin1@s.whatsapp.net" || chats[2].JID != "new@s.whatsapp.net" {
		t.Fatalf("wrong pinned-first sort order: [%s, %s, %s]", chats[0].JID, chats[1].JID, chats[2].JID)
	}
}

func TestDisplayNameNeverRawLIDAndUpgradeRules(t *testing.T) {
	ms, err := Open(filepath.Join(t.TempDir(), "wa-messages.db"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer ms.Close()

	// Raw @lid MUST be sanitized cleanly (never contain "@lid" or "@s.whatsapp.net")
	_ = ms.UpsertChat(Chat{
		JID:         "123456789012345@lid",
		DisplayName: "123456789012345@lid",
		Phone:       "6281234567890",
	})
	c, _ := ms.GetChat("123456789012345@lid")
	if c == nil || strings.Contains(c.DisplayName, "@lid") || !strings.HasPrefix(c.DisplayName, "+62 812-") {
		t.Fatalf("expected clean phone fallback without @lid, got %+v", c)
	}

	// Upgrading fallback phone -> real contact name succeeds
	_ = ms.UpsertChat(Chat{
		JID:         "123456789012345@lid",
		DisplayName: "Rani Wijaya",
		Phone:       "6281234567890",
	})
	c, _ = ms.GetChat("123456789012345@lid")
	if c.DisplayName != "Rani Wijaya" {
		t.Fatalf("expected upgrade to real name, got %q", c.DisplayName)
	}

	// Subsequent live message with only phone/fallback MUST NOT clobber real contact name
	_ = ms.UpsertChat(Chat{
		JID:         "123456789012345@lid",
		DisplayName: "+62 812-3456-7890",
		Phone:       "6281234567890",
	})
	c, _ = ms.GetChat("123456789012345@lid")
	if c.DisplayName != "Rani Wijaya" {
		t.Fatalf("fallback must not overwrite real contact name, got %q", c.DisplayName)
	}
}

func TestJIDLIDAliasMergedMessagesAndPinnedMessage(t *testing.T) {
	ms, err := Open(filepath.Join(t.TempDir(), "wa-messages.db"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer ms.Close()

	pnJID := "628111222333@s.whatsapp.net"
	lidJID := "987654321000@lid"

	_ = ms.UpsertChat(Chat{JID: pnJID, LID: lidJID, Phone: "628111222333", DisplayName: "Andi"})
	_ = ms.UpsertMessage(Message{ID: "m1", ChatJID: pnJID, Timestamp: 1000, Body: "Pesan lama dari PN"})
	_ = ms.UpsertMessage(Message{ID: "m2", ChatJID: lidJID, Timestamp: 2000, Body: "Pesan baru dari LID"})

	// Querying by PN JID MUST return BOTH messages in chronological order
	msgsFromPN, err := ms.GetMessages(pnJID, 0, 50)
	if err != nil || len(msgsFromPN) != 2 {
		t.Fatalf("expected 2 merged messages from PN JID, got %+v err=%v", msgsFromPN, err)
	}
	if msgsFromPN[0].ID != "m1" || msgsFromPN[1].ID != "m2" {
		t.Fatalf("expected [m1, m2], got [%s, %s]", msgsFromPN[0].ID, msgsFromPN[1].ID)
	}

	// Querying by LID JID MUST ALSO return BOTH messages
	msgsFromLID, err := ms.GetMessages(lidJID, 0, 50)
	if err != nil || len(msgsFromLID) != 2 {
		t.Fatalf("expected 2 merged messages from LID JID, got %+v err=%v", msgsFromLID, err)
	}

	// Pinned message persists cleanly and is visible from both PN and LID lookup
	if err := ms.SetPinnedMessage(lidJID, "m2", "Pesan baru dari LID"); err != nil {
		t.Fatalf("set pinned msg: %v", err)
	}
	chat, _ := ms.GetChat(pnJID)
	if chat == nil || chat.PinnedMessageID != "m2" || chat.PinnedMessageText != "Pesan baru dari LID" {
		t.Fatalf("expected pinned message on chat, got %+v", chat)
	}

	// MergeChatAlias removes duplicate @lid chat row if one existed and repoints messages
	_ = ms.UpsertChat(Chat{JID: lidJID, DisplayName: "Andi LID", LastMessageTS: 2500})
	if err := ms.MergeChatAlias(pnJID, lidJID, "628111222333"); err != nil {
		t.Fatalf("merge alias: %v", err)
	}
	if dup, _ := ms.GetChatExact(lidJID); dup != nil {
		t.Fatalf("expected duplicate @lid chat row removed after merge, still found %+v", dup)
	}
	msgsAfter, _ := ms.GetMessages(pnJID, 0, 50)
	if len(msgsAfter) != 2 {
		t.Fatalf("expected 2 messages preserved after alias merge, got %d", len(msgsAfter))
	}
}

func TestStickersRecentAndFavorite(t *testing.T) {
	ms, err := Open(filepath.Join(t.TempDir(), "wa-messages.db"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer ms.Close()

	s1, err := ms.UpsertSticker(Sticker{SHA256: "aaa111", MimeType: "image/webp", Animated: false, FilePath: "/tmp/s1.webp", LastUsedTS: 100})
	if err != nil || s1 == nil {
		t.Fatalf("upsert sticker 1: %v", err)
	}
	s2, err := ms.UpsertSticker(Sticker{SHA256: "bbb222", MimeType: "image/webp", Animated: true, FilePath: "/tmp/s2.webp", LastUsedTS: 200})
	if err != nil || s2 == nil {
		t.Fatalf("upsert sticker 2: %v", err)
	}

	// Toggle favorite on s1
	fav, err := ms.SetStickerFavorite(s1.ID, true)
	if err != nil || !fav.Favorite {
		t.Fatalf("set favorite: %+v err=%v", fav, err)
	}

	// Re-using s1 updates lastUsedTs WITHOUT losing favorite=true
	s1Again, err := ms.UpsertSticker(Sticker{SHA256: "aaa111", MimeType: "image/webp", FilePath: "/tmp/s1.webp", LastUsedTS: 300})
	if err != nil || s1Again.ID != s1.ID || !s1Again.Favorite || s1Again.LastUsedTS != 300 {
		t.Fatalf("expected canonical ID & favorite preserved, got %+v err=%v", s1Again, err)
	}

	recent, favorites, err := ms.ListStickers(50)
	if err != nil || len(recent) != 2 || len(favorites) != 1 {
		t.Fatalf("expected 2 recent & 1 favorite, got recent=%d fav=%d err=%v", len(recent), len(favorites), err)
	}
	if recent[0].ID != s1.ID || favorites[0].ID != s1.ID {
		t.Fatalf("unexpected sticker ordering: recent=%+v fav=%+v", recent, favorites)
	}
}

func TestStickerIDOnMessageAndFavoriteByMessageID(t *testing.T) {
	ms, err := Open(filepath.Join(t.TempDir(), "wa-messages.db"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer ms.Close()

	_ = ms.UpsertChat(Chat{JID: "628555@s.whatsapp.net", DisplayName: "Sinta"})
	stk, err := ms.UpsertSticker(Sticker{SHA256: "deadbeef1234", MimeType: "image/webp", FilePath: "/cache/deadbeef1234.webp", LastUsedTS: 100})
	if err != nil || stk == nil {
		t.Fatalf("upsert sticker: %v", err)
	}

	// Case A: message has media_local_path matching cached sticker (even if sticker_id wasn't set initially)
	_ = ms.UpsertMessage(Message{
		ID:             "wa-msg-stk-1",
		ChatJID:        "628555@s.whatsapp.net",
		Timestamp:      1000,
		MsgType:        "sticker",
		MediaMime:      "image/webp",
		MediaLocalPath: "/cache/deadbeef1234.webp",
	})

	// Reloading messages MUST expose stickerId resolved from cached sticker
	msgs, err := ms.ListMessages("628555@s.whatsapp.net", 0, 20)
	if err != nil || len(msgs) != 1 || msgs[0].StickerID != stk.ID {
		t.Fatalf("expected reloaded sticker message to expose StickerID=%q, got %+v err=%v", stk.ID, msgs, err)
	}

	// ResolveStickerID works with BOTH stk_... and wa-msg-stk-1
	if id, ok := ms.ResolveStickerID(stk.ID); !ok || id != stk.ID {
		t.Fatalf("ResolveStickerID(stkID) failed: id=%q ok=%v", id, ok)
	}
	if id, ok := ms.ResolveStickerID("wa-msg-stk-1"); !ok || id != stk.ID {
		t.Fatalf("ResolveStickerID(msgID) failed: id=%q ok=%v", id, ok)
	}

	// SetStickerFavorite using WhatsApp message ID succeeds & favorites the canonical sticker!
	fav, err := ms.SetStickerFavorite("wa-msg-stk-1", true)
	if err != nil || fav == nil || fav.ID != stk.ID || !fav.Favorite {
		t.Fatalf("SetStickerFavorite by msgID failed: %+v err=%v", fav, err)
	}

	// Case B: UpdateMessageSticker persists explicit sticker_id
	_ = ms.UpsertMessage(Message{ID: "wa-msg-stk-2", ChatJID: "628555@s.whatsapp.net", Timestamp: 2000, MsgType: "sticker"})
	if err := ms.UpdateMessageSticker("wa-msg-stk-2", "/cache/deadbeef1234.webp", stk.ID); err != nil {
		t.Fatalf("UpdateMessageSticker: %v", err)
	}
	reloaded, err := ms.GetMessage("wa-msg-stk-2")
	if err != nil || reloaded == nil || reloaded.StickerID != stk.ID {
		t.Fatalf("expected StickerID=%q after UpdateMessageSticker, got %+v err=%v", stk.ID, reloaded, err)
	}
}
