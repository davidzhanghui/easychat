package httpapi

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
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
	cfg            config.Config
	store          *storage.SQLiteStore
	auth           *auth.Authenticator
	media          media.Store
	hub            *relay.Hub
	nowFn          func() time.Time
	cleanupWake    chan struct{}
	mediaInitLimit *ipRateLimiter
}

// NewServer 构造 HTTP API 服务。
func NewServer(cfg config.Config, store *storage.SQLiteStore, authenticator *auth.Authenticator, mediaStore media.Store, hub *relay.Hub) *Server {
	if cfg.MaxPendingChallenges > 0 {
		authenticator.SetMaxPendingChallenges(cfg.MaxPendingChallenges)
	}
	return &Server{
		cfg:            cfg,
		store:          store,
		auth:           authenticator,
		media:          mediaStore,
		hub:            hub,
		nowFn:          func() time.Time { return time.Now().UTC() },
		cleanupWake:    make(chan struct{}, 1),
		mediaInitLimit: newIPRateLimiter(cfg.MediaInitRateLimitPerIPPerMin, time.Minute),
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
	mux.HandleFunc("POST /v1/media/abort", s.requireAuth(s.handleMediaAbort))
	mux.HandleFunc("GET /v1/media/download", s.requireAuth(s.handleMediaDownload))

	mux.HandleFunc("GET /v1/ws", s.handleWS)
	return mux
}

// RunPurge 执行一次过期数据清理，并通知后台任务执行远端 R2 删除/中止。
func (s *Server) RunPurge(ctx context.Context) (storage.PurgeResult, error) {
	res, err := s.store.PurgeExpired(ctx, s.nowFn())
	if err != nil {
		return res, err
	}
	s.wakeCleanup()
	return res, nil
}

func (s *Server) wakeCleanup() {
	select {
	case s.cleanupWake <- struct{}{}:
	default:
	}
}

// RunCleanupWorker 每个 relayd 实例只启动一个。通知可合并，持久化任务才是事实来源。
func (s *Server) RunCleanupWorker(ctx context.Context) {
	ticker := time.NewTicker(s.cfg.CleanupInterval)
	defer ticker.Stop()
	for ctx.Err() == nil {
		ok, failed := s.ProcessCleanupJobs(ctx)
		if ok+failed > 0 {
			log.Printf("cleanup sweep: succeeded=%d failed=%d", ok, failed)
		}
		if ok+failed >= 100 && ok > 0 {
			continue
		}
		select {
		case <-ctx.Done():
			return
		case <-s.cleanupWake:
		case <-ticker.C:
		}
	}
}

// ProcessCleanupJobs 扫描并幂等执行到期的 R2 清理发件箱任务。
// 返回本轮成功完成的任务数与失败重试的任务数。
func (s *Server) ProcessCleanupJobs(ctx context.Context) (succeeded, failed int) {
	now := s.nowFn()
	jobs, err := s.store.ListDueCleanupJobs(ctx, now, 100)
	if err != nil {
		log.Printf("cleanup list error: %v", sanitizeErr(err))
		return 0, 1
	}
	for _, job := range jobs {
		if ctx.Err() != nil {
			break
		}
		jobCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
		execErr := s.executeCleanupJob(jobCtx, job)
		cancel()
		if execErr == nil {
			if err := s.store.MarkCleanupJobSucceeded(ctx, job.ID); err != nil {
				failed++
				continue
			}
			succeeded++
			continue
		}
		backoff := cleanupBackoff(job.Attempts)
		nextRun := s.nowFn().Add(backoff).Unix()
		if err := s.store.MarkCleanupJobFailed(ctx, job.ID, nextRun, sanitizeErr(execErr)); err != nil {
			log.Printf("cleanup retry persistence failed: %s", sanitizeErr(err))
		}
		failed++
	}
	return succeeded, failed
}

func (s *Server) executeCleanupJob(ctx context.Context, job storage.CleanupJob) error {
	switch job.Op {
	case storage.CleanupOpDeleteObject:
		err := s.media.DeleteObject(ctx, job.ObjectKey)
		if err == nil || media.IsNotFound(err) {
			return nil
		}
		return err
	case storage.CleanupOpAbortMultipart:
		err := s.media.AbortMultipartUpload(ctx, job.ObjectKey, job.UploadID)
		if err == nil {
			return nil
		}
		if !media.IsNotFound(err) {
			return err
		}
		// Abort 返回 NoSuchUpload 时复核远端对象，防止“合并成功但本地未落盘”导致孤儿对象留存
		info, headErr := s.media.HeadObject(ctx, job.ObjectKey)
		if headErr != nil {
			return headErr
		}
		if !info.Exists {
			return nil
		}
		delErr := s.media.DeleteObject(ctx, job.ObjectKey)
		if delErr == nil || media.IsNotFound(delErr) {
			return nil
		}
		// 保留原任务和额度，下一轮再次核实远端对象。
		return delErr
	default:
		return errors.New("unknown_cleanup_op")
	}
}

func cleanupBackoff(attempts int) time.Duration {
	if attempts < 0 {
		attempts = 0
	}
	if attempts > 5 {
		attempts = 5
	}
	d := 30 * time.Second * time.Duration(1<<attempts)
	if d > 15*time.Minute {
		return 15 * time.Minute
	}
	return d
}

func sanitizeErr(err error) string {
	if err == nil {
		return ""
	}
	msg := err.Error()
	// 仅保留短错误摘要，避免在 SQLite 或日志中意外写入签名 URL 或凭证
	if idx := strings.Index(msg, "http"); idx >= 0 {
		msg = strings.TrimSpace(msg[:idx])
	}
	if msg == "" {
		msg = "remote_error"
	}
	if len(msg) > 96 {
		msg = msg[:96]
	}
	return msg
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

// 普通 HTTP API 仅接受 Authorization: Bearer 头，严禁从 URL 查询参数读取凭证防反代日志泄露。
func (s *Server) extractMailboxFromRequest(r *http.Request) (string, error) {
	authz := r.Header.Get("Authorization")
	if !strings.HasPrefix(authz, "Bearer ") {
		return "", auth.ErrInvalidToken
	}
	token := strings.TrimSpace(strings.TrimPrefix(authz, "Bearer "))
	if token == "" {
		return "", auth.ErrInvalidToken
	}
	return s.auth.VerifyToken(token, s.nowFn())
}

// WebSocket 握手允许 Authorization Header 或 ?token=（兼容不支持自定义头的客户端）。
func (s *Server) extractMailboxForWS(r *http.Request) (string, error) {
	if mb, err := s.extractMailboxFromRequest(r); err == nil {
		return mb, nil
	}
	token := strings.TrimSpace(r.URL.Query().Get("token"))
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
	now := s.nowFn()
	cnt, err := s.store.PendingEnvelopeCount(r.Context())
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "storage unavailable")
		return
	}
	cleanupStats, err := s.store.CleanupJobStats(r.Context(), now)
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "storage unavailable")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"status":               "ok",
		"pending_envelopes":    cnt,
		"pending_cleanup_jobs": cleanupStats.PendingCount,
		"cleanup_overdue_jobs": cleanupStats.OverdueCount,
		"max_ttl_seconds":      int64(s.cfg.MaxTTL.Seconds()),
		"server_time_unix_ms":  now.UnixMilli(),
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
	if errors.Is(err, auth.ErrChallengeLimitExceeded) {
		writeJSONError(w, http.StatusTooManyRequests, "too many pending challenges")
		return
	}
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

func isValidBlobID(blobID string) bool {
	if len(blobID) != 32 {
		return false
	}
	for i := 0; i < len(blobID); i++ {
		c := blobID[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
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
		RegistrationID  uint32                       `json:"registration_id"`
		IdentityPub     string                       `json:"identity_pub"`
		SignedPreKeyID  int64                        `json:"signed_prekey_id"`
		SignedPreKey    string                       `json:"signed_prekey"`
		SignedPreKeySig string                       `json:"signed_prekey_sig"`
		OneTimePreKeys  []storage.OneTimePreKeyInput `json:"one_time_prekeys"`
		KyberPreKeyID   uint32                       `json:"kyber_prekey_id"`
		KyberPreKey     string                       `json:"kyber_prekey"`
		KyberPreKeySig  string                       `json:"kyber_prekey_sig"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	bundle := storage.PreKeyBundle{
		MailboxID:         mailboxID,
		RegistrationID:    req.RegistrationID,
		IdentityPubB64:    req.IdentityPub,
		SignedPreKeyID:    req.SignedPreKeyID,
		SignedPreKeyB64:   req.SignedPreKey,
		SignedPreKeySig:   req.SignedPreKeySig,
		KyberPreKeyID:     req.KyberPreKeyID,
		KyberPreKeyB64:    req.KyberPreKey,
		KyberPreKeySigB64: req.KyberPreKeySig,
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
		MsgID                string `json:"msg_id"`
		RecipientMailboxID   string `json:"recipient_mailbox_id"`
		SenderMailboxID      string `json:"sender_mailbox_id"`
		DeliveryToken        string `json:"delivery_token"`
		MessageType          int    `json:"message_type"`
		Ciphertext           []byte `json:"ciphertext"`
		AttachmentKey        string `json:"attachment_key"`
		AttachmentClaimToken string `json:"attachment_claim_token"`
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
		AttachmentKey:      strings.TrimSpace(req.AttachmentKey),
		CreatedAtUnix:      now.Unix(),
		ExpiresAtUnix:      now.Add(s.cfg.MaxTTL).Unix(),
	}

	var (
		seq int64
		dup bool
		err error
	)
	claimToken := strings.TrimSpace(req.AttachmentClaimToken)
	if env.AttachmentKey != "" || claimToken != "" {
		if claimToken == "" {
			writeJSONError(w, http.StatusForbidden, "attachment claim token is required")
			return
		}
		var boundKey string
		var finalExp int64
		seq, boundKey, finalExp, dup, err = s.store.EnqueueEnvelopeWithAttachment(r.Context(), env, claimToken, now)
		if errors.Is(err, storage.ErrUnauthorized) {
			writeJSONError(w, http.StatusForbidden, "invalid or expired attachment claim token")
			return
		}
		if errors.Is(err, storage.ErrConflict) {
			writeJSONError(w, http.StatusConflict, "attachment already bound to another message")
			return
		}
		if err != nil {
			writeJSONError(w, http.StatusInternalServerError, "failed to enqueue attachment envelope")
			return
		}
		env.AttachmentKey = boundKey
		env.ExpiresAtUnix = finalExp
	} else {
		seq, dup, err = s.store.EnqueueEnvelope(r.Context(), env)
		if err != nil {
			writeJSONError(w, http.StatusInternalServerError, "failed to enqueue envelope")
			return
		}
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
	attKey, deleted, err := s.store.AckAndDestroyAt(r.Context(), mailboxID, req.InboxSeq, req.MsgID, s.nowFn())
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to acknowledge envelope")
		return
	}
	if attKey != "" {
		s.wakeCleanup()
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"destroyed": deleted,
		"inbox_seq": req.InboxSeq,
		"msg_id":    req.MsgID,
	})
}

func (s *Server) handleMediaInit(w http.ResponseWriter, r *http.Request, mailboxID string) {
	now := s.nowFn()
	if !s.mediaInitLimit.allow(clientIP(r, s.cfg.TrustProxyHeaders), now) {
		writeJSONError(w, http.StatusTooManyRequests, "media init rate limit exceeded")
		return
	}

	var req struct {
		Kind      string `json:"kind"`
		SizeBytes int64  `json:"size_bytes"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	plan, err := media.ValidateAndPlanMedia(req.Kind, req.SizeBytes, s.cfg)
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
	exp := now.Add(s.cfg.MaxTTL).Unix()
	uploadExp := now.Add(s.cfg.UploadTimeout).Unix()
	if uploadExp > exp {
		uploadExp = exp
	}

	limits := storage.MediaBudgetLimits{
		MaxInFlightPerMailbox:     s.cfg.MaxInFlightUploadsPerMailbox,
		MaxDailyBytesPerMailbox:   s.cfg.MaxDailyUploadBytesPerMailbox,
		MaxUnackedBytesPerMailbox: s.cfg.MaxUnackedBytesPerMailbox,
		MaxGlobalInFlight:         s.cfg.MaxGlobalInFlightUploads,
		MaxGlobalTempBytes:        s.cfg.MaxGlobalTempBytes,
	}
	if err := s.store.ReserveAttachmentLease(r.Context(), storage.AttachmentLease{
		BlobID:                  blobID,
		ObjectKey:               objectKey,
		OwnerMailbox:            mailboxID,
		Kind:                    req.Kind,
		SizeBytes:               req.SizeBytes,
		ExpectedCiphertextBytes: plan.ExpectedCiphertextBytes,
		PartCount:               plan.PartCount,
		UploadExpiresAtUnix:     uploadExp,
		ExpiresAtUnix:           exp,
	}, limits, now); err != nil {
		if errors.Is(err, storage.ErrQuotaExceeded) {
			writeJSONError(w, http.StatusTooManyRequests, "media budget exceeded")
			return
		}
		writeJSONError(w, http.StatusInternalServerError, "failed to reserve media budget")
		return
	}

	initRes, err := s.media.InitMultipartUpload(r.Context(), objectKey, plan.PartSizes, 30*time.Minute)
	localCtx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), 5*time.Second)
	defer cancel()
	if err != nil {
		_ = s.store.ReleaseAttachmentLease(localCtx, blobID)
		writeJSONError(w, http.StatusBadGateway, "failed to initialize R2 multipart upload")
		return
	}

	if err := s.store.ActivateAttachmentLease(localCtx, blobID, initRes.UploadID); err != nil {
		if err := s.store.CancelReservation(localCtx, blobID, storage.CleanupJob{
			Op:            storage.CleanupOpAbortMultipart,
			ObjectKey:     objectKey,
			UploadID:      initRes.UploadID,
			Reason:        "activate_failed",
			CreatedAtUnix: now.Unix(),
			NextRunUnix:   now.Unix(),
		}); err != nil {
			log.Printf("cleanup enqueue failed: %s", sanitizeErr(err))
		}
		s.wakeCleanup()
		writeJSONError(w, http.StatusInternalServerError, "failed to record attachment lease")
		return
	}

	writeJSON(w, http.StatusCreated, map[string]any{
		"blob_id":                   blobID,
		"upload_id":                 initRes.UploadID,
		"object_key":                objectKey,
		"chunk_size":                s.cfg.ChunkSizeBytes,
		"part_count":                plan.PartCount,
		"expected_ciphertext_bytes": plan.ExpectedCiphertextBytes,
		"part_urls":                 initRes.PartURLs,
		"expires_at":                exp,
	})
}

func (s *Server) handleMediaComplete(w http.ResponseWriter, r *http.Request, mailboxID string) {
	var req struct {
		BlobID       string                `json:"blob_id"`
		UploadID     string                `json:"upload_id"`
		RecoverClaim bool                  `json:"recover_claim"`
		Parts        []media.CompletedPart `json:"parts"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	now := s.nowFn()
	lease, err := s.store.GetAttachmentLease(r.Context(), req.BlobID, now)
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
	if lease.State == storage.LeaseStateBound {
		writeJSONError(w, http.StatusConflict, "attachment already bound")
		return
	}
	if lease.State == storage.LeaseStateCompleted {
		resp := map[string]any{
			"blob_id":    lease.BlobID,
			"object_key": lease.ObjectKey,
			"completed":  true,
			"expires_at": lease.ExpiresAtUnix,
		}
		if req.RecoverClaim {
			token, err := randomHex(32)
			if err != nil {
				writeJSONError(w, http.StatusInternalServerError, "failed to issue claim")
				return
			}
			if err = s.store.RotateClaim(r.Context(), lease, storage.HashToken(token), now); err != nil {
				if errors.Is(err, storage.ErrConflict) {
					writeJSONError(w, http.StatusConflict, "claim changed")
					return
				}
				writeJSONError(w, http.StatusInternalServerError, "failed to recover claim")
				return
			}
			resp["claim_token"] = token
		}
		writeJSON(w, http.StatusOK, resp)
		return
	}

	// 计算预期密文总长度与每片长度
	partCount, expectedCipherBytes, expectedPartSizes, err := media.ExpectedCiphertextSize(lease.SizeBytes, s.cfg.ChunkSizeBytes)
	if err != nil || partCount != lease.PartCount {
		writeJSONError(w, http.StatusInternalServerError, "invalid lease plan")
		return
	}
	if lease.ExpectedCiphertextBytes > 0 {
		expectedCipherBytes = lease.ExpectedCiphertextBytes
	}

	// 1. 校验客户端提交的 parts 列表结构
	if len(req.Parts) != partCount {
		_, _ = s.store.DeleteLeaseAndEnqueueCleanup(r.Context(), lease.BlobID, storage.CleanupOpAbortMultipart, "part_count_mismatch", now)
		s.wakeCleanup()
		writeJSONError(w, http.StatusBadRequest, "uploaded parts do not match lease")
		return
	}
	reqByPart := make(map[int]string, len(req.Parts))
	for _, p := range req.Parts {
		etag := media.NormalizeETag(p.ETag)
		if p.PartNumber < 1 || p.PartNumber > partCount || etag == "" {
			_, _ = s.store.DeleteLeaseAndEnqueueCleanup(r.Context(), lease.BlobID, storage.CleanupOpAbortMultipart, "invalid_part_entry", now)
			s.wakeCleanup()
			writeJSONError(w, http.StatusBadRequest, "uploaded parts do not match lease")
			return
		}
		if _, dup := reqByPart[p.PartNumber]; dup {
			_, _ = s.store.DeleteLeaseAndEnqueueCleanup(r.Context(), lease.BlobID, storage.CleanupOpAbortMultipart, "duplicate_part_number", now)
			s.wakeCleanup()
			writeJSONError(w, http.StatusBadRequest, "uploaded parts do not match lease")
			return
		}
		reqByPart[p.PartNumber] = etag
	}

	// 2. 调用 ListParts 核验远端实际分片数、连续编号、ETag 与每片实际字节数
	remoteParts, err := s.media.ListParts(r.Context(), lease.ObjectKey, lease.UploadID)
	// 上次请求可能在合并后、提交 SQLite 前中断。只有该租约专属键上存在
	// 长度匹配的已合并对象，才可从下方的 HeadObject 校验继续。
	if err != nil && !media.IsNotFound(err) {
		writeJSONError(w, http.StatusBadGateway, "failed to verify uploaded parts")
		return
	}
	if err == nil {
		if !verifyUploadedParts(remoteParts, reqByPart, expectedPartSizes) {
			_, _ = s.store.DeleteLeaseAndEnqueueCleanup(r.Context(), lease.BlobID, storage.CleanupOpAbortMultipart, "verify_parts_failed", now)
			s.wakeCleanup()
			writeJSONError(w, http.StatusBadRequest, "uploaded parts do not match lease")
			return
		}

		// 3. 排序后提交 R2 分片合并
		orderedParts := make([]media.CompletedPart, partCount)
		for i := 1; i <= partCount; i++ {
			orderedParts[i-1] = media.CompletedPart{
				PartNumber: i,
				ETag:       reqByPart[i],
			}
		}
		if err := s.media.CompleteMultipartUpload(r.Context(), lease.ObjectKey, lease.UploadID, orderedParts); err != nil {
			writeJSONError(w, http.StatusBadGateway, "failed to complete R2 multipart upload")
			return
		}
	}
	// 4. 合并后调用 HeadObject 复核最终对象总长度
	info, err := s.media.HeadObject(r.Context(), lease.ObjectKey)
	if err != nil {
		writeJSONError(w, http.StatusBadGateway, "failed to verify completed object")
		return
	}
	if !info.Exists {
		writeJSONError(w, http.StatusBadGateway, "completed object not visible")
		return
	}
	if info.Size != expectedCipherBytes {
		_, _ = s.store.DeleteLeaseAndEnqueueCleanup(r.Context(), lease.BlobID, storage.CleanupOpDeleteObject, "verify_size_failed", now)
		s.wakeCleanup()
		writeJSONError(w, http.StatusBadRequest, "completed object size mismatch")
		return
	}

	// 5. 生成一次性 claim_token（仅存 SHA-256 哈希）并完成状态迁移与 24h 计费
	claimToken, err := randomHex(32)
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to allocate claim token")
		return
	}
	now = s.nowFn()
	claimExp := now.Add(s.cfg.UnclaimedTimeout).Unix()
	if claimExp > lease.ExpiresAtUnix {
		claimExp = lease.ExpiresAtUnix
	}
	updated, transitioned, err := s.store.MarkAttachmentCompleted(r.Context(), req.BlobID, mailboxID, storage.HashToken(claimToken), claimExp, now)
	if errors.Is(err, storage.ErrConflict) {
		writeJSONError(w, http.StatusConflict, "attachment already bound")
		return
	}
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to mark lease completed")
		return
	}

	resp := map[string]any{
		"blob_id":    updated.BlobID,
		"object_key": updated.ObjectKey,
		"completed":  true,
		"expires_at": updated.ExpiresAtUnix,
	}
	if transitioned {
		resp["claim_token"] = claimToken
	}
	writeJSON(w, http.StatusOK, resp)
}

func verifyUploadedParts(remote []media.UploadedPart, reqByPart map[int]string, expectedSizes []int64) bool {
	if len(remote) != len(expectedSizes) {
		return false
	}
	seen := make(map[int]struct{}, len(remote))
	for _, p := range remote {
		if p.PartNumber < 1 || p.PartNumber > len(expectedSizes) {
			return false
		}
		if _, dup := seen[p.PartNumber]; dup {
			return false
		}
		seen[p.PartNumber] = struct{}{}
		expectedETag, ok := reqByPart[p.PartNumber]
		if !ok || media.NormalizeETag(p.ETag) != expectedETag {
			return false
		}
		if p.Size != expectedSizes[p.PartNumber-1] {
			return false
		}
	}
	return len(seen) == len(expectedSizes)
}

func (s *Server) handleMediaAbort(w http.ResponseWriter, r *http.Request, mailboxID string) {
	var req struct {
		BlobID   string `json:"blob_id"`
		UploadID string `json:"upload_id"`
	}
	if !s.decodeJSON(w, r, &req) {
		return
	}
	if req.BlobID == "" {
		writeJSONError(w, http.StatusBadRequest, "blob_id is required")
		return
	}
	_, err := s.store.AbortAttachmentLease(r.Context(), req.BlobID, mailboxID, req.UploadID, s.nowFn())
	if errors.Is(err, storage.ErrNotFound) {
		writeJSONError(w, http.StatusNotFound, "attachment lease not found")
		return
	}
	if errors.Is(err, storage.ErrUnauthorized) {
		writeJSONError(w, http.StatusForbidden, "forbidden")
		return
	}
	if errors.Is(err, storage.ErrConflict) {
		writeJSONError(w, http.StatusConflict, "attachment already bound")
		return
	}
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to abort attachment")
		return
	}
	s.wakeCleanup()
	writeJSON(w, http.StatusOK, map[string]bool{"aborted": true})
}

func (s *Server) handleMediaDownload(w http.ResponseWriter, r *http.Request, mailboxID string) {
	blobID := strings.TrimSpace(r.URL.Query().Get("blob_id"))
	if !isValidBlobID(blobID) {
		writeJSONError(w, http.StatusNotFound, "attachment not found")
		return
	}
	now := s.nowFn()
	objectKey, effectiveExp, err := s.store.AuthorizeAttachmentDownload(r.Context(), blobID, mailboxID, now)
	if errors.Is(err, storage.ErrNotFound) {
		writeJSONError(w, http.StatusNotFound, "attachment not found")
		return
	}
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "failed to authorize download")
		return
	}
	remaining := time.Unix(effectiveExp, 0).Sub(now)
	if remaining <= 0 {
		writeJSONError(w, http.StatusNotFound, "attachment not found")
		return
	}
	presignTTL := 15 * time.Minute
	if remaining < presignTTL {
		presignTTL = remaining
	}
	url, err := s.media.PresignDownload(r.Context(), objectKey, presignTTL)
	if err != nil {
		writeJSONError(w, http.StatusBadGateway, "failed to presign download URL")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"blob_id":      blobID,
		"object_key":   objectKey,
		"download_url": url,
		"expires_at":   now.Add(presignTTL).Unix(),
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
	mailboxID, err := s.extractMailboxForWS(r)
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
			attKey, deleted, err := s.store.AckAndDestroyAt(ctx, mailboxID, frame.InboxSeq, frame.MsgID, s.nowFn())
			if err != nil {
				_ = cc.SendJSON(ctx, map[string]string{"type": "error", "error": "ack failed"})
				continue
			}
			if attKey != "" {
				s.wakeCleanup()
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
