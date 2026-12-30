package api

import (
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/gorilla/websocket"

	"coredeck.local/wa-bridge/internal/guard"
	"coredeck.local/wa-bridge/internal/store"
	"coredeck.local/wa-bridge/internal/wa"
)

// Server exposes the loopback-only HTTP + WebSocket IPC API protected by per-launch bearer token.
type Server struct {
	backend  wa.Backend
	token    string
	upgrader websocket.Upgrader
	mux      *http.ServeMux
}

func NewServer(backend wa.Backend, token string) *Server {
	s := &Server{
		backend: backend,
		token:   token,
		upgrader: websocket.Upgrader{
			CheckOrigin: func(r *http.Request) bool { return true },
		},
		mux: http.NewServeMux(),
	}
	s.registerRoutes()
	return s
}

func (s *Server) Handler() http.Handler {
	return s.authMiddleware(s.prefixAliasMiddleware(s.mux))
}

// prefixAliasMiddleware normalizes `/api/wa/...` to `/...` so both `/api/wa/*` and short loopback paths work identically.
func (s *Server) prefixAliasMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/api/wa/") {
			r2 := r.Clone(r.Context())
			r2.URL.Path = strings.TrimPrefix(r.URL.Path, "/api/wa")
			if r2.URL.RawPath != "" && strings.HasPrefix(r2.URL.RawPath, "/api/wa/") {
				r2.URL.RawPath = strings.TrimPrefix(r2.URL.RawPath, "/api/wa")
			}
			next.ServeHTTP(w, r2)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) authMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if s.token != "" {
			got := ""
			if auth := r.Header.Get("Authorization"); strings.HasPrefix(auth, "Bearer ") {
				got = strings.TrimSpace(strings.TrimPrefix(auth, "Bearer "))
			} else if r.URL.Path == "/ws" || r.URL.Path == "/api/wa/ws" {
				got = r.URL.Query().Get("token")
			}
			if subtle.ConstantTimeCompare([]byte(got), []byte(s.token)) != 1 {
				writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": "unauthorized"})
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) registerRoutes() {
	s.mux.HandleFunc("/health", s.handleHealth)
	s.mux.HandleFunc("/status", s.handleStatus)
	s.mux.HandleFunc("/pair/qr", s.handlePairQR)
	s.mux.HandleFunc("/pair/code", s.handlePairCode)
	s.mux.HandleFunc("/logout", s.handleLogout)
	s.mux.HandleFunc("/sync-metadata", s.handleSyncMetadata)
	s.mux.HandleFunc("/avatar", s.handleAvatar)
	s.mux.HandleFunc("/stickers", s.handleListStickers)
	s.mux.HandleFunc("/stickers/", s.handleStickerSubroutes)
	s.mux.HandleFunc("/import-export", s.handleImportExport)
	s.mux.HandleFunc("/chats", s.handleListChats)
	s.mux.HandleFunc("/chats/", s.handleChatSubroutes)
	s.mux.HandleFunc("/search", s.handleSearch)
	s.mux.HandleFunc("/messages/", s.handleMessageSubroutes)
	s.mux.HandleFunc("/ws", s.handleWS)
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	st := s.backend.Status()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"connected": st.Connected,
		"paired":    st.Paired,
		"jid":       st.JID,
		"lid":       st.LID,
		"phone":     st.Phone,
		"pushName":  st.PushName,
	})
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.backend.Status())
}

func (s *Server) handlePairQR(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
		return
	}
	code, err := s.backend.StartQRPairing(r.Context())
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "qr": code, "status": "qr_ready"})
}

func (s *Server) handlePairCode(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
		return
	}
	var req struct {
		Phone string `json:"phone"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)
	code, err := s.backend.RequestPairingCode(r.Context(), req.Phone)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "code": code})
}

func (s *Server) handleLogout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
		return
	}
	if err := s.backend.Logout(r.Context()); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleSyncMetadata(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
		return
	}
	res, err := s.backend.SyncMetadata(r.Context())
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleAvatar(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
		return
	}
	jid := strings.TrimSpace(r.URL.Query().Get("jid"))
	if jid == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "jid_required"})
		return
	}
	raw, mime, err := s.backend.GetAvatar(r.Context(), jid)
	if err != nil || len(raw) == 0 {
		code := http.StatusNotFound
		if err != nil && !errors.Is(err, wa.ErrAvatarNotFound) {
			code = http.StatusNotFound
		}
		writeJSON(w, code, map[string]any{"ok": false, "error": "avatar_not_found"})
		return
	}
	if mime == "" {
		mime = "image/jpeg"
	}
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, max-age=3600")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(raw)
}

func (s *Server) handleListStickers(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
		return
	}
	recent, favorite, err := s.backend.Store().ListStickers(100)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"recent":   recent,
		"favorite": favorite,
	})
}

func (s *Server) handleStickerSubroutes(w http.ResponseWriter, r *http.Request) {
	trimmed := strings.TrimPrefix(r.URL.Path, "/stickers/")
	if trimmed == "favorite" {
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		var req struct {
			ID       string `json:"id"`
			Favorite bool   `json:"favorite"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || strings.TrimSpace(req.ID) == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "sticker_id_required"})
			return
		}
		st, err := s.backend.Store().SetStickerFavorite(req.ID, req.Favorite)
		if err != nil {
			writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "sticker": st})
		return
	}

	slash := strings.LastIndex(trimmed, "/")
	if slash <= 0 {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "not_found"})
		return
	}
	stickerID, err := url.PathUnescape(trimmed[:slash])
	action := trimmed[slash+1:]
	if err != nil || stickerID == "" || action != "file" {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "not_found"})
		return
	}
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
		return
	}
	if resolvedID, ok := s.backend.Store().ResolveStickerID(stickerID); ok {
		stickerID = resolvedID
	}
	raw, mime, err := s.backend.GetStickerFile(r.Context(), stickerID)
	if err != nil || len(raw) == 0 {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "sticker_not_found"})
		return
	}
	if mime == "" {
		mime = "image/webp"
	}
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, max-age=86400")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(raw)
}

func (s *Server) handleImportExport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
		return
	}

	var fileName, chatName, jid string
	var rawBytes []byte

	ct := strings.ToLower(r.Header.Get("Content-Type"))
	if strings.HasPrefix(ct, "multipart/form-data") {
		if err := r.ParseMultipartForm(64 << 20); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid_multipart"})
			return
		}
		file, header, err := r.FormFile("file")
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "file_required"})
			return
		}
		defer file.Close()
		fileName = header.Filename
		chatName = r.FormValue("chatName")
		jid = r.FormValue("jid")
		rawBytes, err = io.ReadAll(io.LimitReader(file, 64<<20))
		if err != nil || len(rawBytes) == 0 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "empty_file"})
			return
		}
	} else {
		var req struct {
			FileName   string `json:"fileName"`
			DataBase64 string `json:"dataBase64"`
			ChatName   string `json:"chatName"`
			JID        string `json:"jid"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 80<<20)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid_json"})
			return
		}
		decoded, err := base64.StdEncoding.DecodeString(req.DataBase64)
		if err != nil || len(decoded) == 0 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid_base64"})
			return
		}
		fileName = req.FileName
		chatName = req.ChatName
		jid = req.JID
		rawBytes = decoded
	}

	res, err := s.backend.ImportExport(r.Context(), fileName, rawBytes, chatName, jid)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleListChats(w http.ResponseWriter, r *http.Request) {
	filter := r.URL.Query().Get("filter")
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	offset, _ := strconv.Atoi(r.URL.Query().Get("offset"))
	chats, err := s.backend.Store().ListChats(filter, limit, offset)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "chats": chats})
}

func (s *Server) handleSearch(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query().Get("q")
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	res, err := s.backend.Store().SearchFTS(q, limit)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleChatSubroutes(w http.ResponseWriter, r *http.Request) {
	trimmed := strings.TrimPrefix(r.URL.Path, "/chats/")
	slash := strings.LastIndex(trimmed, "/")
	if slash <= 0 {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "not_found"})
		return
	}
	rawJID := trimmed[:slash]
	action := trimmed[slash+1:]
	chatJID, err := url.PathUnescape(rawJID)
	if err != nil || chatJID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid_jid"})
		return
	}

	switch action {
	case "messages":
		before, _ := strconv.ParseInt(r.URL.Query().Get("before"), 10, 64)
		limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
		msgs, err := s.backend.Store().ListMessages(chatJID, before, limit)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		resp := map[string]any{"ok": true, "messages": msgs}
		if chat, _ := s.backend.Store().GetChat(chatJID); chat != nil && (chat.PinnedMessageID != "" || chat.PinnedMessageText != "") {
			resp["pinnedMessage"] = store.PinnedMessage{
				ID:   chat.PinnedMessageID,
				Text: chat.PinnedMessageText,
			}
		}
		writeJSON(w, http.StatusOK, resp)

	case "backfill":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		if err := s.backend.RequestBackfill(r.Context(), chatJID); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	case "send":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		if ok, retry := s.backend.RateLimiter().Allow(1); !ok {
			w.Header().Set("Retry-After", strconv.Itoa(int(retry.Seconds())+1))
			writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited"})
			return
		}
		var req struct {
			Text     string `json:"text"`
			QuotedID string `json:"quotedId"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if strings.TrimSpace(req.Text) == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "empty_text"})
			return
		}
		id, ts, err := s.backend.SendText(r.Context(), chatJID, req.Text, req.QuotedID)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "messageId": id, "timestamp": ts})

	case "send-media":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		if ok, retry := s.backend.RateLimiter().Allow(1); !ok {
			w.Header().Set("Retry-After", strconv.Itoa(int(retry.Seconds())+1))
			writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited"})
			return
		}
		var req struct {
			DataBase64  string `json:"dataBase64"`
			MediaType   string `json:"mediaType"`
			MimeType    string `json:"mimeType"`
			FileName    string `json:"fileName"`
			Caption     string `json:"caption"`
			PTT         bool   `json:"ptt"`
			DurationSec int    `json:"durationSec"`
			QuotedID    string `json:"quotedId"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid_json"})
			return
		}
		rawBytes, err := base64.StdEncoding.DecodeString(req.DataBase64)
		if err != nil || len(rawBytes) == 0 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid_media_data"})
			return
		}
		id, ts, err := s.backend.SendMedia(r.Context(), chatJID, rawBytes, req.MediaType, req.MimeType, req.FileName, req.Caption, req.PTT, req.DurationSec, req.QuotedID)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "messageId": id, "timestamp": ts})

	case "send-sticker":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		if ok, retry := s.backend.RateLimiter().Allow(1); !ok {
			w.Header().Set("Retry-After", strconv.Itoa(int(retry.Seconds())+1))
			writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited"})
			return
		}
		var req struct {
			StickerID  string `json:"stickerId"`
			DataBase64 string `json:"dataBase64"`
			MimeType   string `json:"mimeType"`
			Animated   bool   `json:"animated"`
			ReplyToID  string `json:"replyToId"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid_json"})
			return
		}
		var rawBytes []byte
		if strings.TrimSpace(req.DataBase64) != "" {
			decoded, err := base64.StdEncoding.DecodeString(req.DataBase64)
			if err != nil || len(decoded) == 0 {
				writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid_sticker_data"})
				return
			}
			rawBytes = decoded
		}
		if len(rawBytes) == 0 && strings.TrimSpace(req.StickerID) == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "sticker_id_or_data_required"})
			return
		}
		id, ts, err := s.backend.SendSticker(r.Context(), chatJID, req.StickerID, rawBytes, req.MimeType, req.Animated, req.ReplyToID)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "messageId": id, "timestamp": ts})

	case "flags":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		var patch store.ChatFlagPatch
		_ = json.NewDecoder(r.Body).Decode(&patch)
		chat, err := s.backend.Store().PatchChatFlags(chatJID, patch)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "chat": chat})

	case "read":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		if err := s.backend.MarkRead(r.Context(), chatJID); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	case "typing":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		var req struct {
			Typing bool `json:"typing"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if err := s.backend.SendTyping(r.Context(), chatJID, req.Typing); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	default:
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "unknown_chat_action"})
	}
}

func (s *Server) handleMessageSubroutes(w http.ResponseWriter, r *http.Request) {
	trimmed := strings.TrimPrefix(r.URL.Path, "/messages/")
	slash := strings.LastIndex(trimmed, "/")
	if slash <= 0 {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "not_found"})
		return
	}
	msgID, err := url.PathUnescape(trimmed[:slash])
	if err != nil || msgID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid_message_id"})
		return
	}
	action := trimmed[slash+1:]

	switch action {
	case "react":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		var req struct {
			ChatJID string `json:"chatJid"`
			Emoji   string `json:"emoji"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if err := s.backend.React(r.Context(), msgID, req.ChatJID, req.Emoji); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	case "edit":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		var req struct {
			ChatJID string `json:"chatJid"`
			Text    string `json:"text"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if strings.TrimSpace(req.Text) == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "empty_text"})
			return
		}
		existing, _ := s.backend.Store().GetMessage(msgID)
		if existing != nil && !existing.FromMe {
			writeJSON(w, http.StatusForbidden, map[string]any{"ok": false, "error": "forbidden_not_sender"})
			return
		}
		if existing != nil && !guard.CanEditMessage(existing.Timestamp, time.Now()) {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "edit_window_expired"})
			return
		}
		if err := s.backend.EditMessage(r.Context(), msgID, req.ChatJID, req.Text); err != nil {
			if err.Error() == "forbidden_not_sender" {
				writeJSON(w, http.StatusForbidden, map[string]any{"ok": false, "error": err.Error()})
				return
			}
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	case "delete":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		var req struct {
			ChatJID     string `json:"chatJid"`
			ForEveryone bool   `json:"forEveryone"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if err := s.backend.DeleteMessage(r.Context(), msgID, req.ChatJID, req.ForEveryone); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	case "forward":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		var req struct {
			ChatJID    string   `json:"chatJid"`
			TargetJIDs []string `json:"targetJids"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		clean, ok := guard.ValidateForwardTargets(req.TargetJIDs)
		if !ok {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "forward_limit_exceeded"})
			return
		}
		if allowed, retry := s.backend.RateLimiter().Allow(len(clean)); !allowed {
			w.Header().Set("Retry-After", strconv.Itoa(int(retry.Seconds())+1))
			writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited"})
			return
		}
		count, err := s.backend.ForwardMessage(r.Context(), msgID, req.ChatJID, clean)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "forwardedCount": count})

	case "star":
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method_not_allowed"})
			return
		}
		var req struct {
			ChatJID string `json:"chatJid"`
			Starred bool   `json:"starred"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if err := s.backend.StarMessage(r.Context(), msgID, req.ChatJID, req.Starred); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	case "media":
		raw, mime, fname, err := s.backend.DownloadMedia(r.Context(), msgID)
		if err != nil {
			writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		w.Header().Set("Content-Type", mime)
		w.Header().Set("Content-Disposition", `inline; filename="`+fname+`"`)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(raw)

	default:
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "unknown_message_action"})
	}
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request) {
	conn, err := s.upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer conn.Close()

	ch, unsub := s.backend.SubscribeEvents()
	defer unsub()

	// Send initial status snapshot immediately
	_ = conn.WriteJSON(wa.Event{Type: "status", Data: s.backend.Status()})

	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			if _, _, err := conn.ReadMessage(); err != nil {
				return
			}
		}
	}()

	ping := time.NewTicker(25 * time.Second)
	defer ping.Stop()

	for {
		select {
		case ev, ok := <-ch:
			if !ok {
				return
			}
			if err := conn.WriteJSON(ev); err != nil {
				return
			}
		case <-ping.C:
			if err := conn.WriteMessage(websocket.PingMessage, nil); err != nil {
				return
			}
		case <-done:
			return
		}
	}
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
