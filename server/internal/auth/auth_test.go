package auth

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"strings"
	"testing"
	"time"
)

func TestChallengeResponseAuthFlow(t *testing.T) {
	a := NewAuthenticator(strings.Repeat("s", 32), 2*time.Minute, time.Hour)
	now := time.Now().UTC()

	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	mb := MailboxIDFromPublicKey(pub)
	pubB64 := base64.StdEncoding.EncodeToString(pub)

	ch, err := a.IssueChallenge(mb, pubB64, now)
	if err != nil {
		t.Fatalf("issue challenge: %v", err)
	}
	nonce, _ := base64.StdEncoding.DecodeString(ch.Nonce)
	sigB64 := base64.StdEncoding.EncodeToString(ed25519.Sign(priv, nonce))

	token, _, err := a.VerifyAndIssueToken(ch.ChallengeID, mb, pubB64, sigB64, now)
	if err != nil {
		t.Fatalf("verify token: %v", err)
	}

	gotMB, err := a.VerifyToken(token, now.Add(30*time.Minute))
	if err != nil || gotMB != mb {
		t.Fatalf("verify bearer token failed: mb=%q err=%v", gotMB, err)
	}

	// 重放同一 challenge 必须被拒绝
	_, _, err = a.VerifyAndIssueToken(ch.ChallengeID, mb, pubB64, sigB64, now)
	if !errors.Is(err, ErrInvalidChallenge) {
		t.Fatalf("expected ErrInvalidChallenge on replay, got %v", err)
	}

	// 过期 Token 必须被拒绝
	if _, err := a.VerifyToken(token, now.Add(2*time.Hour)); !errors.Is(err, ErrInvalidToken) {
		t.Fatalf("expected ErrInvalidToken when expired, got %v", err)
	}
}

func TestChallengeRejectsWrongKeySignature(t *testing.T) {
	a := NewAuthenticator(strings.Repeat("k", 32), 2*time.Minute, time.Hour)
	now := time.Now().UTC()

	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	_, wrongPriv, _ := ed25519.GenerateKey(rand.Reader)
	mb := MailboxIDFromPublicKey(pub)
	pubB64 := base64.StdEncoding.EncodeToString(pub)

	ch, err := a.IssueChallenge(mb, pubB64, now)
	if err != nil {
		t.Fatalf("issue challenge: %v", err)
	}
	nonce, _ := base64.StdEncoding.DecodeString(ch.Nonce)
	badSig := base64.StdEncoding.EncodeToString(ed25519.Sign(wrongPriv, nonce))

	if _, _, err := a.VerifyAndIssueToken(ch.ChallengeID, mb, pubB64, badSig, now); !errors.Is(err, ErrInvalidSignature) {
		t.Fatalf("expected ErrInvalidSignature, got %v", err)
	}
}

func TestChallengeLimitPreventsUnboundedMemoryGrowth(t *testing.T) {
	a := NewAuthenticator(strings.Repeat("m", 32), 2*time.Minute, time.Hour)
	a.SetMaxPendingChallenges(2)
	now := time.Now().UTC()

	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	mb := MailboxIDFromPublicKey(pub)
	pubB64 := base64.StdEncoding.EncodeToString(pub)

	if _, err := a.IssueChallenge(mb, pubB64, now); err != nil {
		t.Fatalf("challenge 1 failed: %v", err)
	}
	if _, err := a.IssueChallenge(mb, pubB64, now); err != nil {
		t.Fatalf("challenge 2 failed: %v", err)
	}
	if _, err := a.IssueChallenge(mb, pubB64, now); !errors.Is(err, ErrChallengeLimitExceeded) {
		t.Fatalf("expected ErrChallengeLimitExceeded, got %v", err)
	}
	// 过期后自动回收并恢复签发
	if _, err := a.IssueChallenge(mb, pubB64, now.Add(3*time.Minute)); err != nil {
		t.Fatalf("expected challenge to succeed after expiry purge, got %v", err)
	}
}
