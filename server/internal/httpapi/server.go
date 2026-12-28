package httpapi

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"

	"easychat/server/internal/auth"
	"easychat/server/internal/config"
	"easychat/server/internal/media"
	"easychat/server/internal/relay"
	"easychat/server/internal/storage"
)

// Server 封装 EasyChat 盲化中转服务的全部 HTTP 与 WebSocket 路由。
type Server struct {
	cfg   config.Config
	store *storage.SQLiteStore
	auth  *auth.Authenticator
	media media.Store
	hub   *relay.Hub
	nowFn func() time.Time
}

// NewServer 构造 HTTP API 服务。
func NewServer(cfg config.Config, store *storage.SQLiteStore, authenticator *auth.Authenticator, mediaStore media.Store, hub *relay.Hub) *Server {
	return &Server{
		cfg:   cfg,
		store: store,
		auth:  authenticator,
		media: mediaStore,
		hub:   hub,
		nowFn: func() time.Time { return time.Now().UTC() },
	}
}

// SetClock 供测试注入可控时钟。
func (s *Server) SetClock(fn func() time.Time) {
	if fn != nil {
		s.nowFn = fn
	}
}

// Handler 返回注册好全部路由的 http.Handler。
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.handleHealthz)

	mux.HandleFunc("POST /v1/auth/challenge", s.handleAuthChallenge)
	mux.HandleFunc("POST /v1/auth/verify", s.handleAuthVerify)

	mux.HandleFunc("POST /v1/pair/create", s.requireAuth(s.handlePairCreate))
	mux.HandleFunc("POST /v1/pair/claim", s.requireAuth(s.handlePairClaim))

	mux.HandleFunc("POST /v1/prekeys", s.requireAuth(s.handleUpsertPreKeys))
	mux.HandleFunc("GET /v1/prekeys/{mailbox_id}", s.requireAuth(s.handlePopPreKeys))

	mux.HandleFunc("POST /v1/delivery-tokens", s.requireAuth(s.handleRegisterDeliveryToken))
	mux.HandleFunc("DELETE /v1/delivery-tokens/{token_hash}", s.requireAuth(s.handleRevokeDeliveryToken))

	mux.HandleFunc("POST /v1/messages", s.handleSendMessage)
	mux.HandleFunc("GET /v1/messages", s.requireAuth(s.handlePullMessages))
	mux.HandleFunc("POST /v1/messages/ack", s.requireAuth(s.handleAckMessage))

	mux.HandleFunc("POST /v1/media/init", s.requireAuth(s.handleMediaInit))
	mux.HandleFunc("POST /v1/media/complete", s.requireAuth(s.handleMediaComplete))
	mux.HandleFunc("GET /v1/media/download", s.requireAuth(s.handleMediaDownload))

	mux.HandleFunc("GET /v1/ws", s.handleWS)
	return mux
}

// RunPurge 执行一次过期数据与关联 R2 对象的物理清理。
func (s *Server) RunPurge(ctx context.Context) (storage.PurgeResult, error) {
	res, err := s.store.PurgeExpired(ctx, s.nowFn())
	if err != nil {
		return res, err
	}
	for _, key := range res.DeletedObjectKeys {
		_ = s.media.DeleteObject(ctx, key)
	}
	return res, nil
}

type authedHandler func(w http.ResponseWriter, r *http.Request, mailboxID string)

func (s *Server) requireAuth(next authedHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		mb, err := s.extractMailboxFromRequest(r)
		if err != nil {
			writeJSONError(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		next(w, r, mb)
	}
}

func (s *Server) extractMailboxFromRequest(r *http.Request) (string, error) {
	token := ""
	authz := r.Header.Get("Authorization")
	if strings.HasPrefix(authz, "Bearer ") {
		token = strings.TrimSpace(strings.TrimPrefix(authz, "Bearer "))
	}
	if token == "" {
		token = strings.TrimSpace(r.URL.Query().Get("token"))
	}
	if token == "" {
		return "", auth.ErrInvalidToken
	}
	return s.auth.VerifyToken(token, s.nowFn())
}

func (s *Server) decodeJSON(w http.ResponseWriter, r *http.Request, dst any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, s.cfg.MaxRequestBodySize)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid JSON payload")
		return false
	}
	return true
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeJSONError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}

func (s *Server) handleHealthz(w http.ResponseWriter, r *http.Request) {
	cnt, err := s.store.PendingEnvelopeCount(r.Context())
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "storage unavailable")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"status":              "ok",
		"pending_envelopes":   cnt,
		"max_ttl_seconds":     int64(s.cfg.MaxTTL.Seconds()),
		"r2_bucket":           s.cfg.R2Bucket,
		"server_time_unix_ms": s.nowFn().UnixMilli(),
	})
}

func (s *Server) handleAuthChallenge(w http.ResponseWriter, r *http.Request) {
	var req struct {
		MailboxID  string `json:"mailbox_id"`
		Ed25519Pub string `json:"ed25519_pub"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	ch, err := s.auth.IssueChallenge(req.MailboxID, req.Ed25519Pub, s.nowFn())
	if err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid mailbox or public key")
		return
	}
	writeJSON(w, http.StatusOK, ch)
}

func (s *Server) handleAuthVerify(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ChallengeID string `json:"challenge_id"`
		MailboxID   string `json:"mailbox_id"`
		Ed25519Pub  string `json:"ed25519_pub"`
		Signature   string `json:"signature"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	token, exp, err := s.auth.VerifyAndIssueToken(req.ChallengeID, req.MailboxID, req.Ed25519Pub, req.Signature, s.nowFn())
	if err != nil {
		writeJSONError(w, http.StatusUnauthorized, "authentication failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"token":      token,
		"expires_at": exp,
	})
}

func randomHex(n int) (string, error) {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

func generatePairCode() (string, error) {
	raw, err := randomHex(4)
	if err != nil {
		return "", err
	}
	up := strings.ToUpper(raw)
	return fmt.Sprintf("EC-%s-%s", up[:4], up[4:8]), nil
}

func (s *Server) handlePairCreate(w http.ResponseWriter, r *http.Request, mailboxID string) {
	var req struct {
		PayloadJSON string `json:"payload_json"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	if req.PayloadJSON == "" {
		writeJSONError(w, http.StatusBadRequest, "payload_json is required")
		return
	}
	code, err := generatePairCode()
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to generate pair code")
		return
	}
	now := s.nowFn()
	rec := storage.PairRecord{
		Code:          code,
		MailboxID:     mailboxID,
		PayloadJSON:   req.PayloadJSON,
		CreatedAtUnix: now.Unix(),
		ExpiresAtUnix: now.Add(s.cfg.PairCodeTTL).Unix(),
	}
	if err := s.store.CreatePairCode(r.Context(), rec); err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to store pair code")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"code":       rec.Code,
		"expires_at": rec.ExpiresAtUnix,
	})
}

func (s *Server) handlePairClaim(w http.ResponseWriter, r *http.Request, _ string) {
	var req struct {
		Code string `json:"code"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	rec, err := s.store.ClaimPairCode(r.Context(), strings.TrimSpace(req.Code), s.nowFn())
	if errors.Is(err, storage.ErrNotFound) {
		writeJSONError(w, http.StatusNotFound, "pair code not found or expired")
		return
	}
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to claim pair code")
		return
	}
	writeJSON(w, http.StatusOK, rec)
}

func (s *Server) handleUpsertPreKeys(w http.ResponseWriter, r *http.Request, mailboxID string) {
	var req struct {
		IdentityPub     string                       `json:"identity_pub"`
		SignedPreKeyID  int64                        `json:"signed_prekey_id"`
		SignedPreKey    string                       `json:"signed_prekey"`
		SignedPreKeySig string                       `json:"signed_prekey_sig"`
		OneTimePreKeys  []storage.OneTimePreKeyInput `json:"one_time_prekeys"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	bundle := storage.PreKeyBundle{
		MailboxID:       mailboxID,
		IdentityPubB64:  req.IdentityPub,
		SignedPreKeyID:  req.SignedPreKeyID,
		SignedPreKeyB64: req.SignedPreKey,
		SignedPreKeySig: req.SignedPreKeySig,
	}
	if err := s.store.UpsertPreKeyBundle(r.Context(), bundle, req.OneTimePreKeys, s.nowFn()); err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to store prekeys")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handlePopPreKeys(w http.ResponseWriter, r *http.Request, _ string) {
	target := r.PathValue("mailbox_id")
	bundle, err := s.store.PopPreKeyBundle(r.Context(), target)
	if errors.Is(err, storage.ErrNotFound) {
		writeJSONError(w, http.StatusNotFound, "prekey bundle not found")
		return
	}
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to fetch prekey bundle")
		return
	}
	writeJSON(w, http.StatusOK, bundle)
}

func (s *Server) handleRegisterDeliveryToken(w http.ResponseWriter, r *http.Request, mailboxID string) {
	var req struct {
		Token string `json:"token"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	if len(req.Token) < 16 {
		writeJSONError(w, http.StatusBadRequest, "delivery token must be at least 16 characters")
		return
	}
	hash, err := s.store.RegisterDeliveryToken(r.Context(), mailboxID, req.Token, s.nowFn())
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to register delivery token")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]string{"token_hash": hash})
}

func (s *Server) handleRevokeDeliveryToken(w http.ResponseWriter, r *http.Request, mailboxID string) {
	hash := r.PathValue("token_hash")
	err := s.store.RevokeDeliveryToken(r.Context(), mailboxID, hash, s.nowFn())
	if errors.Is(err, storage.ErrNotFound) {
		writeJSONError(w, http.StatusNotFound, "delivery token not found")
		return
	}
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to revoke delivery token")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"revoked": true})
}

func (s *Server) handleSendMessage(w http.ResponseWriter, r *http.Request) {
	var req struct {
		MsgID              string `json:"msg_id"`
		RecipientMailboxID string `json:"recipient_mailbox_id"`
		SenderMailboxID    string `json:"sender_mailbox_id"`
		DeliveryToken      string `json:"delivery_token"`
		MessageType        int    `json:"message_type"`
		Ciphertext         []byte `json:"ciphertext"`
		AttachmentKey      string `json:"attachment_key"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	if req.MsgID == "" || req.RecipientMailboxID == "" || len(req.Ciphertext) == 0 {
		writeJSONError(w, http.StatusBadRequest, "msg_id, recipient_mailbox_id and ciphertext are required")
		return
	}
	if err := s.store.ValidateDeliveryToken(r.Context(), req.RecipientMailboxID, req.DeliveryToken); err != nil {
		writeJSONError(w, http.StatusForbidden, "invalid or revoked delivery token")
		return
	}

	now := s.nowFn()
	env := storage.Envelope{
		MsgID:              req.MsgID,
		RecipientMailboxID: req.RecipientMailboxID,
		SenderMailboxID:    req.SenderMailboxID,
		MessageType:        req.MessageType,
		Ciphertext:         req.Ciphertext,
		AttachmentKey:      req.AttachmentKey,
		CreatedAtUnix:      now.Unix(),
		ExpiresAtUnix:      now.Add(s.cfg.MaxTTL).Unix(),
	}
	seq, dup, err := s.store.EnqueueEnvelope(r.Context(), env)
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to enqueue envelope")
		return
	}
	env.InboxSeq = seq

	if !dup {
		s.hub.PushEnvelope(r.Context(), env)
	}
	writeJSON(w, http.StatusAccepted, map[string]any{
		"msg_id":    req.MsgID,
		"inbox_seq": seq,
		"duplicate": dup,
	})
}

func (s *Server) handlePullMessages(w http.ResponseWriter, r *http.Request, mailboxID string) {
	afterSeq, _ := strconv.ParseInt(r.URL.Query().Get("after_seq"), 10, 64)
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 || limit > 100 {
		limit = 50
	}
	envs, err := s.store.PullSince(r.Context(), mailboxID, afterSeq, limit, s.nowFn())
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to pull envelopes")
		return
	}
	if envs == nil {
		envs = []storage.Envelope{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"envelopes": envs,
		"has_more":  len(envs) == limit,
	})
}

func (s *Server) handleAckMessage(w http.ResponseWriter, r *http.Request, mailboxID string) {
	var req struct {
		InboxSeq int64  `json:"inbox_seq"`
		MsgID    string `json:"msg_id"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	if req.InboxSeq <= 0 || req.MsgID == "" {
		writeJSONError(w, http.StatusBadRequest, "inbox_seq and msg_id are required")
		return
	}
	attKey, deleted, err := s.store.AckAndDestroy(r.Context(), mailboxID, req.InboxSeq, req.MsgID)
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to acknowledge envelope")
		return
	}
	if attKey != "" {
		_ = s.media.DeleteObject(r.Context(), attKey)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"destroyed": deleted,
		"inbox_seq": req.InboxSeq,
		"msg_id":    req.MsgID,
	})
}

func (s *Server) handleMediaInit(w http.ResponseWriter, r *http.Request, mailboxID string) {
	var req struct {
		Kind      string `json:"kind"`
		SizeBytes int64  `json:"size_bytes"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	partCount, err := media.ValidateMediaQuota(req.Kind, req.SizeBytes, s.cfg)
	if err != nil {
		writeJSONError(w, http.StatusBadRequest, err.Error())
		return
	}

	blobID, err := randomHex(16)
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to allocate blob id")
		return
	}
	objectKey := "tmp/" + blobID
	initRes, err := s.media.InitMultipartUpload(r.Context(), objectKey, partCount, 30*time.Minute)
	if err != nil {
		writeJSONError(w, http.StatusBadGateway, "failed to initialize R2 multipart upload")
		return
	}

	now := s.nowFn()
	exp := now.Add(s.cfg.MaxTTL).Unix()
	if err := s.store.SaveAttachmentLease(r.Context(), storage.AttachmentLease{
		BlobID:        blobID,
		ObjectKey:     objectKey,
		UploadID:      initRes.UploadID,
		OwnerMailbox:  mailboxID,
		Kind:          req.Kind,
		SizeBytes:     req.SizeBytes,
		PartCount:     partCount,
		Completed:     false,
		ExpiresAtUnix: exp,
	}, now); err != nil {
		_ = s.media.AbortMultipartUpload(r.Context(), objectKey, initRes.UploadID)
		writeJSONError(w, http.StatusInternalServerError, "failed to record attachment lease")
		return
	}

	writeJSON(w, http.StatusCreated, map[string]any{
		"blob_id":    blobID,
		"upload_id":  initRes.UploadID,
		"object_key": objectKey,
		"chunk_size": s.cfg.ChunkSizeBytes,
		"part_count": partCount,
		"part_urls":  initRes.PartURLs,
		"expires_at": exp,
	})
}

func (s *Server) handleMediaComplete(w http.ResponseWriter, r *http.Request, mailboxID string) {
	var req struct {
		BlobID   string                `json:"blob_id"`
		UploadID string                `json:"upload_id"`
		Parts    []media.CompletedPart `json:"parts"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	lease, err := s.store.GetAttachmentLease(r.Context(), req.BlobID, s.nowFn())
	if errors.Is(err, storage.ErrNotFound) {
		writeJSONError(w, http.StatusNotFound, "attachment lease not found")
		return
	}
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to read attachment lease")
		return
	}
	if lease.OwnerMailbox != mailboxID || lease.UploadID != req.UploadID {
		writeJSONError(w, http.StatusForbidden, "forbidden")
		return
	}
	if err := s.media.CompleteMultipartUpload(r.Context(), lease.ObjectKey, lease.UploadID, req.Parts); err != nil {
		writeJSONError(w, http.StatusBadGateway, "failed to complete R2 multipart upload")
		return
	}
	if _, err := s.store.MarkAttachmentCompleted(r.Context(), req.BlobID, mailboxID); err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to mark lease completed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"blob_id":    lease.BlobID,
		"object_key": lease.ObjectKey,
		"completed":  true,
	})
}

func (s *Server) handleMediaDownload(w http.ResponseWriter, r *http.Request, _ string) {
	blobID := strings.TrimSpace(r.URL.Query().Get("blob_id"))
	if blobID == "" {
		writeJSONError(w, http.StatusBadRequest, "blob_id is required")
		return
	}
	lease, err := s.store.GetAttachmentLease(r.Context(), blobID, s.nowFn())
	if errors.Is(err, storage.ErrNotFound) || !lease.Completed {
		writeJSONError(w, http.StatusNotFound, "attachment not found")
		return
	}
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to read attachment lease")
		return
	}
	url, err := s.media.PresignDownload(r.Context(), lease.ObjectKey, 15*time.Minute)
	if err != nil {
		writeJSONError(w, http.StatusBadGateway, "failed to presign download URL")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"blob_id":      lease.BlobID,
		"object_key":   lease.ObjectKey,
		"download_url": url,
	})
}

type wsClientFrame struct {
	Type     string `json:"type"`
	AfterSeq int64  `json:"after_seq"`
	Limit    int    `json:"limit"`
	InboxSeq int64  `json:"inbox_seq"`
	MsgID    string `json:"msg_id"`
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request) {
	mailboxID, err := s.extractMailboxFromRequest(r)
	if err != nil {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		InsecureSkipVerify: false,
	})
	if err != nil {
		return
	}
	defer func() { _ = conn.CloseNow() }()

	cc := s.hub.Register(mailboxID, conn)
	defer s.hub.Unregister(cc)

	ctx := r.Context()
	for {
		_, payload, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var frame wsClientFrame
		if err := json.Unmarshal(payload, &frame); err != nil {
			_ = cc.SendJSON(ctx, map[string]string{"type": "error", "error": "invalid frame"})
			continue
		}
		switch frame.Type {
		case "ping":
			_ = cc.SendJSON(ctx, map[string]any{"type": "pong", "ts_unix_ms": s.nowFn().UnixMilli()})
		case "pull_since":
			limit := frame.Limit
			if limit <= 0 || limit > 100 {
				limit = 50
			}
			envs, err := s.store.PullSince(ctx, mailboxID, frame.AfterSeq, limit, s.nowFn())
			if err != nil {
				_ = cc.SendJSON(ctx, map[string]string{"type": "error", "error": "pull failed"})
				continue
			}
			if envs == nil {
				envs = []storage.Envelope{}
			}
			_ = cc.SendJSON(ctx, map[string]any{
				"type":      "pull_resp",
				"envelopes": envs,
				"has_more":  len(envs) == limit,
			})
		case "ack":
			attKey, deleted, err := s.store.AckAndDestroy(ctx, mailboxID, frame.InboxSeq, frame.MsgID)
			if err != nil {
				_ = cc.SendJSON(ctx, map[string]string{"type": "error", "error": "ack failed"})
				continue
			}
			if attKey != "" {
				_ = s.media.DeleteObject(ctx, attKey)
			}
			_ = cc.SendJSON(ctx, map[string]any{
				"type":      "ack_ok",
				"inbox_seq": frame.InboxSeq,
				"msg_id":    frame.MsgID,
				"destroyed": deleted,
			})
		default:
			_ = cc.SendJSON(ctx, map[string]string{"type": "error", "error": "unknown frame type"})
		}
	}
}
