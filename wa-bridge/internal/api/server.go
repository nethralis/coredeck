package api

import (
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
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
	return s.authMiddleware(s.mux)
}

func (s *Server) authMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if s.token != "" {
			got := ""
			if auth := r.Header.Get("Authorization"); strings.HasPrefix(auth, "Bearer ") {
				got = strings.TrimSpace(strings.TrimPrefix(auth, "Bearer "))
			} else if r.URL.Path == "/ws" {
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
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "messages": msgs})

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
