package storage

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

var (
	// ErrNotFound 表示记录不存在、已过期或已被一次性消费。
	ErrNotFound = errors.New("not found")
	// ErrUnauthorized 表示凭证无效或已吊销。
	ErrUnauthorized = errors.New("unauthorized")
)

// Envelope 是 SQLite 中暂存的盲化密文信封。
type Envelope struct {
	InboxSeq           int64  `json:"inbox_seq"`
	MsgID              string `json:"msg_id"`
	RecipientMailboxID string `json:"recipient_mailbox_id"`
	SenderMailboxID    string `json:"sender_mailbox_id,omitempty"`
	MessageType        int    `json:"message_type"`
	Ciphertext         []byte `json:"ciphertext"`
	AttachmentKey      string `json:"attachment_key,omitempty"`
	CreatedAtUnix      int64  `json:"created_at_unix"`
	ExpiresAtUnix      int64  `json:"expires_at_unix"`
}

// PairRecord 表示一次性临时连接码绑定的握手载荷。
type PairRecord struct {
	Code          string `json:"code"`
	MailboxID     string `json:"mailbox_id"`
	PayloadJSON   string `json:"payload_json"`
	CreatedAtUnix int64  `json:"created_at_unix"`
	ExpiresAtUnix int64  `json:"expires_at_unix"`
}

// PreKeyBundle 表示目标方的 Signal 预密钥包（不含私钥）。
type PreKeyBundle struct {
	MailboxID       string `json:"mailbox_id"`
	IdentityPubB64  string `json:"identity_pub"`
	SignedPreKeyID  int64  `json:"signed_prekey_id"`
	SignedPreKeyB64 string `json:"signed_prekey"`
	SignedPreKeySig string `json:"signed_prekey_sig"`
	OneTimePreKeyID *int64 `json:"one_time_prekey_id,omitempty"`
	OneTimePreKey   string `json:"one_time_prekey,omitempty"`
}

// AttachmentLease 记录待销毁的 Cloudflare R2 临时密文对象键与过期时间。
type AttachmentLease struct {
	BlobID        string `json:"blob_id"`
	ObjectKey     string `json:"object_key"`
	UploadID      string `json:"upload_id"`
	OwnerMailbox  string `json:"owner_mailbox"`
	Kind          string `json:"kind"`
	SizeBytes     int64  `json:"size_bytes"`
	PartCount     int    `json:"part_count"`
	Completed     bool   `json:"completed"`
	ExpiresAtUnix int64  `json:"expires_at_unix"`
}

// PurgeResult 返回一次 TTL 清理的统计与待删除对象键。
type PurgeResult struct {
	DeletedEnvelopes  int64
	DeletedPairCodes  int64
	DeletedObjectKeys []string
}

// SQLiteStore 封装基于纯 Go modernc.org/sqlite 的 WAL 临时密文信箱。
type SQLiteStore struct {
	db *sql.DB
}

// OpenSQLite 打开并初始化 WAL 模式 SQLite 数据库。
func OpenSQLite(path string) (*SQLiteStore, error) {
	dsn := path
	if path != ":memory:" && !strings.Contains(path, "?") {
		dsn = path + "?_pragma=journal_mode(WAL)&_pragma=synchronous(FULL)&_pragma=foreign_keys(ON)&_pragma=busy_timeout(5000)"
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	// SQLite 单写连接避免并发 SQLITE_BUSY，同时确保 :memory: 测试共享同一个库。
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	pragmas := []string{
		"PRAGMA journal_mode=WAL;",
		"PRAGMA synchronous=FULL;",
		"PRAGMA foreign_keys=ON;",
		"PRAGMA busy_timeout=5000;",
	}
	for _, p := range pragmas {
		if _, err := db.Exec(p); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("apply %s: %w", p, err)
		}
	}

	s := &SQLiteStore{db: db}
	if err := s.migrate(context.Background()); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

// Close 关闭底层 SQLite 连接。
func (s *SQLiteStore) Close() error {
	return s.db.Close()
}

func (s *SQLiteStore) migrate(ctx context.Context) error {
	schema := `
CREATE TABLE IF NOT EXISTS envelopes (
	inbox_seq            INTEGER PRIMARY KEY AUTOINCREMENT,
	msg_id               TEXT    NOT NULL UNIQUE,
	recipient_mailbox_id TEXT    NOT NULL,
	sender_mailbox_id    TEXT    NOT NULL DEFAULT '',
	message_type         INTEGER NOT NULL DEFAULT 0,
	ciphertext           BLOB    NOT NULL,
	attachment_key       TEXT    NOT NULL DEFAULT '',
	created_at_unix      INTEGER NOT NULL,
	expires_at_unix      INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_envelopes_recipient_seq
	ON envelopes (recipient_mailbox_id, inbox_seq);
CREATE INDEX IF NOT EXISTS idx_envelopes_expires
	ON envelopes (expires_at_unix);

CREATE TABLE IF NOT EXISTS delivery_tokens (
	recipient_mailbox_id TEXT    NOT NULL,
	token_hash           TEXT    NOT NULL,
	created_at_unix      INTEGER NOT NULL,
	revoked_at_unix      INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (recipient_mailbox_id, token_hash)
);

CREATE TABLE IF NOT EXISTS pair_codes (
	code            TEXT    PRIMARY KEY,
	mailbox_id      TEXT    NOT NULL,
	payload_json    TEXT    NOT NULL,
	created_at_unix INTEGER NOT NULL,
	expires_at_unix INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS prekey_bundles (
	mailbox_id        TEXT    PRIMARY KEY,
	identity_pub      TEXT    NOT NULL,
	signed_prekey_id  INTEGER NOT NULL,
	signed_prekey     TEXT    NOT NULL,
	signed_prekey_sig TEXT    NOT NULL,
	updated_at_unix   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS one_time_prekeys (
	mailbox_id TEXT    NOT NULL,
	prekey_id  INTEGER NOT NULL,
	public_key TEXT    NOT NULL,
	PRIMARY KEY (mailbox_id, prekey_id)
);

CREATE TABLE IF NOT EXISTS attachment_leases (
	blob_id         TEXT    PRIMARY KEY,
	object_key      TEXT    NOT NULL UNIQUE,
	upload_id       TEXT    NOT NULL DEFAULT '',
	owner_mailbox   TEXT    NOT NULL,
	kind            TEXT    NOT NULL,
	size_bytes      INTEGER NOT NULL,
	part_count      INTEGER NOT NULL,
	completed       INTEGER NOT NULL DEFAULT 0,
	created_at_unix INTEGER NOT NULL,
	expires_at_unix INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_attachment_leases_expires
	ON attachment_leases (expires_at_unix);
`
	if _, err := s.db.ExecContext(ctx, schema); err != nil {
		return fmt.Errorf("migrate sqlite schema: %w", err)
	}
	return nil
}

// HashDeliveryToken 计算 Delivery Token 的 SHA-256 十六进制摘要（服务端不存明文 Token）。
func HashDeliveryToken(rawToken string) string {
	sum := sha256.Sum256([]byte(rawToken))
	return hex.EncodeToString(sum[:])
}

// RegisterDeliveryToken 注册一个允许向 recipientMailboxID 投递的 Token 哈希。
func (s *SQLiteStore) RegisterDeliveryToken(ctx context.Context, recipientMailboxID, rawToken string, now time.Time) (string, error) {
	tokenHash := HashDeliveryToken(rawToken)
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO delivery_tokens (recipient_mailbox_id, token_hash, created_at_unix, revoked_at_unix)
		VALUES (?, ?, ?, 0)
		ON CONFLICT(recipient_mailbox_id, token_hash) DO UPDATE SET revoked_at_unix = 0
	`, recipientMailboxID, tokenHash, now.Unix())
	if err != nil {
		return "", fmt.Errorf("register delivery token: %w", err)
	}
	return tokenHash, nil
}

// RevokeDeliveryToken 吊销某个联系人对应的投递凭证。
func (s *SQLiteStore) RevokeDeliveryToken(ctx context.Context, recipientMailboxID, tokenHash string, now time.Time) error {
	res, err := s.db.ExecContext(ctx, `
		UPDATE delivery_tokens
		SET revoked_at_unix = ?
		WHERE recipient_mailbox_id = ? AND token_hash = ? AND revoked_at_unix = 0
	`, now.Unix(), recipientMailboxID, tokenHash)
	if err != nil {
		return fmt.Errorf("revoke delivery token: %w", err)
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	return nil
}

// ValidateDeliveryToken 校验投递凭证是否属于目标信箱且未被吊销。
func (s *SQLiteStore) ValidateDeliveryToken(ctx context.Context, recipientMailboxID, rawToken string) error {
	if recipientMailboxID == "" || rawToken == "" {
		return ErrUnauthorized
	}
	tokenHash := HashDeliveryToken(rawToken)
	var revokedAt int64
	err := s.db.QueryRowContext(ctx, `
		SELECT revoked_at_unix FROM delivery_tokens
		WHERE recipient_mailbox_id = ? AND token_hash = ?
	`, recipientMailboxID, tokenHash).Scan(&revokedAt)
	if errors.Is(err, sql.ErrNoRows) || revokedAt != 0 {
		return ErrUnauthorized
	}
	if err != nil {
		return fmt.Errorf("validate delivery token: %w", err)
	}
	return nil
}

// EnqueueEnvelope 按 msg_id 幂等写入盲化密文并返回分配的 inbox_seq。
func (s *SQLiteStore) EnqueueEnvelope(ctx context.Context, env Envelope) (seq int64, duplicate bool, err error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, false, fmt.Errorf("begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	res, err := tx.ExecContext(ctx, `
		INSERT OR IGNORE INTO envelopes (
			msg_id, recipient_mailbox_id, sender_mailbox_id, message_type,
			ciphertext, attachment_key, created_at_unix, expires_at_unix
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
	`, env.MsgID, env.RecipientMailboxID, env.SenderMailboxID, env.MessageType,
		env.Ciphertext, env.AttachmentKey, env.CreatedAtUnix, env.ExpiresAtUnix)
	if err != nil {
		return 0, false, fmt.Errorf("insert envelope: %w", err)
	}
	affected, _ := res.RowsAffected()
	duplicate = affected == 0

	if err := tx.QueryRowContext(ctx, `SELECT inbox_seq FROM envelopes WHERE msg_id = ?`, env.MsgID).Scan(&seq); err != nil {
		return 0, false, fmt.Errorf("query inbox_seq: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return 0, false, fmt.Errorf("commit enqueue: %w", err)
	}
	return seq, duplicate, nil
}

// PullSince 按 inbox_seq 升序拉取未过期的待签收密文。
func (s *SQLiteStore) PullSince(ctx context.Context, recipientMailboxID string, afterSeq int64, limit int, now time.Time) ([]Envelope, error) {
	if limit <= 0 || limit > 100 {
		limit = 50
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT inbox_seq, msg_id, recipient_mailbox_id, sender_mailbox_id,
		       message_type, ciphertext, attachment_key, created_at_unix, expires_at_unix
		FROM envelopes
		WHERE recipient_mailbox_id = ? AND inbox_seq > ? AND expires_at_unix > ?
		ORDER BY inbox_seq ASC
		LIMIT ?
	`, recipientMailboxID, afterSeq, now.Unix(), limit)
	if err != nil {
		return nil, fmt.Errorf("pull since: %w", err)
	}
	defer func() { _ = rows.Close() }()

	var out []Envelope
	for rows.Next() {
		var e Envelope
		if err := rows.Scan(
			&e.InboxSeq, &e.MsgID, &e.RecipientMailboxID, &e.SenderMailboxID,
			&e.MessageType, &e.Ciphertext, &e.AttachmentKey, &e.CreatedAtUnix, &e.ExpiresAtUnix,
		); err != nil {
			return nil, fmt.Errorf("scan envelope: %w", err)
		}
		out = append(out, e)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("rows err: %w", err)
	}
	return out, nil
}

// AckAndDestroy 在事务内物理删除已签收密文，并返回关联的 R2 临时对象键。
func (s *SQLiteStore) AckAndDestroy(ctx context.Context, recipientMailboxID string, inboxSeq int64, msgID string) (attachmentKey string, deleted bool, err error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return "", false, fmt.Errorf("begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	err = tx.QueryRowContext(ctx, `
		SELECT attachment_key FROM envelopes
		WHERE recipient_mailbox_id = ? AND inbox_seq = ? AND msg_id = ?
	`, recipientMailboxID, inboxSeq, msgID).Scan(&attachmentKey)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, fmt.Errorf("lookup envelope for ack: %w", err)
	}

	if _, err := tx.ExecContext(ctx, `
		DELETE FROM envelopes
		WHERE recipient_mailbox_id = ? AND inbox_seq = ? AND msg_id = ?
	`, recipientMailboxID, inboxSeq, msgID); err != nil {
		return "", false, fmt.Errorf("delete envelope: %w", err)
	}

	if attachmentKey != "" {
		if _, err := tx.ExecContext(ctx, `DELETE FROM attachment_leases WHERE object_key = ?`, attachmentKey); err != nil {
			return "", false, fmt.Errorf("delete attachment lease: %w", err)
		}
	}

	if err := tx.Commit(); err != nil {
		return "", false, fmt.Errorf("commit ack: %w", err)
	}
	return attachmentKey, true, nil
}

// PurgeExpired 物理删除所有已过期的密文、临时连接码和附件租约，并返回需要从 R2 删除的对象键列表。
func (s *SQLiteStore) PurgeExpired(ctx context.Context, now time.Time) (PurgeResult, error) {
	nowUnix := now.Unix()
	var res PurgeResult

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return res, fmt.Errorf("begin purge tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	seen := make(map[string]struct{})
	addKey := func(k string) {
		if k == "" {
			return
		}
		if _, ok := seen[k]; !ok {
			seen[k] = struct{}{}
			res.DeletedObjectKeys = append(res.DeletedObjectKeys, k)
		}
	}

	envRows, err := tx.QueryContext(ctx, `SELECT attachment_key FROM envelopes WHERE expires_at_unix <= ? AND attachment_key != ''`, nowUnix)
	if err != nil {
		return res, fmt.Errorf("query expired envelope keys: %w", err)
	}
	for envRows.Next() {
		var k string
		if err := envRows.Scan(&k); err == nil {
			addKey(k)
		}
	}
	_ = envRows.Close()

	delEnv, err := tx.ExecContext(ctx, `DELETE FROM envelopes WHERE expires_at_unix <= ?`, nowUnix)
	if err != nil {
		return res, fmt.Errorf("delete expired envelopes: %w", err)
	}
	res.DeletedEnvelopes, _ = delEnv.RowsAffected()

	delPair, err := tx.ExecContext(ctx, `DELETE FROM pair_codes WHERE expires_at_unix <= ?`, nowUnix)
	if err != nil {
		return res, fmt.Errorf("delete expired pair codes: %w", err)
	}
	res.DeletedPairCodes, _ = delPair.RowsAffected()

	leaseRows, err := tx.QueryContext(ctx, `SELECT object_key FROM attachment_leases WHERE expires_at_unix <= ?`, nowUnix)
	if err != nil {
		return res, fmt.Errorf("query expired leases: %w", err)
	}
	for leaseRows.Next() {
		var k string
		if err := leaseRows.Scan(&k); err == nil {
			addKey(k)
		}
	}
	_ = leaseRows.Close()

	if _, err := tx.ExecContext(ctx, `DELETE FROM attachment_leases WHERE expires_at_unix <= ?`, nowUnix); err != nil {
		return res, fmt.Errorf("delete expired leases: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return res, fmt.Errorf("commit purge: %w", err)
	}
	return res, nil
}

// PendingEnvelopeCount 返回当前库中暂存的密文总量（仅用于健康检查，不暴露用户身份）。
func (s *SQLiteStore) PendingEnvelopeCount(ctx context.Context) (int64, error) {
	var count int64
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM envelopes`).Scan(&count); err != nil {
		return 0, err
	}
	return count, nil
}

// CreatePairCode 存储一次性临时连接码。
func (s *SQLiteStore) CreatePairCode(ctx context.Context, rec PairRecord) error {
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO pair_codes (code, mailbox_id, payload_json, created_at_unix, expires_at_unix)
		VALUES (?, ?, ?, ?, ?)
	`, rec.Code, rec.MailboxID, rec.PayloadJSON, rec.CreatedAtUnix, rec.ExpiresAtUnix)
	if err != nil {
		return fmt.Errorf("create pair code: %w", err)
	}
	return nil
}

// ClaimPairCode 原子一次性消费临时连接码。
func (s *SQLiteStore) ClaimPairCode(ctx context.Context, code string, now time.Time) (PairRecord, error) {
	var rec PairRecord
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return rec, err
	}
	defer func() { _ = tx.Rollback() }()

	err = tx.QueryRowContext(ctx, `
		SELECT code, mailbox_id, payload_json, created_at_unix, expires_at_unix
		FROM pair_codes WHERE code = ? AND expires_at_unix > ?
	`, code, now.Unix()).Scan(&rec.Code, &rec.MailboxID, &rec.PayloadJSON, &rec.CreatedAtUnix, &rec.ExpiresAtUnix)
	if errors.Is(err, sql.ErrNoRows) {
		return PairRecord{}, ErrNotFound
	}
	if err != nil {
		return PairRecord{}, err
	}

	if _, err := tx.ExecContext(ctx, `DELETE FROM pair_codes WHERE code = ?`, code); err != nil {
		return PairRecord{}, err
	}
	if err := tx.Commit(); err != nil {
		return PairRecord{}, err
	}
	return rec, nil
}

// OneTimePreKeyInput 上传的一次性 PreKey 公钥。
type OneTimePreKeyInput struct {
	ID        int64  `json:"id"`
	PublicKey string `json:"public_key"`
}

// UpsertPreKeyBundle 保存本机 Signed PreKey 与一批一次性 PreKey。
func (s *SQLiteStore) UpsertPreKeyBundle(ctx context.Context, b PreKeyBundle, oneTimeKeys []OneTimePreKeyInput, now time.Time) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO prekey_bundles (mailbox_id, identity_pub, signed_prekey_id, signed_prekey, signed_prekey_sig, updated_at_unix)
		VALUES (?, ?, ?, ?, ?, ?)
		ON CONFLICT(mailbox_id) DO UPDATE SET
			identity_pub = excluded.identity_pub,
			signed_prekey_id = excluded.signed_prekey_id,
			signed_prekey = excluded.signed_prekey,
			signed_prekey_sig = excluded.signed_prekey_sig,
			updated_at_unix = excluded.updated_at_unix
	`, b.MailboxID, b.IdentityPubB64, b.SignedPreKeyID, b.SignedPreKeyB64, b.SignedPreKeySig, now.Unix()); err != nil {
		return err
	}

	for _, k := range oneTimeKeys {
		if _, err := tx.ExecContext(ctx, `
			INSERT OR IGNORE INTO one_time_prekeys (mailbox_id, prekey_id, public_key)
			VALUES (?, ?, ?)
		`, b.MailboxID, k.ID, k.PublicKey); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// PopPreKeyBundle 获取目标方 PreKey Bundle，若有一次性 PreKey 则原子取出即删。
func (s *SQLiteStore) PopPreKeyBundle(ctx context.Context, mailboxID string) (PreKeyBundle, error) {
	var b PreKeyBundle
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return b, err
	}
	defer func() { _ = tx.Rollback() }()

	err = tx.QueryRowContext(ctx, `
		SELECT mailbox_id, identity_pub, signed_prekey_id, signed_prekey, signed_prekey_sig
		FROM prekey_bundles WHERE mailbox_id = ?
	`, mailboxID).Scan(&b.MailboxID, &b.IdentityPubB64, &b.SignedPreKeyID, &b.SignedPreKeyB64, &b.SignedPreKeySig)
	if errors.Is(err, sql.ErrNoRows) {
		return PreKeyBundle{}, ErrNotFound
	}
	if err != nil {
		return PreKeyBundle{}, err
	}

	var otpkID int64
	var otpkPub string
	otErr := tx.QueryRowContext(ctx, `
		SELECT prekey_id, public_key FROM one_time_prekeys
		WHERE mailbox_id = ? ORDER BY prekey_id ASC LIMIT 1
	`, mailboxID).Scan(&otpkID, &otpkPub)
	if otErr == nil {
		b.OneTimePreKeyID = &otpkID
		b.OneTimePreKey = otpkPub
		if _, err := tx.ExecContext(ctx, `DELETE FROM one_time_prekeys WHERE mailbox_id = ? AND prekey_id = ?`, mailboxID, otpkID); err != nil {
			return PreKeyBundle{}, err
		}
	} else if !errors.Is(otErr, sql.ErrNoRows) {
		return PreKeyBundle{}, otErr
	}

	if err := tx.Commit(); err != nil {
		return PreKeyBundle{}, err
	}
	return b, nil
}

// SaveAttachmentLease 记录临时分片上传租约。
func (s *SQLiteStore) SaveAttachmentLease(ctx context.Context, l AttachmentLease, now time.Time) error {
	completedInt := 0
	if l.Completed {
		completedInt = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO attachment_leases (
			blob_id, object_key, upload_id, owner_mailbox, kind,
			size_bytes, part_count, completed, created_at_unix, expires_at_unix
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`, l.BlobID, l.ObjectKey, l.UploadID, l.OwnerMailbox, l.Kind, l.SizeBytes, l.PartCount, completedInt, now.Unix(), l.ExpiresAtUnix)
	return err
}

// MarkAttachmentCompleted 标记分片上传合并完成。
func (s *SQLiteStore) MarkAttachmentCompleted(ctx context.Context, blobID, ownerMailbox string) (AttachmentLease, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return AttachmentLease{}, err
	}
	defer func() { _ = tx.Rollback() }()

	var l AttachmentLease
	var completedInt int
	err = tx.QueryRowContext(ctx, `
		SELECT blob_id, object_key, upload_id, owner_mailbox, kind, size_bytes, part_count, completed, expires_at_unix
		FROM attachment_leases WHERE blob_id = ?
	`, blobID).Scan(&l.BlobID, &l.ObjectKey, &l.UploadID, &l.OwnerMailbox, &l.Kind, &l.SizeBytes, &l.PartCount, &completedInt, &l.ExpiresAtUnix)
	if errors.Is(err, sql.ErrNoRows) {
		return AttachmentLease{}, ErrNotFound
	}
	if err != nil {
		return AttachmentLease{}, err
	}
	if l.OwnerMailbox != ownerMailbox {
		return AttachmentLease{}, ErrUnauthorized
	}

	if _, err := tx.ExecContext(ctx, `UPDATE attachment_leases SET completed = 1 WHERE blob_id = ?`, blobID); err != nil {
		return AttachmentLease{}, err
	}
	l.Completed = true
	if err := tx.Commit(); err != nil {
		return AttachmentLease{}, err
	}
	return l, nil
}

// GetAttachmentLease 读取未过期的附件租约。
func (s *SQLiteStore) GetAttachmentLease(ctx context.Context, blobID string, now time.Time) (AttachmentLease, error) {
	var l AttachmentLease
	var completedInt int
	err := s.db.QueryRowContext(ctx, `
		SELECT blob_id, object_key, upload_id, owner_mailbox, kind, size_bytes, part_count, completed, expires_at_unix
		FROM attachment_leases WHERE blob_id = ? AND expires_at_unix > ?
	`, blobID, now.Unix()).Scan(&l.BlobID, &l.ObjectKey, &l.UploadID, &l.OwnerMailbox, &l.Kind, &l.SizeBytes, &l.PartCount, &completedInt, &l.ExpiresAtUnix)
	if errors.Is(err, sql.ErrNoRows) {
		return AttachmentLease{}, ErrNotFound
	}
	if err != nil {
		return AttachmentLease{}, err
	}
	l.Completed = completedInt == 1
	return l, nil
}
