package store

import (
	"path/filepath"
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
		JID:         "6281234567890@s.whatsapp.net",
		LID:         "123456789012345@lid",
		Phone:       "6281234567890",
		DisplayName: "Budi Santoso",
		UnreadCount: 2,
		Pinned:      true,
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
