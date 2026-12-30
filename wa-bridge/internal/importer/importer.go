package importer

import (
	"archive/zip"
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"coredeck.local/wa-bridge/internal/store"
)

const maxExportTxtBytes = 50 * 1024 * 1024 // 50 MB safety cap against zip bombs

// ImportResult summarizes a local offline WhatsApp export import.
type ImportResult struct {
	OK                bool   `json:"ok"`
	ImportedCount     int    `json:"importedCount"`
	SkippedDuplicates int    `json:"skippedDuplicates"`
	ChatJID           string `json:"chatJid"`
	DisplayName       string `json:"displayName"`
}

// ParsedMessage is an intermediate parsed chat line before persisting to SQLite.
type ParsedMessage struct {
	Timestamp int64
	Sender    string
	Body      string
}

var (
	// Android formats:
	//   30/12/25, 14.22 - Budi: Halo bro
	//   30/12/2025, 14:22 - Budi: Halo bro
	//   12/30/25, 2:22 PM - Budi: Hello
	//   30/12/25 14.22 - Budi: Halo
	reAndroidHeader = regexp.MustCompile(`^(\d{1,2}[/\-.]\d{1,2}[/\-.]\d{2,4}),?\s+(\d{1,2}[:.]\d{2}(?:[:.]\d{2})?(?:\s*[AaPp][Mm])?)\s*[-–—]\s*(.*)$`)

	// iOS formats:
	//   [30/12/25, 14.22.05] Budi: Halo bro
	//   [30/12/2025, 14:22:05] Budi: Halo bro
	//   [12/30/25, 2:22:05 PM] Budi: Hello
	reIOSHeader = regexp.MustCompile(`^\[(\d{1,2}[/\-.]\d{1,2}[/\-.]\d{2,4}),?\s+(\d{1,2}[:.]\d{2}(?:[:.]\d{2})?(?:\s*[AaPp][Mm])?)\]\s*(.*)$`)
)

// ExtractExportText handles either a raw .txt export or a .zip archive containing a WhatsApp export .txt file.
func ExtractExportText(fileName string, data []byte) (string, string, error) {
	if len(data) == 0 {
		return "", "", errors.New("empty_export_file")
	}

	isZip := strings.HasSuffix(strings.ToLower(strings.TrimSpace(fileName)), ".zip") ||
		(len(data) >= 4 && data[0] == 'P' && data[1] == 'K' && data[2] == 0x03 && data[3] == 0x04)

	if !isZip {
		if len(data) > maxExportTxtBytes {
			return "", "", errors.New("export_file_too_large")
		}
		return string(data), fileName, nil
	}

	zr, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		return "", "", fmt.Errorf("invalid_zip: %w", err)
	}

	var best *zip.File
	for _, f := range zr.File {
		if f.FileInfo().IsDir() {
			continue
		}
		lower := strings.ToLower(filepath.Base(f.Name))
		if !strings.HasSuffix(lower, ".txt") {
			continue
		}
		if best == nil || lower == "_chat.txt" || strings.Contains(lower, "whatsapp") {
			best = f
			if lower == "_chat.txt" {
				break
			}
		}
	}
	if best == nil {
		return "", "", errors.New("no_txt_in_zip")
	}

	rc, err := best.Open()
	if err != nil {
		return "", "", err
	}
	defer rc.Close()

	limited := io.LimitReader(rc, maxExportTxtBytes+1)
	raw, err := io.ReadAll(limited)
	if err != nil {
		return "", "", err
	}
	if len(raw) > maxExportTxtBytes {
		return "", "", errors.New("export_txt_too_large")
	}

	derivedName := fileName
	if derivedName == "" || strings.EqualFold(filepath.Base(best.Name), "_chat.txt") == false {
		if derivedName == "" {
			derivedName = best.Name
		}
	}
	return string(raw), derivedName, nil
}

// ParseExportText parses Android & iOS WhatsApp exported chat text into chronological messages.
// System lines (no "Sender: body") are skipped cleanly; multi-line messages are joined with "\n".
func ParseExportText(content string) []ParsedMessage {
	// Normalize line endings and strip UTF-8 BOM + bidi control characters
	content = strings.TrimPrefix(content, "\uFEFF")
	content = strings.ReplaceAll(content, "\r\n", "\n")
	content = strings.ReplaceAll(content, "\r", "\n")

	scanner := bufio.NewScanner(strings.NewReader(content))
	// Allow long single messages up to 2 MB
	scanner.Buffer(make([]byte, 64*1024), 2*1024*1024)

	msgs := make([]ParsedMessage, 0, 256)
	var current *ParsedMessage

	flush := func() {
		if current != nil {
			current.Body = strings.TrimRight(current.Body, "\n")
			if current.Body != "" && !isSystemPlaceholder(current.Sender, current.Body) {
				msgs = append(msgs, *current)
			}
			current = nil
		}
	}

	for scanner.Scan() {
		rawLine := cleanInvisiblePrefix(scanner.Text())
		dateStr, timeStr, rest, matched := matchHeaderLine(rawLine)
		if matched {
			flush()
			sender, body, ok := splitSenderBody(rest)
			if !ok {
				// System line (e.g. encryption notice, group created, added member) -> skip!
				continue
			}
			ts := parseWhatsAppTimestamp(dateStr, timeStr)
			current = &ParsedMessage{
				Timestamp: ts,
				Sender:    strings.TrimSpace(sender),
				Body:      body,
			}
		} else if current != nil {
			// Continuation of multi-line message
			current.Body += "\n" + rawLine
		}
	}
	flush()
	return msgs
}

// ImportBytes parses a .txt or .zip WhatsApp export and inserts messages idempotently into MessageStore.
// 100% offline/local — performs ZERO network requests to WhatsApp servers.
func ImportBytes(ms *store.MessageStore, fileName string, data []byte, chatName, explicitJID string) (ImportResult, error) {
	if ms == nil {
		return ImportResult{}, errors.New("store_unavailable")
	}
	txt, effectiveFile, err := ExtractExportText(fileName, data)
	if err != nil {
		return ImportResult{}, err
	}

	parsed := ParseExportText(txt)
	resolvedName := strings.TrimSpace(chatName)
	if resolvedName == "" {
		resolvedName = deriveChatNameFromFileName(effectiveFile)
	}
	if resolvedName == "" {
		resolvedName = "Imported WhatsApp Chat"
	}

	// Count distinct senders to detect group chats automatically
	senders := make(map[string]struct{})
	for _, p := range parsed {
		if p.Sender != "" {
			senders[strings.ToLower(p.Sender)] = struct{}{}
		}
	}
	isGroup := len(senders) > 2

	chatJID := strings.TrimSpace(explicitJID)
	if chatJID == "" {
		if existing, _ := ms.FindChatByDisplayName(resolvedName); existing != nil {
			chatJID = existing.JID
			resolvedName = existing.DisplayName
		} else {
			h := sha256.Sum256([]byte(strings.ToLower(resolvedName)))
			chatJID = "import-" + hex.EncodeToString(h[:6]) + "@import.local"
		}
	}

	// Ensure chat exists in DB before inserting messages
	existingChat, _ := ms.GetChat(chatJID)
	if existingChat == nil {
		var lastTS int64
		var lastPreview string
		if len(parsed) > 0 {
			last := parsed[len(parsed)-1]
			lastTS = last.Timestamp
			lastPreview = last.Body
			if len(lastPreview) > 140 {
				lastPreview = lastPreview[:140]
			}
		}
		if err := ms.UpsertChat(store.Chat{
			JID:                chatJID,
			DisplayName:        resolvedName,
			IsGroup:            isGroup,
			LastMessageTS:      lastTS,
			LastMessagePreview: lastPreview,
		}); err != nil {
			return ImportResult{}, err
		}
	} else {
		chatJID = existingChat.JID
		if existingChat.DisplayName != "" && !store.IsFallbackDisplayName(existingChat.DisplayName) {
			resolvedName = existingChat.DisplayName
		}
	}

	batch := make([]store.Message, 0, len(parsed))
	for _, p := range parsed {
		id := DeterministicMessageID(chatJID, p.Timestamp, p.Sender, p.Body)
		batch = append(batch, store.Message{
			ID:         id,
			ChatJID:    chatJID,
			SenderJID:  chatJID,
			SenderName: p.Sender,
			FromMe:     false,
			Timestamp:  p.Timestamp,
			MsgType:    "text",
			Body:       p.Body,
			Status:     "read",
		})
	}

	inserted, skipped, err := ms.InsertMessagesBatch(batch)
	if err != nil {
		return ImportResult{}, err
	}

	return ImportResult{
		OK:                true,
		ImportedCount:     inserted,
		SkippedDuplicates: skipped,
		ChatJID:           chatJID,
		DisplayName:       resolvedName,
	}, nil
}

// DeterministicMessageID computes a stable synthetic ID from chatJid|timestamp|sender|body for idempotent imports.
func DeterministicMessageID(chatJID string, ts int64, sender, body string) string {
	h := sha256.Sum256([]byte(chatJID + "|" + strconv.FormatInt(ts, 10) + "|" + sender + "|" + body))
	return "imp-" + hex.EncodeToString(h[:12])
}

func cleanInvisiblePrefix(s string) string {
	// Replace narrow no-break space (U+202F) and non-breaking space (U+00A0) with regular space
	s = strings.ReplaceAll(s, "\u202f", " ")
	s = strings.ReplaceAll(s, "\u00a0", " ")
	// Strip leading directional marks (LTR/RTL/LRE/RLE/PDF/LRI/RLI/FSI/PDI/BOM)
	return strings.TrimLeft(s, "\uFEFF\u200e\u200f\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069")
}

func matchHeaderLine(line string) (dateStr, timeStr, rest string, ok bool) {
	if m := reAndroidHeader.FindStringSubmatch(line); len(m) == 4 {
		return m[1], m[2], m[3], true
	}
	if m := reIOSHeader.FindStringSubmatch(line); len(m) == 4 {
		return m[1], m[2], m[3], true
	}
	return "", "", "", false
}

func splitSenderBody(rest string) (sender, body string, ok bool) {
	rest = cleanInvisiblePrefix(rest)
	idx := strings.Index(rest, ": ")
	if idx <= 0 {
		// Handle "Sender:" with empty or trailing colon edge case
		if strings.HasSuffix(rest, ":") {
			return "", "", false
		}
		return "", "", false
	}
	sender = strings.TrimSpace(rest[:idx])
	body = cleanInvisiblePrefix(rest[idx+2:])
	if sender == "" {
		return "", "", false
	}
	return sender, body, true
}

func isSystemPlaceholder(sender, body string) bool {
	lower := strings.ToLower(strings.TrimSpace(body))
	if strings.Contains(lower, "messages and calls are end-to-end encrypted") ||
		strings.Contains(lower, "pesan dan panggilan terenkripsi secara end-to-end") {
		return true
	}
	return false
}

func deriveChatNameFromFileName(fileName string) string {
	base := filepath.Base(strings.TrimSpace(fileName))
	if base == "" || base == "." {
		return ""
	}
	ext := filepath.Ext(base)
	name := strings.TrimSuffix(base, ext)
	prefixes := []string{
		"WhatsApp Chat with ",
		"Chat WhatsApp dengan ",
		"WhatsApp Chat - ",
		"WhatsApp Chat_",
		"_chat",
	}
	for _, p := range prefixes {
		if strings.HasPrefix(strings.ToLower(name), strings.ToLower(p)) {
			name = strings.TrimSpace(name[len(p):])
			break
		}
	}
	return strings.TrimSpace(name)
}

func parseWhatsAppTimestamp(dateStr, timeStr string) int64 {
	// Split date on /, -, or .
	sep := "/"
	if strings.Contains(dateStr, "-") {
		sep = "-"
	} else if strings.Contains(dateStr, ".") {
		sep = "."
	}
	parts := strings.Split(dateStr, sep)
	if len(parts) != 3 {
		return time.Now().Unix()
	}
	a, _ := strconv.Atoi(parts[0])
	b, _ := strconv.Atoi(parts[1])
	yr, _ := strconv.Atoi(parts[2])
	if yr < 100 {
		yr += 2000
	}

	// Parse time (supports HH.mm, HH:mm, HH.mm.ss, HH:mm:ss, with optional AM/PM)
	tsClean := strings.TrimSpace(strings.ToUpper(timeStr))
	isAM := strings.HasSuffix(tsClean, "AM")
	isPM := strings.HasSuffix(tsClean, "PM")
	if isAM {
		tsClean = strings.TrimSpace(strings.TrimSuffix(tsClean, "AM"))
	} else if isPM {
		tsClean = strings.TrimSpace(strings.TrimSuffix(tsClean, "PM"))
	}
	tsClean = strings.ReplaceAll(tsClean, ".", ":")
	tParts := strings.Split(tsClean, ":")
	hour, min, sec := 0, 0, 0
	if len(tParts) >= 2 {
		hour, _ = strconv.Atoi(tParts[0])
		min, _ = strconv.Atoi(tParts[1])
	}
	if len(tParts) >= 3 {
		sec, _ = strconv.Atoi(tParts[2])
	}
	if isPM && hour < 12 {
		hour += 12
	} else if isAM && hour == 12 {
		hour = 0
	}

	// Determine day vs month cleanly:
	// - If a > 12 -> definitely dd/MM
	// - Else if b > 12 -> definitely MM/dd (US format)
	// - Else if AM/PM with colon time -> US MM/dd convention; otherwise default dd/MM (Indonesia/EU)
	day, month := a, b
	if a <= 12 && b > 12 {
		month, day = a, b
	} else if a <= 12 && b <= 12 && (isAM || isPM) && strings.Contains(timeStr, ":") {
		month, day = a, b
	}
	if month < 1 || month > 12 {
		month = 1
	}
	if day < 1 || day > 31 {
		day = 1
	}

	t := time.Date(yr, time.Month(month), day, hour, min, sec, 0, time.Local)
	return t.Unix()
}
