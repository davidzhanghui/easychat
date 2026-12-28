package tests

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"easychat/server/internal/auth"
	"easychat/server/internal/config"
	"easychat/server/internal/httpapi"
	"easychat/server/internal/media"
	"easychat/server/internal/relay"
	"easychat/server/internal/storage"
)

type testEnv struct {
	server    *httptest.Server
	api       *httpapi.Server
	store     *storage.SQLiteStore
	mockR2    *media.MockStore
	now       time.Time
	cleanupFn func()
}

func newTestEnv(t *testing.T) *testEnv {
	t.Helper()
	cfg := config.Default()
	cfg.TokenSecret = strings.Repeat("z", 32)
	cfg.DevMockR2 = true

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

func doJSON(t *testing.T, method, url, bearer string, body any, out any) int {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode json: %v", err)
		}
	}
	req, err := http.NewRequest(method, url, &buf)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("do request %s %s: %v", method, url, err)
	}
	defer func() { _ = resp.Body.Close() }()
	if out != nil {
		_ = json.NewDecoder(resp.Body).Decode(out)
	}
	return resp.StatusCode
}

func authenticateClient(t *testing.T, baseURL string) (mailboxID, token string) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	mailboxID = auth.MailboxIDFromPublicKey(pub)
	pubB64 := base64.StdEncoding.EncodeToString(pub)

	var ch auth.ChallengeResponse
	code := doJSON(t, http.MethodPost, baseURL+"/v1/auth/challenge", "", map[string]string{
		"mailbox_id":  mailboxID,
		"ed25519_pub": pubB64,
	}, &ch)
	if code != http.StatusOK {
		t.Fatalf("challenge status=%d", code)
	}
	nonce, _ := base64.StdEncoding.DecodeString(ch.Nonce)
	sigB64 := base64.StdEncoding.EncodeToString(ed25519.Sign(priv, nonce))

	var tokResp struct {
		Token string `json:"token"`
	}
	code = doJSON(t, http.MethodPost, baseURL+"/v1/auth/verify", "", map[string]string{
		"challenge_id": ch.ChallengeID,
		"mailbox_id":   mailboxID,
		"ed25519_pub":  pubB64,
		"signature":    sigB64,
	}, &tokResp)
	if code != http.StatusOK || tokResp.Token == "" {
		t.Fatalf("verify status=%d", code)
	}
	return mailboxID, tokResp.Token
}

func TestEndToEndRelayZeroRetentionAndMediaQuotas(t *testing.T) {
	env := newTestEnv(t)
	defer env.cleanupFn()
	base := env.server.URL

	mbA, tokA := authenticateClient(t, base)
	mbB, tokB := authenticateClient(t, base)

	// 1. 临时连接码一次性握手
	var pairCreate struct {
		Code string `json:"code"`
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/pair/create", tokA, map[string]string{"payload_json": `{"mb":"` + mbA + `"}`}, &pairCreate); code != http.StatusCreated {
		t.Fatalf("pair create status=%d", code)
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/pair/claim", tokB, map[string]string{"code": pairCreate.Code}, nil); code != http.StatusOK {
		t.Fatalf("first pair claim status=%d", code)
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/pair/claim", tokB, map[string]string{"code": pairCreate.Code}, nil); code != http.StatusNotFound {
		t.Fatalf("expected 404 on second pair claim, got %d", code)
	}

	// 2. Delivery Token 授权与拒绝未授权投递
	deliveryToken := "dt-alice-to-bob-secret-001"
	var regResp struct {
		TokenHash string `json:"token_hash"`
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/delivery-tokens", tokB, map[string]string{"token": deliveryToken}, &regResp); code != http.StatusCreated {
		t.Fatalf("register delivery token status=%d", code)
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/messages", "", map[string]any{
		"msg_id":               "unauth-1",
		"recipient_mailbox_id": mbB,
		"delivery_token":       "wrong-token-00000000",
		"ciphertext":           []byte("spam"),
	}, nil); code != http.StatusForbidden {
		t.Fatalf("expected 403 for unauthorized delivery token, got %d", code)
	}

	// 3. 离线发送 5 条消息（其中第 1 条重复投递验证幂等）
	for i := 1; i <= 5; i++ {
		var sendResp struct {
			InboxSeq  int64 `json:"inbox_seq"`
			Duplicate bool  `json:"duplicate"`
		}
		body := map[string]any{
			"msg_id":               fmt.Sprintf("offline-%d", i),
			"recipient_mailbox_id": mbB,
			"sender_mailbox_id":    mbA,
			"delivery_token":       deliveryToken,
			"message_type":         1,
			"ciphertext":           []byte(fmt.Sprintf("cipher-%d", i)),
		}
		if code := doJSON(t, http.MethodPost, base+"/v1/messages", "", body, &sendResp); code != http.StatusAccepted || sendResp.Duplicate {
			t.Fatalf("send %d failed: code=%d dup=%v", i, code, sendResp.Duplicate)
		}
		if i == 1 {
			if code := doJSON(t, http.MethodPost, base+"/v1/messages", "", body, &sendResp); code != http.StatusAccepted || !sendResp.Duplicate {
				t.Fatalf("expected duplicate ack for offline-1")
			}
		}
	}

	// 4. B 重连补拉全部 5 条并逐条签收物理销毁
	var pullResp struct {
		Envelopes []storage.Envelope `json:"envelopes"`
	}
	if code := doJSON(t, http.MethodGet, base+"/v1/messages?after_seq=0&limit=50", tokB, nil, &pullResp); code != http.StatusOK {
		t.Fatalf("pull status=%d", code)
	}
	if len(pullResp.Envelopes) != 5 {
		t.Fatalf("expected 5 offline envelopes, got %d", len(pullResp.Envelopes))
	}
	for idx, e := range pullResp.Envelopes {
		if idx > 0 && e.InboxSeq <= pullResp.Envelopes[idx-1].InboxSeq {
			t.Fatalf("envelopes out of order")
		}
		if code := doJSON(t, http.MethodPost, base+"/v1/messages/ack", tokB, map[string]any{
			"inbox_seq": e.InboxSeq,
			"msg_id":    e.MsgID,
		}, nil); code != http.StatusOK {
			t.Fatalf("ack failed for %s: %d", e.MsgID, code)
		}
	}

	if cnt, _ := env.store.PendingEnvelopeCount(context.Background()); cnt != 0 {
		t.Fatalf("expected 0 envelopes after ack, got %d", cnt)
	}

	// 5. WebSocket 在线实时推送与 WS ACK 物理销毁
	wsURL := "ws" + strings.TrimPrefix(base, "http") + "/v1/ws?token=" + tokB
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("ws dial: %v", err)
	}
	defer func() { _ = conn.CloseNow() }()

	if code := doJSON(t, http.MethodPost, base+"/v1/messages", "", map[string]any{
		"msg_id":               "ws-live-1",
		"recipient_mailbox_id": mbB,
		"delivery_token":       deliveryToken,
		"ciphertext":           []byte("live-cipher"),
	}, nil); code != http.StatusAccepted {
		t.Fatalf("live send status=%d", code)
	}

	var pushFrame struct {
		Type     string           `json:"type"`
		Envelope storage.Envelope `json:"envelope"`
	}
	if err := wsjson.Read(ctx, conn, &pushFrame); err != nil {
		t.Fatalf("ws read push: %v", err)
	}
	if pushFrame.Type != "push" || pushFrame.Envelope.MsgID != "ws-live-1" {
		t.Fatalf("unexpected ws push frame: %+v", pushFrame)
	}
	if err := wsjson.Write(ctx, conn, map[string]any{
		"type":      "ack",
		"inbox_seq": pushFrame.Envelope.InboxSeq,
		"msg_id":    pushFrame.Envelope.MsgID,
	}); err != nil {
		t.Fatalf("ws write ack: %v", err)
	}
	var ackResp struct {
		Type      string `json:"type"`
		Destroyed bool   `json:"destroyed"`
	}
	if err := wsjson.Read(ctx, conn, &ackResp); err != nil {
		t.Fatalf("ws read ack_ok: %v", err)
	}
	if ackResp.Type != "ack_ok" || !ackResp.Destroyed {
		t.Fatalf("unexpected ws ack resp: %+v", ackResp)
	}

	// 6. 大文件配额校验：视频 200MB=20片，201MB拒绝；文档 50MB=5片，51MB拒绝
	var initVideo struct {
		BlobID                  string `json:"blob_id"`
		UploadID                string `json:"upload_id"`
		ObjectKey               string `json:"object_key"`
		PartCount               int    `json:"part_count"`
		ExpectedCiphertextBytes int64  `json:"expected_ciphertext_bytes"`
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
		"kind":       "video",
		"size_bytes": 200 * 1024 * 1024,
	}, &initVideo); code != http.StatusCreated || initVideo.PartCount != 20 || initVideo.ExpectedCiphertextBytes != 209715860 {
		t.Fatalf("video 200MiB init failed: code=%d parts=%d expected=%d", code, initVideo.PartCount, initVideo.ExpectedCiphertextBytes)
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
		"kind":       "video",
		"size_bytes": 201 * 1024 * 1024,
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for 201MiB video, got %d", code)
	}
	var initDoc struct {
		BlobID                  string `json:"blob_id"`
		UploadID                string `json:"upload_id"`
		ObjectKey               string `json:"object_key"`
		PartCount               int    `json:"part_count"`
		ExpectedCiphertextBytes int64  `json:"expected_ciphertext_bytes"`
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
		"kind":       "document",
		"size_bytes": 50 * 1024 * 1024,
	}, &initDoc); code != http.StatusCreated || initDoc.PartCount != 5 || initDoc.ExpectedCiphertextBytes != 52428965 {
		t.Fatalf("doc 50MiB init failed: code=%d parts=%d expected=%d", code, initDoc.PartCount, initDoc.ExpectedCiphertextBytes)
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/init", tokA, map[string]any{
		"kind":       "document",
		"size_bytes": 51 * 1024 * 1024,
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for 51MiB document, got %d", code)
	}

	// 7. 48 小时 TTL 到期自动物理清理：
	// - 视频已完成合并并绑定消息 -> 触发 DeleteObject
	// - 文档保持未完成上传 -> 触发 AbortMultipartUpload（而非 DeleteObject）
	videoParts := make([]media.CompletedPart, initVideo.PartCount)
	for i := 1; i <= initVideo.PartCount; i++ {
		videoParts[i-1] = media.CompletedPart{PartNumber: i, ETag: fmt.Sprintf("etag-%d", i)}
	}
	var completeVideo struct {
		ClaimToken string `json:"claim_token"`
		ObjectKey  string `json:"object_key"`
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/media/complete", tokA, map[string]any{
		"blob_id":   initVideo.BlobID,
		"upload_id": initVideo.UploadID,
		"parts":     videoParts,
	}, &completeVideo); code != http.StatusOK || completeVideo.ClaimToken == "" {
		t.Fatalf("video complete failed: code=%d resp=%+v", code, completeVideo)
	}
	if code := doJSON(t, http.MethodPost, base+"/v1/messages", "", map[string]any{
		"msg_id":                 "ttl-expire-1",
		"recipient_mailbox_id":   mbB,
		"delivery_token":         deliveryToken,
		"ciphertext":             []byte("will-expire"),
		"attachment_key":         completeVideo.ObjectKey,
		"attachment_claim_token": completeVideo.ClaimToken,
	}, nil); code != http.StatusAccepted {
		t.Fatalf("ttl send status=%d", code)
	}
	env.now = env.now.Add(48*time.Hour + time.Minute)
	purgeRes, err := env.api.RunPurge(context.Background())
	if err != nil {
		t.Fatalf("run purge: %v", err)
	}
	if purgeRes.DeletedEnvelopes != 1 {
		t.Fatalf("expected 1 purged envelope, got %+v", purgeRes)
	}
	env.api.ProcessCleanupJobs(context.Background())
	deletedKeys := env.mockR2.DeletedKeys()
	deletedSet := make(map[string]bool, len(deletedKeys))
	for _, k := range deletedKeys {
		deletedSet[k] = true
	}
	if !deletedSet[initVideo.ObjectKey] {
		t.Fatalf("expected completed video object %q deleted on TTL purge, got %v", initVideo.ObjectKey, deletedKeys)
	}
	aborted := env.mockR2.AbortedUploads()
	abortedSet := make(map[string]bool, len(aborted))
	for _, u := range aborted {
		abortedSet[u] = true
	}
	if !abortedSet[initDoc.UploadID] {
		t.Fatalf("expected incomplete doc upload %q aborted on TTL purge, got %v", initDoc.UploadID, aborted)
	}
}
