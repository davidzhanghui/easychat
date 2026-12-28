package auth

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"time"
)

var (
	// ErrInvalidChallenge 表示 Challenge 不存在、已过期或已被消费。
	ErrInvalidChallenge = errors.New("invalid or expired challenge")
	// ErrInvalidSignature 表示 Ed25519 签名或公钥绑定校验失败。
	ErrInvalidSignature = errors.New("invalid ed25519 signature")
	// ErrInvalidToken 表示 Bearer Token 无效或已过期。
	ErrInvalidToken = errors.New("invalid or expired token")
	// ErrChallengeLimitExceeded 表示待消费鉴权挑战已达到内存上限。
	ErrChallengeLimitExceeded = errors.New("too many pending challenges")
)

const DefaultMaxPendingChallenges = 10000

type challengeEntry struct {
	mailboxID string
	pubKey    ed25519.PublicKey
	nonce     []byte
	expiresAt time.Time
}

// ChallengeResponse 是下发给客户端的一次性鉴权挑战。
type ChallengeResponse struct {
	ChallengeID string `json:"challenge_id"`
	Nonce       string `json:"nonce"`
	ExpiresAt   int64  `json:"expires_at"`
}

// TokenClaims 是签发后的短期 Bearer Token 载荷。
type TokenClaims struct {
	MailboxID string `json:"mb"`
	ExpiresAt int64  `json:"exp"`
}

// Authenticator 实现无账号 Ed25519 Challenge-Response 与 HMAC Bearer Token。
type Authenticator struct {
	secret       []byte
	challengeTTL time.Duration
	tokenTTL     time.Duration
	maxPending   int

	mu         sync.Mutex
	challenges map[string]challengeEntry
}

// NewAuthenticator 创建鉴权器。
func NewAuthenticator(secret string, challengeTTL, tokenTTL time.Duration) *Authenticator {
	return &Authenticator{
		secret:       []byte(secret),
		challengeTTL: challengeTTL,
		tokenTTL:     tokenTTL,
		maxPending:   DefaultMaxPendingChallenges,
		challenges:   make(map[string]challengeEntry),
	}
}

// SetMaxPendingChallenges 配置待消费挑战的内存上限（防止无界增长 DoS）。
func (a *Authenticator) SetMaxPendingChallenges(limit int) {
	if limit <= 0 {
		return
	}
	a.mu.Lock()
	a.maxPending = limit
	a.mu.Unlock()
}

// MailboxIDFromPublicKey 将 Ed25519 公钥确定性映射为信箱 ID（取 SHA-256 前 16 字节十六进制）。
func MailboxIDFromPublicKey(pub ed25519.PublicKey) string {
	sum := sha256.Sum256(pub)
	return hex.EncodeToString(sum[:16])
}

// IssueChallenge 为目标信箱签发一次性 32 字节随机挑战。
func (a *Authenticator) IssueChallenge(mailboxID, pubB64 string, now time.Time) (ChallengeResponse, error) {
	pubRaw, err := base64.StdEncoding.DecodeString(pubB64)
	if err != nil || len(pubRaw) != ed25519.PublicKeySize {
		return ChallengeResponse{}, ErrInvalidSignature
	}
	pub := ed25519.PublicKey(pubRaw)
	if MailboxIDFromPublicKey(pub) != mailboxID {
		return ChallengeResponse{}, ErrInvalidSignature
	}

	nonce := make([]byte, 32)
	idRaw := make([]byte, 16)
	if _, err := rand.Read(nonce); err != nil {
		return ChallengeResponse{}, err
	}
	if _, err := rand.Read(idRaw); err != nil {
		return ChallengeResponse{}, err
	}
	id := hex.EncodeToString(idRaw)
	exp := now.Add(a.challengeTTL)

	a.mu.Lock()
	// 顺手清理过期 challenge 防止内存累积
	for k, v := range a.challenges {
		if !v.expiresAt.After(now) {
			delete(a.challenges, k)
		}
	}
	if len(a.challenges) >= a.maxPending {
		a.mu.Unlock()
		return ChallengeResponse{}, ErrChallengeLimitExceeded
	}
	a.challenges[id] = challengeEntry{
		mailboxID: mailboxID,
		pubKey:    pub,
		nonce:     nonce,
		expiresAt: exp,
	}
	a.mu.Unlock()

	return ChallengeResponse{
		ChallengeID: id,
		Nonce:       base64.StdEncoding.EncodeToString(nonce),
		ExpiresAt:   exp.Unix(),
	}, nil
}

// VerifyAndIssueToken 消费挑战、验证 Ed25519 签名并签发短期 Bearer Token。
func (a *Authenticator) VerifyAndIssueToken(challengeID, mailboxID, pubB64, sigB64 string, now time.Time) (token string, expiresAt int64, err error) {
	a.mu.Lock()
	entry, ok := a.challenges[challengeID]
	if ok {
		// 无论验签成败均立即删除，防止重放攻击。
		delete(a.challenges, challengeID)
	}
	a.mu.Unlock()

	if !ok || !entry.expiresAt.After(now) {
		return "", 0, ErrInvalidChallenge
	}
	if entry.mailboxID != mailboxID {
		return "", 0, ErrInvalidSignature
	}
	pubRaw, err := base64.StdEncoding.DecodeString(pubB64)
	if err != nil || len(pubRaw) != ed25519.PublicKeySize || !hmac.Equal(pubRaw, entry.pubKey) {
		return "", 0, ErrInvalidSignature
	}
	sigRaw, err := base64.StdEncoding.DecodeString(sigB64)
	if err != nil || len(sigRaw) != ed25519.SignatureSize {
		return "", 0, ErrInvalidSignature
	}
	if !ed25519.Verify(entry.pubKey, entry.nonce, sigRaw) {
		return "", 0, ErrInvalidSignature
	}

	exp := now.Add(a.tokenTTL).Unix()
	claims := TokenClaims{
		MailboxID: mailboxID,
		ExpiresAt: exp,
	}
	payloadBytes, err := json.Marshal(claims)
	if err != nil {
		return "", 0, err
	}
	payloadB64 := base64.RawURLEncoding.EncodeToString(payloadBytes)
	sig := a.sign(payloadB64)
	return payloadB64 + "." + sig, exp, nil
}

// VerifyToken 校验 Bearer Token 签名与过期时间并返回绑定的信箱 ID。
func (a *Authenticator) VerifyToken(token string, now time.Time) (string, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return "", ErrInvalidToken
	}
	expectedSig := a.sign(parts[0])
	if !hmac.Equal([]byte(parts[1]), []byte(expectedSig)) {
		return "", ErrInvalidToken
	}
	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return "", ErrInvalidToken
	}
	var claims TokenClaims
	if err := json.Unmarshal(payloadBytes, &claims); err != nil {
		return "", ErrInvalidToken
	}
	if claims.MailboxID == "" || claims.ExpiresAt <= now.Unix() {
		return "", ErrInvalidToken
	}
	return claims.MailboxID, nil
}

func (a *Authenticator) sign(payloadB64 string) string {
	mac := hmac.New(sha256.New, a.secret)
	_, _ = mac.Write([]byte(payloadB64))
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}
