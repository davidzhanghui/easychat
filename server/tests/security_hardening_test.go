package tests

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"easychat/server/internal/auth"
	"easychat/server/internal/config"
	"easychat/server/internal/httpapi"
	"easychat/server/internal/media"
	"easychat/server/internal/relay"
	"easychat/server/internal/storage"
)

func newCustomTestEnv(t *testing.T, mutate func(*config.Config)) *testEnv {
	t.Helper()
	cfg := config.Default()
	cfg.TokenSecret = strings.Repeat("s", 32)
	cfg.DevMockR2 = true
	if mutate != nil {
		mutate(&cfg)
	}
	store, err := storage.OpenSQLite(":memory:")
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	mockR2 := media.NewMockStore(cfg.R2Bucket)
	authenticator := auth.NewAuthenticator(cfg.TokenSecret, cfg.ChallengeTTL, cfg.TokenTTL)
	hub := relay.NewHub()
	api := httpapi.NewServer(cfg, store, authenticator, mockR2, hub)
	env := &testEnv{
		store:  store,
		api:    api,
		mockR2: mockR2,
		now:    time.Now().UTC(),
	}
	api.SetClock(func() time.Time { return env.now })
	env.server = httptest.NewServer(api.Handler())
	env.cleanupFn = func() {
		env.server.Close()
		_ = store.Close()
	}
	return env
}

// F1: ListParts / HeadObject 校验不符必须拒绝发布并入队清理
func TestMediaCompleteRejectsTamperedPartsAndSizeMismatch(t *testing.T) {
	env := newCustomTestEnv(t, nil)
	defer env.cleanupFn()
	base := env.server.URL
	_, tokA := authenticateClient(t, base)

	// 1. 分片实际尺寸与预期不一致
	var init1 struct {
		BlobID    string `json:"blob_id"`
		UploadID  string `json:"upload_id"`
		ObjectKey string `json:"object_key"`
		PartCount int    `json:"part_count"`
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
		"kind": "document", "size_bytes": 1024,
	}, &init1); code != http.StatusCreated {
		t.Fatalf("init1 failed: %d", code)
	}
	env.mockR2.SetUploadedParts(init1.UploadID, []media.UploadedPart{
		{PartNumber: 1, ETag: "etag-1", Size: 999999},
	})
	if code := doJSON(t, http.MethodPost, base+"/v1/media/complete", tokA, map[string]any{
		"blob_id":   init1.BlobID,
		"upload_id": init1.UploadID,
		"parts":     []media.CompletedPart{{PartNumber: 1, ETag: "etag-1"}},
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 on tampered part size, got %d", code)
	}
	env.api.ProcessCleanupJobs(context.Background())
	if env.mockR2.HasUpload(init1.UploadID) {
		t.Fatalf("tampered multipart upload must be aborted")
	}

	// 2. 合法完成但模拟 ETag 不一致
	var init2 struct {
		BlobID   string `json:"blob_id"`
		UploadID string `json:"upload_id"`
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
		"kind": "image", "size_bytes": 2048,
	}, &init2); code != http.StatusCreated {
		t.Fatalf("init2 failed: %d", code)
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/complete", tokA, map[string]any{
		"blob_id":   init2.BlobID,
		"upload_id": init2.UploadID,
		"parts":     []media.CompletedPart{{PartNumber: 1, ETag: "wrong-etag"}},
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 on mismatched ETag, got %d", code)
	}
	env.api.ProcessCleanupJobs(context.Background())
	if env.mockR2.HasUpload(init2.UploadID) {
		t.Fatalf("mismatched ETag upload must be aborted")
	}

	// 3. 重复 complete 幂等，不重复计费，不返新 claim_token
	var init3 struct {
		BlobID   string `json:"blob_id"`
		UploadID string `json:"upload_id"`
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
		"kind": "image", "size_bytes": 512,
	}, &init3); code != http.StatusCreated {
		t.Fatalf("init3 failed: %d", code)
	}
	var comp1, comp2 struct {
		Completed  bool   `json:"completed"`
		ClaimToken string `json:"claim_token"`
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/complete", tokA, map[string]any{
		"blob_id":   init3.BlobID,
		"upload_id": init3.UploadID,
		"parts":     []media.CompletedPart{{PartNumber: 1, ETag: "etag-1"}},
	}, &comp1); code != http.StatusOK || !comp1.Completed || comp1.ClaimToken == "" {
		t.Fatalf("first complete failed: code=%d %+v", code, comp1)
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/complete", tokA, map[string]any{
		"blob_id":   init3.BlobID,
		"upload_id": init3.UploadID,
		"parts":     []media.CompletedPart{{PartNumber: 1, ETag: "etag-1"}},
	}, &comp2); code != http.StatusOK || !comp2.Completed || comp2.ClaimToken != "" {
		t.Fatalf("second complete must be idempotent without reissuing claim_token: code=%d %+v", code, comp2)
	}
}

// F2: 并发预算、主动取消释放额度、全局预算耗尽不影响文本消息与清理、IP 限流
func TestMediaBudgetsAndRateLimits(t *testing.T) {
	env := newCustomTestEnv(t, func(c *config.Config) {
		c.MaxInFlightUploadsPerMailbox = 2
		c.MaxGlobalInFlightUploads = 2
		c.MediaInitRateLimitPerIPPerMin = 50
	})
	defer env.cleanupFn()
	base := env.server.URL
	mbA, tokA := authenticateClient(t, base)
	mbB, tokB := authenticateClient(t, base)

	dt := "dt-budget-test-secret-0001"
	doJSON(t, http.MethodPost, base+"/v1/delivery-tokens", tokB, map[string]string{"token": dt}, nil)

	// 并发发起 5 次 init，最多只有 2 次成功
	var wg sync.WaitGroup
	var mu sync.Mutex
	var created []struct {
		BlobID   string `json:"blob_id"`
		UploadID string `json:"upload_id"`
	}
	var rejected int
	for i := 0; i < 5; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var r struct {
				BlobID   string `json:"blob_id"`
				UploadID string `json:"upload_id"`
			}
			code := doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
				"kind": "document", "size_bytes": 1024,
			}, &r)
			mu.Lock()
			defer mu.Unlock()
			if code == http.StatusCreated {
				created = append(created, r)
			} else if code == http.StatusTooManyRequests {
				rejected++
			}
		}()
	}
	wg.Wait()
	if len(created) != 2 || rejected != 3 {
		t.Fatalf("expected 2 created and 3 rejected, got created=%d rejected=%d", len(created), rejected)
	}

	// 全局媒体预算已满时，文本消息依然正常投递与 ACK
	if code := doJSON(t, http.MethodPost, base+"/v1/messages", "", map[string]any{
		"msg_id": "text-during-media-full", "recipient_mailbox_id": mbB, "sender_mailbox_id": mbA,
		"delivery_token": dt, "ciphertext": []byte("ok"),
	}, nil); code != http.StatusAccepted {
		t.Fatalf("text message must succeed even when media budget full, got %d", code)
	}

	// 主动取消 1 个上传后释放额度
	if code := doJSON(t, http.MethodPost, base+"/v1/media/abort", tokA, map[string]string{
		"blob_id": created[0].BlobID, "upload_id": created[0].UploadID,
	}, nil); code != http.StatusOK {
		t.Fatalf("abort failed: %d", code)
	}
	env.api.ProcessCleanupJobs(context.Background())
	if env.mockR2.HasUpload(created[0].UploadID) {
		t.Fatalf("aborted upload must be removed from R2")
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
		"kind": "document", "size_bytes": 1024,
	}, nil); code != http.StatusCreated {
		t.Fatalf("expected init to succeed after abort released budget, got %d", code)
	}

	// IP 限流测试
	envRL := newCustomTestEnv(t, func(c *config.Config) {
		c.MediaInitRateLimitPerIPPerMin = 2
	})
	defer envRL.cleanupFn()
	_, tokRL := authenticateClient(t, envRL.server.URL)
	for i := 0; i < 2; i++ {
		if code := doJSON(t, http.MethodPost, envRL.server.URL+"/v1/media/init", tokRL, map[string]any{
			"kind": "image", "size_bytes": 100,
		}, nil); code != http.StatusCreated {
			t.Fatalf("init %d expected 201, got %d", i+1, code)
		}
	}
	if code := doJSON(t, http.MethodPost, envRL.server.URL+"/v1/media/init", tokRL, map[string]any{
		"kind": "image", "size_bytes": 100,
	}, nil); code != http.StatusTooManyRequests {
		t.Fatalf("expected 429 on IP rate limit, got %d", code)
	}
}

// F3 + F6: 故障与重启后清理任务持久化恢复；Abort 遇 NoSuchUpload 核验远端对象并转删除
func TestCleanupOutboxRecoveryAfterRestartAndAbortRace(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "relay.db")
	cfg := config.Default()
	cfg.TokenSecret = strings.Repeat("r", 32)
	cfg.DevMockR2 = true
	cfg.MaxGlobalTempBytes = 1057

	store1, err := storage.OpenSQLite(dbPath)
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	mockR2 := media.NewMockStore(cfg.R2Bucket)
	auth1 := auth.NewAuthenticator(cfg.TokenSecret, cfg.ChallengeTTL, cfg.TokenTTL)
	api1 := httpapi.NewServer(cfg, store1, auth1, mockR2, relay.NewHub())
	srv1 := httptest.NewServer(api1.Handler())
	now := time.Now().UTC()
	api1.SetClock(func() time.Time { return now })

	_, tokA := authenticateClient(t, srv1.URL)
	mbB, tokB := authenticateClient(t, srv1.URL)
	dt := "dt-outbox-test-secret-0001"
	doJSON(t, http.MethodPost, srv1.URL+"/v1/delivery-tokens", tokB, map[string]string{"token": dt}, nil)

	var initResp struct {
		BlobID    string `json:"blob_id"`
		UploadID  string `json:"upload_id"`
		ObjectKey string `json:"object_key"`
	}
	doJSON(t, http.MethodPost, srv1.URL+"/v1/media/init", tokA, map[string]any{
		"kind": "image", "size_bytes": 1024,
	}, &initResp)
	var compResp struct {
		ClaimToken string `json:"claim_token"`
	}
	doJSON(t, http.MethodPost, srv1.URL+"/v1/media/complete", tokA, map[string]any{
		"blob_id": initResp.BlobID, "upload_id": initResp.UploadID,
		"parts": []media.CompletedPart{{PartNumber: 1, ETag: "etag-1"}},
	}, &compResp)
	var sendResp struct {
		InboxSeq int64 `json:"inbox_seq"`
	}
	doJSON(t, http.MethodPost, srv1.URL+"/v1/messages", "", map[string]any{
		"msg_id": "ack-retry-1", "recipient_mailbox_id": mbB, "delivery_token": dt,
		"ciphertext": []byte("ct"), "attachment_key": initResp.ObjectKey, "attachment_claim_token": compResp.ClaimToken,
	}, &sendResp)

	// 模拟 R2 DeleteObject 瞬时故障
	mockR2.SetDeleteError(errors.New("temporary r2 outage"))
	if code := doJSON(t, http.MethodPost, srv1.URL+"/v1/messages/ack", tokB, map[string]any{
		"inbox_seq": sendResp.InboxSeq, "msg_id": "ack-retry-1",
	}, nil); code != http.StatusOK {
		t.Fatalf("ack should succeed locally even if R2 fails temporarily, got %d", code)
	}
	if ok, fail := api1.ProcessCleanupJobs(context.Background()); ok != 0 || fail != 1 {
		t.Fatal("ACK should enqueue exactly one job for the worker")
	}
	if !mockR2.HasObject(initResp.ObjectKey) {
		t.Fatalf("object should still exist while R2 failed")
	}
	srv1.Close()
	_ = store1.Close()

	// 模拟进程重启，重新打开同一 SQLite 文件，R2 恢复
	store2, err := storage.OpenSQLite(dbPath)
	if err != nil {
		t.Fatalf("reopen sqlite: %v", err)
	}
	defer func() { _ = store2.Close() }()
	mockR2.SetDeleteError(nil)
	api2 := httpapi.NewServer(cfg, store2, auth.NewAuthenticator(cfg.TokenSecret, cfg.ChallengeTTL, cfg.TokenTTL), mockR2, relay.NewHub())
	later := now.Add(2 * time.Minute)
	api2.SetClock(func() time.Time { return later })

	probe := storage.AttachmentLease{BlobID: "probe", ObjectKey: "tmp/probe", OwnerMailbox: "test", SizeBytes: 1, ExpectedCiphertextBytes: 34, ExpiresAtUnix: later.Add(time.Hour).Unix()}
	limits := storage.MediaBudgetLimits{MaxGlobalTempBytes: 1057, MaxGlobalInFlight: 10, MaxInFlightPerMailbox: 10, MaxUnackedBytesPerMailbox: 2000, MaxDailyBytesPerMailbox: 2000}
	if err := store2.ReserveAttachmentLease(context.Background(), probe, limits, later); !errors.Is(err, storage.ErrQuotaExceeded) {
		t.Fatalf("pending job after restart must be charged: %v", err)
	}
	okCount, failCount := api2.ProcessCleanupJobs(context.Background())
	if okCount != 1 || failCount != 0 {
		t.Fatalf("expected 1 cleanup job recovered after restart, got ok=%d fail=%d", okCount, failCount)
	}
	if err := store2.ReserveAttachmentLease(context.Background(), probe, limits, later); err != nil {
		t.Fatal(err)
	}
	if mockR2.HasObject(initResp.ObjectKey) {
		t.Fatalf("object must be deleted after outbox recovery")
	}

	// Abort 返回 NoSuchUpload 但对象已存在（合并成功本地未落盘竞态）时，必须自动转 DeleteObject
	raceKey := "tmp/deadbeefdeadbeefdeadbeefdeadbeef"
	mockR2.SetObjectSize(raceKey, 1234)
	_ = store2.EnqueueCleanupJob(context.Background(), storage.CleanupJob{
		Op: storage.CleanupOpAbortMultipart, ObjectKey: raceKey, UploadID: "gone-upload",
		Reason: "upload_timeout", CreatedAtUnix: later.Unix(), NextRunUnix: later.Unix(),
	})
	okRace, failRace := api2.ProcessCleanupJobs(context.Background())
	if okRace != 1 || failRace != 0 || mockR2.HasObject(raceKey) {
		t.Fatalf("abort race must detect and delete existing object: ok=%d fail=%d exists=%v", okRace, failRace, mockR2.HasObject(raceKey))
	}
}

func authenticateExistingKey(t *testing.T, baseURL string, mailboxID string, pubB64 string, priv ed25519.PrivateKey) string {
	t.Helper()
	var ch auth.ChallengeResponse
	if code := doJSON(t, http.MethodPost, baseURL+"/v1/auth/challenge", "", map[string]string{
		"mailbox_id":  mailboxID,
		"ed25519_pub": pubB64,
	}, &ch); code != http.StatusOK {
		t.Fatalf("re-auth challenge status=%d", code)
	}
	nonce, _ := base64.StdEncoding.DecodeString(ch.Nonce)
	sigB64 := base64.StdEncoding.EncodeToString(ed25519.Sign(priv, nonce))
	var tokResp struct {
		Token string `json:"token"`
	}
	if code := doJSON(t, http.MethodPost, baseURL+"/v1/auth/verify", "", map[string]string{
		"challenge_id": ch.ChallengeID,
		"mailbox_id":   mailboxID,
		"ed25519_pub":  pubB64,
		"signature":    sigB64,
	}, &tokResp); code != http.StatusOK || tokResp.Token == "" {
		t.Fatalf("re-auth verify status=%d", code)
	}
	return tokResp.Token
}

// F4 + F5 + F7: 防止越权销毁他人附件、禁止未授权下载、统一 TTL 上限与下载 TTL 截断
func TestAttachmentBindingDownloadAuthAndUnifiedTTL(t *testing.T) {
	env := newCustomTestEnv(t, nil)
	defer env.cleanupFn()
	base := env.server.URL
	_, tokA := authenticateClient(t, base)
	pubB, privB, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("gen bob key: %v", err)
	}
	mbB := auth.MailboxIDFromPublicKey(pubB)
	pubBB64 := base64.StdEncoding.EncodeToString(pubB)
	tokB := authenticateExistingKey(t, base, mbB, pubBB64, privB)
	mbC, tokC := authenticateClient(t, base)

	dtB := "dt-bob-secret-0000000001"
	dtC := "dt-eve-secret-0000000001"
	doJSON(t, http.MethodPost, base+"/v1/delivery-tokens", tokB, map[string]string{"token": dtB}, nil)
	doJSON(t, http.MethodPost, base+"/v1/delivery-tokens", tokC, map[string]string{"token": dtC}, nil)

	var initResp struct {
		BlobID    string `json:"blob_id"`
		UploadID  string `json:"upload_id"`
		ObjectKey string `json:"object_key"`
	}
	doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
		"kind": "image", "size_bytes": 1024,
	}, &initResp)
	var compResp struct {
		ClaimToken string `json:"claim_token"`
	}
	doJSON(t, http.MethodPost, base+"/v1/media/complete", tokA, map[string]any{
		"blob_id": initResp.BlobID, "upload_id": initResp.UploadID,
		"parts": []media.CompletedPart{{PartNumber: 1, ETag: "etag-1"}},
	}, &compResp)

	oldClaim := compResp.ClaimToken
	recovery := map[string]any{"blob_id": initResp.BlobID, "upload_id": initResp.UploadID, "recover_claim": true}
	if code := doJSON(t, "POST", base+"/v1/media/complete", tokA, recovery, &compResp); code != 200 || compResp.ClaimToken == oldClaim {
		t.Fatal("rotation failed")
	}
	if code := doJSON(t, "POST", base+"/v1/messages", "", map[string]any{"msg_id": "old", "recipient_mailbox_id": mbB, "delivery_token": dtB, "ciphertext": []byte("text"), "attachment_claim_token": oldClaim}, nil); code != 403 {
		t.Fatal("old claim must be invalid")
	}
	// 未投递绑定前，任何人（包括上传者）不可通过 download 接口下载
	if code := doJSON(t, http.MethodGet, base+"/v1/media/download?blob_id="+initResp.BlobID, tokC, nil, nil); code != http.StatusNotFound {
		t.Fatalf("expected 404 before binding, got %d", code)
	}

	// Eve 试图不带 claim_token 伪造绑定 Alice 的 attachment_key 并自我 ACK 销毁 -> 必须 403
	if code := doJSON(t, http.MethodPost, base+"/v1/messages", "", map[string]any{
		"msg_id": "evil-steal", "recipient_mailbox_id": mbC, "delivery_token": dtC,
		"ciphertext": []byte("evil"), "attachment_key": initResp.ObjectKey,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 when forging attachment_key without claim_token, got %d", code)
	}

	// 延迟 30 分钟后投递给 Bob -> 信封过期时间不得晚于租约的绝对 48h 上限
	env.now = env.now.Add(30 * time.Minute)
	if code := doJSON(t, http.MethodPost, base+"/v1/messages", "", map[string]any{
		"msg_id": "att-legit-1", "recipient_mailbox_id": mbB, "delivery_token": dtB,
		"ciphertext": []byte("legit"), "attachment_key": initResp.ObjectKey, "attachment_claim_token": compResp.ClaimToken,
	}, nil); code != http.StatusAccepted {
		t.Fatalf("legit attachment send failed: %d", code)
	}

	if code := doJSON(t, "POST", base+"/v1/media/complete", tokA, recovery, nil); code != 409 {
		t.Fatal("bound lease cannot rotate")
	}
	// 同一租约禁止绑定到第二条不同消息
	if code := doJSON(t, http.MethodPost, base+"/v1/messages", "", map[string]any{
		"msg_id": "att-reuse-2", "recipient_mailbox_id": mbC, "delivery_token": dtC,
		"ciphertext": []byte("reuse"), "attachment_key": initResp.ObjectKey, "attachment_claim_token": compResp.ClaimToken,
	}, nil); code != http.StatusConflict {
		t.Fatalf("expected 409 when reusing claim_token for another message, got %d", code)
	}

	// Eve 不可下载发给 Bob 的附件
	if code := doJSON(t, http.MethodGet, base+"/v1/media/download?blob_id="+initResp.BlobID, tokC, nil, nil); code != http.StatusNotFound {
		t.Fatalf("expected 404 for non-recipient download, got %d", code)
	}

	// Bob 可以下载，且在临近到期前 5 分钟下载时 presignTTL 必须被截断为 <= 5m（超过 24h 后先用同一 Ed25519 密钥刷新 Bearer Token）
	env.now = env.now.Add(47*time.Hour + 25*time.Minute)
	tokB = authenticateExistingKey(t, base, mbB, pubBB64, privB)
	if code := doJSON(t, http.MethodGet, base+"/v1/media/download?blob_id="+initResp.BlobID, tokB, nil, nil); code != http.StatusOK {
		t.Fatalf("expected 200 for recipient download, got %d", code)
	}
	if ttl := env.mockR2.GetLastDownloadTTL(); ttl > 5*time.Minute+time.Second || ttl <= 0 {
		t.Fatalf("expected download presign TTL capped at remaining ~5m, got %v", ttl)
	}

	// 确认接收者拉取的信封 expires_at 与租约对齐，推进 6 分钟后即不可拉取且不可下载
	env.now = env.now.Add(6 * time.Minute)
	var pull struct {
		Envelopes []storage.Envelope `json:"envelopes"`
	}
	doJSON(t, http.MethodGet, base+"/v1/messages?after_seq=0&limit=10", tokB, nil, &pull)
	if len(pull.Envelopes) != 0 {
		t.Fatalf("expected envelope expired together with attachment at 48h mark, got %d", len(pull.Envelopes))
	}
	if code := doJSON(t, http.MethodGet, base+"/v1/media/download?blob_id="+initResp.BlobID, tokB, nil, nil); code != http.StatusNotFound {
		t.Fatalf("expected 404 after unified 48h expiry, got %d", code)
	}
	_ = mbB
}

// 补充加固验证：普通 HTTP 禁用 ?token=，/healthz 不暴露桶名
func TestQueryTokenRejectedOnHTTPAndHealthzMinimal(t *testing.T) {
	env := newCustomTestEnv(t, nil)
	defer env.cleanupFn()
	base := env.server.URL
	_, tok := authenticateClient(t, base)

	if code := doJSON(t, http.MethodGet, base+"/v1/messages?token="+tok, "", nil, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 when passing bearer token via URL query on HTTP endpoint, got %d", code)
	}

	var health map[string]any
	if code := doJSON(t, http.MethodGet, base+"/healthz", "", nil, &health); code != http.StatusOK {
		t.Fatalf("healthz failed: %d", code)
	}
	if _, exposed := health["r2_bucket"]; exposed {
		t.Fatalf("/healthz must not expose r2_bucket, got %+v", health)
	}
	if _, hasCleanup := health["pending_cleanup_jobs"]; !hasCleanup {
		t.Fatalf("/healthz should expose pending_cleanup_jobs counter, got %+v", health)
	}
}

func TestClaimRecoveryAndPendingBudget(t *testing.T) {
	env := newCustomTestEnv(t, func(c *config.Config) { c.MaxGlobalTempBytes = 1057; c.MaxDailyUploadBytesPerMailbox = 2114 })
	defer env.cleanupFn()
	base := env.server.URL
	_, owner := authenticateClient(t, base)
	_, other := authenticateClient(t, base)
	var obj struct {
		Blob   string `json:"blob_id"`
		Upload string `json:"upload_id"`
	}
	initUpload := func() int {
		return doJSON(t, "POST", base+"/v1/media/init", owner, map[string]any{"kind": "image", "size_bytes": 1024}, &obj)
	}
	if initUpload() != 201 {
		t.Fatal("init")
	}
	body := map[string]any{"blob_id": obj.Blob, "upload_id": obj.Upload, "parts": []media.CompletedPart{{PartNumber: 1, ETag: "etag-1"}}}
	var first, retry struct {
		Claim string `json:"claim_token"`
	}
	complete := func(tok string, out any) int { return doJSON(t, "POST", base+"/v1/media/complete", tok, body, out) }
	if complete(owner, &first) != 200 || first.Claim == "" {
		t.Fatal("complete")
	}
	body["recover_claim"] = true
	if complete(owner, &retry) != 200 || retry.Claim == "" || retry.Claim == first.Claim {
		t.Error("missing recovered claim")
	}
	if complete(other, nil) != 403 {
		t.Error("recovery must require owner")
	}
	if doJSON(t, "POST", base+"/v1/media/abort", owner, map[string]string{"blob_id": obj.Blob, "upload_id": obj.Upload}, nil) != 200 {
		t.Fatal("abort")
	}
	if initUpload() != 429 {
		t.Fatal("pending remote delete must remain charged")
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); env.api.RunCleanupWorker(ctx) }()
	defer func() { cancel(); <-done }()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if initUpload() == 201 {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatal("worker did not release budget")
}

func TestResumeAfterRemoteCompleteBeforeLocalCommit(t *testing.T) {
	env := newCustomTestEnv(t, nil)
	defer env.cleanupFn()
	base := env.server.URL
	_, owner := authenticateClient(t, base)
	var obj struct {
		Blob   string `json:"blob_id"`
		Upload string `json:"upload_id"`
	}
	if doJSON(t, "POST", base+"/v1/media/init", owner, map[string]any{"kind": "image", "size_bytes": 1000}, &obj) != 201 {
		t.Fatal("init")
	}
	body := map[string]any{"blob_id": obj.Blob, "upload_id": obj.Upload, "parts": []media.CompletedPart{{PartNumber: 1, ETag: "etag-1"}}}
	env.mockR2.HeadErr = errors.New("temporary failure")
	if doJSON(t, "POST", base+"/v1/media/complete", owner, body, nil) != 502 {
		t.Fatal("expected transient error")
	}
	env.mockR2.HeadErr = nil
	body["recover_claim"] = true
	result := map[string]any{}
	if code := doJSON(t, "POST", base+"/v1/media/complete", owner, body, &result); code != 200 || result["claim_token"] == nil {
		t.Fatalf("failed to resume: %d", code)
	}
}

func TestAbortFailureKeepsReservationUntilWorkerSucceeds(t *testing.T) {
	env := newCustomTestEnv(t, func(c *config.Config) { c.MaxGlobalTempBytes = 1057 })
	defer env.cleanupFn()
	base := env.server.URL
	_, owner := authenticateClient(t, base)
	var obj struct {
		Blob   string `json:"blob_id"`
		Upload string `json:"upload_id"`
	}
	initUpload := func() int {
		return doJSON(t, "POST", base+"/v1/media/init", owner, map[string]any{"kind": "image", "size_bytes": 1024}, &obj)
	}
	if initUpload() != http.StatusCreated {
		t.Fatal("init")
	}
	env.mockR2.SetAbortError(errors.New("storage temporarily unavailable"))
	if doJSON(t, "POST", base+"/v1/media/abort", owner, map[string]string{"blob_id": obj.Blob, "upload_id": obj.Upload}, nil) != http.StatusOK {
		t.Fatal("abort")
	}
	if ok, fail := env.api.ProcessCleanupJobs(context.Background()); ok != 0 || fail != 1 {
		t.Fatal("expected pending abort")
	}
	if initUpload() != http.StatusTooManyRequests {
		t.Fatal("failed abort freed budget too early")
	}
	env.mockR2.SetAbortError(nil)
	env.now = env.now.Add(2 * time.Minute)
	if ok, fail := env.api.ProcessCleanupJobs(context.Background()); ok != 1 || fail != 0 {
		t.Fatal("retry failed")
	}
	if initUpload() != http.StatusCreated {
		t.Fatal("successful retry must release the budget")
	}
}
