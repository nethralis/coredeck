package wa

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
	_ "modernc.org/sqlite"

	"coredeck.local/wa-bridge/internal/guard"
	"coredeck.local/wa-bridge/internal/importer"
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

// SyncMetadataResult summarizes a metadata sync run across contacts, groups, and pinned chats.
type SyncMetadataResult struct {
	OK              bool `json:"ok"`
	UpdatedContacts int  `json:"updatedContacts"`
	UpdatedGroups   int  `json:"updatedGroups"`
	UpdatedPinned   int  `json:"updatedPinned"`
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
	IsAnimated  bool   `json:"isAnimated,omitempty"`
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
	SendSticker(ctx context.Context, chatJID, stickerID string, data []byte, mimeType string, animated bool, replyToID string) (string, int64, error)
	React(ctx context.Context, msgID, chatJID, emoji string) error
	EditMessage(ctx context.Context, msgID, chatJID, newText string) error
	DeleteMessage(ctx context.Context, msgID, chatJID string, forEveryone bool) error
	ForwardMessage(ctx context.Context, msgID, chatJID string, targetJIDs []string) (int, error)
	StarMessage(ctx context.Context, msgID, chatJID string, starred bool) error
	MarkRead(ctx context.Context, chatJID string) error
	SendTyping(ctx context.Context, chatJID string, typing bool) error
	DownloadMedia(ctx context.Context, msgID string) ([]byte, string, string, error)
	RequestBackfill(ctx context.Context, chatJID string) error
	SyncMetadata(ctx context.Context) (SyncMetadataResult, error)
	GetAvatar(ctx context.Context, jid string) ([]byte, string, error)
	GetStickerFile(ctx context.Context, stickerID string) ([]byte, string, error)
	ImportExport(ctx context.Context, fileName string, data []byte, chatName, chatJID string) (importer.ImportResult, error)
	Close() error
}

// Client wraps go.mau.fi/whatsmeow with pure-Go SQLite session + message store and anti-ban guardrails.
type Client struct {
	dataDir     string
	msgStore    *store.MessageStore
	sessionDB   *sql.DB
	container   *sqlstore.Container
	waClient    *whatsmeow.Client
	limiter     *guard.SendRateLimiter
	avatarCache *AvatarCache
	httpClient  *http.Client

	mu           sync.RWMutex
	pendingQR    string
	lastError    string
	lastAutoSync time.Time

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
		dataDir:     dataDir,
		msgStore:    msgStore,
		sessionDB:   sessionDB,
		container:   container,
		waClient:    waCli,
		limiter:     guard.NewSendRateLimiter(nil),
		avatarCache: NewAvatarCache(filepath.Join(dataDir, "avatars"), 24*time.Hour, 30*time.Minute, nil),
		httpClient:  &http.Client{Timeout: 12 * time.Second},
		subs:        make(map[chan Event]struct{}),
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

// ResolveBestContactName returns the best human-friendly name in strict priority order:
// FullName -> FirstName -> BusinessName -> PushName.
func ResolveBestContactName(info types.ContactInfo) string {
	candidates := []string{
		info.FullName,
		info.FirstName,
		info.BusinessName,
		info.PushName,
	}
	for _, cand := range candidates {
		clean := strings.TrimSpace(cand)
		if clean == "" {
			continue
		}
		lower := strings.ToLower(clean)
		if strings.Contains(lower, "@lid") || strings.Contains(lower, "@s.whatsapp.net") || strings.Contains(lower, "@g.us") {
			continue
		}
		return clean
	}
	return ""
}

// IsAnimatedWebP inspects RIFF/WEBP bytes for the VP8X animation flag or ANIM chunk.
func IsAnimatedWebP(data []byte) bool {
	if len(data) < 16 {
		return false
	}
	if string(data[0:4]) != "RIFF" || string(data[8:12]) != "WEBP" {
		return false
	}
	return bytes.Contains(data[12:], []byte("ANIM"))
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
		// Automatically run metadata sync once shortly after connect (rate-guarded at max 1x per 5 min)
		c.mu.Lock()
		shouldSync := c.lastAutoSync.IsZero() || time.Since(c.lastAutoSync) > 5*time.Minute
		if shouldSync {
			c.lastAutoSync = time.Now()
		}
		c.mu.Unlock()
		if shouldSync {
			time.AfterFunc(2*time.Second, func() {
				ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
				defer cancel()
				_, _ = c.SyncMetadata(ctx)
			})
		}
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
	case *events.Pin:
		if evt.Action != nil {
			pinned := evt.Action.GetPinned()
			ts := evt.Timestamp.Unix()
			if ts <= 0 {
				ts = time.Now().Unix()
			}
			jidStr := evt.JID.String()
			_, _, _ = c.msgStore.UpdateChatMetadata(jidStr, "", "", "", &pinned, &ts, nil, nil)
			c.emit("chat_updated", map[string]any{"chatJid": jidStr, "pinned": pinned, "pinnedAt": ts})
		}
	case *events.Mute:
		if evt.Action != nil {
			muted := evt.Action.GetMuted()
			jidStr := evt.JID.String()
			_, _, _ = c.msgStore.UpdateChatMetadata(jidStr, "", "", "", nil, nil, &muted, nil)
			c.emit("chat_updated", map[string]any{"chatJid": jidStr, "muted": muted})
		}
	case *events.Archive:
		if evt.Action != nil {
			archived := evt.Action.GetArchived()
			jidStr := evt.JID.String()
			_, _, _ = c.msgStore.UpdateChatMetadata(jidStr, "", "", "", nil, nil, nil, &archived)
			c.emit("chat_updated", map[string]any{"chatJid": jidStr, "archived": archived})
		}
	case *events.Contact:
		if evt.Action != nil {
			name := strings.TrimSpace(evt.Action.GetFullName())
			if name == "" {
				name = strings.TrimSpace(evt.Action.GetFirstName())
			}
			if name != "" {
				jidStr := evt.JID.String()
				_, _, _ = c.msgStore.UpdateChatMetadata(jidStr, "", "", name, nil, nil, nil, nil)
				c.emit("chat_updated", map[string]any{"chatJid": jidStr, "displayName": name})
			}
		}
	case *events.ChatPresence:
		c.emit("presence", map[string]any{
			"chatJid": evt.Chat.String(),
			"sender":  evt.Sender.String(),
			"state":   string(evt.State),
			"media":   string(evt.Media),
		})
	}
}

func (c *Client) lookupContactName(ctx context.Context, jids ...types.JID) string {
	if c.waClient == nil || c.waClient.Store == nil || c.waClient.Store.Contacts == nil {
		return ""
	}
	for _, j := range jids {
		if j.IsEmpty() {
			continue
		}
		info, err := c.waClient.Store.Contacts.GetContact(ctx, j)
		if err == nil && info.Found {
			if best := ResolveBestContactName(info); best != "" {
				return best
			}
		}
	}
	return ""
}

func (c *Client) resolveLIDAndPhone(ctx context.Context, parsedJID types.JID, existingLID, existingPhone string) (lidStr, phone string, pnJID types.JID) {
	lidStr = strings.TrimSpace(existingLID)
	phone = strings.TrimSpace(existingPhone)

	switch parsedJID.Server {
	case types.DefaultUserServer:
		phone = parsedJID.User
		pnJID = parsedJID
		if lidStr == "" && c.waClient != nil && c.waClient.Store != nil && c.waClient.Store.LIDs != nil {
			if foundLID, err := c.waClient.Store.LIDs.GetLIDForPN(ctx, parsedJID); err == nil && !foundLID.IsEmpty() {
				lidStr = foundLID.String()
			}
		}
	case types.HiddenUserServer:
		if lidStr == "" {
			lidStr = parsedJID.String()
		}
		if c.waClient != nil && c.waClient.Store != nil && c.waClient.Store.LIDs != nil {
			if foundPN, err := c.waClient.Store.LIDs.GetPNForLID(ctx, parsedJID); err == nil && !foundPN.IsEmpty() {
				pnJID = foundPN
				phone = foundPN.User
			}
		}
	}
	if pnJID.IsEmpty() && phone != "" {
		pnJID = types.NewJID(phone, types.DefaultUserServer)
	}
	return lidStr, phone, pnJID
}

// SyncMetadata resolves real contact names, group names, LID<->PN mappings, and native pinned status
// for every existing chat in wa-messages.db WITHOUT re-pairing.
func (c *Client) SyncMetadata(ctx context.Context) (SyncMetadataResult, error) {
	res := SyncMetadataResult{OK: true}
	chats, err := c.msgStore.ListAllChats()
	if err != nil {
		return res, err
	}

	// 1. Batch-load contacts from whatsmeow local contact store
	contactMap := map[string]types.ContactInfo{}
	if c.waClient != nil && c.waClient.Store != nil && c.waClient.Store.Contacts != nil {
		if allContacts, err := c.waClient.Store.Contacts.GetAllContacts(ctx); err == nil {
			for j, info := range allContacts {
				contactMap[j.String()] = info
			}
		}
	}

	// 2. Batch-load joined groups in a single network call when connected
	groupMap := map[string]string{}
	if c.waClient != nil && c.waClient.IsConnected() {
		if groups, err := c.waClient.GetJoinedGroups(ctx); err == nil {
			for _, g := range groups {
				if g != nil && strings.TrimSpace(g.Name) != "" {
					groupMap[g.JID.String()] = strings.TrimSpace(g.Name)
				}
			}
		}
	}

	fallbackGroupLookups := 0
	for _, ch := range chats {
		parsedJID, err := types.ParseJID(ch.JID)
		if err != nil {
			continue
		}

		// Group chat name resolution
		if ch.IsGroup || parsedJID.Server == types.GroupServer {
			groupName := groupMap[ch.JID]
			if groupName == "" && c.waClient != nil && c.waClient.IsConnected() && fallbackGroupLookups < 10 && store.IsFallbackDisplayName(ch.DisplayName) {
				fallbackGroupLookups++
				if info, err := c.waClient.GetGroupInfo(ctx, parsedJID); err == nil && info != nil {
					groupName = strings.TrimSpace(info.Name)
				}
			}
			var pinnedPtr *bool
			var mutedPtr *bool
			var archivedPtr *bool
			if c.waClient != nil && c.waClient.Store != nil && c.waClient.Store.ChatSettings != nil {
				if cs, err := c.waClient.Store.ChatSettings.GetChatSettings(ctx, parsedJID); err == nil && cs.Found {
					p := cs.Pinned
					m := !cs.MutedUntil.IsZero() && cs.MutedUntil.After(time.Now())
					a := cs.Archived
					pinnedPtr = &p
					mutedPtr = &m
					archivedPtr = &a
				}
			}
			nameChanged, pinChanged, _ := c.msgStore.UpdateChatMetadata(ch.JID, "", "", groupName, pinnedPtr, nil, mutedPtr, archivedPtr)
			if nameChanged {
				res.UpdatedGroups++
			}
			if pinChanged {
				res.UpdatedPinned++
			}
			continue
		}

		// 1:1 Contact chat resolution (LID <-> PN + ContactStore priority + ChatSettings)
		lidStr, phone, pnJID := c.resolveLIDAndPhone(ctx, parsedJID, ch.LID, ch.Phone)

		// If this row is keyed by @lid and we resolved its canonical PN JID, merge alias cleanly!
		targetJID := ch.JID
		if parsedJID.Server == types.HiddenUserServer && !pnJID.IsEmpty() {
			if err := c.msgStore.MergeChatAlias(pnJID.String(), ch.JID, phone); err == nil {
				targetJID = pnJID.String()
			}
		} else if parsedJID.Server == types.DefaultUserServer && lidStr != "" {
			_ = c.msgStore.MergeChatAlias(ch.JID, lidStr, phone)
		}

		// Resolve best contact name: FullName -> FirstName -> BusinessName -> PushName
		bestName := ""
		lookupKeys := []types.JID{parsedJID}
		if !pnJID.IsEmpty() {
			lookupKeys = append(lookupKeys, pnJID)
		}
		if lidStr != "" {
			if lj, err := types.ParseJID(lidStr); err == nil {
				lookupKeys = append(lookupKeys, lj)
			}
		}
		for _, k := range lookupKeys {
			if info, ok := contactMap[k.String()]; ok {
				if n := ResolveBestContactName(info); n != "" {
					bestName = n
					break
				}
			}
		}
		if bestName == "" {
			bestName = c.lookupContactName(ctx, lookupKeys...)
		}
		if bestName == "" && phone != "" {
			bestName = store.FormatPhoneDisplay(phone)
		}

		var pinnedPtr *bool
		var mutedPtr *bool
		var archivedPtr *bool
		if c.waClient != nil && c.waClient.Store != nil && c.waClient.Store.ChatSettings != nil {
			for _, k := range lookupKeys {
				if cs, err := c.waClient.Store.ChatSettings.GetChatSettings(ctx, k); err == nil && cs.Found {
					p := cs.Pinned
					m := !cs.MutedUntil.IsZero() && cs.MutedUntil.After(time.Now())
					a := cs.Archived
					pinnedPtr = &p
					mutedPtr = &m
					archivedPtr = &a
					break
				}
			}
		}

		nameChanged, pinChanged, _ := c.msgStore.UpdateChatMetadata(targetJID, lidStr, phone, bestName, pinnedPtr, nil, mutedPtr, archivedPtr)
		if nameChanged {
			res.UpdatedContacts++
		}
		if pinChanged {
			res.UpdatedPinned++
		}
	}

	c.emit("metadata_synced", res)
	return res, nil
}

// GetAvatar lazily fetches and caches a contact/group profile picture JPEG with 24h disk TTL & 30m negative cache TTL.
func (c *Client) GetAvatar(ctx context.Context, jidStr string) ([]byte, string, error) {
	raw, err := c.avatarCache.Get(ctx, jidStr, func(fetchCtx context.Context, target string) ([]byte, error) {
		if c.waClient == nil || !c.waClient.IsConnected() {
			return nil, ErrAvatarNotFound
		}
		parsed, err := types.ParseJID(target)
		if err != nil {
			return nil, ErrAvatarNotFound
		}

		info, err := c.waClient.GetProfilePictureInfo(fetchCtx, parsed, &whatsmeow.GetProfilePictureParams{Preview: true})
		if (err != nil || info == nil || info.URL == "") && parsed.Server == types.HiddenUserServer {
			// Try resolved PN JID if LID lookup had no picture
			_, _, pnJID := c.resolveLIDAndPhone(fetchCtx, parsed, target, "")
			if !pnJID.IsEmpty() {
				info, err = c.waClient.GetProfilePictureInfo(fetchCtx, pnJID, &whatsmeow.GetProfilePictureParams{Preview: true})
			}
		}
		if err != nil || info == nil || info.URL == "" {
			return nil, ErrAvatarNotFound
		}

		req, err := http.NewRequestWithContext(fetchCtx, http.MethodGet, info.URL, nil)
		if err != nil {
			return nil, err
		}
		resp, err := c.httpClient.Do(req)
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return nil, ErrAvatarNotFound
		}
		data, err := io.ReadAll(io.LimitReader(resp.Body, 5*1024*1024))
		if err != nil || len(data) == 0 {
			return nil, ErrAvatarNotFound
		}
		return data, nil
	})
	if err != nil {
		return nil, "", err
	}
	return raw, "image/jpeg", nil
}

// IngestHistorySync stores INITIAL_BOOTSTRAP / RECENT / ON_DEMAND chats and message metadata into SQLite+FTS5
// strictly WITHOUT eagerly downloading any media blobs (lazy on-demand media download only!).
func (c *Client) IngestHistorySync(data *waHistorySync.HistorySync) {
	if data == nil {
		return
	}
	ctx := context.Background()
	pushNames := map[string]string{}
	for _, p := range data.GetPushnames() {
		if id := strings.TrimSpace(p.GetID()); id != "" && strings.TrimSpace(p.GetPushname()) != "" {
			pushNames[id] = strings.TrimSpace(p.GetPushname())
		}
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
		resolvedLID, resolvedPhone, pnJID := c.resolveLIDAndPhone(ctx, parsedJID, lidStr, phone)
		if resolvedLID != "" {
			lidStr = resolvedLID
		}
		if resolvedPhone != "" {
			phone = resolvedPhone
		}

		isGroup := parsedJID.Server == types.GroupServer
		displayName := strings.TrimSpace(conv.GetName())
		if displayName == "" {
			displayName = strings.TrimSpace(conv.GetDisplayName())
		}
		if !isGroup && (displayName == "" || store.IsFallbackDisplayName(displayName)) {
			if contactName := c.lookupContactName(ctx, parsedJID, pnJID); contactName != "" {
				displayName = contactName
			}
		}
		if displayName == "" || store.IsFallbackDisplayName(displayName) {
			if pn := pushNames[jidStr]; pn != "" {
				displayName = pn
			} else if !pnJID.IsEmpty() && pushNames[pnJID.String()] != "" {
				displayName = pushNames[pnJID.String()]
			}
		}
		displayName = store.SanitizeDisplayName(displayName, phone, jidStr)

		pinnedOrder := int64(conv.GetPinned())
		_ = c.msgStore.UpsertChat(store.Chat{
			JID:           jidStr,
			LID:           lidStr,
			Phone:         phone,
			DisplayName:   displayName,
			IsGroup:       isGroup,
			UnreadCount:   int(conv.GetUnreadCount()),
			Pinned:        pinnedOrder > 0,
			PinnedAt:      pinnedOrder,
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

			// Handle history pin-in-chat event if present
			if pin := wm.GetPinInChat(); pin != nil && pin.GetKey() != nil {
				c.applyWebPinInChat(jidStr, pin)
			}
			if wm.GetMessage() != nil && wm.GetMessage().GetPinInChatMessage() != nil {
				c.applyE2EPinInChat(jidStr, wm.GetMessage().GetPinInChatMessage())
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

func (c *Client) applyWebPinInChat(chatJID string, pin *waWeb.PinInChat) {
	if pin == nil || pin.GetKey() == nil {
		return
	}
	targetID := pin.GetKey().GetID()
	if pin.GetType() == 2 { // UNPIN_FOR_ALL
		_ = c.msgStore.SetPinnedMessage(chatJID, "", "")
		return
	}
	if targetID == "" {
		return
	}
	preview := "Pesan disematkan"
	if target, _ := c.msgStore.GetMessage(targetID); target != nil {
		if target.Body != "" {
			preview = target.Body
		} else if target.Caption != "" {
			preview = target.Caption
		} else {
			preview = "[" + target.MsgType + "]"
		}
	}
	_ = c.msgStore.SetPinnedMessage(chatJID, targetID, preview)
}

func (c *Client) applyE2EPinInChat(chatJID string, pin *waE2E.PinInChatMessage) {
	if pin == nil || pin.GetKey() == nil {
		return
	}
	targetID := pin.GetKey().GetID()
	if pin.GetType() == waE2E.PinInChatMessage_UNPIN_FOR_ALL {
		_ = c.msgStore.SetPinnedMessage(chatJID, "", "")
		c.emit("chat_updated", map[string]any{"chatJid": chatJID, "pinnedMessageId": "", "pinnedMessageText": ""})
		return
	}
	if targetID == "" {
		return
	}
	preview := "Pesan disematkan"
	if target, _ := c.msgStore.GetMessage(targetID); target != nil {
		if target.Body != "" {
			preview = target.Body
		} else if target.Caption != "" {
			preview = target.Caption
		} else {
			preview = "[" + target.MsgType + "]"
		}
	}
	_ = c.msgStore.SetPinnedMessage(chatJID, targetID, preview)
	c.emit("chat_updated", map[string]any{"chatJid": chatJID, "pinnedMessageId": targetID, "pinnedMessageText": preview})
}

func (c *Client) ingestLiveMessage(evt *events.Message) {
	if evt == nil || evt.Message == nil {
		return
	}
	chatJID := evt.Info.Chat.String()

	// Handle PinInChatMessage cleanly
	if pinMsg := evt.Message.GetPinInChatMessage(); pinMsg != nil {
		c.applyE2EPinInChat(chatJID, pinMsg)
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
				c.emit("message_deleted", map[string]any{"id": targetID, "chatJid": chatJID, "forEveryone": true})
			}
			return
		case waE2E.ProtocolMessage_MESSAGE_EDIT:
			if targetID := protoMsg.GetKey().GetID(); targetID != "" && protoMsg.GetEditedMessage() != nil {
				newBody := extractPlainText(protoMsg.GetEditedMessage())
				_ = c.msgStore.UpdateMessageEdit(targetID, newBody, evt.Info.Timestamp.Unix())
				c.emit("message_edited", map[string]any{"id": targetID, "chatJid": chatJID, "body": newBody})
			}
			return
		}
	}

	ctx := context.Background()
	senderJID := evt.Info.Sender.String()
	senderLID := ""
	if evt.Info.Sender.Server == types.HiddenUserServer {
		senderLID = evt.Info.Sender.String()
	} else if !evt.Info.SenderAlt.IsEmpty() && evt.Info.SenderAlt.Server == types.HiddenUserServer {
		senderLID = evt.Info.SenderAlt.String()
	}

	chatLID, phone, pnJID := c.resolveLIDAndPhone(ctx, evt.Info.Chat, "", "")
	if !evt.Info.IsGroup && chatLID == "" && senderLID != "" && !evt.Info.IsFromMe {
		chatLID = senderLID
	}
	// Canonicalize 1:1 chat JID to PN JID when available so LID & PN stay unified
	canonicalChatJID := chatJID
	if !evt.Info.IsGroup && evt.Info.Chat.Server == types.HiddenUserServer && !pnJID.IsEmpty() {
		canonicalChatJID = pnJID.String()
	}

	existingChat, _ := c.msgStore.GetChat(canonicalChatJID)
	displayName := ""
	if evt.Info.IsGroup {
		if existingChat != nil && !store.IsFallbackDisplayName(existingChat.DisplayName) {
			displayName = existingChat.DisplayName
		} else if c.waClient != nil && c.waClient.IsConnected() {
			if gi, err := c.waClient.GetGroupInfo(ctx, evt.Info.Chat); err == nil && gi != nil && strings.TrimSpace(gi.Name) != "" {
				displayName = strings.TrimSpace(gi.Name)
			}
		}
	} else {
		displayName = c.lookupContactName(ctx, evt.Info.Chat, pnJID)
		if displayName == "" && !evt.Info.IsFromMe {
			displayName = strings.TrimSpace(evt.Info.PushName)
		}
	}
	displayName = store.SanitizeDisplayName(displayName, phone, canonicalChatJID)

	unread := 0
	if existingChat != nil {
		unread = existingChat.UnreadCount
	}
	if !evt.Info.IsFromMe {
		unread++
	}
	_ = c.msgStore.UpsertChat(store.Chat{
		JID:           canonicalChatJID,
		LID:           chatLID,
		Phone:         phone,
		DisplayName:   displayName,
		IsGroup:       evt.Info.IsGroup,
		UnreadCount:   unread,
		LastMessageTS: evt.Info.Timestamp.Unix(),
	})

	senderDisplay := strings.TrimSpace(evt.Info.PushName)
	if !evt.Info.IsFromMe {
		if resolved := c.lookupContactName(ctx, evt.Info.Sender, evt.Info.SenderAlt); resolved != "" {
			senderDisplay = resolved
		}
	}

	rec := ExtractMessageRecord(
		evt.Info.ID,
		canonicalChatJID,
		senderJID,
		senderLID,
		senderDisplay,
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
		m.MediaMetaJSON = encodeMediaMeta(img.GetDirectPath(), img.GetFileEncSHA256(), img.GetFileSHA256(), img.GetMediaKey(), "image", "image", false)
	case msg.GetDocumentMessage() != nil:
		doc := msg.GetDocumentMessage()
		m.MsgType = "document"
		m.Caption = doc.GetCaption()
		m.Body = m.Caption
		m.MediaMime = doc.GetMimetype()
		m.MediaFilename = doc.GetFileName()
		m.MediaSize = int64(doc.GetFileLength())
		ctxInfo = doc.GetContextInfo()
		m.MediaMetaJSON = encodeMediaMeta(doc.GetDirectPath(), doc.GetFileEncSHA256(), doc.GetFileSHA256(), doc.GetMediaKey(), "document", "document", false)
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
		m.MediaMetaJSON = encodeMediaMeta(aud.GetDirectPath(), aud.GetFileEncSHA256(), aud.GetFileSHA256(), aud.GetMediaKey(), "audio", "audio", false)
	case msg.GetStickerMessage() != nil:
		st := msg.GetStickerMessage()
		m.MsgType = "sticker"
		m.MediaMime = st.GetMimetype()
		if m.MediaMime == "" {
			m.MediaMime = "image/webp"
		}
		m.MediaFilename = id + ".webp"
		m.MediaSize = int64(st.GetFileLength())
		ctxInfo = st.GetContextInfo()
		m.MediaMetaJSON = encodeMediaMeta(st.GetDirectPath(), st.GetFileEncSHA256(), st.GetFileSHA256(), st.GetMediaKey(), "sticker", "image", st.GetIsAnimated())
	case msg.GetVideoMessage() != nil:
		vid := msg.GetVideoMessage()
		m.MsgType = "video"
		m.Caption = vid.GetCaption()
		m.Body = m.Caption
		m.MediaMime = vid.GetMimetype()
		m.MediaSize = int64(vid.GetFileLength())
		m.MediaDurationSec = int(vid.GetSeconds())
		ctxInfo = vid.GetContextInfo()
		m.MediaMetaJSON = encodeMediaMeta(vid.GetDirectPath(), vid.GetFileEncSHA256(), vid.GetFileSHA256(), vid.GetMediaKey(), "video", "video", false)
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

func encodeMediaMeta(directPath string, encHash, fileHash, mediaKey []byte, mediaType, mmsType string, isAnimated bool) string {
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
		IsAnimated:  isAnimated,
	}
	b, _ := json.Marshal(meta)
	return string(b)
}

func (c *Client) cacheStickerBytes(raw []byte, mimeType string, animated bool) (*store.Sticker, string) {
	if len(raw) == 0 {
		return nil, ""
	}
	if strings.TrimSpace(mimeType) == "" {
		mimeType = "image/webp"
	}
	sum := sha256.Sum256(raw)
	sumHex := hex.EncodeToString(sum[:])
	isAnim := animated || IsAnimatedWebP(raw)

	stickerDir := filepath.Join(c.dataDir, "stickers")
	_ = os.MkdirAll(stickerDir, 0o755)
	filePath := filepath.Join(stickerDir, sumHex+".webp")
	if _, err := os.Stat(filePath); err != nil {
		_ = os.WriteFile(filePath, raw, 0o600)
	}
	st, err := c.msgStore.UpsertSticker(store.Sticker{
		SHA256:     sumHex,
		MimeType:   mimeType,
		Animated:   isAnim,
		FilePath:   filePath,
		LastUsedTS: time.Now().Unix(),
	})
	if err != nil {
		return nil, filePath
	}
	return st, filePath
}

func (c *Client) GetStickerFile(ctx context.Context, stickerID string) ([]byte, string, error) {
	st, err := c.msgStore.GetSticker(stickerID)
	if err != nil || st == nil {
		return nil, "", errors.New("sticker_not_found")
	}
	if strings.TrimSpace(st.FilePath) == "" {
		return nil, "", errors.New("sticker_file_missing")
	}
	raw, err := os.ReadFile(st.FilePath)
	if err != nil {
		return nil, "", errors.New("sticker_file_missing")
	}
	mime := st.MimeType
	if mime == "" {
		mime = "image/webp"
	}
	return raw, mime, nil
}

func (c *Client) SendSticker(ctx context.Context, chatJID, stickerID string, data []byte, mimeType string, animated bool, replyToID string) (string, int64, error) {
	if !c.waClient.IsConnected() {
		return "", 0, errors.New("whatsapp_not_connected")
	}
	jid, err := types.ParseJID(chatJID)
	if err != nil {
		return "", 0, fmt.Errorf("invalid jid: %w", err)
	}

	if len(data) == 0 && strings.TrimSpace(stickerID) != "" {
		st, err := c.msgStore.GetSticker(stickerID)
		if err != nil || st == nil {
			return "", 0, errors.New("sticker_not_found")
		}
		raw, err := os.ReadFile(st.FilePath)
		if err != nil || len(raw) == 0 {
			return "", 0, errors.New("sticker_file_missing")
		}
		data = raw
		if mimeType == "" {
			mimeType = st.MimeType
		}
		animated = animated || st.Animated
	}
	if len(data) == 0 {
		return "", 0, errors.New("empty_sticker_data")
	}
	if strings.TrimSpace(mimeType) == "" {
		mimeType = "image/webp"
	}
	isAnim := animated || IsAnimatedWebP(data)

	up, err := c.waClient.Upload(ctx, data, whatsmeow.MediaImage)
	if err != nil {
		return "", 0, fmt.Errorf("upload sticker: %w", err)
	}

	var ctxInfo *waE2E.ContextInfo
	if replyToID != "" {
		ctxInfo = &waE2E.ContextInfo{StanzaID: proto.String(replyToID)}
	}
	waMsg := &waE2E.Message{
		StickerMessage: &waE2E.StickerMessage{
			Mimetype:      proto.String(mimeType),
			IsAnimated:    proto.Bool(isAnim),
			URL:           &up.URL,
			DirectPath:    &up.DirectPath,
			MediaKey:      up.MediaKey,
			FileEncSHA256: up.FileEncSHA256,
			FileSHA256:    up.FileSHA256,
			FileLength:    &up.FileLength,
			ContextInfo:   ctxInfo,
		},
	}

	resp, err := c.waClient.SendMessage(ctx, jid, waMsg)
	if err != nil {
		return "", 0, err
	}
	ts := resp.Timestamp.Unix()
	stk, stickerPath := c.cacheStickerBytes(data, mimeType, isAnim)
	resolvedStickerID := stickerID
	if stk != nil {
		resolvedStickerID = stk.ID
	}

	rec := store.Message{
		ID:             resp.ID,
		ChatJID:        chatJID,
		SenderJID:      c.Status().JID,
		SenderLID:      c.Status().LID,
		FromMe:         true,
		Timestamp:      ts,
		MsgType:        "sticker",
		QuotedID:       replyToID,
		MediaMime:      mimeType,
		MediaFilename:  resp.ID + ".webp",
		MediaSize:      int64(len(data)),
		MediaLocalPath: stickerPath,
		StickerID:      resolvedStickerID,
		Status:         "sent",
		Reactions:      map[string]string{},
	}
	_ = c.msgStore.UpsertMessage(rec)
	c.emit("message", rec)
	return resp.ID, ts, nil
}

func (c *Client) ImportExport(ctx context.Context, fileName string, data []byte, chatName, chatJID string) (importer.ImportResult, error) {
	res, err := importer.ImportBytes(c.msgStore, fileName, data, chatName, chatJID)
	if err == nil {
		c.emit("history_synced", map[string]any{
			"syncType": "LOCAL_EXPORT_IMPORT",
			"chatJid":  res.ChatJID,
			"count":    res.ImportedCount,
		})
	}
	return res, err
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
	if strings.EqualFold(mediaType, "sticker") {
		return c.SendSticker(ctx, chatJID, "", data, mimeType, IsAnimatedWebP(data), quotedID)
	}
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
// Stickers are also automatically cached in `<dataDir>/stickers/` and registered as recent stickers.
func (c *Client) DownloadMedia(ctx context.Context, msgID string) ([]byte, string, string, error) {
	m, err := c.msgStore.GetMessage(msgID)
	if err != nil || m == nil {
		return nil, "", "", errors.New("message_not_found")
	}
	mime := m.MediaMime
	if mime == "" {
		if m.MsgType == "sticker" {
			mime = "image/webp"
		} else {
			mime = "application/octet-stream"
		}
	}
	fname := m.MediaFilename
	if fname == "" {
		if m.MsgType == "sticker" {
			fname = msgID + ".webp"
		} else {
			fname = msgID + ".bin"
		}
	}
	if m.MediaLocalPath != "" {
		if b, err := os.ReadFile(m.MediaLocalPath); err == nil {
			if m.MsgType == "sticker" {
				if stk, stkPath := c.cacheStickerBytes(b, mime, IsAnimatedWebP(b)); stk != nil && m.StickerID != stk.ID {
					_ = c.msgStore.UpdateMessageSticker(msgID, stkPath, stk.ID)
				}
			}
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

	if m.MsgType == "sticker" || strings.EqualFold(mime, "image/webp") {
		stk, stickerPath := c.cacheStickerBytes(raw, mime, meta.IsAnimated || IsAnimatedWebP(raw))
		stkID := ""
		if stk != nil {
			stkID = stk.ID
		}
		_ = c.msgStore.UpdateMessageSticker(msgID, stickerPath, stkID)
		return raw, mime, fname, nil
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
