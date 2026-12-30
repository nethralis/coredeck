package store

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"

	_ "modernc.org/sqlite"
)

// Chat represents a LID-first WhatsApp conversation stored in wa-messages.db.
type Chat struct {
	JID                string `json:"jid"`
	LID                string `json:"lid"`
	Phone              string `json:"phone"`
	DisplayName        string `json:"displayName"`
	IsGroup            bool   `json:"isGroup"`
	UnreadCount        int    `json:"unreadCount"`
	Pinned             bool   `json:"pinned"`
	PinnedAt           int64  `json:"pinnedAt"`
	Muted              bool   `json:"muted"`
	Archived           bool   `json:"archived"`
	ExcludeFromNara    bool   `json:"excludeFromNara"`
	LastMessageTS      int64  `json:"lastMessageTs"`
	LastMessagePreview string `json:"lastMessagePreview"`
	PinnedMessageID    string `json:"pinnedMessageId"`
	PinnedMessageText  string `json:"pinnedMessageText"`
	UpdatedAt          int64  `json:"updatedAt"`
}

// PinnedMessage is the compact pinned message payload attached to chat message listings.
type PinnedMessage struct {
	ID   string `json:"id"`
	Text string `json:"text"`
}

// Sticker represents a cached local WebP sticker (recent or favorite) in wa-messages.db.
type Sticker struct {
	ID         string `json:"id"`
	SHA256     string `json:"sha256"`
	MimeType   string `json:"mimeType"`
	Animated   bool   `json:"animated"`
	Favorite   bool   `json:"favorite"`
	FilePath   string `json:"-"`
	LastUsedTS int64  `json:"lastUsedTs"`
}

// Message represents a WhatsApp message with lazy media metadata (media_local_path empty until downloaded).
type Message struct {
	ID                 string            `json:"id"`
	ChatJID            string            `json:"chatJid"`
	SenderJID          string            `json:"senderJid"`
	SenderLID          string            `json:"senderLid"`
	SenderName         string            `json:"senderName"`
	FromMe             bool              `json:"fromMe"`
	Timestamp          int64             `json:"timestamp"`
	MsgType            string            `json:"msgType"` // text, image, document, sticker, audio, ptt, video
	Body               string            `json:"body"`
	Caption            string            `json:"caption"`
	QuotedID           string            `json:"quotedId"`
	QuotedBody         string            `json:"quotedBody"`
	QuotedSender       string            `json:"quotedSender"`
	MediaMime          string            `json:"mediaMime"`
	MediaFilename      string            `json:"mediaFilename"`
	MediaSize          int64             `json:"mediaSize"`
	MediaDurationSec   int               `json:"mediaDurationSec"`
	MediaLocalPath     string            `json:"mediaLocalPath"`
	MediaMetaJSON      string            `json:"mediaMetaJson,omitempty"`
	StickerID          string            `json:"stickerId,omitempty"`
	Status             string            `json:"status"` // pending, sent, delivered, read
	Starred            bool              `json:"starred"`
	Edited             bool              `json:"edited"`
	EditedAt           int64             `json:"editedAt"`
	DeletedForEveryone bool              `json:"deletedForEveryone"`
	DeletedForMe       bool              `json:"deletedForMe"`
	Reactions          map[string]string `json:"reactions"` // senderJID -> emoji
}

// SearchResult combines FTS5 matching chats and message hits.
type SearchResult struct {
	Query    string    `json:"query"`
	Chats    []Chat    `json:"chats"`
	Messages []Message `json:"messages"`
}

// MessageStore wraps pure-Go SQLite (modernc.org/sqlite) with WAL mode and FTS5.
type MessageStore struct {
	db     *sql.DB
	dbPath string
}

// Open creates/opens wa-messages.db in WAL mode with FTS5 virtual table and LID-first schema.
func Open(dbPath string) (*MessageStore, error) {
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o755); err != nil {
		return nil, fmt.Errorf("create db dir: %w", err)
	}
	dsn := fmt.Sprintf("file:%s?_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(ON)", filepath.ToSlash(dbPath))
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	ms := &MessageStore{db: db, dbPath: dbPath}
	if err := ms.initSchema(); err != nil {
		_ = db.Close()
		return nil, err
	}
	return ms, nil
}

func (s *MessageStore) Close() error {
	if s == nil || s.db == nil {
		return nil
	}
	return s.db.Close()
}

func (s *MessageStore) DBPath() string { return s.dbPath }

// JournalMode returns the active SQLite journal_mode pragma (expected "wal").
func (s *MessageStore) JournalMode() (string, error) {
	var mode string
	err := s.db.QueryRow(`PRAGMA journal_mode;`).Scan(&mode)
	return strings.ToLower(strings.TrimSpace(mode)), err
}

func (s *MessageStore) initSchema() error {
	schema := `
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;

CREATE TABLE IF NOT EXISTS chats (
    jid TEXT PRIMARY KEY,
    lid TEXT NOT NULL DEFAULT '',
    phone TEXT NOT NULL DEFAULT '',
    display_name TEXT NOT NULL DEFAULT '',
    is_group INTEGER NOT NULL DEFAULT 0,
    unread_count INTEGER NOT NULL DEFAULT 0,
    pinned INTEGER NOT NULL DEFAULT 0,
    pinned_at INTEGER NOT NULL DEFAULT 0,
    muted INTEGER NOT NULL DEFAULT 0,
    archived INTEGER NOT NULL DEFAULT 0,
    exclude_from_nara INTEGER NOT NULL DEFAULT 0,
    last_message_ts INTEGER NOT NULL DEFAULT 0,
    last_message_preview TEXT NOT NULL DEFAULT '',
    pinned_message_id TEXT NOT NULL DEFAULT '',
    pinned_message_text TEXT NOT NULL DEFAULT '',
    updated_at INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_chats_lid ON chats(lid);
CREATE INDEX IF NOT EXISTS idx_chats_phone ON chats(phone);
CREATE INDEX IF NOT EXISTS idx_chats_sort ON chats(archived, pinned DESC, last_message_ts DESC);

CREATE TABLE IF NOT EXISTS messages (
    rowid INTEGER PRIMARY KEY AUTOINCREMENT,
    id TEXT NOT NULL UNIQUE,
    chat_jid TEXT NOT NULL,
    sender_jid TEXT NOT NULL DEFAULT '',
    sender_lid TEXT NOT NULL DEFAULT '',
    sender_name TEXT NOT NULL DEFAULT '',
    from_me INTEGER NOT NULL DEFAULT 0,
    timestamp INTEGER NOT NULL DEFAULT 0,
    msg_type TEXT NOT NULL DEFAULT 'text',
    body TEXT NOT NULL DEFAULT '',
    caption TEXT NOT NULL DEFAULT '',
    quoted_id TEXT NOT NULL DEFAULT '',
    quoted_body TEXT NOT NULL DEFAULT '',
    quoted_sender TEXT NOT NULL DEFAULT '',
    media_mime TEXT NOT NULL DEFAULT '',
    media_filename TEXT NOT NULL DEFAULT '',
    media_size INTEGER NOT NULL DEFAULT 0,
    media_duration_sec INTEGER NOT NULL DEFAULT 0,
    media_local_path TEXT NOT NULL DEFAULT '',
    media_meta_json TEXT NOT NULL DEFAULT '',
    sticker_id TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'sent',
    starred INTEGER NOT NULL DEFAULT 0,
    edited INTEGER NOT NULL DEFAULT 0,
    edited_at INTEGER NOT NULL DEFAULT 0,
    deleted_for_everyone INTEGER NOT NULL DEFAULT 0,
    deleted_for_me INTEGER NOT NULL DEFAULT 0,
    reactions_json TEXT NOT NULL DEFAULT '{}'
);

CREATE INDEX IF NOT EXISTS idx_messages_chat_ts ON messages(chat_jid, timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_messages_id ON messages(id);

CREATE TABLE IF NOT EXISTS stickers (
    id TEXT PRIMARY KEY,
    sha256 TEXT NOT NULL UNIQUE,
    mime_type TEXT NOT NULL DEFAULT 'image/webp',
    animated INTEGER NOT NULL DEFAULT 0,
    favorite INTEGER NOT NULL DEFAULT 0,
    file_path TEXT NOT NULL DEFAULT '',
    last_used_ts INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_stickers_fav_used ON stickers(favorite DESC, last_used_ts DESC);

CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
    body,
    caption,
    sender_name,
    chat_jid UNINDEXED,
    content='messages',
    content_rowid='rowid'
);

CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
    INSERT INTO messages_fts(rowid, body, caption, sender_name, chat_jid)
    VALUES (new.rowid, new.body, new.caption, new.sender_name, new.chat_jid);
END;

CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
    INSERT INTO messages_fts(messages_fts, rowid, body, caption, sender_name, chat_jid)
    VALUES('delete', old.rowid, old.body, old.caption, old.sender_name, old.chat_jid);
END;

CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE ON messages BEGIN
    INSERT INTO messages_fts(messages_fts, rowid, body, caption, sender_name, chat_jid)
    VALUES('delete', old.rowid, old.body, old.caption, old.sender_name, old.chat_jid);
    INSERT INTO messages_fts(rowid, body, caption, sender_name, chat_jid)
    VALUES (new.rowid, new.body, new.caption, new.sender_name, new.chat_jid);
END;
`
	if _, err := s.db.Exec(schema); err != nil {
		return err
	}

	// Idempotent schema migrations for existing v0.23.0 databases
	migrations := []string{
		`ALTER TABLE chats ADD COLUMN pinned_at INTEGER NOT NULL DEFAULT 0`,
		`ALTER TABLE chats ADD COLUMN pinned_message_id TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE chats ADD COLUMN pinned_message_text TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE messages ADD COLUMN sticker_id TEXT NOT NULL DEFAULT ''`,
	}
	for _, stmt := range migrations {
		if _, err := s.db.Exec(stmt); err != nil && !strings.Contains(strings.ToLower(err.Error()), "duplicate column") {
			return fmt.Errorf("migration %q: %w", stmt, err)
		}
	}
	_, err := s.db.Exec(`CREATE INDEX IF NOT EXISTS idx_chats_sort_v2 ON chats(archived, pinned DESC, pinned_at DESC, last_message_ts DESC)`)
	return err
}

func boolToInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

// IsFallbackDisplayName returns true when a display name is empty, a raw JID/LID, or just a phone number/digits.
func IsFallbackDisplayName(name string) bool {
	s := strings.TrimSpace(name)
	if s == "" {
		return true
	}
	lower := strings.ToLower(s)
	if strings.Contains(lower, "@lid") ||
		strings.Contains(lower, "@s.whatsapp.net") ||
		strings.Contains(lower, "@g.us") ||
		strings.Contains(lower, "@broadcast") ||
		strings.Contains(lower, "@newsletter") {
		return true
	}
	hasDigit := false
	for _, r := range s {
		if unicode.IsDigit(r) {
			hasDigit = true
			continue
		}
		if r == '+' || r == '-' || r == ' ' || r == '(' || r == ')' || r == '.' {
			continue
		}
		return false
	}
	return hasDigit
}

// FormatPhoneDisplay formats a raw phone digit string into a clean human-readable number (e.g., "+62 812-3456-7890").
func FormatPhoneDisplay(phone string) string {
	var digits strings.Builder
	for _, r := range phone {
		if r >= '0' && r <= '9' {
			digits.WriteRune(r)
		}
	}
	d := digits.String()
	if d == "" {
		return ""
	}
	// Indonesian format: +62 812-3456-7890
	if strings.HasPrefix(d, "62") && len(d) >= 10 {
		rest := d[2:]
		switch {
		case len(rest) >= 11:
			return fmt.Sprintf("+62 %s-%s-%s", rest[:3], rest[3:7], rest[7:])
		case len(rest) >= 8:
			return fmt.Sprintf("+62 %s-%s-%s", rest[:3], rest[3:7], rest[7:])
		default:
			return "+62 " + rest
		}
	}
	// US/CA format: +1 415-555-2671
	if strings.HasPrefix(d, "1") && len(d) == 11 {
		return fmt.Sprintf("+1 %s-%s-%s", d[1:4], d[4:7], d[7:])
	}
	if len(d) > 6 {
		return "+" + d[:2] + " " + d[2:]
	}
	return "+" + d
}

// SanitizeDisplayName guarantees a human-friendly display name and NEVER returns raw @lid or @s.whatsapp.net.
func SanitizeDisplayName(candidate, phone, fallbackJID string) string {
	clean := strings.TrimSpace(candidate)
	if clean != "" && !strings.Contains(strings.ToLower(clean), "@lid") &&
		!strings.Contains(strings.ToLower(clean), "@s.whatsapp.net") &&
		!strings.Contains(strings.ToLower(clean), "@g.us") {
		// If candidate is raw unformatted digits like "6281234567890", format nicely
		if IsFallbackDisplayName(clean) && !strings.Contains(clean, " ") && !strings.Contains(clean, "-") {
			if formatted := FormatPhoneDisplay(clean); formatted != "" {
				return formatted
			}
		}
		return clean
	}
	if formatted := FormatPhoneDisplay(phone); formatted != "" {
		return formatted
	}
	// Strip any @server suffix from fallback JID
	user := strings.TrimSpace(fallbackJID)
	if at := strings.Index(user, "@"); at > 0 {
		server := strings.ToLower(user[at+1:])
		user = user[:at]
		if server == "s.whatsapp.net" {
			if formatted := FormatPhoneDisplay(user); formatted != "" {
				return formatted
			}
		}
		if server == "g.us" {
			return "Grup WhatsApp"
		}
	}
	if user != "" {
		// Never expose raw @lid; if it looks like a phone (<=13 digits), format as phone, otherwise clean contact label
		if len(user) <= 13 && IsFallbackDisplayName(user) {
			if formatted := FormatPhoneDisplay(user); formatted != "" {
				return formatted
			}
		}
		return "Kontak " + user[max(0, len(user)-4):]
	}
	return "WhatsApp Chat"
}

func max(a, b int) int {
	if a > b {
		return a
	}
	return b
}

func shouldReplaceDisplayName(existing, incoming string) bool {
	in := strings.TrimSpace(incoming)
	if in == "" {
		return false
	}
	ex := strings.TrimSpace(existing)
	if ex == "" {
		return true
	}
	exFallback := IsFallbackDisplayName(ex)
	inFallback := IsFallbackDisplayName(in)
	if exFallback && !inFallback {
		return true
	}
	if !exFallback && inFallback {
		return false
	}
	// Both are real names or both are fallbacks: prefer non-raw JID over raw JID, or newer real name
	if strings.Contains(ex, "@") && !strings.Contains(in, "@") {
		return true
	}
	if !exFallback && !inFallback {
		return true
	}
	return !strings.Contains(in, "@")
}

const chatSelectCols = `
jid, lid, phone, display_name, is_group, unread_count,
pinned, pinned_at, muted, archived, exclude_from_nara,
last_message_ts, last_message_preview, pinned_message_id, pinned_message_text, updated_at`

func (s *MessageStore) UpsertChat(c Chat) error {
	if strings.TrimSpace(c.JID) == "" {
		return errors.New("chat jid is required")
	}
	now := time.Now().Unix()
	if c.UpdatedAt == 0 {
		c.UpdatedAt = now
	}
	if c.Pinned && c.PinnedAt == 0 {
		c.PinnedAt = now
	}
	c.DisplayName = SanitizeDisplayName(c.DisplayName, c.Phone, c.JID)

	existing, _ := s.GetChatExact(c.JID)
	finalName := c.DisplayName
	if existing != nil && !shouldReplaceDisplayName(existing.DisplayName, c.DisplayName) {
		finalName = existing.DisplayName
	}

	pinned := c.Pinned
	pinnedAt := c.PinnedAt
	if existing != nil && !c.Pinned && existing.Pinned {
		// UpsertChat from live message shouldn't accidentally clear existing pin state
		pinned = existing.Pinned
		pinnedAt = existing.PinnedAt
	} else if existing != nil && c.Pinned && pinnedAt == 0 && existing.PinnedAt > 0 {
		pinnedAt = existing.PinnedAt
	}

	_, err := s.db.Exec(`
INSERT INTO chats (
    jid, lid, phone, display_name, is_group, unread_count,
    pinned, pinned_at, muted, archived, exclude_from_nara,
    last_message_ts, last_message_preview, pinned_message_id, pinned_message_text, updated_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(jid) DO UPDATE SET
    lid = CASE WHEN excluded.lid <> '' THEN excluded.lid ELSE chats.lid END,
    phone = CASE WHEN excluded.phone <> '' THEN excluded.phone ELSE chats.phone END,
    display_name = excluded.display_name,
    is_group = CASE WHEN excluded.is_group = 1 THEN 1 ELSE chats.is_group END,
    unread_count = CASE WHEN excluded.unread_count >= 0 THEN excluded.unread_count ELSE chats.unread_count END,
    pinned = excluded.pinned,
    pinned_at = excluded.pinned_at,
    muted = CASE WHEN excluded.muted = 1 THEN 1 ELSE chats.muted END,
    archived = CASE WHEN excluded.archived = 1 THEN 1 ELSE chats.archived END,
    last_message_ts = CASE WHEN excluded.last_message_ts > chats.last_message_ts THEN excluded.last_message_ts ELSE chats.last_message_ts END,
    last_message_preview = CASE WHEN excluded.last_message_ts >= chats.last_message_ts AND excluded.last_message_preview <> '' THEN excluded.last_message_preview ELSE chats.last_message_preview END,
    pinned_message_id = CASE WHEN excluded.pinned_message_id <> '' THEN excluded.pinned_message_id ELSE chats.pinned_message_id END,
    pinned_message_text = CASE WHEN excluded.pinned_message_text <> '' THEN excluded.pinned_message_text ELSE chats.pinned_message_text END,
    updated_at = excluded.updated_at
`,
		c.JID, c.LID, c.Phone, finalName, boolToInt(c.IsGroup), c.UnreadCount,
		boolToInt(pinned), pinnedAt, boolToInt(c.Muted), boolToInt(c.Archived), boolToInt(c.ExcludeFromNara),
		c.LastMessageTS, c.LastMessagePreview, c.PinnedMessageID, c.PinnedMessageText, c.UpdatedAt,
	)
	return err
}

// GetChatExact looks up a chat strictly by primary key jid.
func (s *MessageStore) GetChatExact(jid string) (*Chat, error) {
	row := s.db.QueryRow(`SELECT `+chatSelectCols+` FROM chats WHERE jid = ?`, jid)
	c, err := scanChat(row)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return c, err
}

// GetChat looks up a chat by jid, falling back to lid if not found by primary jid.
func (s *MessageStore) GetChat(jidOrLid string) (*Chat, error) {
	c, err := s.GetChatExact(jidOrLid)
	if err != nil || c != nil {
		return c, err
	}
	row := s.db.QueryRow(`SELECT `+chatSelectCols+` FROM chats WHERE lid = ? LIMIT 1`, jidOrLid)
	c, err = scanChat(row)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return c, err
}

// FindChatByDisplayName returns an existing chat matching display_name case-insensitively.
func (s *MessageStore) FindChatByDisplayName(name string) (*Chat, error) {
	clean := strings.TrimSpace(name)
	if clean == "" {
		return nil, nil
	}
	row := s.db.QueryRow(`SELECT `+chatSelectCols+` FROM chats WHERE LOWER(display_name) = LOWER(?) LIMIT 1`, clean)
	c, err := scanChat(row)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return c, err
}

// ListAllChats returns every chat in wa-messages.db (including archived) for metadata sync.
func (s *MessageStore) ListAllChats() ([]Chat, error) {
	rows, err := s.db.Query(`SELECT ` + chatSelectCols + ` FROM chats ORDER BY pinned DESC, pinned_at DESC, last_message_ts DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]Chat, 0)
	for rows.Next() {
		c, err := scanChat(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *c)
	}
	return out, rows.Err()
}

// ResolveChatAliases returns all distinct JID/LID aliases linked to a conversation plus the primary Chat row if present.
func (s *MessageStore) ResolveChatAliases(chatJID string) ([]string, *Chat, error) {
	seen := make(map[string]struct{})
	add := func(v string) {
		v = strings.TrimSpace(v)
		if v != "" {
			seen[v] = struct{}{}
		}
	}
	add(chatJID)

	var primary *Chat
	rows, err := s.db.Query(`SELECT `+chatSelectCols+` FROM chats WHERE jid = ? OR lid = ?`, chatJID, chatJID)
	if err != nil {
		return []string{chatJID}, nil, err
	}
	var phones []string
	for rows.Next() {
		c, err := scanChat(rows)
		if err != nil {
			continue
		}
		if primary == nil || c.JID == chatJID {
			cp := *c
			primary = &cp
		}
		add(c.JID)
		add(c.LID)
		if !c.IsGroup && c.Phone != "" {
			phones = append(phones, c.Phone)
		}
	}
	_ = rows.Close()

	// Also find any sibling row sharing the same LID or non-group phone
	for _, p := range phones {
		prows, err := s.db.Query(`SELECT jid, lid FROM chats WHERE is_group = 0 AND phone = ?`, p)
		if err == nil {
			for prows.Next() {
				var j, l string
				if prows.Scan(&j, &l) == nil {
					add(j)
					add(l)
				}
			}
			_ = prows.Close()
		}
	}
	// Expand 1 hop by LID/JID cross-reference
	snapshot := make([]string, 0, len(seen))
	for k := range seen {
		snapshot = append(snapshot, k)
	}
	for _, alias := range snapshot {
		arows, err := s.db.Query(`SELECT jid, lid FROM chats WHERE jid = ? OR lid = ?`, alias, alias)
		if err == nil {
			for arows.Next() {
				var j, l string
				if arows.Scan(&j, &l) == nil {
					add(j)
					add(l)
				}
			}
			_ = arows.Close()
		}
	}

	out := make([]string, 0, len(seen))
	for k := range seen {
		out = append(out, k)
	}
	return out, primary, nil
}

// MergeChatAlias links an alias JID (typically @lid) into a canonical primary chat row (typically @s.whatsapp.net)
// and repoints any messages stored under aliasJID so chat lists don't show duplicates and history is unified.
func (s *MessageStore) MergeChatAlias(primaryJID, aliasJID, phone string) error {
	primaryJID = strings.TrimSpace(primaryJID)
	aliasJID = strings.TrimSpace(aliasJID)
	if primaryJID == "" || aliasJID == "" || primaryJID == aliasJID {
		return nil
	}
	primary, err := s.GetChatExact(primaryJID)
	if err != nil {
		return err
	}
	alias, err := s.GetChatExact(aliasJID)
	if err != nil {
		return err
	}
	if alias == nil {
		if primary != nil {
			_, err = s.db.Exec(`UPDATE chats SET lid = CASE WHEN lid = '' THEN ? ELSE lid END, phone = CASE WHEN phone = '' THEN ? ELSE phone END, updated_at = ? WHERE jid = ?`,
				aliasJID, phone, time.Now().Unix(), primaryJID)
		}
		return err
	}
	if primary == nil {
		// Promote alias row into primaryJID while preserving lid = aliasJID
		merged := *alias
		merged.JID = primaryJID
		if strings.HasSuffix(aliasJID, "@lid") {
			merged.LID = aliasJID
		}
		if phone != "" {
			merged.Phone = phone
		}
		merged.DisplayName = SanitizeDisplayName(merged.DisplayName, merged.Phone, primaryJID)
		if err := s.UpsertChat(merged); err != nil {
			return err
		}
		_, _ = s.db.Exec(`UPDATE messages SET chat_jid = ? WHERE chat_jid = ?`, primaryJID, aliasJID)
		_, _ = s.db.Exec(`DELETE FROM chats WHERE jid = ?`, aliasJID)
		return nil
	}

	// Both exist: merge best metadata into primary, repoint messages, delete duplicate alias row
	mergedName := primary.DisplayName
	if shouldReplaceDisplayName(mergedName, alias.DisplayName) {
		mergedName = alias.DisplayName
	}
	mergedLID := primary.LID
	if mergedLID == "" {
		if alias.LID != "" {
			mergedLID = alias.LID
		} else if strings.HasSuffix(aliasJID, "@lid") {
			mergedLID = aliasJID
		}
	}
	mergedPhone := primary.Phone
	if mergedPhone == "" {
		if phone != "" {
			mergedPhone = phone
		} else {
			mergedPhone = alias.Phone
		}
	}
	mergedPinned := primary.Pinned || alias.Pinned
	mergedPinnedAt := primary.PinnedAt
	if alias.PinnedAt > mergedPinnedAt {
		mergedPinnedAt = alias.PinnedAt
	}
	mergedMuted := primary.Muted || alias.Muted
	mergedExclude := primary.ExcludeFromNara || alias.ExcludeFromNara
	mergedUnread := primary.UnreadCount
	if alias.UnreadCount > mergedUnread {
		mergedUnread = alias.UnreadCount
	}
	mergedLastTS := primary.LastMessageTS
	mergedPreview := primary.LastMessagePreview
	if alias.LastMessageTS > mergedLastTS {
		mergedLastTS = alias.LastMessageTS
		mergedPreview = alias.LastMessagePreview
	}
	mergedPinMsgID := primary.PinnedMessageID
	mergedPinMsgText := primary.PinnedMessageText
	if mergedPinMsgID == "" && alias.PinnedMessageID != "" {
		mergedPinMsgID = alias.PinnedMessageID
		mergedPinMsgText = alias.PinnedMessageText
	}

	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.Exec(`
UPDATE chats SET
    lid = ?, phone = ?, display_name = ?, unread_count = ?,
    pinned = ?, pinned_at = ?, muted = ?, exclude_from_nara = ?,
    last_message_ts = ?, last_message_preview = ?,
    pinned_message_id = ?, pinned_message_text = ?, updated_at = ?
WHERE jid = ?`,
		mergedLID, mergedPhone, mergedName, mergedUnread,
		boolToInt(mergedPinned), mergedPinnedAt, boolToInt(mergedMuted), boolToInt(mergedExclude),
		mergedLastTS, mergedPreview, mergedPinMsgID, mergedPinMsgText, time.Now().Unix(), primaryJID,
	); err != nil {
		return err
	}
	if _, err := tx.Exec(`UPDATE messages SET chat_jid = ? WHERE chat_jid = ?`, primaryJID, aliasJID); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM chats WHERE jid = ?`, aliasJID); err != nil {
		return err
	}
	return tx.Commit()
}

// UpdateChatMetadata updates contact/group name, lid, phone, and optional pin/mute/archive fields on an existing chat.
func (s *MessageStore) UpdateChatMetadata(jid, lid, phone, displayName string, pinned *bool, pinnedAt *int64, muted *bool, archived *bool) (nameChanged, pinChanged bool, err error) {
	existing, err := s.GetChatExact(jid)
	if err != nil || existing == nil {
		return false, false, err
	}

	newLID := existing.LID
	if lid != "" {
		newLID = lid
	}
	newPhone := existing.Phone
	if phone != "" {
		newPhone = phone
	}
	newName := existing.DisplayName
	sanitized := SanitizeDisplayName(displayName, newPhone, jid)
	if displayName != "" && shouldReplaceDisplayName(existing.DisplayName, sanitized) && sanitized != existing.DisplayName {
		newName = sanitized
		nameChanged = true
	} else if IsFallbackDisplayName(existing.DisplayName) {
		cleanFallback := SanitizeDisplayName("", newPhone, jid)
		if cleanFallback != existing.DisplayName {
			newName = cleanFallback
			nameChanged = true
		}
	}

	newPinned := existing.Pinned
	newPinnedAt := existing.PinnedAt
	if pinned != nil {
		if *pinned != existing.Pinned {
			pinChanged = true
		}
		newPinned = *pinned
		if newPinned {
			if pinnedAt != nil && *pinnedAt > 0 {
				newPinnedAt = *pinnedAt
			} else if newPinnedAt == 0 {
				newPinnedAt = time.Now().Unix()
			}
		} else {
			newPinnedAt = 0
		}
	}
	newMuted := existing.Muted
	if muted != nil {
		newMuted = *muted
	}
	newArchived := existing.Archived
	if archived != nil {
		newArchived = *archived
	}

	if newLID == existing.LID && newPhone == existing.Phone && newName == existing.DisplayName &&
		newPinned == existing.Pinned && newPinnedAt == existing.PinnedAt &&
		newMuted == existing.Muted && newArchived == existing.Archived {
		return false, false, nil
	}

	_, err = s.db.Exec(`
UPDATE chats
SET lid = ?, phone = ?, display_name = ?, pinned = ?, pinned_at = ?, muted = ?, archived = ?, updated_at = ?
WHERE jid = ?`,
		newLID, newPhone, newName, boolToInt(newPinned), newPinnedAt, boolToInt(newMuted), boolToInt(newArchived), time.Now().Unix(), jid)
	return nameChanged, pinChanged, err
}

// SetPinnedMessage updates the pinned message banner metadata for a chat and all its JID/LID aliases.
func (s *MessageStore) SetPinnedMessage(chatJID, msgID, text string) error {
	aliases, _, err := s.ResolveChatAliases(chatJID)
	if err != nil {
		return err
	}
	cleanText := strings.TrimSpace(text)
	if len(cleanText) > 200 {
		cleanText = cleanText[:200]
	}
	placeholders := make([]string, len(aliases))
	args := make([]any, 0, len(aliases)+3)
	args = append(args, strings.TrimSpace(msgID), cleanText, time.Now().Unix())
	for i, a := range aliases {
		placeholders[i] = "?"
		args = append(args, a)
	}
	q := fmt.Sprintf(`UPDATE chats SET pinned_message_id = ?, pinned_message_text = ?, updated_at = ? WHERE jid IN (%s)`, strings.Join(placeholders, ","))
	_, err = s.db.Exec(q, args...)
	return err
}

type scanner interface {
	Scan(dest ...any) error
}

func scanChat(sc scanner) (*Chat, error) {
	var c Chat
	var isGroup, pinned, muted, archived, exclude int
	if err := sc.Scan(
		&c.JID, &c.LID, &c.Phone, &c.DisplayName, &isGroup, &c.UnreadCount,
		&pinned, &c.PinnedAt, &muted, &archived, &exclude,
		&c.LastMessageTS, &c.LastMessagePreview, &c.PinnedMessageID, &c.PinnedMessageText, &c.UpdatedAt,
	); err != nil {
		return nil, err
	}
	c.IsGroup = isGroup != 0
	c.Pinned = pinned != 0
	c.Muted = muted != 0
	c.Archived = archived != 0
	c.ExcludeFromNara = exclude != 0
	return &c, nil
}

// ListChats returns chats filtered by all|unread|groups|pinned|archived,
// strictly sorted by pinned DESC, pinned_at DESC, last_message_ts DESC.
func (s *MessageStore) ListChats(filter string, limit, offset int) ([]Chat, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	if offset < 0 {
		offset = 0
	}
	where := "archived = 0"
	switch strings.ToLower(strings.TrimSpace(filter)) {
	case "unread":
		where = "archived = 0 AND unread_count > 0"
	case "groups":
		where = "archived = 0 AND is_group = 1"
	case "pinned":
		where = "archived = 0 AND pinned = 1"
	case "archived":
		where = "archived = 1"
	default:
		where = "archived = 0"
	}

	q := fmt.Sprintf(`
SELECT %s
FROM chats
WHERE %s
ORDER BY pinned DESC, pinned_at DESC, last_message_ts DESC, display_name ASC
LIMIT ? OFFSET ?`, chatSelectCols, where)

	rows, err := s.db.Query(q, limit, offset)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Chat, 0)
	for rows.Next() {
		c, err := scanChat(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *c)
	}
	return out, rows.Err()
}

// ChatFlagPatch updates optional boolean flags or unread count on a chat.
type ChatFlagPatch struct {
	Pinned          *bool `json:"pinned"`
	Muted           *bool `json:"muted"`
	Archived        *bool `json:"archived"`
	ExcludeFromNara *bool `json:"excludeFromNara"`
	UnreadCount     *int  `json:"unreadCount"`
}

func (s *MessageStore) PatchChatFlags(jid string, patch ChatFlagPatch) (*Chat, error) {
	now := time.Now().Unix()
	sets := make([]string, 0, 7)
	args := make([]any, 0, 8)
	if patch.Pinned != nil {
		sets = append(sets, "pinned = ?")
		args = append(args, boolToInt(*patch.Pinned))
		sets = append(sets, "pinned_at = ?")
		if *patch.Pinned {
			args = append(args, now)
		} else {
			args = append(args, int64(0))
		}
	}
	if patch.Muted != nil {
		sets = append(sets, "muted = ?")
		args = append(args, boolToInt(*patch.Muted))
	}
	if patch.Archived != nil {
		sets = append(sets, "archived = ?")
		args = append(args, boolToInt(*patch.Archived))
	}
	if patch.ExcludeFromNara != nil {
		sets = append(sets, "exclude_from_nara = ?")
		args = append(args, boolToInt(*patch.ExcludeFromNara))
	}
	if patch.UnreadCount != nil {
		v := *patch.UnreadCount
		if v < 0 {
			v = 0
		}
		sets = append(sets, "unread_count = ?")
		args = append(args, v)
	}
	if len(sets) == 0 {
		return s.GetChat(jid)
	}
	sets = append(sets, "updated_at = ?")
	args = append(args, now)
	args = append(args, jid)

	res, err := s.db.Exec(fmt.Sprintf("UPDATE chats SET %s WHERE jid = ?", strings.Join(sets, ", ")), args...)
	if err != nil {
		return nil, err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		// Create stub chat if not yet in DB (e.g., privacy flag set early)
		_ = s.UpsertChat(Chat{JID: jid, DisplayName: SanitizeDisplayName("", "", jid)})
		_, _ = s.db.Exec(fmt.Sprintf("UPDATE chats SET %s WHERE jid = ?", strings.Join(sets, ", ")), args...)
	}
	return s.GetChat(jid)
}

func (s *MessageStore) IncrementUnread(jid string, delta int) error {
	if delta <= 0 {
		return nil
	}
	_, err := s.db.Exec(`UPDATE chats SET unread_count = unread_count + ?, updated_at = ? WHERE jid = ?`, delta, time.Now().Unix(), jid)
	return err
}

func (s *MessageStore) UpsertMessage(m Message) error {
	if strings.TrimSpace(m.ID) == "" || strings.TrimSpace(m.ChatJID) == "" {
		return errors.New("message id and chatJid are required")
	}
	if m.MsgType == "" {
		m.MsgType = "text"
	}
	if m.Status == "" {
		m.Status = "sent"
	}
	if m.Reactions == nil {
		m.Reactions = map[string]string{}
	}
	rxBytes, _ := json.Marshal(m.Reactions)

	_, err := s.db.Exec(`
INSERT INTO messages (
    id, chat_jid, sender_jid, sender_lid, sender_name, from_me, timestamp,
    msg_type, body, caption, quoted_id, quoted_body, quoted_sender,
    media_mime, media_filename, media_size, media_duration_sec, media_local_path, media_meta_json, sticker_id,
    status, starred, edited, edited_at, deleted_for_everyone, deleted_for_me, reactions_json
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
    body = CASE WHEN excluded.body <> '' THEN excluded.body ELSE messages.body END,
    caption = CASE WHEN excluded.caption <> '' THEN excluded.caption ELSE messages.caption END,
    sender_lid = CASE WHEN excluded.sender_lid <> '' THEN excluded.sender_lid ELSE messages.sender_lid END,
    sender_name = CASE WHEN excluded.sender_name <> '' THEN excluded.sender_name ELSE messages.sender_name END,
    media_local_path = CASE WHEN excluded.media_local_path <> '' THEN excluded.media_local_path ELSE messages.media_local_path END,
    media_meta_json = CASE WHEN excluded.media_meta_json <> '' THEN excluded.media_meta_json ELSE messages.media_meta_json END,
    sticker_id = CASE WHEN excluded.sticker_id <> '' THEN excluded.sticker_id ELSE messages.sticker_id END,
    status = CASE WHEN excluded.status <> '' THEN excluded.status ELSE messages.status END,
    edited = CASE WHEN excluded.edited = 1 THEN 1 ELSE messages.edited END,
    edited_at = CASE WHEN excluded.edited_at > 0 THEN excluded.edited_at ELSE messages.edited_at END,
    deleted_for_everyone = CASE WHEN excluded.deleted_for_everyone = 1 THEN 1 ELSE messages.deleted_for_everyone END
`,
		m.ID, m.ChatJID, m.SenderJID, m.SenderLID, m.SenderName, boolToInt(m.FromMe), m.Timestamp,
		m.MsgType, m.Body, m.Caption, m.QuotedID, m.QuotedBody, m.QuotedSender,
		m.MediaMime, m.MediaFilename, m.MediaSize, m.MediaDurationSec, m.MediaLocalPath, m.MediaMetaJSON, m.StickerID,
		m.Status, boolToInt(m.Starred), boolToInt(m.Edited), m.EditedAt, boolToInt(m.DeletedForEveryone),
		boolToInt(m.DeletedForMe), string(rxBytes),
	)
	if err != nil {
		return err
	}

	preview := messagePreview(m)
	_, _ = s.db.Exec(`
UPDATE chats
SET last_message_ts = CASE WHEN ? > last_message_ts THEN ? ELSE last_message_ts END,
    last_message_preview = CASE WHEN ? >= last_message_ts THEN ? ELSE last_message_preview END,
    updated_at = ?
WHERE jid = ?`, m.Timestamp, m.Timestamp, m.Timestamp, preview, time.Now().Unix(), m.ChatJID)

	return nil
}

// InsertMessagesBatch inserts imported messages idempotently via INSERT OR IGNORE inside a single transaction.
// Returns (insertedCount, skippedDuplicates, error).
func (s *MessageStore) InsertMessagesBatch(msgs []Message) (int, int, error) {
	if len(msgs) == 0 {
		return 0, 0, nil
	}
	tx, err := s.db.Begin()
	if err != nil {
		return 0, 0, err
	}
	defer func() { _ = tx.Rollback() }()

	stmt, err := tx.Prepare(`
INSERT OR IGNORE INTO messages (
    id, chat_jid, sender_jid, sender_lid, sender_name, from_me, timestamp,
    msg_type, body, caption, quoted_id, quoted_body, quoted_sender,
    media_mime, media_filename, media_size, media_duration_sec, media_local_path, media_meta_json, sticker_id,
    status, starred, edited, edited_at, deleted_for_everyone, deleted_for_me, reactions_json
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if err != nil {
		return 0, 0, err
	}
	defer stmt.Close()

	inserted := 0
	skipped := 0
	var newestTS int64
	var newestPreview string
	var targetChatJID string

	for _, m := range msgs {
		if strings.TrimSpace(m.ID) == "" || strings.TrimSpace(m.ChatJID) == "" {
			continue
		}
		targetChatJID = m.ChatJID
		if m.MsgType == "" {
			m.MsgType = "text"
		}
		if m.Status == "" {
			m.Status = "read"
		}
		res, err := stmt.Exec(
			m.ID, m.ChatJID, m.SenderJID, m.SenderLID, m.SenderName, boolToInt(m.FromMe), m.Timestamp,
			m.MsgType, m.Body, m.Caption, m.QuotedID, m.QuotedBody, m.QuotedSender,
			m.MediaMime, m.MediaFilename, m.MediaSize, m.MediaDurationSec, m.MediaLocalPath, m.MediaMetaJSON, m.StickerID,
			m.Status, boolToInt(m.Starred), boolToInt(m.Edited), m.EditedAt, boolToInt(m.DeletedForEveryone),
			boolToInt(m.DeletedForMe), "{}",
		)
		if err != nil {
			return 0, 0, err
		}
		aff, _ := res.RowsAffected()
		if aff > 0 {
			inserted++
		} else {
			skipped++
		}
		if m.Timestamp >= newestTS {
			newestTS = m.Timestamp
			newestPreview = messagePreview(m)
		}
	}

	if targetChatJID != "" && newestTS > 0 {
		_, _ = tx.Exec(`
UPDATE chats
SET last_message_ts = CASE WHEN ? > last_message_ts THEN ? ELSE last_message_ts END,
    last_message_preview = CASE WHEN ? >= last_message_ts THEN ? ELSE last_message_preview END,
    updated_at = ?
WHERE jid = ?`, newestTS, newestTS, newestTS, newestPreview, time.Now().Unix(), targetChatJID)
	}

	if err := tx.Commit(); err != nil {
		return 0, 0, err
	}
	return inserted, skipped, nil
}

func messagePreview(m Message) string {
	preview := m.Body
	if preview == "" {
		preview = m.Caption
	}
	if preview == "" {
		preview = "[" + m.MsgType + "]"
	}
	if len(preview) > 140 {
		preview = preview[:140]
	}
	return preview
}

func scanMessage(sc scanner) (*Message, error) {
	var m Message
	var fromMe, starred, edited, delAll, delMe int
	var rxJSON string
	if err := sc.Scan(
		&m.ID, &m.ChatJID, &m.SenderJID, &m.SenderLID, &m.SenderName, &fromMe, &m.Timestamp,
		&m.MsgType, &m.Body, &m.Caption, &m.QuotedID, &m.QuotedBody, &m.QuotedSender,
		&m.MediaMime, &m.MediaFilename, &m.MediaSize, &m.MediaDurationSec, &m.MediaLocalPath, &m.MediaMetaJSON, &m.StickerID,
		&m.Status, &starred, &edited, &m.EditedAt, &delAll, &delMe, &rxJSON,
	); err != nil {
		return nil, err
	}
	m.FromMe = fromMe != 0
	m.Starred = starred != 0
	m.Edited = edited != 0
	m.DeletedForEveryone = delAll != 0
	m.DeletedForMe = delMe != 0
	m.Reactions = map[string]string{}
	if rxJSON != "" {
		_ = json.Unmarshal([]byte(rxJSON), &m.Reactions)
	}
	return &m, nil
}

const msgSelectCols = `
id, chat_jid, sender_jid, sender_lid, sender_name, from_me, timestamp,
msg_type, body, caption, quoted_id, quoted_body, quoted_sender,
media_mime, media_filename, media_size, media_duration_sec, media_local_path, media_meta_json, sticker_id,
status, starred, edited, edited_at, deleted_for_everyone, deleted_for_me, reactions_json`

func (s *MessageStore) populateStickerID(m *Message) {
	if m == nil || m.MsgType != "sticker" || m.StickerID != "" || m.MediaLocalPath == "" {
		return
	}
	var stID string
	if err := s.db.QueryRow(`SELECT id FROM stickers WHERE file_path = ? LIMIT 1`, m.MediaLocalPath).Scan(&stID); err == nil && stID != "" {
		m.StickerID = stID
	}
}

func (s *MessageStore) GetMessage(id string) (*Message, error) {
	row := s.db.QueryRow(`SELECT `+msgSelectCols+` FROM messages WHERE id = ?`, id)
	m, err := scanMessage(row)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err == nil {
		s.populateStickerID(m)
	}
	return m, err
}

// GetMessages is an alias for ListMessages supporting JID/LID alias merging.
func (s *MessageStore) GetMessages(chatJID string, beforeTS int64, limit int) ([]Message, error) {
	return s.ListMessages(chatJID, beforeTS, limit)
}

// ListMessages returns non-deleted-for-me messages for a chat across ALL linked JID & LID aliases,
// ordered chronologically ascending for UI display.
func (s *MessageStore) ListMessages(chatJID string, beforeTS int64, limit int) ([]Message, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	aliases, _, err := s.ResolveChatAliases(chatJID)
	if err != nil || len(aliases) == 0 {
		aliases = []string{chatJID}
	}

	placeholders := make([]string, len(aliases))
	args := make([]any, 0, len(aliases)+2)
	for i, a := range aliases {
		placeholders[i] = "?"
		args = append(args, a)
	}

	var query string
	if beforeTS > 0 {
		query = fmt.Sprintf(
			`SELECT `+msgSelectCols+` FROM messages WHERE chat_jid IN (%s) AND deleted_for_me = 0 AND timestamp < ? ORDER BY timestamp DESC LIMIT ?`,
			strings.Join(placeholders, ","),
		)
		args = append(args, beforeTS, limit)
	} else {
		query = fmt.Sprintf(
			`SELECT `+msgSelectCols+` FROM messages WHERE chat_jid IN (%s) AND deleted_for_me = 0 ORDER BY timestamp DESC LIMIT ?`,
			strings.Join(placeholders, ","),
		)
		args = append(args, limit)
	}

	rows, err := s.db.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Message, 0)
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *m)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	_ = rows.Close()
	for i := range out {
		s.populateStickerID(&out[i])
	}
	// Reverse to chronological ascending for UI display
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	return out, nil
}

// SearchFTS searches both chats (by display_name, phone, lid, jid) and messages via SQLite FTS5.
func (s *MessageStore) SearchFTS(query string, limit int) (*SearchResult, error) {
	q := strings.TrimSpace(query)
	if limit <= 0 || limit > 100 {
		limit = 30
	}
	res := &SearchResult{
		Query:    q,
		Chats:    make([]Chat, 0),
		Messages: make([]Message, 0),
	}
	if q == "" {
		return res, nil
	}

	likePattern := "%" + q + "%"
	chatRows, err := s.db.Query(`
SELECT `+chatSelectCols+`
FROM chats
WHERE display_name LIKE ? OR phone LIKE ? OR lid LIKE ? OR jid LIKE ?
ORDER BY pinned DESC, pinned_at DESC, last_message_ts DESC
LIMIT ?`, likePattern, likePattern, likePattern, likePattern, limit)
	if err != nil {
		return nil, err
	}
	for chatRows.Next() {
		if c, err := scanChat(chatRows); err == nil {
			res.Chats = append(res.Chats, *c)
		}
	}
	_ = chatRows.Close()

	ftsQuery := buildSafeFTSQuery(q)
	if ftsQuery != "" {
		msgRows, err := s.db.Query(`
SELECT m.id, m.chat_jid, m.sender_jid, m.sender_lid, m.sender_name, m.from_me, m.timestamp,
       m.msg_type, m.body, m.caption, m.quoted_id, m.quoted_body, m.quoted_sender,
       m.media_mime, m.media_filename, m.media_size, m.media_duration_sec, m.media_local_path, m.media_meta_json, m.sticker_id,
       m.status, m.starred, m.edited, m.edited_at, m.deleted_for_everyone, m.deleted_for_me, m.reactions_json
FROM messages_fts f
JOIN messages m ON m.rowid = f.rowid
WHERE messages_fts MATCH ? AND m.deleted_for_me = 0 AND m.deleted_for_everyone = 0
ORDER BY m.timestamp DESC
LIMIT ?`, ftsQuery, limit)
		if err != nil {
			return nil, err
		}
		for msgRows.Next() {
			if m, err := scanMessage(msgRows); err == nil {
				res.Messages = append(res.Messages, *m)
			}
		}
		_ = msgRows.Close()
	}

	return res, nil
}

func buildSafeFTSQuery(raw string) string {
	fields := strings.Fields(raw)
	if len(fields) == 0 {
		return ""
	}
	tokens := make([]string, 0, len(fields))
	for _, f := range fields {
		clean := strings.ReplaceAll(f, `"`, "")
		clean = strings.TrimSpace(clean)
		if clean == "" {
			continue
		}
		tokens = append(tokens, `"`+clean+`"*`)
	}
	return strings.Join(tokens, " ")
}

func (s *MessageStore) UpdateMessageEdit(id, newBody string, editedAt int64) error {
	_, err := s.db.Exec(`UPDATE messages SET body = ?, edited = 1, edited_at = ? WHERE id = ?`, newBody, editedAt, id)
	return err
}

func (s *MessageStore) UpdateMessageDeleted(id string, forEveryone bool) error {
	if forEveryone {
		_, err := s.db.Exec(`UPDATE messages SET deleted_for_everyone = 1, body = '', caption = '' WHERE id = ?`, id)
		return err
	}
	_, err := s.db.Exec(`UPDATE messages SET deleted_for_me = 1 WHERE id = ?`, id)
	return err
}

func (s *MessageStore) UpdateMessageStarred(id string, starred bool) error {
	_, err := s.db.Exec(`UPDATE messages SET starred = ? WHERE id = ?`, boolToInt(starred), id)
	return err
}

func (s *MessageStore) UpdateMessageStatus(id, status string) error {
	_, err := s.db.Exec(`UPDATE messages SET status = ? WHERE id = ?`, status, id)
	return err
}

func (s *MessageStore) UpdateMessageMediaPath(id, localPath string) error {
	_, err := s.db.Exec(`UPDATE messages SET media_local_path = ? WHERE id = ?`, localPath, id)
	return err
}

func (s *MessageStore) UpdateMessageSticker(id, localPath, stickerID string) error {
	_, err := s.db.Exec(`
UPDATE messages
SET media_local_path = CASE WHEN ? <> '' THEN ? ELSE media_local_path END,
    sticker_id = CASE WHEN ? <> '' THEN ? ELSE sticker_id END
WHERE id = ?`, localPath, localPath, stickerID, stickerID, id)
	return err
}

func (s *MessageStore) SetReaction(msgID, senderJID, emoji string) (*Message, error) {
	m, err := s.GetMessage(msgID)
	if err != nil || m == nil {
		return nil, err
	}
	if m.Reactions == nil {
		m.Reactions = map[string]string{}
	}
	if strings.TrimSpace(emoji) == "" {
		delete(m.Reactions, senderJID)
	} else {
		m.Reactions[senderJID] = emoji
	}
	raw, _ := json.Marshal(m.Reactions)
	if _, err := s.db.Exec(`UPDATE messages SET reactions_json = ? WHERE id = ?`, string(raw), msgID); err != nil {
		return nil, err
	}
	return m, nil
}

// --- Sticker Store (Recent & Favorite Local WebP Cache) ---

func scanSticker(sc scanner) (*Sticker, error) {
	var st Sticker
	var animated, favorite int
	if err := sc.Scan(&st.ID, &st.SHA256, &st.MimeType, &animated, &favorite, &st.FilePath, &st.LastUsedTS); err != nil {
		return nil, err
	}
	st.Animated = animated != 0
	st.Favorite = favorite != 0
	return &st, nil
}

// UpsertSticker inserts or updates a sticker keyed by sha256, preserving favorite state and canonical ID.
func (s *MessageStore) UpsertSticker(st Sticker) (*Sticker, error) {
	if strings.TrimSpace(st.SHA256) == "" {
		return nil, errors.New("sticker sha256 is required")
	}
	if strings.TrimSpace(st.ID) == "" {
		h := sha256.Sum256([]byte(st.SHA256))
		st.ID = "stk_" + hex.EncodeToString(h[:8])
	}
	if strings.TrimSpace(st.MimeType) == "" {
		st.MimeType = "image/webp"
	}
	if st.LastUsedTS == 0 {
		st.LastUsedTS = time.Now().Unix()
	}

	_, err := s.db.Exec(`
INSERT INTO stickers (id, sha256, mime_type, animated, favorite, file_path, last_used_ts)
VALUES (?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(sha256) DO UPDATE SET
    mime_type = CASE WHEN excluded.mime_type <> '' THEN excluded.mime_type ELSE stickers.mime_type END,
    animated = CASE WHEN excluded.animated = 1 THEN 1 ELSE stickers.animated END,
    file_path = CASE WHEN excluded.file_path <> '' THEN excluded.file_path ELSE stickers.file_path END,
    last_used_ts = CASE WHEN excluded.last_used_ts > stickers.last_used_ts THEN excluded.last_used_ts ELSE stickers.last_used_ts END
`,
		st.ID, st.SHA256, st.MimeType, boolToInt(st.Animated), boolToInt(st.Favorite), st.FilePath, st.LastUsedTS,
	)
	if err != nil {
		return nil, err
	}
	return s.GetStickerBySHA256(st.SHA256)
}

func (s *MessageStore) GetSticker(id string) (*Sticker, error) {
	row := s.db.QueryRow(`SELECT id, sha256, mime_type, animated, favorite, file_path, last_used_ts FROM stickers WHERE id = ?`, id)
	st, err := scanSticker(row)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return st, err
}

func (s *MessageStore) GetStickerBySHA256(sum string) (*Sticker, error) {
	row := s.db.QueryRow(`SELECT id, sha256, mime_type, animated, favorite, file_path, last_used_ts FROM stickers WHERE sha256 = ?`, sum)
	st, err := scanSticker(row)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return st, err
}

func (s *MessageStore) ListStickers(limit int) (recent []Sticker, favorite []Sticker, err error) {
	if limit <= 0 || limit > 200 {
		limit = 100
	}
	recent = make([]Sticker, 0)
	favorite = make([]Sticker, 0)

	rRows, err := s.db.Query(`SELECT id, sha256, mime_type, animated, favorite, file_path, last_used_ts FROM stickers ORDER BY last_used_ts DESC LIMIT ?`, limit)
	if err != nil {
		return nil, nil, err
	}
	for rRows.Next() {
		if st, err := scanSticker(rRows); err == nil {
			recent = append(recent, *st)
		}
	}
	_ = rRows.Close()

	fRows, err := s.db.Query(`SELECT id, sha256, mime_type, animated, favorite, file_path, last_used_ts FROM stickers WHERE favorite = 1 ORDER BY last_used_ts DESC LIMIT ?`, limit)
	if err != nil {
		return nil, nil, err
	}
	for fRows.Next() {
		if st, err := scanSticker(fRows); err == nil {
			favorite = append(favorite, *st)
		}
	}
	_ = fRows.Close()

	return recent, favorite, nil
}

// ResolveStickerID resolves either a canonical sticker ID (`stk_<hash>`) OR a WhatsApp message ID
// belonging to a cached sticker message into the canonical `stickers.id`.
func (s *MessageStore) ResolveStickerID(idOrMsgID string) (string, bool) {
	clean := strings.TrimSpace(idOrMsgID)
	if clean == "" {
		return "", false
	}
	if st, err := s.GetSticker(clean); err == nil && st != nil {
		return st.ID, true
	}
	msg, err := s.GetMessage(clean)
	if err != nil || msg == nil {
		return "", false
	}
	if msg.StickerID != "" {
		if st, err := s.GetSticker(msg.StickerID); err == nil && st != nil {
			return st.ID, true
		}
	}
	if msg.MediaLocalPath != "" {
		var stID string
		if err := s.db.QueryRow(`SELECT id FROM stickers WHERE file_path = ? LIMIT 1`, msg.MediaLocalPath).Scan(&stID); err == nil && stID != "" {
			_, _ = s.db.Exec(`UPDATE messages SET sticker_id = ? WHERE id = ?`, stID, msg.ID)
			return stID, true
		}
	}
	return "", false
}

func (s *MessageStore) SetStickerFavorite(idOrMsgID string, fav bool) (*Sticker, error) {
	resolvedID, ok := s.ResolveStickerID(idOrMsgID)
	if !ok {
		return nil, errors.New("sticker_not_found")
	}
	res, err := s.db.Exec(`UPDATE stickers SET favorite = ? WHERE id = ?`, boolToInt(fav), resolvedID)
	if err != nil {
		return nil, err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return nil, errors.New("sticker_not_found")
	}
	return s.GetSticker(resolvedID)
}
