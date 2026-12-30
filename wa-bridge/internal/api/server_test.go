package api

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"google.golang.org/protobuf/proto"

	"coredeck.local/wa-bridge/internal/guard"
	"coredeck.local/wa-bridge/internal/importer"
	"coredeck.local/wa-bridge/internal/store"
	"coredeck.local/wa-bridge/internal/wa"
)

type fakeBackend struct {
	st           *store.MessageStore
	rl           *guard.SendRateLimiter
	avatarCache  *wa.AvatarCache
	sentCount    int
	stickerSends int
	avatarHits   int
	markReadCnt  int
	avatars      map[string][]byte
	stickers     map[string][]byte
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
func (f *fakeBackend) SendSticker(ctx context.Context, chatJID, stickerID string, data []byte, mimeType string, animated bool, replyToID string) (string, int64, error) {
	f.stickerSends++
	return "stk-msg-1", time.Now().Unix(), nil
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
func (f *fakeBackend) SyncMetadata(ctx context.Context) (wa.SyncMetadataResult, error) {
	return wa.SyncMetadataResult{OK: true, UpdatedContacts: 3, UpdatedGroups: 2, UpdatedPinned: 1}, nil
}
func (f *fakeBackend) GetAvatar(ctx context.Context, jid string) ([]byte, string, error) {
	if f.avatarCache == nil {
		if b, ok := f.avatars[jid]; ok {
			return b, "image/jpeg", nil
		}
		return nil, "", wa.ErrAvatarNotFound
	}
	b, err := f.avatarCache.Get(ctx, jid, func(ctx context.Context, target string) ([]byte, error) {
		f.avatarHits++
		if img, ok := f.avatars[target]; ok {
			return img, nil
		}
		return nil, wa.ErrAvatarNotFound
	})
	if err != nil {
		return nil, "", err
	}
	return b, "image/jpeg", nil
}
func (f *fakeBackend) GetStickerFile(ctx context.Context, stickerID string) ([]byte, string, error) {
	if b, ok := f.stickers[stickerID]; ok {
		return b, "image/webp", nil
	}
	if st, _ := f.st.GetSticker(stickerID); st != nil && st.FilePath != "" {
		if b, err := os.ReadFile(st.FilePath); err == nil {
			return b, st.MimeType, nil
		}
	}
	return nil, "", errors.New("sticker_not_found")
}
func (f *fakeBackend) ImportExport(ctx context.Context, fileName string, data []byte, chatName, chatJID string) (importer.ImportResult, error) {
	return importer.ImportBytes(f.st, fileName, data, chatName, chatJID)
}
func (f *fakeBackend) Close() error { return nil }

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
		"/chats/628111@s.whatsapp.net/send-sticker",
		"/chats/628111@s.whatsapp.net/flags",
		"/chats/628111@s.whatsapp.net/read",
		"/chats/628111@s.whatsapp.net/typing",
		"/chats/628111@s.whatsapp.net/backfill",
		"/messages/fresh-msg/edit",
		"/messages/fresh-msg/delete",
		"/messages/fresh-msg/forward",
		"/messages/fresh-msg/react",
		"/messages/fresh-msg/star",
		"/api/wa/sync-metadata",
		"/api/wa/stickers/favorite",
		"/api/wa/import-export",
	}
	for _, route := range writeRoutes {
		r = doReq("GET", route, nil)
		if r.StatusCode != http.StatusMethodNotAllowed {
			t.Fatalf("GET %s expected 405 Method Not Allowed, got %d", route, r.StatusCode)
		}
		r.Body.Close()
	}
}

func TestV0231Endpoints_SyncMetadataAvatarStickersImportAndPinnedMessage(t *testing.T) {
	tmp := t.TempDir()
	st, err := store.Open(filepath.Join(tmp, "wa-messages.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	now := time.Now()
	fb := &fakeBackend{
		st:          st,
		rl:          guard.NewSendRateLimiter(func() time.Time { return now }),
		avatarCache: wa.NewAvatarCache(filepath.Join(tmp, "avatars"), 24*time.Hour, 30*time.Minute, func() time.Time { return now }),
		avatars: map[string][]byte{
			"628111@s.whatsapp.net": {0xFF, 0xD8, 0xFF, 0xE0},
		},
		stickers: map[string][]byte{},
	}
	srv := NewServer(fb, "tok-v0231")
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	doReq := func(method, path string, body any) *http.Response {
		var buf bytes.Buffer
		if body != nil {
			_ = json.NewEncoder(&buf).Encode(body)
		}
		req, _ := http.NewRequest(method, ts.URL+path, &buf)
		req.Header.Set("Authorization", "Bearer tok-v0231")
		req.Header.Set("Content-Type", "application/json")
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("request %s %s failed: %v", method, path, err)
		}
		return r
	}

	// 1. POST /api/wa/sync-metadata
	r := doReq("POST", "/api/wa/sync-metadata", map[string]any{})
	if r.StatusCode != http.StatusOK {
		t.Fatalf("sync-metadata expected 200, got %d", r.StatusCode)
	}
	var syncResp wa.SyncMetadataResult
	_ = json.NewDecoder(r.Body).Decode(&syncResp)
	r.Body.Close()
	if !syncResp.OK || syncResp.UpdatedContacts != 3 || syncResp.UpdatedGroups != 2 || syncResp.UpdatedPinned != 1 {
		t.Fatalf("unexpected sync-metadata resp: %+v", syncResp)
	}

	// 2. GET /api/wa/avatar (hit 200 image/jpeg + negative-cached 404 without upstream spam)
	r = doReq("GET", "/api/wa/avatar?jid=628111@s.whatsapp.net", nil)
	if r.StatusCode != http.StatusOK || r.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("expected 200 image/jpeg avatar, got %d %q", r.StatusCode, r.Header.Get("Content-Type"))
	}
	r.Body.Close()

	beforeMissHits := fb.avatarHits
	for i := 0; i < 4; i++ {
		r = doReq("GET", "/api/wa/avatar?jid=missing@s.whatsapp.net", nil)
		if r.StatusCode != http.StatusNotFound {
			t.Fatalf("missing avatar attempt %d expected 404, got %d", i, r.StatusCode)
		}
		r.Body.Close()
	}
	if fb.avatarHits-beforeMissHits != 1 {
		t.Fatalf("expected negative cache to block repeated upstream avatar hits, got %d hits", fb.avatarHits-beforeMissHits)
	}

	// 3. Stickers: list, favorite toggle, file fetch, send-sticker with rate-limiter
	stkFile := filepath.Join(tmp, "sample.webp")
	webpBytes := []byte("RIFF\x10\x00\x00\x00WEBPVP8 \x04\x00\x00\x00test")
	_ = os.WriteFile(stkFile, webpBytes, 0o600)
	stk, _ := st.UpsertSticker(store.Sticker{SHA256: "hash-webp-1", MimeType: "image/webp", FilePath: stkFile, LastUsedTS: 100})

	r = doReq("POST", "/api/wa/stickers/favorite", map[string]any{"id": stk.ID, "favorite": true})
	if r.StatusCode != http.StatusOK {
		t.Fatalf("sticker favorite expected 200, got %d", r.StatusCode)
	}
	r.Body.Close()

	r = doReq("GET", "/api/wa/stickers", nil)
	var stkList struct {
		OK       bool            `json:"ok"`
		Recent   []store.Sticker `json:"recent"`
		Favorite []store.Sticker `json:"favorite"`
	}
	_ = json.NewDecoder(r.Body).Decode(&stkList)
	r.Body.Close()
	if !stkList.OK || len(stkList.Recent) != 1 || len(stkList.Favorite) != 1 {
		t.Fatalf("unexpected stickers list: %+v", stkList)
	}

	r = doReq("GET", "/api/wa/stickers/"+stk.ID+"/file", nil)
	bodyBytes, _ := io.ReadAll(r.Body)
	r.Body.Close()
	if r.StatusCode != http.StatusOK || r.Header.Get("Content-Type") != "image/webp" || !bytes.Equal(bodyBytes, webpBytes) {
		t.Fatalf("unexpected sticker file response: status=%d ct=%q len=%d", r.StatusCode, r.Header.Get("Content-Type"), len(bodyBytes))
	}

	// SendSticker respects burst <= 5 anti-ban rate limiter (6th -> 429)
	for i := 0; i < guard.MaxSendBurst; i++ {
		r = doReq("POST", "/api/wa/chats/628111@s.whatsapp.net/send-sticker", map[string]any{"stickerId": stk.ID})
		if r.StatusCode != http.StatusOK {
			t.Fatalf("send-sticker %d expected 200, got %d", i+1, r.StatusCode)
		}
		r.Body.Close()
	}
	r = doReq("POST", "/api/wa/chats/628111@s.whatsapp.net/send-sticker", map[string]any{"stickerId": stk.ID})
	if r.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("6th send-sticker expected 429 rate_limited, got %d", r.StatusCode)
	}
	r.Body.Close()

	// 4. POST /api/wa/import-export (JSON .txt + Multipart .zip idempotency)
	exportTxt := "30/12/25, 09.00 - Dika: Pagi bro!\n30/12/25, 09.01 - Me: Pagi juga!\n"
	r = doReq("POST", "/api/wa/import-export", map[string]any{
		"fileName":   "WhatsApp Chat with Dika.txt",
		"dataBase64": base64.StdEncoding.EncodeToString([]byte(exportTxt)),
	})
	var imp1 importer.ImportResult
	_ = json.NewDecoder(r.Body).Decode(&imp1)
	r.Body.Close()
	if !imp1.OK || imp1.ImportedCount != 2 || imp1.SkippedDuplicates != 0 {
		t.Fatalf("unexpected json import resp: %+v", imp1)
	}

	// Multipart .zip re-import skips duplicates
	var zipBuf bytes.Buffer
	zw := zip.NewWriter(&zipBuf)
	zf, _ := zw.Create("_chat.txt")
	_, _ = zf.Write([]byte(exportTxt))
	_ = zw.Close()

	var mpBuf bytes.Buffer
	mw := multipart.NewWriter(&mpBuf)
	fw, _ := mw.CreateFormFile("file", "WhatsApp Chat with Dika.zip")
	_, _ = fw.Write(zipBuf.Bytes())
	_ = mw.Close()

	mpReq, _ := http.NewRequest("POST", ts.URL+"/api/wa/import-export", &mpBuf)
	mpReq.Header.Set("Authorization", "Bearer tok-v0231")
	mpReq.Header.Set("Content-Type", mw.FormDataContentType())
	mpResp, err := http.DefaultClient.Do(mpReq)
	if err != nil || mpResp.StatusCode != http.StatusOK {
		t.Fatalf("multipart zip import failed: status=%v err=%v", mpResp.StatusCode, err)
	}
	var imp2 importer.ImportResult
	_ = json.NewDecoder(mpResp.Body).Decode(&imp2)
	mpResp.Body.Close()
	if !imp2.OK || imp2.ImportedCount != 0 || imp2.SkippedDuplicates != 2 {
		t.Fatalf("expected 0 imported and 2 skipped duplicates on re-import, got %+v", imp2)
	}

	// 5. GET /api/wa/chats/{jid}/messages returns pinnedMessage + alias merged messages + stickerId
	_ = st.UpsertChat(store.Chat{JID: "628222@s.whatsapp.net", LID: "777@lid", DisplayName: "Maya"})
	_ = st.UpsertMessage(store.Message{ID: "pm1", ChatJID: "628222@s.whatsapp.net", Timestamp: 100, Body: "Alamat kantor baru di SCBD"})
	_ = st.UpsertMessage(store.Message{ID: "pm2", ChatJID: "777@lid", Timestamp: 200, Body: "Oke noted"})
	_ = st.UpsertMessage(store.Message{ID: "stk-wa-msg-99", ChatJID: "628222@s.whatsapp.net", Timestamp: 250, MsgType: "sticker", MediaMime: "image/webp", MediaLocalPath: stkFile, StickerID: stk.ID})
	_ = st.SetPinnedMessage("628222@s.whatsapp.net", "pm1", "Alamat kantor baru di SCBD")

	r = doReq("GET", "/api/wa/chats/628222@s.whatsapp.net/messages", nil)
	var msgResp struct {
		OK            bool                 `json:"ok"`
		Messages      []store.Message      `json:"messages"`
		PinnedMessage *store.PinnedMessage `json:"pinnedMessage"`
	}
	_ = json.NewDecoder(r.Body).Decode(&msgResp)
	r.Body.Close()
	if !msgResp.OK || len(msgResp.Messages) != 3 || msgResp.PinnedMessage == nil || msgResp.PinnedMessage.ID != "pm1" {
		t.Fatalf("expected 3 merged messages + pinnedMessage pm1, got %+v", msgResp)
	}
	if msgResp.Messages[2].ID != "stk-wa-msg-99" || msgResp.Messages[2].StickerID != stk.ID {
		t.Fatalf("expected sticker message to expose stickerId=%q, got %+v", stk.ID, msgResp.Messages[2])
	}

	// 6. Tap-to-favorite using WhatsApp message ID (fallback path) MUST succeed with 200!
	r = doReq("POST", "/api/wa/stickers/favorite", map[string]any{"id": "stk-wa-msg-99", "favorite": false})
	if r.StatusCode != http.StatusOK {
		t.Fatalf("sticker favorite by wa message ID expected 200, got %d", r.StatusCode)
	}
	var favByMsgResp struct {
		OK      bool          `json:"ok"`
		Sticker store.Sticker `json:"sticker"`
	}
	_ = json.NewDecoder(r.Body).Decode(&favByMsgResp)
	r.Body.Close()
	if !favByMsgResp.OK || favByMsgResp.Sticker.ID != stk.ID || favByMsgResp.Sticker.Favorite {
		t.Fatalf("expected canonical sticker %q updated via msgID, got %+v", stk.ID, favByMsgResp)
	}

	// GET /api/wa/stickers/{msgId}/file also resolves message ID cleanly
	r = doReq("GET", "/api/wa/stickers/stk-wa-msg-99/file", nil)
	r.Body.Close()
	if r.StatusCode != http.StatusOK {
		t.Fatalf("sticker file by wa message ID expected 200, got %d", r.StatusCode)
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
