package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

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
	Muted              bool   `json:"muted"`
	Archived           bool   `json:"archived"`
	ExcludeFromNara    bool   `json:"excludeFromNara"`
	LastMessageTS      int64  `json:"lastMessageTs"`
	LastMessagePreview string `json:"lastMessagePreview"`
	UpdatedAt          int64  `json:"updatedAt"`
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
    muted INTEGER NOT NULL DEFAULT 0,
    archived INTEGER NOT NULL DEFAULT 0,
    exclude_from_nara INTEGER NOT NULL DEFAULT 0,
    last_message_ts INTEGER NOT NULL DEFAULT 0,
    last_message_preview TEXT NOT NULL DEFAULT '',
    updated_at INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_chats_lid ON chats(lid);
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
	_, err := s.db.Exec(schema)
	return err
}

func boolToInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

func (s *MessageStore) UpsertChat(c Chat) error {
	if strings.TrimSpace(c.JID) == "" {
		return errors.New("chat jid is required")
	}
	now := time.Now().Unix()
	if c.UpdatedAt == 0 {
		c.UpdatedAt = now
	}
	_, err := s.db.Exec(`
INSERT INTO chats (
    jid, lid, phone, display_name, is_group, unread_count,
    pinned, muted, archived, exclude_from_nara, last_message_ts, last_message_preview, updated_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(jid) DO UPDATE SET
    lid = CASE WHEN excluded.lid <> '' THEN excluded.lid ELSE chats.lid END,
    phone = CASE WHEN excluded.phone <> '' THEN excluded.phone ELSE chats.phone END,
    display_name = CASE WHEN excluded.display_name <> '' THEN excluded.display_name ELSE chats.display_name END,
    is_group = CASE WHEN excluded.is_group = 1 THEN 1 ELSE chats.is_group END,
    unread_count = CASE WHEN excluded.unread_count >= 0 THEN excluded.unread_count ELSE chats.unread_count END,
    last_message_ts = CASE WHEN excluded.last_message_ts > chats.last_message_ts THEN excluded.last_message_ts ELSE chats.last_message_ts END,
    last_message_preview = CASE WHEN excluded.last_message_ts >= chats.last_message_ts AND excluded.last_message_preview <> '' THEN excluded.last_message_preview ELSE chats.last_message_preview END,
    updated_at = excluded.updated_at
`,
		c.JID, c.LID, c.Phone, c.DisplayName, boolToInt(c.IsGroup), c.UnreadCount,
		boolToInt(c.Pinned), boolToInt(c.Muted), boolToInt(c.Archived), boolToInt(c.ExcludeFromNara),
		c.LastMessageTS, c.LastMessagePreview, c.UpdatedAt,
	)
	return err
}

func (s *MessageStore) GetChat(jid string) (*Chat, error) {
	row := s.db.QueryRow(`
SELECT jid, lid, phone, display_name, is_group, unread_count,
       pinned, muted, archived, exclude_from_nara, last_message_ts, last_message_preview, updated_at
FROM chats WHERE jid = ?`, jid)
	c, err := scanChat(row)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return c, err
}

type scanner interface {
	Scan(dest ...any) error
}

func scanChat(sc scanner) (*Chat, error) {
	var c Chat
	var isGroup, pinned, muted, archived, exclude int
	if err := sc.Scan(
		&c.JID, &c.LID, &c.Phone, &c.DisplayName, &isGroup, &c.UnreadCount,
		&pinned, &muted, &archived, &exclude, &c.LastMessageTS, &c.LastMessagePreview, &c.UpdatedAt,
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

// ListChats returns chats filtered by all|unread|groups|pinned|archived, sorted by pinned then last_message_ts DESC.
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
SELECT jid, lid, phone, display_name, is_group, unread_count,
       pinned, muted, archived, exclude_from_nara, last_message_ts, last_message_preview, updated_at
FROM chats
WHERE %s
ORDER BY pinned DESC, last_message_ts DESC, display_name ASC
LIMIT ? OFFSET ?`, where)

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
	sets := make([]string, 0, 6)
	args := make([]any, 0, 7)
	if patch.Pinned != nil {
		sets = append(sets, "pinned = ?")
		args = append(args, boolToInt(*patch.Pinned))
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
	args = append(args, time.Now().Unix())
	args = append(args, jid)

	res, err := s.db.Exec(fmt.Sprintf("UPDATE chats SET %s WHERE jid = ?", strings.Join(sets, ", ")), args...)
	if err != nil {
		return nil, err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		// Create stub chat if not yet in DB (e.g., privacy flag set early)
		_ = s.UpsertChat(Chat{JID: jid, DisplayName: jid})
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
    media_mime, media_filename, media_size, media_duration_sec, media_local_path, media_meta_json,
    status, starred, edited, edited_at, deleted_for_everyone, deleted_for_me, reactions_json
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
    body = CASE WHEN excluded.body <> '' THEN excluded.body ELSE messages.body END,
    caption = CASE WHEN excluded.caption <> '' THEN excluded.caption ELSE messages.caption END,
    sender_lid = CASE WHEN excluded.sender_lid <> '' THEN excluded.sender_lid ELSE messages.sender_lid END,
    sender_name = CASE WHEN excluded.sender_name <> '' THEN excluded.sender_name ELSE messages.sender_name END,
    media_local_path = CASE WHEN excluded.media_local_path <> '' THEN excluded.media_local_path ELSE messages.media_local_path END,
    media_meta_json = CASE WHEN excluded.media_meta_json <> '' THEN excluded.media_meta_json ELSE messages.media_meta_json END,
    status = CASE WHEN excluded.status <> '' THEN excluded.status ELSE messages.status END,
    edited = CASE WHEN excluded.edited = 1 THEN 1 ELSE messages.edited END,
    edited_at = CASE WHEN excluded.edited_at > 0 THEN excluded.edited_at ELSE messages.edited_at END,
    deleted_for_everyone = CASE WHEN excluded.deleted_for_everyone = 1 THEN 1 ELSE messages.deleted_for_everyone END
`,
		m.ID, m.ChatJID, m.SenderJID, m.SenderLID, m.SenderName, boolToInt(m.FromMe), m.Timestamp,
		m.MsgType, m.Body, m.Caption, m.QuotedID, m.QuotedBody, m.QuotedSender,
		m.MediaMime, m.MediaFilename, m.MediaSize, m.MediaDurationSec, m.MediaLocalPath, m.MediaMetaJSON,
		m.Status, boolToInt(m.Starred), boolToInt(m.Edited), m.EditedAt, boolToInt(m.DeletedForEveryone),
		boolToInt(m.DeletedForMe), string(rxBytes),
	)
	if err != nil {
		return err
	}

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

	_, _ = s.db.Exec(`
UPDATE chats
SET last_message_ts = CASE WHEN ? > last_message_ts THEN ? ELSE last_message_ts END,
    last_message_preview = CASE WHEN ? >= last_message_ts THEN ? ELSE last_message_preview END,
    updated_at = ?
WHERE jid = ?`, m.Timestamp, m.Timestamp, m.Timestamp, preview, time.Now().Unix(), m.ChatJID)

	return nil
}

func scanMessage(sc scanner) (*Message, error) {
	var m Message
	var fromMe, starred, edited, delAll, delMe int
	var rxJSON string
	if err := sc.Scan(
		&m.ID, &m.ChatJID, &m.SenderJID, &m.SenderLID, &m.SenderName, &fromMe, &m.Timestamp,
		&m.MsgType, &m.Body, &m.Caption, &m.QuotedID, &m.QuotedBody, &m.QuotedSender,
		&m.MediaMime, &m.MediaFilename, &m.MediaSize, &m.MediaDurationSec, &m.MediaLocalPath, &m.MediaMetaJSON,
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
media_mime, media_filename, media_size, media_duration_sec, media_local_path, media_meta_json,
status, starred, edited, edited_at, deleted_for_everyone, deleted_for_me, reactions_json`

func (s *MessageStore) GetMessage(id string) (*Message, error) {
	row := s.db.QueryRow(`SELECT `+msgSelectCols+` FROM messages WHERE id = ?`, id)
	m, err := scanMessage(row)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return m, err
}

// ListMessages returns non-deleted-for-me messages for a chat, newest-first or paginated before a timestamp.
func (s *MessageStore) ListMessages(chatJID string, beforeTS int64, limit int) ([]Message, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	var rows *sql.Rows
	var err error
	if beforeTS > 0 {
		rows, err = s.db.Query(
			`SELECT `+msgSelectCols+` FROM messages WHERE chat_jid = ? AND deleted_for_me = 0 AND timestamp < ? ORDER BY timestamp DESC LIMIT ?`,
			chatJID, beforeTS, limit,
		)
	} else {
		rows, err = s.db.Query(
			`SELECT `+msgSelectCols+` FROM messages WHERE chat_jid = ? AND deleted_for_me = 0 ORDER BY timestamp DESC LIMIT ?`,
			chatJID, limit,
		)
	}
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
	// Reverse to chronological ascending for UI display
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	return out, rows.Err()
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
SELECT jid, lid, phone, display_name, is_group, unread_count,
       pinned, muted, archived, exclude_from_nara, last_message_ts, last_message_preview, updated_at
FROM chats
WHERE display_name LIKE ? OR phone LIKE ? OR lid LIKE ? OR jid LIKE ?
ORDER BY pinned DESC, last_message_ts DESC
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
       m.media_mime, m.media_filename, m.media_size, m.media_duration_sec, m.media_local_path, m.media_meta_json,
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
