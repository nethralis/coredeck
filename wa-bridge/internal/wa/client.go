package wa

import (
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
	_ "modernc.org/sqlite"

	"coredeck.local/wa-bridge/internal/guard"
	"coredeck.local/wa-bridge/internal/store"
)

// StatusSnapshot reflects the current sidecar & WhatsApp connection state.
type StatusSnapshot struct {
	Connected bool   `json:"connected"`
	Paired    bool   `json:"paired"`
	JID       string `json:"jid"`
	LID       string `json:"lid"`
	Phone     string `json:"phone"`
	PushName  string `json:"pushName"`
	PendingQR string `json:"pendingQr,omitempty"`
	LastError string `json:"lastError,omitempty"`
}

// Event is pushed to subscribed WebSocket clients.
type Event struct {
	Type string `json:"type"`
	Data any    `json:"data"`
}

// MediaMeta stores lightweight lazy-download pointers without ever eagerly downloading blobs.
type MediaMeta struct {
	DirectPath  string `json:"directPath"`
	EncFileHash string `json:"encFileHash"` // base64
	FileHash    string `json:"fileHash"`    // base64
	MediaKey    string `json:"mediaKey"`    // base64
	MediaType   string `json:"mediaType"`   // image, document, audio, sticker, video
	MmsType     string `json:"mmsType"`
}

// Backend defines the WhatsApp operations consumed by the HTTP/WS API server (mockable in tests).
type Backend interface {
	Store() *store.MessageStore
	RateLimiter() *guard.SendRateLimiter
	SubscribeEvents() (chan Event, func())
	Status() StatusSnapshot
	StartQRPairing(ctx context.Context) (string, error)
	RequestPairingCode(ctx context.Context, phone string) (string, error)
	Logout(ctx context.Context) error
	SendText(ctx context.Context, chatJID, text, quotedID string) (string, int64, error)
	SendMedia(ctx context.Context, chatJID string, data []byte, mediaType, mimeType, fileName, caption string, ptt bool, durationSec int, quotedID string) (string, int64, error)
	React(ctx context.Context, msgID, chatJID, emoji string) error
	EditMessage(ctx context.Context, msgID, chatJID, newText string) error
	DeleteMessage(ctx context.Context, msgID, chatJID string, forEveryone bool) error
	ForwardMessage(ctx context.Context, msgID, chatJID string, targetJIDs []string) (int, error)
	StarMessage(ctx context.Context, msgID, chatJID string, starred bool) error
	MarkRead(ctx context.Context, chatJID string) error
	SendTyping(ctx context.Context, chatJID string, typing bool) error
	DownloadMedia(ctx context.Context, msgID string) ([]byte, string, string, error)
	RequestBackfill(ctx context.Context, chatJID string) error
	Close() error
}

// Client wraps go.mau.fi/whatsmeow with pure-Go SQLite session + message store and anti-ban guardrails.
type Client struct {
	dataDir   string
	msgStore  *store.MessageStore
	sessionDB *sql.DB
	container *sqlstore.Container
	waClient  *whatsmeow.Client
	limiter   *guard.SendRateLimiter

	mu        sync.RWMutex
	pendingQR string
	lastError string

	subMu sync.RWMutex
	subs  map[chan Event]struct{}
}

// NewClient initializes wa-session.db (whatsmeow sqlstore via modernc.org/sqlite) and wa-messages.db (WAL + FTS5).
func NewClient(ctx context.Context, dataDir string) (*Client, error) {
	if err := os.MkdirAll(dataDir, 0o755); err != nil {
		return nil, fmt.Errorf("mkdir dataDir: %w", err)
	}

	msgStore, err := store.Open(filepath.Join(dataDir, "wa-messages.db"))
	if err != nil {
		return nil, fmt.Errorf("open message store: %w", err)
	}

	sessionPath := filepath.Join(dataDir, "wa-session.db")
	dsn := fmt.Sprintf("file:%s?_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(ON)", filepath.ToSlash(sessionPath))
	sessionDB, err := sql.Open("sqlite", dsn)
	if err != nil {
		_ = msgStore.Close()
		return nil, fmt.Errorf("open session sqlite: %w", err)
	}
	sessionDB.SetMaxOpenConns(1)
	sessionDB.SetMaxIdleConns(1)

	container := sqlstore.NewWithDB(sessionDB, "sqlite3", waLog.Noop)
	if err := container.Upgrade(ctx); err != nil {
		_ = sessionDB.Close()
		_ = msgStore.Close()
		return nil, fmt.Errorf("upgrade session schema: %w", err)
	}

	deviceStore, err := container.GetFirstDevice(ctx)
	if err != nil {
		_ = sessionDB.Close()
		_ = msgStore.Close()
		return nil, fmt.Errorf("get first device: %w", err)
	}

	waCli := whatsmeow.NewClient(deviceStore, waLog.Noop)
	// Explicit human-driven only: NEVER auto-mark-read or auto-send presence!
	waCli.EnableAutoReconnect = true

	c := &Client{
		dataDir:   dataDir,
		msgStore:  msgStore,
		sessionDB: sessionDB,
		container: container,
		waClient:  waCli,
		limiter:   guard.NewSendRateLimiter(nil),
		subs:      make(map[chan Event]struct{}),
	}
	waCli.AddEventHandler(c.handleEvent)

	// If already paired from a previous run, connect silently in background
	if waCli.Store.ID != nil {
		go func() {
			if err := waCli.Connect(); err != nil {
				c.setLastError(err.Error())
			}
		}()
	}

	return c, nil
}

func (c *Client) Store() *store.MessageStore        { return c.msgStore }
func (c *Client) RateLimiter() *guard.SendRateLimiter { return c.limiter }

func (c *Client) SubscribeEvents() (chan Event, func()) {
	ch := make(chan Event, 64)
	c.subMu.Lock()
	c.subs[ch] = struct{}{}
	c.subMu.Unlock()
	return ch, func() {
		c.subMu.Lock()
		delete(c.subs, ch)
		close(ch)
		c.subMu.Unlock()
	}
}

func (c *Client) emit(evType string, data any) {
	ev := Event{Type: evType, Data: data}
	c.subMu.RLock()
	for ch := range c.subs {
		select {
		case ch <- ev:
		default:
		}
	}
	c.subMu.RUnlock()
}

func (c *Client) setLastError(msg string) {
	c.mu.Lock()
	c.lastError = msg
	c.mu.Unlock()
}

func (c *Client) Status() StatusSnapshot {
	c.mu.RLock()
	qr := c.pendingQR
	lastErr := c.lastError
	c.mu.RUnlock()

	snap := StatusSnapshot{
		Connected: c.waClient.IsConnected(),
		Paired:    c.waClient.Store.ID != nil,
		PendingQR: qr,
		LastError: lastErr,
	}
	if c.waClient.Store.ID != nil {
		snap.JID = c.waClient.Store.ID.String()
		snap.Phone = c.waClient.Store.ID.User
	}
	if !c.waClient.Store.LID.IsEmpty() {
		snap.LID = c.waClient.Store.LID.String()
	}
	snap.PushName = c.waClient.Store.PushName
	return snap
}

func (c *Client) StartQRPairing(ctx context.Context) (string, error) {
	if c.waClient.Store.ID != nil {
		return "", errors.New("already_paired")
	}
	if c.waClient.IsConnected() {
		c.waClient.Disconnect()
	}

	qrChan, err := c.waClient.GetQRChannel(context.Background())
	if err != nil {
		return "", err
	}
	if err := c.waClient.Connect(); err != nil {
		return "", err
	}

	firstCode := make(chan string, 1)
	go func() {
		sentFirst := false
		for evt := range qrChan {
			switch evt.Event {
			case "code":
				c.mu.Lock()
				c.pendingQR = evt.Code
				c.lastError = ""
				c.mu.Unlock()
				c.emit("qr", map[string]any{"code": evt.Code, "timeoutSec": int(evt.Timeout.Seconds())})
				if !sentFirst {
					sentFirst = true
					firstCode <- evt.Code
				}
			case "success":
				c.mu.Lock()
				c.pendingQR = ""
				c.mu.Unlock()
				c.emit("paired", c.Status())
			case "timeout", "err-client-outdated", "err-scanned-without-multidevice":
				c.mu.Lock()
				c.pendingQR = ""
				c.lastError = evt.Event
				c.mu.Unlock()
				c.emit("status", c.Status())
			}
		}
		if !sentFirst {
			close(firstCode)
		}
	}()

	select {
	case code := <-firstCode:
		return code, nil
	case <-time.After(12 * time.Second):
		return "", errors.New("qr_timeout")
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func (c *Client) RequestPairingCode(ctx context.Context, phone string) (string, error) {
	if c.waClient.Store.ID != nil {
		return "", errors.New("already_paired")
	}
	digits := sanitizePhoneDigits(phone)
	if len(digits) < 8 {
		return "", errors.New("invalid_phone_number")
	}
	if !c.waClient.IsConnected() {
		if err := c.waClient.Connect(); err != nil {
			return "", err
		}
		select {
		case <-time.After(1200 * time.Millisecond):
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}

	code, err := c.waClient.PairPhone(ctx, digits, true, whatsmeow.PairClientChrome, "Chrome (Windows)")
	if err != nil {
		c.setLastError(err.Error())
		return "", err
	}
	formatted := formatPairCode(code)
	c.emit("pair_code", map[string]any{"code": formatted})
	return formatted, nil
}

func sanitizePhoneDigits(raw string) string {
	var b strings.Builder
	for _, r := range raw {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func formatPairCode(code string) string {
	clean := strings.ToUpper(strings.ReplaceAll(strings.TrimSpace(code), "-", ""))
	if len(clean) == 8 {
		return clean[:4] + "-" + clean[4:]
	}
	return clean
}

func (c *Client) Logout(ctx context.Context) error {
	if c.waClient.Store.ID != nil {
		_ = c.waClient.Logout(ctx)
	}
	c.waClient.Disconnect()
	c.mu.Lock()
	c.pendingQR = ""
	c.mu.Unlock()
	c.emit("logged_out", c.Status())
	return nil
}

func (c *Client) handleEvent(rawEvt any) {
	switch evt := rawEvt.(type) {
	case *events.Connected:
		c.setLastError("")
		c.emit("status", c.Status())
	case *events.Disconnected:
		c.emit("status", c.Status())
	case *events.LoggedOut:
		c.mu.Lock()
		c.pendingQR = ""
		c.lastError = "logged_out"
		c.mu.Unlock()
		c.emit("logged_out", c.Status())
	case *events.HistorySync:
		c.IngestHistorySync(evt.Data)
	case *events.Message:
		c.ingestLiveMessage(evt)
	case *events.Receipt:
		c.ingestReceipt(evt)
	case *events.ChatPresence:
		c.emit("presence", map[string]any{
			"chatJid": evt.Chat.String(),
			"sender":  evt.Sender.String(),
			"state":   string(evt.State),
			"media":   string(evt.Media),
		})
	}
}

// IngestHistorySync stores INITIAL_BOOTSTRAP / RECENT / ON_DEMAND chats and message metadata into SQLite+FTS5
// strictly WITHOUT eagerly downloading any media blobs (lazy on-demand media download only!).
func (c *Client) IngestHistorySync(data *waHistorySync.HistorySync) {
	if data == nil {
		return
	}
	for _, conv := range data.GetConversations() {
		jidStr := strings.TrimSpace(conv.GetID())
		if jidStr == "" {
			continue
		}
		parsedJID, _ := types.ParseJID(jidStr)
		lidStr := strings.TrimSpace(conv.GetLidJID())
		phone := ""
		if parsedJID.Server == types.DefaultUserServer {
			phone = parsedJID.User
		}
		if pn := strings.TrimSpace(conv.GetPnJID()); pn != "" {
			if pJID, err := types.ParseJID(pn); err == nil {
				phone = pJID.User
			}
		}
		displayName := strings.TrimSpace(conv.GetName())
		if displayName == "" {
			displayName = strings.TrimSpace(conv.GetDisplayName())
		}
		if displayName == "" {
			if phone != "" {
				displayName = "+" + phone
			} else {
				displayName = parsedJID.User
			}
		}
		_ = c.msgStore.UpsertChat(store.Chat{
			JID:           jidStr,
			LID:           lidStr,
			Phone:         phone,
			DisplayName:   displayName,
			IsGroup:       parsedJID.Server == types.GroupServer,
			UnreadCount:   int(conv.GetUnreadCount()),
			Pinned:        conv.GetPinned() > 0,
			Muted:         conv.GetMuteEndTime() > 0,
			Archived:      conv.GetArchived(),
			LastMessageTS: int64(conv.GetConversationTimestamp()),
		})

		for _, hm := range conv.GetMessages() {
			wm := hm.GetMessage()
			if wm == nil || wm.GetKey() == nil {
				continue
			}
			msgID := wm.GetKey().GetID()
			if msgID == "" {
				continue
			}
			fromMe := wm.GetKey().GetFromMe()
			senderJID := wm.GetKey().GetParticipant()
			if senderJID == "" {
				senderJID = jidStr
			}
			ts := int64(wm.GetMessageTimestamp())
			m := ExtractMessageRecord(msgID, jidStr, senderJID, "", wm.GetPushName(), fromMe, ts, wm.GetMessage())
			if m != nil {
				// MediaLocalPath intentionally stays empty -> lazy download on demand!
				_ = c.msgStore.UpsertMessage(*m)
			}
		}
	}
	c.emit("history_synced", map[string]any{
		"syncType": data.GetSyncType().String(),
		"count":    len(data.GetConversations()),
	})
}

func (c *Client) ingestLiveMessage(evt *events.Message) {
	if evt == nil || evt.Message == nil {
		return
	}
	// Handle reaction message cleanly
	if rx := evt.Message.GetReactionMessage(); rx != nil {
		targetID := rx.GetKey().GetID()
		if targetID != "" {
			updated, _ := c.msgStore.SetReaction(targetID, evt.Info.Sender.String(), rx.GetText())
			if updated != nil {
				c.emit("message_reaction", updated)
			}
		}
		return
	}

	// Handle protocol message (revoke / edit)
	if protoMsg := evt.Message.GetProtocolMessage(); protoMsg != nil {
		switch protoMsg.GetType() {
		case waE2E.ProtocolMessage_REVOKE:
			if targetID := protoMsg.GetKey().GetID(); targetID != "" {
				_ = c.msgStore.UpdateMessageDeleted(targetID, true)
				c.emit("message_deleted", map[string]any{"id": targetID, "chatJid": evt.Info.Chat.String(), "forEveryone": true})
			}
			return
		case waE2E.ProtocolMessage_MESSAGE_EDIT:
			if targetID := protoMsg.GetKey().GetID(); targetID != "" && protoMsg.GetEditedMessage() != nil {
				newBody := extractPlainText(protoMsg.GetEditedMessage())
				_ = c.msgStore.UpdateMessageEdit(targetID, newBody, evt.Info.Timestamp.Unix())
				c.emit("message_edited", map[string]any{"id": targetID, "chatJid": evt.Info.Chat.String(), "body": newBody})
			}
			return
		}
	}

	chatJID := evt.Info.Chat.String()
	senderJID := evt.Info.Sender.String()
	senderLID := ""
	if evt.Info.Sender.Server == types.HiddenUserServer {
		senderLID = evt.Info.Sender.String()
	} else if !evt.Info.SenderAlt.IsEmpty() && evt.Info.SenderAlt.Server == types.HiddenUserServer {
		senderLID = evt.Info.SenderAlt.String()
	}

	phone := ""
	if evt.Info.Chat.Server == types.DefaultUserServer {
		phone = evt.Info.Chat.User
	}
	displayName := strings.TrimSpace(evt.Info.PushName)
	if displayName == "" {
		if phone != "" {
			displayName = "+" + phone
		} else {
			displayName = evt.Info.Chat.User
		}
	}

	existingChat, _ := c.msgStore.GetChat(chatJID)
	unread := 0
	if existingChat != nil {
		unread = existingChat.UnreadCount
	}
	if !evt.Info.IsFromMe {
		unread++
	}
	_ = c.msgStore.UpsertChat(store.Chat{
		JID:           chatJID,
		LID:           senderLID,
		Phone:         phone,
		DisplayName:   displayName,
		IsGroup:       evt.Info.IsGroup,
		UnreadCount:   unread,
		LastMessageTS: evt.Info.Timestamp.Unix(),
	})

	rec := ExtractMessageRecord(
		evt.Info.ID,
		chatJID,
		senderJID,
		senderLID,
		evt.Info.PushName,
		evt.Info.IsFromMe,
		evt.Info.Timestamp.Unix(),
		evt.Message,
	)
	if rec != nil {
		_ = c.msgStore.UpsertMessage(*rec)
		c.emit("message", rec)
	}
}

func (c *Client) ingestReceipt(evt *events.Receipt) {
	status := "delivered"
	if evt.Type == types.ReceiptTypeRead || evt.Type == types.ReceiptTypeReadSelf {
		status = "read"
	}
	for _, id := range evt.MessageIDs {
		_ = c.msgStore.UpdateMessageStatus(id, status)
	}
	c.emit("receipt", map[string]any{
		"chatJid":    evt.Chat.String(),
		"messageIds": evt.MessageIDs,
		"status":     status,
	})
}

func extractPlainText(msg *waE2E.Message) string {
	if msg == nil {
		return ""
	}
	if msg.GetConversation() != "" {
		return msg.GetConversation()
	}
	if ext := msg.GetExtendedTextMessage(); ext != nil {
		return ext.GetText()
	}
	return ""
}

// ExtractMessageRecord extracts text + lightweight media metadata (ZERO eager downloads).
func ExtractMessageRecord(id, chatJID, senderJID, senderLID, senderName string, fromMe bool, ts int64, msg *waE2E.Message) *store.Message {
	if msg == nil {
		return nil
	}
	m := &store.Message{
		ID:         id,
		ChatJID:    chatJID,
		SenderJID:  senderJID,
		SenderLID:  senderLID,
		SenderName: senderName,
		FromMe:     fromMe,
		Timestamp:  ts,
		MsgType:    "text",
		Status:     "sent",
		Reactions:  map[string]string{},
	}

	var ctxInfo *waE2E.ContextInfo
	switch {
	case msg.GetConversation() != "":
		m.Body = msg.GetConversation()
	case msg.GetExtendedTextMessage() != nil:
		ext := msg.GetExtendedTextMessage()
		m.Body = ext.GetText()
		ctxInfo = ext.GetContextInfo()
	case msg.GetImageMessage() != nil:
		img := msg.GetImageMessage()
		m.MsgType = "image"
		m.Caption = img.GetCaption()
		m.Body = m.Caption
		m.MediaMime = img.GetMimetype()
		m.MediaSize = int64(img.GetFileLength())
		ctxInfo = img.GetContextInfo()
		m.MediaMetaJSON = encodeMediaMeta(img.GetDirectPath(), img.GetFileEncSHA256(), img.GetFileSHA256(), img.GetMediaKey(), "image", "image")
	case msg.GetDocumentMessage() != nil:
		doc := msg.GetDocumentMessage()
		m.MsgType = "document"
		m.Caption = doc.GetCaption()
		m.Body = m.Caption
		m.MediaMime = doc.GetMimetype()
		m.MediaFilename = doc.GetFileName()
		m.MediaSize = int64(doc.GetFileLength())
		ctxInfo = doc.GetContextInfo()
		m.MediaMetaJSON = encodeMediaMeta(doc.GetDirectPath(), doc.GetFileEncSHA256(), doc.GetFileSHA256(), doc.GetMediaKey(), "document", "document")
	case msg.GetAudioMessage() != nil:
		aud := msg.GetAudioMessage()
		if aud.GetPTT() {
			m.MsgType = "ptt"
		} else {
			m.MsgType = "audio"
		}
		m.MediaMime = aud.GetMimetype()
		m.MediaSize = int64(aud.GetFileLength())
		m.MediaDurationSec = int(aud.GetSeconds())
		ctxInfo = aud.GetContextInfo()
		m.MediaMetaJSON = encodeMediaMeta(aud.GetDirectPath(), aud.GetFileEncSHA256(), aud.GetFileSHA256(), aud.GetMediaKey(), "audio", "audio")
	case msg.GetStickerMessage() != nil:
		st := msg.GetStickerMessage()
		m.MsgType = "sticker"
		m.MediaMime = st.GetMimetype()
		m.MediaSize = int64(st.GetFileLength())
		ctxInfo = st.GetContextInfo()
		m.MediaMetaJSON = encodeMediaMeta(st.GetDirectPath(), st.GetFileEncSHA256(), st.GetFileSHA256(), st.GetMediaKey(), "sticker", "image")
	case msg.GetVideoMessage() != nil:
		vid := msg.GetVideoMessage()
		m.MsgType = "video"
		m.Caption = vid.GetCaption()
		m.Body = m.Caption
		m.MediaMime = vid.GetMimetype()
		m.MediaSize = int64(vid.GetFileLength())
		m.MediaDurationSec = int(vid.GetSeconds())
		ctxInfo = vid.GetContextInfo()
		m.MediaMetaJSON = encodeMediaMeta(vid.GetDirectPath(), vid.GetFileEncSHA256(), vid.GetFileSHA256(), vid.GetMediaKey(), "video", "video")
	default:
		return nil
	}

	if ctxInfo != nil && ctxInfo.GetStanzaID() != "" {
		m.QuotedID = ctxInfo.GetStanzaID()
		m.QuotedSender = ctxInfo.GetParticipant()
		if qm := ctxInfo.GetQuotedMessage(); qm != nil {
			m.QuotedBody = extractPlainText(qm)
		}
	}
	return m
}

func encodeMediaMeta(directPath string, encHash, fileHash, mediaKey []byte, mediaType, mmsType string) string {
	if directPath == "" && len(mediaKey) == 0 {
		return ""
	}
	meta := MediaMeta{
		DirectPath:  directPath,
		EncFileHash: base64.StdEncoding.EncodeToString(encHash),
		FileHash:    base64.StdEncoding.EncodeToString(fileHash),
		MediaKey:    base64.StdEncoding.EncodeToString(mediaKey),
		MediaType:   mediaType,
		MmsType:     mmsType,
	}
	b, _ := json.Marshal(meta)
	return string(b)
}

func (c *Client) SendText(ctx context.Context, chatJID, text, quotedID string) (string, int64, error) {
	if !c.waClient.IsConnected() {
		return "", 0, errors.New("whatsapp_not_connected")
	}
	jid, err := types.ParseJID(chatJID)
	if err != nil {
		return "", 0, fmt.Errorf("invalid jid: %w", err)
	}

	var waMsg *waE2E.Message
	var quotedBody, quotedSender string
	if quotedID != "" {
		if qm, _ := c.msgStore.GetMessage(quotedID); qm != nil {
			quotedBody = qm.Body
			quotedSender = qm.SenderJID
		}
		waMsg = &waE2E.Message{
			ExtendedTextMessage: &waE2E.ExtendedTextMessage{
				Text: proto.String(text),
				ContextInfo: &waE2E.ContextInfo{
					StanzaID:      proto.String(quotedID),
					Participant:   proto.String(quotedSender),
					QuotedMessage: &waE2E.Message{Conversation: proto.String(quotedBody)},
				},
			},
		}
	} else {
		waMsg = &waE2E.Message{Conversation: proto.String(text)}
	}

	resp, err := c.waClient.SendMessage(ctx, jid, waMsg)
	if err != nil {
		return "", 0, err
	}
	ts := resp.Timestamp.Unix()
	rec := store.Message{
		ID:           resp.ID,
		ChatJID:      chatJID,
		SenderJID:    c.Status().JID,
		SenderLID:    c.Status().LID,
		FromMe:       true,
		Timestamp:    ts,
		MsgType:      "text",
		Body:         text,
		QuotedID:     quotedID,
		QuotedBody:   quotedBody,
		QuotedSender: quotedSender,
		Status:       "sent",
		Reactions:    map[string]string{},
	}
	_ = c.msgStore.UpsertMessage(rec)
	c.emit("message", rec)
	return resp.ID, ts, nil
}

func (c *Client) SendMedia(ctx context.Context, chatJID string, data []byte, mediaType, mimeType, fileName, caption string, ptt bool, durationSec int, quotedID string) (string, int64, error) {
	if !c.waClient.IsConnected() {
		return "", 0, errors.New("whatsapp_not_connected")
	}
	jid, err := types.ParseJID(chatJID)
	if err != nil {
		return "", 0, fmt.Errorf("invalid jid: %w", err)
	}

	var waMediaType whatsmeow.MediaType
	switch strings.ToLower(mediaType) {
	case "image", "sticker":
		waMediaType = whatsmeow.MediaImage
	case "audio", "ptt":
		waMediaType = whatsmeow.MediaAudio
	case "video":
		waMediaType = whatsmeow.MediaVideo
	default:
		waMediaType = whatsmeow.MediaDocument
	}

	up, err := c.waClient.Upload(ctx, data, waMediaType)
	if err != nil {
		return "", 0, fmt.Errorf("upload media: %w", err)
	}

	var ctxInfo *waE2E.ContextInfo
	if quotedID != "" {
		ctxInfo = &waE2E.ContextInfo{StanzaID: proto.String(quotedID)}
	}

	var waMsg *waE2E.Message
	resolvedType := strings.ToLower(mediaType)
	switch resolvedType {
	case "image":
		waMsg = &waE2E.Message{
			ImageMessage: &waE2E.ImageMessage{
				Caption:       proto.String(caption),
				Mimetype:      proto.String(mimeType),
				URL:           &up.URL,
				DirectPath:    &up.DirectPath,
				MediaKey:      up.MediaKey,
				FileEncSHA256: up.FileEncSHA256,
				FileSHA256:    up.FileSHA256,
				FileLength:    &up.FileLength,
				ContextInfo:   ctxInfo,
			},
		}
	case "sticker":
		waMsg = &waE2E.Message{
			StickerMessage: &waE2E.StickerMessage{
				Mimetype:      proto.String(mimeType),
				URL:           &up.URL,
				DirectPath:    &up.DirectPath,
				MediaKey:      up.MediaKey,
				FileEncSHA256: up.FileEncSHA256,
				FileSHA256:    up.FileSHA256,
				FileLength:    &up.FileLength,
				ContextInfo:   ctxInfo,
			},
		}
	case "audio", "ptt":
		if ptt || resolvedType == "ptt" {
			resolvedType = "ptt"
			if mimeType == "" {
				mimeType = "audio/ogg; codecs=opus"
			}
		}
		sec := uint32(durationSec)
		waMsg = &waE2E.Message{
			AudioMessage: &waE2E.AudioMessage{
				Mimetype:      proto.String(mimeType),
				PTT:           proto.Bool(ptt || resolvedType == "ptt"),
				Seconds:       proto.Uint32(sec),
				URL:           &up.URL,
				DirectPath:    &up.DirectPath,
				MediaKey:      up.MediaKey,
				FileEncSHA256: up.FileEncSHA256,
				FileSHA256:    up.FileSHA256,
				FileLength:    &up.FileLength,
				ContextInfo:   ctxInfo,
			},
		}
	default:
		resolvedType = "document"
		waMsg = &waE2E.Message{
			DocumentMessage: &waE2E.DocumentMessage{
				Caption:       proto.String(caption),
				Mimetype:      proto.String(mimeType),
				FileName:      proto.String(fileName),
				Title:         proto.String(fileName),
				URL:           &up.URL,
				DirectPath:    &up.DirectPath,
				MediaKey:      up.MediaKey,
				FileEncSHA256: up.FileEncSHA256,
				FileSHA256:    up.FileSHA256,
				FileLength:    &up.FileLength,
				ContextInfo:   ctxInfo,
			},
		}
	}

	resp, err := c.waClient.SendMessage(ctx, jid, waMsg)
	if err != nil {
		return "", 0, err
	}
	ts := resp.Timestamp.Unix()

	// Cache locally so sent media opens immediately
	mediaDir := filepath.Join(c.dataDir, "media")
	_ = os.MkdirAll(mediaDir, 0o755)
	localPath := filepath.Join(mediaDir, resp.ID+"_"+filepath.Base(fileName))
	_ = os.WriteFile(localPath, data, 0o600)

	rec := store.Message{
		ID:               resp.ID,
		ChatJID:          chatJID,
		SenderJID:        c.Status().JID,
		FromMe:           true,
		Timestamp:        ts,
		MsgType:          resolvedType,
		Body:             caption,
		Caption:          caption,
		QuotedID:         quotedID,
		MediaMime:        mimeType,
		MediaFilename:    fileName,
		MediaSize:        int64(len(data)),
		MediaDurationSec: durationSec,
		MediaLocalPath:   localPath,
		Status:           "sent",
		Reactions:        map[string]string{},
	}
	_ = c.msgStore.UpsertMessage(rec)
	c.emit("message", rec)
	return resp.ID, ts, nil
}

func (c *Client) React(ctx context.Context, msgID, chatJID, emoji string) error {
	jid, err := types.ParseJID(chatJID)
	if err != nil {
		return err
	}
	sender := types.EmptyJID
	if existing, _ := c.msgStore.GetMessage(msgID); existing != nil && !existing.FromMe && existing.SenderJID != "" {
		if parsed, err := types.ParseJID(existing.SenderJID); err == nil {
			sender = parsed
		}
	}
	if c.waClient.IsConnected() {
		_, err = c.waClient.SendMessage(ctx, jid, c.waClient.BuildReaction(jid, sender, msgID, emoji))
		if err != nil {
			return err
		}
	}
	updated, err := c.msgStore.SetReaction(msgID, c.Status().JID, emoji)
	if err == nil && updated != nil {
		c.emit("message_reaction", updated)
	}
	return err
}

func (c *Client) EditMessage(ctx context.Context, msgID, chatJID, newText string) error {
	existing, err := c.msgStore.GetMessage(msgID)
	if err != nil || existing == nil {
		return errors.New("message_not_found")
	}
	if !existing.FromMe {
		return errors.New("forbidden_not_sender")
	}
	if !guard.CanEditMessage(existing.Timestamp, time.Now()) {
		return errors.New("edit_window_expired")
	}
	jid, err := types.ParseJID(chatJID)
	if err != nil {
		return err
	}
	if c.waClient.IsConnected() {
		editMsg := c.waClient.BuildEdit(jid, msgID, &waE2E.Message{Conversation: proto.String(newText)})
		if _, err := c.waClient.SendMessage(ctx, jid, editMsg); err != nil {
			return err
		}
	}
	now := time.Now().Unix()
	if err := c.msgStore.UpdateMessageEdit(msgID, newText, now); err != nil {
		return err
	}
	c.emit("message_edited", map[string]any{"id": msgID, "chatJid": chatJID, "body": newText, "editedAt": now})
	return nil
}

func (c *Client) DeleteMessage(ctx context.Context, msgID, chatJID string, forEveryone bool) error {
	if forEveryone && c.waClient.IsConnected() {
		jid, err := types.ParseJID(chatJID)
		if err != nil {
			return err
		}
		revoke := c.waClient.BuildRevoke(jid, types.EmptyJID, msgID)
		if _, err := c.waClient.SendMessage(ctx, jid, revoke); err != nil {
			return err
		}
	}
	if err := c.msgStore.UpdateMessageDeleted(msgID, forEveryone); err != nil {
		return err
	}
	c.emit("message_deleted", map[string]any{"id": msgID, "chatJid": chatJID, "forEveryone": forEveryone})
	return nil
}

func (c *Client) ForwardMessage(ctx context.Context, msgID, chatJID string, targetJIDs []string) (int, error) {
	clean, ok := guard.ValidateForwardTargets(targetJIDs)
	if !ok {
		return 0, errors.New("forward_limit_exceeded")
	}
	orig, err := c.msgStore.GetMessage(msgID)
	if err != nil || orig == nil {
		return 0, errors.New("message_not_found")
	}
	count := 0
	for _, target := range clean {
		text := orig.Body
		if text == "" {
			text = orig.Caption
		}
		if text == "" {
			continue
		}
		if _, _, err := c.SendText(ctx, target, text, ""); err == nil {
			count++
		}
	}
	return count, nil
}

func (c *Client) StarMessage(ctx context.Context, msgID, chatJID string, starred bool) error {
	if err := c.msgStore.UpdateMessageStarred(msgID, starred); err != nil {
		return err
	}
	c.emit("message_starred", map[string]any{"id": msgID, "chatJid": chatJID, "starred": starred})
	return nil
}

// MarkRead sends explicit read receipts ONLY when invoked by the user opening a chat.
func (c *Client) MarkRead(ctx context.Context, chatJID string) error {
	zero := 0
	_, _ = c.msgStore.PatchChatFlags(chatJID, store.ChatFlagPatch{UnreadCount: &zero})
	if !c.waClient.IsConnected() {
		return nil
	}
	jid, err := types.ParseJID(chatJID)
	if err != nil {
		return err
	}
	msgs, _ := c.msgStore.ListMessages(chatJID, 0, 20)
	bySender := map[string][]types.MessageID{}
	for _, m := range msgs {
		if m.FromMe {
			continue
		}
		bySender[m.SenderJID] = append(bySender[m.SenderJID], m.ID)
	}
	now := time.Now()
	for senderStr, ids := range bySender {
		senderJID := types.EmptyJID
		if jid.Server == types.GroupServer && senderStr != "" {
			if parsed, err := types.ParseJID(senderStr); err == nil {
				senderJID = parsed
			}
		}
		_ = c.waClient.MarkRead(ctx, ids, now, jid, senderJID)
	}
	c.emit("chat_updated", map[string]any{"chatJid": chatJID, "unreadCount": 0})
	return nil
}

func (c *Client) SendTyping(ctx context.Context, chatJID string, typing bool) error {
	if !c.waClient.IsConnected() {
		return nil
	}
	jid, err := types.ParseJID(chatJID)
	if err != nil {
		return err
	}
	state := types.ChatPresencePaused
	if typing {
		state = types.ChatPresenceComposing
	}
	return c.waClient.SendChatPresence(ctx, jid, state, types.ChatPresenceMediaText)
}

// DownloadMedia performs lazy on-demand download of an attachment only when requested by the user.
func (c *Client) DownloadMedia(ctx context.Context, msgID string) ([]byte, string, string, error) {
	m, err := c.msgStore.GetMessage(msgID)
	if err != nil || m == nil {
		return nil, "", "", errors.New("message_not_found")
	}
	mime := m.MediaMime
	if mime == "" {
		mime = "application/octet-stream"
	}
	fname := m.MediaFilename
	if fname == "" {
		fname = msgID + ".bin"
	}
	if m.MediaLocalPath != "" {
		if b, err := os.ReadFile(m.MediaLocalPath); err == nil {
			return b, mime, fname, nil
		}
	}
	if m.MediaMetaJSON == "" {
		return nil, "", "", errors.New("no_media_metadata")
	}
	if !c.waClient.IsConnected() {
		return nil, "", "", errors.New("whatsapp_not_connected")
	}
	var meta MediaMeta
	if err := json.Unmarshal([]byte(m.MediaMetaJSON), &meta); err != nil {
		return nil, "", "", err
	}
	encHash, _ := base64.StdEncoding.DecodeString(meta.EncFileHash)
	fileHash, _ := base64.StdEncoding.DecodeString(meta.FileHash)
	mediaKey, _ := base64.StdEncoding.DecodeString(meta.MediaKey)

	var waMediaType whatsmeow.MediaType
	switch meta.MediaType {
	case "image", "sticker":
		waMediaType = whatsmeow.MediaImage
	case "audio":
		waMediaType = whatsmeow.MediaAudio
	case "video":
		waMediaType = whatsmeow.MediaVideo
	default:
		waMediaType = whatsmeow.MediaDocument
	}

	raw, err := c.waClient.DownloadMediaWithPath(ctx, meta.DirectPath, encHash, fileHash, mediaKey, waMediaType, meta.MmsType, false)
	if err != nil {
		return nil, "", "", err
	}

	mediaDir := filepath.Join(c.dataDir, "media")
	_ = os.MkdirAll(mediaDir, 0o755)
	localPath := filepath.Join(mediaDir, msgID+"_"+filepath.Base(fname))
	_ = os.WriteFile(localPath, raw, 0o600)
	_ = c.msgStore.UpdateMessageMediaPath(msgID, localPath)
	return raw, mime, fname, nil
}

// RequestBackfill asks the primary phone device for older messages on-demand when user scrolls up.
func (c *Client) RequestBackfill(ctx context.Context, chatJID string) error {
	if !c.waClient.IsConnected() {
		return errors.New("whatsapp_not_connected")
	}
	msgs, err := c.msgStore.ListMessages(chatJID, 0, 50)
	if err != nil || len(msgs) == 0 {
		return errors.New("no_anchor_message")
	}
	oldest := msgs[0]
	jid, err := types.ParseJID(chatJID)
	if err != nil {
		return err
	}
	info := &types.MessageInfo{
		MessageSource: types.MessageSource{
			Chat:     jid,
			IsFromMe: oldest.FromMe,
		},
		ID:        oldest.ID,
		Timestamp: time.Unix(oldest.Timestamp, 0),
	}
	reqMsg := c.waClient.BuildHistorySyncRequest(info, 50)
	_, err = c.waClient.SendPeerMessage(ctx, reqMsg)
	return err
}

func (c *Client) Close() error {
	if c.waClient != nil {
		c.waClient.Disconnect()
	}
	if c.sessionDB != nil {
		_ = c.sessionDB.Close()
	}
	if c.msgStore != nil {
		_ = c.msgStore.Close()
	}
	return nil
}
