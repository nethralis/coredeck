package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"google.golang.org/protobuf/proto"

	"coredeck.local/wa-bridge/internal/guard"
	"coredeck.local/wa-bridge/internal/store"
	"coredeck.local/wa-bridge/internal/wa"
)

type fakeBackend struct {
	st          *store.MessageStore
	rl          *guard.SendRateLimiter
	sentCount   int
	markReadCnt int
}

func (f *fakeBackend) Store() *store.MessageStore        { return f.st }
func (f *fakeBackend) RateLimiter() *guard.SendRateLimiter { return f.rl }
func (f *fakeBackend) SubscribeEvents() (chan wa.Event, func()) {
	ch := make(chan wa.Event, 4)
	return ch, func() { close(ch) }
}
func (f *fakeBackend) Status() wa.StatusSnapshot {
	return wa.StatusSnapshot{Connected: true, Paired: true, JID: "628000000@s.whatsapp.net", LID: "999@lid", Phone: "628000000"}
}
func (f *fakeBackend) StartQRPairing(ctx context.Context) (string, error)               { return "qr-mock-123", nil }
func (f *fakeBackend) RequestPairingCode(ctx context.Context, p string) (string, error) { return "ABCD-1234", nil }
func (f *fakeBackend) Logout(ctx context.Context) error                                 { return nil }
func (f *fakeBackend) SendText(ctx context.Context, chatJID, text, quotedID string) (string, int64, error) {
	f.sentCount++
	ts := time.Now().Unix()
	id := "sent-" + chatJID
	_ = f.st.UpsertMessage(store.Message{ID: id, ChatJID: chatJID, FromMe: true, Timestamp: ts, MsgType: "text", Body: text})
	return id, ts, nil
}
func (f *fakeBackend) SendMedia(ctx context.Context, chatJID string, data []byte, mediaType, mimeType, fileName, caption string, ptt bool, durationSec int, quotedID string) (string, int64, error) {
	f.sentCount++
	return "media-1", time.Now().Unix(), nil
}
func (f *fakeBackend) React(ctx context.Context, msgID, chatJID, emoji string) error {
	_, err := f.st.SetReaction(msgID, "me", emoji)
	return err
}
func (f *fakeBackend) EditMessage(ctx context.Context, msgID, chatJID, newText string) error {
	return f.st.UpdateMessageEdit(msgID, newText, time.Now().Unix())
}
func (f *fakeBackend) DeleteMessage(ctx context.Context, msgID, chatJID string, forEveryone bool) error {
	return f.st.UpdateMessageDeleted(msgID, forEveryone)
}
func (f *fakeBackend) ForwardMessage(ctx context.Context, msgID, chatJID string, targetJIDs []string) (int, error) {
	f.sentCount += len(targetJIDs)
	return len(targetJIDs), nil
}
func (f *fakeBackend) StarMessage(ctx context.Context, msgID, chatJID string, starred bool) error {
	return f.st.UpdateMessageStarred(msgID, starred)
}
func (f *fakeBackend) MarkRead(ctx context.Context, chatJID string) error {
	f.markReadCnt++
	zero := 0
	_, err := f.st.PatchChatFlags(chatJID, store.ChatFlagPatch{UnreadCount: &zero})
	return err
}
func (f *fakeBackend) SendTyping(ctx context.Context, chatJID string, typing bool) error { return nil }
func (f *fakeBackend) DownloadMedia(ctx context.Context, msgID string) ([]byte, string, string, error) {
	return nil, "", "", errors.New("not_found")
}
func (f *fakeBackend) RequestBackfill(ctx context.Context, chatJID string) error { return nil }
func (f *fakeBackend) Close() error                                              { return nil }

func TestTokenAuthAndRateLimitAndForwardAndEditWindow(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "wa-messages.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	now := time.Now()
	fb := &fakeBackend{
		st: st,
		rl: guard.NewSendRateLimiter(func() time.Time { return now }),
	}
	srv := NewServer(fb, "secret-token-xyz")
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	// 1. Token auth rejects missing/wrong token
	resp, err := http.Get(ts.URL + "/health")
	if err != nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got status=%v err=%v", resp.StatusCode, err)
	}
	resp.Body.Close()

	doReq := func(method, path string, body any) *http.Response {
		var buf bytes.Buffer
		if body != nil {
			_ = json.NewEncoder(&buf).Encode(body)
		}
		req, _ := http.NewRequest(method, ts.URL+path, &buf)
		req.Header.Set("Authorization", "Bearer secret-token-xyz")
		req.Header.Set("Content-Type", "application/json")
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("request %s %s failed: %v", method, path, err)
		}
		return r
	}

	// Valid token succeeds
	r := doReq("GET", "/health", nil)
	if r.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 with valid token, got %d", r.StatusCode)
	}
	r.Body.Close()

	// 2. Rate limiter allows 5 burst sends, 6th returns 429 rate_limited
	for i := 0; i < guard.MaxSendBurst; i++ {
		r = doReq("POST", "/chats/628111@s.whatsapp.net/send", map[string]any{"text": "halo"})
		if r.StatusCode != http.StatusOK {
			t.Fatalf("send %d expected 200, got %d", i+1, r.StatusCode)
		}
		r.Body.Close()
	}
	r = doReq("POST", "/chats/628111@s.whatsapp.net/send", map[string]any{"text": "spam"})
	if r.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("6th burst send expected 429 rate_limited, got %d", r.StatusCode)
	}
	r.Body.Close()

	// 3. Forward capped strictly at max 5 chats
	now = now.Add(60 * time.Second)
	r = doReq("POST", "/messages/m1/forward", map[string]any{
		"chatJid":    "628111@s.whatsapp.net",
		"targetJids": []string{"1@s.whatsapp.net", "2@s.whatsapp.net", "3@s.whatsapp.net", "4@s.whatsapp.net", "5@s.whatsapp.net", "6@s.whatsapp.net"},
	})
	if r.StatusCode != http.StatusBadRequest {
		t.Fatalf("forwarding to 6 chats expected 400, got %d", r.StatusCode)
	}
	r.Body.Close()

	// 4. Edit enforces 15-minute window
	oldTs := time.Now().Add(-16 * time.Minute).Unix()
	_ = st.UpsertMessage(store.Message{ID: "old-msg", ChatJID: "628111@s.whatsapp.net", FromMe: true, Timestamp: oldTs, Body: "lama"})
	r = doReq("POST", "/messages/old-msg/edit", map[string]any{"chatJid": "628111@s.whatsapp.net", "text": "baru"})
	if r.StatusCode != http.StatusBadRequest {
		t.Fatalf("edit past 15m expected 400, got %d", r.StatusCode)
	}
	r.Body.Close()

	freshTs := time.Now().Add(-2 * time.Minute).Unix()
	_ = st.UpsertMessage(store.Message{ID: "fresh-msg", ChatJID: "628111@s.whatsapp.net", FromMe: true, Timestamp: freshTs, Body: "awal"})
	r = doReq("POST", "/messages/fresh-msg/edit", map[string]any{"chatJid": "628111@s.whatsapp.net", "text": "revisi"})
	if r.StatusCode != http.StatusOK {
		t.Fatalf("edit within 15m expected 200, got %d", r.StatusCode)
	}
	r.Body.Close()

	// 5. Edit ownership: editing someone else's message MUST return 403 Forbidden
	_ = st.UpsertMessage(store.Message{ID: "other-msg", ChatJID: "628111@s.whatsapp.net", FromMe: false, Timestamp: freshTs, Body: "pesan orang"})
	r = doReq("POST", "/messages/other-msg/edit", map[string]any{"chatJid": "628111@s.whatsapp.net", "text": "hack"})
	if r.StatusCode != http.StatusForbidden {
		t.Fatalf("editing non-own message expected 403 Forbidden, got %d", r.StatusCode)
	}
	r.Body.Close()

	// 6. Write routes reject GET with 405 Method Not Allowed
	writeRoutes := []string{
		"/chats/628111@s.whatsapp.net/send",
		"/chats/628111@s.whatsapp.net/send-media",
		"/chats/628111@s.whatsapp.net/flags",
		"/chats/628111@s.whatsapp.net/read",
		"/chats/628111@s.whatsapp.net/typing",
		"/chats/628111@s.whatsapp.net/backfill",
		"/messages/fresh-msg/edit",
		"/messages/fresh-msg/delete",
		"/messages/fresh-msg/forward",
		"/messages/fresh-msg/react",
		"/messages/fresh-msg/star",
	}
	for _, route := range writeRoutes {
		r = doReq("GET", route, nil)
		if r.StatusCode != http.StatusMethodNotAllowed {
			t.Fatalf("GET %s expected 405 Method Not Allowed, got %d", route, r.StatusCode)
		}
		r.Body.Close()
	}
}

func TestHistorySyncStoresMetadataWithoutEagerMediaDownload(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "wa-messages.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	// Extract image message from HistorySync payload without any network/WhatsApp connection
	imgMsg := &waE2E.Message{
		ImageMessage: &waE2E.ImageMessage{
			Caption:    proto.String("Foto struk kantor"),
			Mimetype:   proto.String("image/jpeg"),
			DirectPath: proto.String("/v/t62.7118-24/sample"),
			FileLength: proto.Uint64(54321),
			MediaKey:   []byte{1, 2, 3, 4},
		},
	}
	hs := &waHistorySync.HistorySync{
		SyncType: waHistorySync.HistorySync_INITIAL_BOOTSTRAP.Enum(),
		Conversations: []*waHistorySync.Conversation{
			{
				ID:          proto.String("628999@s.whatsapp.net"),
				LidJID:      proto.String("777888@lid"),
				Name:        proto.String("Sinta"),
				UnreadCount: proto.Uint32(1),
				Messages: []*waHistorySync.HistorySyncMsg{
					{
						Message: &waWeb.WebMessageInfo{
							Key: &waCommon.MessageKey{
								ID:        proto.String("hist-img-1"),
								RemoteJID: proto.String("628999@s.whatsapp.net"),
								FromMe:    proto.Bool(false),
							},
							MessageTimestamp: proto.Uint64(1700001000),
							Message:          imgMsg,
						},
					},
				},
			},
		},
	}

	// Simulate ExtractMessageRecord directly on HistorySync message
	conv := hs.GetConversations()[0]
	wm := conv.GetMessages()[0].GetMessage()
	rec := wa.ExtractMessageRecord(
		wm.GetKey().GetID(),
		conv.GetID(),
		conv.GetID(),
		conv.GetLidJID(),
		conv.GetName(),
		wm.GetKey().GetFromMe(),
		int64(wm.GetMessageTimestamp()),
		wm.GetMessage(),
	)
	if rec == nil {
		t.Fatalf("expected extracted record")
	}
	if rec.MediaLocalPath != "" {
		t.Fatalf("MediaLocalPath must remain empty on HistorySync (lazy download only), got %q", rec.MediaLocalPath)
	}
	if rec.MediaMetaJSON == "" {
		t.Fatalf("MediaMetaJSON must preserve lazy download pointers")
	}
	if err := st.UpsertMessage(*rec); err != nil {
		t.Fatalf("upsert message: %v", err)
	}
	fts, err := st.SearchFTS("struk", 10)
	if err != nil || len(fts.Messages) != 1 || fts.Messages[0].ID != "hist-img-1" {
		t.Fatalf("expected FTS5 search hit on HistorySync caption, got %+v err=%v", fts, err)
	}
}
