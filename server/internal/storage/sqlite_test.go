package storage

import (
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"testing"
	"time"
)

func TestSQLiteEnvelopeLifecycleAndDestroy(t *testing.T) {
	store, err := OpenSQLite(":memory:")
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer func() { _ = store.Close() }()

	ctx := context.Background()
	now := time.Now().UTC()

	env := Envelope{
		MsgID:              "msg-1",
		RecipientMailboxID: "mb-b",
		SenderMailboxID:    "mb-a",
		MessageType:        1,
		Ciphertext:         []byte("opaque-ciphertext"),
		AttachmentKey:      "tmp/blob-1",
		CreatedAtUnix:      now.Unix(),
		ExpiresAtUnix:      now.Add(48 * time.Hour).Unix(),
	}

	seq1, dup1, err := store.EnqueueEnvelope(ctx, env)
	if err != nil || dup1 || seq1 <= 0 {
		t.Fatalf("enqueue failed: seq=%d dup=%v err=%v", seq1, dup1, err)
	}

	// 幂等重发同一 msg_id 不得新增记录
	seq2, dup2, err := store.EnqueueEnvelope(ctx, env)
	if err != nil || !dup2 || seq2 != seq1 {
		t.Fatalf("expected duplicate idempotent ack: seq=%d dup=%v err=%v", seq2, dup2, err)
	}

	pulled, err := store.PullSince(ctx, "mb-b", 0, 10, now)
	if err != nil || len(pulled) != 1 || pulled[0].MsgID != "msg-1" {
		t.Fatalf("unexpected pull result: len=%d err=%v", len(pulled), err)
	}

	// 其他信箱无法越权拉取或销毁
	otherPull, err := store.PullSince(ctx, "mb-c", 0, 10, now)
	if err != nil || len(otherPull) != 0 {
		t.Fatalf("expected empty pull for other mailbox")
	}
	_, deleted, err := store.AckAndDestroy(ctx, "mb-c", seq1, "msg-1")
	if err != nil || deleted {
		t.Fatalf("other mailbox must not delete envelope")
	}

	// 正确信箱签收后物理删除
	attKey, deleted, err := store.AckAndDestroy(ctx, "mb-b", seq1, "msg-1")
	if err != nil || !deleted || attKey != "tmp/blob-1" {
		t.Fatalf("ack destroy failed: key=%q deleted=%v err=%v", attKey, deleted, err)
	}
	cnt, err := store.PendingEnvelopeCount(ctx)
	if err != nil || cnt != 0 {
		t.Fatalf("expected 0 pending envelopes after ack, got %d (err=%v)", cnt, err)
	}
}

func TestSQLitePurgeExpiredAndPairCodeOneShot(t *testing.T) {
	store, err := OpenSQLite(":memory:")
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer func() { _ = store.Close() }()

	ctx := context.Background()
	now := time.Now().UTC()

	// 写入已过期密文和租约
	_, _, err = store.EnqueueEnvelope(ctx, Envelope{
		MsgID:              "expired-1",
		RecipientMailboxID: "mb-b",
		Ciphertext:         []byte("old"),
		AttachmentKey:      "tmp/expired-blob",
		CreatedAtUnix:      now.Add(-49 * time.Hour).Unix(),
		ExpiresAtUnix:      now.Add(-1 * time.Hour).Unix(),
	})
	if err != nil {
		t.Fatalf("enqueue expired: %v", err)
	}
	if err := store.SaveAttachmentLease(ctx, AttachmentLease{
		BlobID:        "expired-blob",
		ObjectKey:     "tmp/expired-blob",
		OwnerMailbox:  "mb-a",
		Kind:          "document",
		SizeBytes:     1024,
		PartCount:     1,
		Completed:     true,
		ExpiresAtUnix: now.Add(-1 * time.Hour).Unix(),
	}, now.Add(-49*time.Hour)); err != nil {
		t.Fatalf("save lease: %v", err)
	}

	res, err := store.PurgeExpired(ctx, now)
	if err != nil {
		t.Fatalf("purge failed: %v", err)
	}
	if res.DeletedEnvelopes != 1 || len(res.DeletedObjectKeys) != 1 || res.DeletedObjectKeys[0] != "tmp/expired-blob" {
		t.Fatalf("unexpected purge result: %+v", res)
	}

	// 连接码一次性领取
	if err := store.CreatePairCode(ctx, PairRecord{
		Code:          "EC-1234-ABCD",
		MailboxID:     "mb-a",
		PayloadJSON:   `{"pub":"demo"}`,
		CreatedAtUnix: now.Unix(),
		ExpiresAtUnix: now.Add(10 * time.Minute).Unix(),
	}); err != nil {
		t.Fatalf("create pair code: %v", err)
	}
	rec, err := store.ClaimPairCode(ctx, "EC-1234-ABCD", now)
	if err != nil || rec.MailboxID != "mb-a" {
		t.Fatalf("claim pair code failed: %v", err)
	}
	_, err = store.ClaimPairCode(ctx, "EC-1234-ABCD", now)
	if !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound on second claim, got %v", err)
	}
}

func TestSQLiteDeliveryTokenAndPreKeyPop(t *testing.T) {
	store, err := OpenSQLite(":memory:")
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer func() { _ = store.Close() }()

	ctx := context.Background()
	now := time.Now().UTC()

	hash, err := store.RegisterDeliveryToken(ctx, "mb-b", "secret-token-xyz", now)
	if err != nil {
		t.Fatalf("register token: %v", err)
	}
	if err := store.ValidateDeliveryToken(ctx, "mb-b", "secret-token-xyz"); err != nil {
		t.Fatalf("expected valid token, got %v", err)
	}
	if err := store.RevokeDeliveryToken(ctx, "mb-b", hash, now); err != nil {
		t.Fatalf("revoke token: %v", err)
	}
	if err := store.ValidateDeliveryToken(ctx, "mb-b", "secret-token-xyz"); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("expected ErrUnauthorized after revoke, got %v", err)
	}

	// PreKey 一次性取出即删
	if err := store.UpsertPreKeyBundle(ctx, PreKeyBundle{
		MailboxID:       "mb-b",
		IdentityPubB64:  "idpub",
		SignedPreKeyID:  1,
		SignedPreKeyB64: "spk",
		SignedPreKeySig: "sig",
	}, []OneTimePreKeyInput{{ID: 100, PublicKey: "otpk-100"}}, now); err != nil {
		t.Fatalf("upsert prekeys: %v", err)
	}
	b1, err := store.PopPreKeyBundle(ctx, "mb-b")
	if err != nil || b1.OneTimePreKeyID == nil || *b1.OneTimePreKeyID != 100 {
		t.Fatalf("expected otpk 100 on first pop: %+v err=%v", b1, err)
	}
	b2, err := store.PopPreKeyBundle(ctx, "mb-b")
	if err != nil || b2.OneTimePreKeyID != nil {
		t.Fatalf("expected empty otpk on second pop: %+v err=%v", b2, err)
	}
}

func TestSQLiteCompositeMsgIDAndKyberPreKeys(t *testing.T) {
	store, err := OpenSQLite(":memory:")
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer func() { _ = store.Close() }()

	ctx := context.Background()
	now := time.Now().UTC()

	// 不同信箱使用同一 msg_id 不得互相覆盖或串 seq
	seqA, dupA, err := store.EnqueueEnvelope(ctx, Envelope{
		MsgID:              "shared-msg-id",
		RecipientMailboxID: "mb-a",
		Ciphertext:         []byte("for-a"),
		CreatedAtUnix:      now.Unix(),
		ExpiresAtUnix:      now.Add(time.Hour).Unix(),
	})
	if err != nil || dupA {
		t.Fatalf("enqueue mb-a failed: seq=%d dup=%v err=%v", seqA, dupA, err)
	}
	seqB, dupB, err := store.EnqueueEnvelope(ctx, Envelope{
		MsgID:              "shared-msg-id",
		RecipientMailboxID: "mb-b",
		Ciphertext:         []byte("for-b"),
		CreatedAtUnix:      now.Unix(),
		ExpiresAtUnix:      now.Add(time.Hour).Unix(),
	})
	if err != nil || dupB || seqB == seqA {
		t.Fatalf("enqueue mb-b must be independent: seqA=%d seqB=%d dup=%v err=%v", seqA, seqB, dupB, err)
	}

	// Kyber1024 PreKey Bundle 完整存取
	if err := store.UpsertPreKeyBundle(ctx, PreKeyBundle{
		MailboxID:         "mb-k",
		RegistrationID:    777,
		IdentityPubB64:    "idpub",
		SignedPreKeyID:    2,
		SignedPreKeyB64:   "spk",
		SignedPreKeySig:   "spksig",
		KyberPreKeyID:     9,
		KyberPreKeyB64:    "kyber-pub",
		KyberPreKeySigB64: "kyber-sig",
	}, nil, now); err != nil {
		t.Fatalf("upsert kyber bundle: %v", err)
	}
	got, err := store.PopPreKeyBundle(ctx, "mb-k")
	if err != nil {
		t.Fatalf("pop kyber bundle: %v", err)
	}
	if got.RegistrationID != 777 || got.KyberPreKeyID != 9 || got.KyberPreKeyB64 != "kyber-pub" || got.KyberPreKeySigB64 != "kyber-sig" {
		t.Fatalf("unexpected kyber bundle: %+v", got)
	}
}

func TestSQLiteMigratesLegacyCleanupJobsReservedBytes(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "legacy.db")
	rawDB, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open raw sqlite: %v", err)
	}
	_, err = rawDB.Exec(`
		CREATE TABLE media_cleanup_jobs (
			id              INTEGER PRIMARY KEY AUTOINCREMENT,
			op              TEXT    NOT NULL,
			object_key      TEXT    NOT NULL,
			upload_id       TEXT    NOT NULL DEFAULT '',
			reason          TEXT    NOT NULL DEFAULT '',
			created_at_unix INTEGER NOT NULL,
			attempts        INTEGER NOT NULL DEFAULT 0,
			next_run_unix   INTEGER NOT NULL,
			last_error      TEXT    NOT NULL DEFAULT ''
		);
	`)
	_ = rawDB.Close()
	if err != nil {
		t.Fatalf("seed legacy table: %v", err)
	}

	store, err := OpenSQLite(dbPath)
	if err != nil {
		t.Fatalf("open migrated sqlite: %v", err)
	}
	defer func() { _ = store.Close() }()

	now := time.Now().UTC()
	err = store.ReserveAttachmentLease(context.Background(), AttachmentLease{
		BlobID:                  "0123456789abcdef0123456789abcdef",
		ObjectKey:               "tmp/0123456789abcdef0123456789abcdef",
		OwnerMailbox:            "mb-a",
		Kind:                    "image",
		SizeBytes:               1024,
		ExpectedCiphertextBytes: 1057,
		PartCount:               1,
		UploadExpiresAtUnix:     now.Add(time.Hour).Unix(),
		ExpiresAtUnix:           now.Add(48 * time.Hour).Unix(),
	}, MediaBudgetLimits{
		MaxInFlightPerMailbox:     5,
		MaxDailyBytesPerMailbox:   1024 * 1024,
		MaxUnackedBytesPerMailbox: 1024 * 1024,
		MaxGlobalInFlight:         10,
		MaxGlobalTempBytes:        10 * 1024 * 1024,
	}, now)
	if err != nil {
		t.Fatalf("reserve lease after legacy migration failed: %v", err)
	}
}
