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

const (
	LeaseStateUploading = "uploading"
	LeaseStateCompleted = "completed"
	LeaseStateBound     = "bound"

	CleanupOpDeleteObject   = "delete_object"
	CleanupOpAbortMultipart = "abort_multipart"
)

var (
	// ErrNotFound 表示记录不存在、已过期或已被一次性消费。
	ErrNotFound = errors.New("not found")
	// ErrUnauthorized 表示凭证无效或已吊销。
	ErrUnauthorized = errors.New("unauthorized")
	// ErrConflict 表示状态冲突（如同一附件租约被重复绑定到不同消息）。
	ErrConflict = errors.New("conflict")
	// ErrQuotaExceeded 表示超出单邮箱或全局媒体资源预算。
	ErrQuotaExceeded = errors.New("media budget exceeded")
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

// PreKeyBundle 表示目标方的 Signal PQXDH 预密钥包（不含私钥）。
type PreKeyBundle struct {
	MailboxID         string `json:"mailbox_id"`
	RegistrationID    uint32 `json:"registration_id"`
	IdentityPubB64    string `json:"identity_pub"`
	SignedPreKeyID    int64  `json:"signed_prekey_id"`
	SignedPreKeyB64   string `json:"signed_prekey"`
	SignedPreKeySig   string `json:"signed_prekey_sig"`
	OneTimePreKeyID   *int64 `json:"one_time_prekey_id,omitempty"`
	OneTimePreKey     string `json:"one_time_prekey,omitempty"`
	KyberPreKeyID     uint32 `json:"kyber_prekey_id,omitempty"`
	KyberPreKeyB64    string `json:"kyber_prekey,omitempty"`
	KyberPreKeySigB64 string `json:"kyber_prekey_sig,omitempty"`
}

// AttachmentLease 记录待销毁的 Cloudflare R2 临时密文对象键与完整状态机。
type AttachmentLease struct {
	BlobID                  string `json:"blob_id"`
	ObjectKey               string `json:"object_key"`
	UploadID                string `json:"upload_id"`
	OwnerMailbox            string `json:"owner_mailbox"`
	Kind                    string `json:"kind"`
	SizeBytes               int64  `json:"size_bytes"`
	ExpectedCiphertextBytes int64  `json:"expected_ciphertext_bytes"`
	PartCount               int    `json:"part_count"`
	State                   string `json:"state"`
	Completed               bool   `json:"completed"`
	CreatedAtUnix           int64  `json:"created_at_unix"`
	UploadExpiresAtUnix     int64  `json:"upload_expires_at_unix"`
	ClaimExpiresAtUnix      int64  `json:"claim_expires_at_unix"`
	ClaimTokenHash          string `json:"-"`
	BoundRecipientMailbox   string `json:"-"`
	BoundMsgID              string `json:"-"`
	ExpiresAtUnix           int64  `json:"expires_at_unix"`
}

// MediaBudgetLimits 定义单邮箱与全局的原子预留上限。
type MediaBudgetLimits struct {
	MaxInFlightPerMailbox     int
	MaxDailyBytesPerMailbox   int64
	MaxUnackedBytesPerMailbox int64
	MaxGlobalInFlight         int
	MaxGlobalTempBytes        int64
}

// CleanupJob 是持久化在 SQLite 中的 R2 清理发件箱任务（零敏感数据）。
type CleanupJob struct {
	ID            int64
	Op            string
	ObjectKey     string
	UploadID      string
	Reason        string
	CreatedAtUnix int64
	Attempts      int
	NextRunUnix   int64
	LastError     string
}

// CleanupStats 汇总待执行清理任务健康度指标。
type CleanupStats struct {
	PendingCount     int64
	OldestAgeSeconds int64
	OverdueCount     int64
}

// PurgeResult 返回一次 TTL 清理的统计与待删除对象键。
type PurgeResult struct {
	DeletedEnvelopes   int64
	DeletedPairCodes   int64
	DeletedObjectKeys  []string
	EnqueuedDeletes    int64
	EnqueuedAborts     int64
	DeletedUsageEvents int64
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
	msg_id               TEXT    NOT NULL,
	recipient_mailbox_id TEXT    NOT NULL,
	sender_mailbox_id    TEXT    NOT NULL DEFAULT '',
	message_type         INTEGER NOT NULL DEFAULT 0,
	ciphertext           BLOB    NOT NULL,
	attachment_key       TEXT    NOT NULL DEFAULT '',
	created_at_unix      INTEGER NOT NULL,
	expires_at_unix      INTEGER NOT NULL,
	UNIQUE (recipient_mailbox_id, msg_id)
);
CREATE INDEX IF NOT EXISTS idx_envelopes_recipient_seq
	ON envelopes (recipient_mailbox_id, inbox_seq);
CREATE INDEX IF NOT EXISTS idx_envelopes_expires
	ON envelopes (expires_at_unix);
CREATE INDEX IF NOT EXISTS idx_envelopes_recipient_att
	ON envelopes (recipient_mailbox_id, attachment_key);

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
	registration_id   INTEGER NOT NULL DEFAULT 1,
	identity_pub      TEXT    NOT NULL,
	signed_prekey_id  INTEGER NOT NULL,
	signed_prekey     TEXT    NOT NULL,
	signed_prekey_sig TEXT    NOT NULL,
	kyber_prekey_id   INTEGER NOT NULL DEFAULT 0,
	kyber_prekey      TEXT    NOT NULL DEFAULT '',
	kyber_prekey_sig  TEXT    NOT NULL DEFAULT '',
	updated_at_unix   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS one_time_prekeys (
	mailbox_id TEXT    NOT NULL,
	prekey_id  INTEGER NOT NULL,
	public_key TEXT    NOT NULL,
	PRIMARY KEY (mailbox_id, prekey_id)
);

CREATE TABLE IF NOT EXISTS attachment_leases (
	blob_id                   TEXT    PRIMARY KEY,
	object_key                TEXT    NOT NULL UNIQUE,
	upload_id                 TEXT    NOT NULL DEFAULT '',
	owner_mailbox             TEXT    NOT NULL,
	kind                      TEXT    NOT NULL,
	size_bytes                INTEGER NOT NULL,
	expected_ciphertext_bytes INTEGER NOT NULL DEFAULT 0,
	part_count                INTEGER NOT NULL,
	state                     TEXT    NOT NULL DEFAULT 'uploading',
	completed                 INTEGER NOT NULL DEFAULT 0,
	created_at_unix           INTEGER NOT NULL,
	upload_expires_at_unix    INTEGER NOT NULL DEFAULT 0,
	claim_expires_at_unix     INTEGER NOT NULL DEFAULT 0,
	claim_token_hash          TEXT    NOT NULL DEFAULT '',
	bound_recipient_mailbox   TEXT    NOT NULL DEFAULT '',
	bound_msg_id              TEXT    NOT NULL DEFAULT '',
	expires_at_unix           INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_attachment_leases_expires
	ON attachment_leases (expires_at_unix);

CREATE TABLE IF NOT EXISTS media_cleanup_jobs (
	id              INTEGER PRIMARY KEY AUTOINCREMENT,
	op              TEXT    NOT NULL,
	object_key      TEXT    NOT NULL,
	upload_id       TEXT    NOT NULL DEFAULT '',
	reason          TEXT    NOT NULL DEFAULT '',
	created_at_unix INTEGER NOT NULL,
	reserved_bytes  INTEGER NOT NULL DEFAULT 0,
	attempts        INTEGER NOT NULL DEFAULT 0,
	next_run_unix   INTEGER NOT NULL,
	last_error      TEXT    NOT NULL DEFAULT ''
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_cleanup_jobs_unique
	ON media_cleanup_jobs (op, object_key, upload_id);
CREATE INDEX IF NOT EXISTS idx_cleanup_jobs_next_run
	ON media_cleanup_jobs (next_run_unix);

CREATE TABLE IF NOT EXISTS media_usage_events (
	id              INTEGER PRIMARY KEY AUTOINCREMENT,
	mailbox_id      TEXT    NOT NULL,
	size_bytes      INTEGER NOT NULL,
	created_at_unix INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_media_usage_mailbox_time
	ON media_usage_events (mailbox_id, created_at_unix);
`
	if _, err := s.db.ExecContext(ctx, schema); err != nil {
		return fmt.Errorf("migrate sqlite schema: %w", err)
	}

	// 兼容旧库平滑升级新增列
	if err := s.ensureColumn(ctx, "prekey_bundles", "registration_id", "INTEGER NOT NULL DEFAULT 1"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "prekey_bundles", "kyber_prekey_id", "INTEGER NOT NULL DEFAULT 0"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "prekey_bundles", "kyber_prekey", "TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "prekey_bundles", "kyber_prekey_sig", "TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "attachment_leases", "expected_ciphertext_bytes", "INTEGER NOT NULL DEFAULT 0"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "attachment_leases", "state", "TEXT NOT NULL DEFAULT 'uploading'"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "attachment_leases", "upload_expires_at_unix", "INTEGER NOT NULL DEFAULT 0"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "attachment_leases", "claim_expires_at_unix", "INTEGER NOT NULL DEFAULT 0"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "attachment_leases", "claim_token_hash", "TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "attachment_leases", "bound_recipient_mailbox", "TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "attachment_leases", "bound_msg_id", "TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	if err := s.ensureColumn(ctx, "media_cleanup_jobs", "reserved_bytes", "INTEGER NOT NULL DEFAULT 0"); err != nil {
		return err
	}

	// 旧库中若存在 completed=1 但 state 仍为 uploading 的行，平滑回填
	_, _ = s.db.ExecContext(ctx, `UPDATE attachment_leases SET state = 'completed' WHERE completed = 1 AND state = 'uploading'`)
	_, _ = s.db.ExecContext(ctx, `UPDATE attachment_leases SET expected_ciphertext_bytes = size_bytes WHERE expected_ciphertext_bytes = 0 AND size_bytes > 0`)

	// 检查并创建依赖新增列的索引（旧库升级后安全创建）
	if _, err := s.db.ExecContext(ctx, `CREATE INDEX IF NOT EXISTS idx_attachment_leases_owner_state ON attachment_leases (owner_mailbox, state)`); err != nil {
		return fmt.Errorf("create owner state index: %w", err)
	}
	if _, err := s.db.ExecContext(ctx, `CREATE INDEX IF NOT EXISTS idx_attachment_leases_claim_hash ON attachment_leases (claim_token_hash)`); err != nil {
		return fmt.Errorf("create claim hash index: %w", err)
	}

	// 旧库 envelopes 若仍是全局 UNIQUE(msg_id)，则重建为 UNIQUE(recipient_mailbox_id, msg_id)
	if err := s.migrateEnvelopesCompositeUnique(ctx); err != nil {
		return err
	}
	return nil
}

func (s *SQLiteStore) ensureColumn(ctx context.Context, table, column, def string) error {
	rows, err := s.db.QueryContext(ctx, fmt.Sprintf("PRAGMA table_info(%s)", table))
	if err != nil {
		return fmt.Errorf("pragma table_info %s: %w", table, err)
	}
	defer func() { _ = rows.Close() }()
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			return err
		}
		if name == column {
			return nil
		}
	}
	_, err = s.db.ExecContext(ctx, fmt.Sprintf("ALTER TABLE %s ADD COLUMN %s %s", table, column, def))
	if err != nil {
		return fmt.Errorf("alter table %s add %s: %w", table, column, err)
	}
	return nil
}

func (s *SQLiteStore) migrateEnvelopesCompositeUnique(ctx context.Context) error {
	var createSQL string
	err := s.db.QueryRowContext(ctx, `SELECT sql FROM sqlite_master WHERE type='table' AND name='envelopes'`).Scan(&createSQL)
	if err != nil {
		return err
	}
	if strings.Contains(createSQL, "UNIQUE (recipient_mailbox_id, msg_id)") || strings.Contains(createSQL, "UNIQUE(recipient_mailbox_id, msg_id)") {
		return nil
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	stmts := []string{
		`CREATE TABLE envelopes_v2 (
			inbox_seq            INTEGER PRIMARY KEY AUTOINCREMENT,
			msg_id               TEXT    NOT NULL,
			recipient_mailbox_id TEXT    NOT NULL,
			sender_mailbox_id    TEXT    NOT NULL DEFAULT '',
			message_type         INTEGER NOT NULL DEFAULT 0,
			ciphertext           BLOB    NOT NULL,
			attachment_key       TEXT    NOT NULL DEFAULT '',
			created_at_unix      INTEGER NOT NULL,
			expires_at_unix      INTEGER NOT NULL,
			UNIQUE (recipient_mailbox_id, msg_id)
		)`,
		`INSERT INTO envelopes_v2 (inbox_seq, msg_id, recipient_mailbox_id, sender_mailbox_id, message_type, ciphertext, attachment_key, created_at_unix, expires_at_unix)
		 SELECT inbox_seq, msg_id, recipient_mailbox_id, sender_mailbox_id, message_type, ciphertext, attachment_key, created_at_unix, expires_at_unix FROM envelopes`,
		`DROP TABLE envelopes`,
		`ALTER TABLE envelopes_v2 RENAME TO envelopes`,
		`CREATE INDEX IF NOT EXISTS idx_envelopes_recipient_seq ON envelopes (recipient_mailbox_id, inbox_seq)`,
		`CREATE INDEX IF NOT EXISTS idx_envelopes_expires ON envelopes (expires_at_unix)`,
		`CREATE INDEX IF NOT EXISTS idx_envelopes_recipient_att ON envelopes (recipient_mailbox_id, attachment_key)`,
	}
	for _, stmt := range stmts {
		if _, err := tx.ExecContext(ctx, stmt); err != nil {
			return fmt.Errorf("migrate envelopes v2: %w", err)
		}
	}
	return tx.Commit()
}

// HashToken 计算凭证（Delivery Token 或 Claim Token）的 SHA-256 十六进制摘要。
func HashToken(rawToken string) string {
	sum := sha256.Sum256([]byte(rawToken))
	return hex.EncodeToString(sum[:])
}

// HashDeliveryToken 计算 Delivery Token 的 SHA-256 十六进制摘要（服务端不存明文 Token）。
func HashDeliveryToken(rawToken string) string {
	return HashToken(rawToken)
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

// EnqueueEnvelope 按 (recipient_mailbox_id, msg_id) 幂等写入盲化密文并返回分配的 inbox_seq。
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

	if err := tx.QueryRowContext(ctx, `
		SELECT inbox_seq FROM envelopes WHERE recipient_mailbox_id = ? AND msg_id = ?
	`, env.RecipientMailboxID, env.MsgID).Scan(&seq); err != nil {
		return 0, false, fmt.Errorf("query inbox_seq: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return 0, false, fmt.Errorf("commit enqueue: %w", err)
	}
	return seq, duplicate, nil
}

// EnqueueEnvelopeWithAttachment 在单事务内校验一次性 claimToken、绑定已完成附件并统一截止时间。
func (s *SQLiteStore) EnqueueEnvelopeWithAttachment(ctx context.Context, env Envelope, claimToken string, now time.Time) (seq int64, boundObjectKey string, finalExpiry int64, duplicate bool, err error) {
	if claimToken == "" {
		return 0, "", 0, false, ErrUnauthorized
	}
	tokenHash := HashToken(claimToken)
	nowUnix := now.Unix()

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, "", 0, false, fmt.Errorf("begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	// 1. 检查幂等重试：同一接收者与 msg_id 已入队且关联同一租约
	var existingSeq int64
	var existingKey string
	var existingExp int64
	err = tx.QueryRowContext(ctx, `
		SELECT inbox_seq, attachment_key, expires_at_unix
		FROM envelopes
		WHERE recipient_mailbox_id = ? AND msg_id = ?
	`, env.RecipientMailboxID, env.MsgID).Scan(&existingSeq, &existingKey, &existingExp)
	if err == nil {
		// 核对已有信封确实绑定了同一 claim_token，防止用别人的 msg_id 探测或混淆
		var boundHash string
		_ = tx.QueryRowContext(ctx, `
			SELECT claim_token_hash FROM attachment_leases
			WHERE object_key = ? AND bound_recipient_mailbox = ? AND bound_msg_id = ?
		`, existingKey, env.RecipientMailboxID, env.MsgID).Scan(&boundHash)
		if boundHash != "" && boundHash != tokenHash {
			return 0, "", 0, false, ErrConflict
		}
		if env.AttachmentKey != "" && existingKey != env.AttachmentKey {
			return 0, "", 0, false, ErrConflict
		}
		return existingSeq, existingKey, existingExp, true, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return 0, "", 0, false, err
	}

	// 2. 按 claim_token_hash 反查已完成且未过期的租约
	var blobID, objectKey, state, boundRecipient, boundMsgID string
	var claimExp, leaseExp int64
	err = tx.QueryRowContext(ctx, `
		SELECT blob_id, object_key, state, claim_expires_at_unix, expires_at_unix, bound_recipient_mailbox, bound_msg_id
		FROM attachment_leases
		WHERE claim_token_hash = ?
	`, tokenHash).Scan(&blobID, &objectKey, &state, &claimExp, &leaseExp, &boundRecipient, &boundMsgID)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, "", 0, false, ErrUnauthorized
	}
	if err != nil {
		return 0, "", 0, false, err
	}
	if state == LeaseStateBound {
		return 0, "", 0, false, ErrConflict
	}
	if state != LeaseStateCompleted || leaseExp <= nowUnix || (claimExp > 0 && claimExp <= nowUnix) {
		return 0, "", 0, false, ErrUnauthorized
	}
	if env.AttachmentKey != "" && env.AttachmentKey != objectKey {
		return 0, "", 0, false, ErrUnauthorized
	}

	// 3. 统一截止时间：消息不得晚于附件绝对截止时间
	finalExpiry = env.ExpiresAtUnix
	if finalExpiry <= 0 || finalExpiry > leaseExp {
		finalExpiry = leaseExp
	}

	// 4. 原子绑定租约与信封
	upd, err := tx.ExecContext(ctx, `
		UPDATE attachment_leases
		SET state = ?, bound_recipient_mailbox = ?, bound_msg_id = ?
		WHERE blob_id = ? AND state = ? AND claim_token_hash = ?
	`, LeaseStateBound, env.RecipientMailboxID, env.MsgID, blobID, LeaseStateCompleted, tokenHash)
	if err != nil {
		return 0, "", 0, false, err
	}
	if n, _ := upd.RowsAffected(); n != 1 {
		return 0, "", 0, false, ErrConflict
	}

	res, err := tx.ExecContext(ctx, `
		INSERT INTO envelopes (
			msg_id, recipient_mailbox_id, sender_mailbox_id, message_type,
			ciphertext, attachment_key, created_at_unix, expires_at_unix
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
	`, env.MsgID, env.RecipientMailboxID, env.SenderMailboxID, env.MessageType,
		env.Ciphertext, objectKey, env.CreatedAtUnix, finalExpiry)
	if err != nil {
		return 0, "", 0, false, fmt.Errorf("insert envelope with attachment: %w", err)
	}
	seq, err = res.LastInsertId()
	if err != nil {
		return 0, "", 0, false, err
	}
	if err := tx.Commit(); err != nil {
		return 0, "", 0, false, err
	}
	return seq, objectKey, finalExpiry, false, nil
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

// AckAndDestroy 在事务内物理删除已签收密文、对应租约，并原子写入 R2 删除发件箱任务。
func (s *SQLiteStore) AckAndDestroy(ctx context.Context, recipientMailboxID string, inboxSeq int64, msgID string) (attachmentKey string, deleted bool, err error) {
	return s.AckAndDestroyAt(ctx, recipientMailboxID, inboxSeq, msgID, time.Now().UTC())
}

// AckAndDestroyAt 使用调用方指定时钟执行事务性签收删除与清理发件箱入队。
func (s *SQLiteStore) AckAndDestroyAt(ctx context.Context, recipientMailboxID string, inboxSeq int64, msgID string, now time.Time) (attachmentKey string, deleted bool, err error) {
	nowUnix := now.Unix()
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

		if err := enqueueCleanupJobTx(ctx, tx, CleanupJob{
			Op:            CleanupOpDeleteObject,
			ObjectKey:     attachmentKey,
			Reason:        "ack",
			CreatedAtUnix: nowUnix,
			NextRunUnix:   nowUnix,
		}); err != nil {
			return "", false, fmt.Errorf("enqueue ack cleanup: %w", err)
		}
		if _, err := tx.ExecContext(ctx, `DELETE FROM attachment_leases WHERE object_key = ?`, attachmentKey); err != nil {
			return "", false, fmt.Errorf("delete attachment lease: %w", err)
		}
	}

	if err := tx.Commit(); err != nil {
		return "", false, fmt.Errorf("commit ack: %w", err)
	}
	return attachmentKey, true, nil
}

// PurgeExpired 物理删除所有过期记录，并在同一事务内按租约状态入队 abort_multipart / delete_object 任务。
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

	// 1. 过期信封关联的附件统一入队 delete_object
	envRows, err := tx.QueryContext(ctx, `SELECT attachment_key FROM envelopes WHERE expires_at_unix <= ? AND attachment_key != ''`, nowUnix)
	if err != nil {
		return res, fmt.Errorf("query expired envelope keys: %w", err)
	}
	var envKeys []string
	for envRows.Next() {
		var k string
		if err := envRows.Scan(&k); err == nil {
			envKeys = append(envKeys, k)
		}
	}
	_ = envRows.Close()

	for _, k := range envKeys {
		addKey(k)
		if err := enqueueCleanupJobTx(ctx, tx, CleanupJob{
			Op:            CleanupOpDeleteObject,
			ObjectKey:     k,
			Reason:        "ttl_expired",
			CreatedAtUnix: nowUnix,
			NextRunUnix:   nowUnix,
		}); err != nil {
			return res, err
		}
		res.EnqueuedDeletes++
	}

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

	// 2. 过期附件租约：严格按状态机区分 abort_multipart 与 delete_object
	leaseRows, err := tx.QueryContext(ctx, `
		SELECT blob_id, object_key, upload_id, state
		FROM attachment_leases
		WHERE expires_at_unix <= ?
		   OR (state = 'uploading' AND upload_expires_at_unix > 0 AND upload_expires_at_unix <= ?)
		   OR (state = 'completed' AND claim_expires_at_unix > 0 AND claim_expires_at_unix <= ?)
	`, nowUnix, nowUnix, nowUnix)
	if err != nil {
		return res, fmt.Errorf("query expired leases: %w", err)
	}
	type expiredLease struct {
		blobID    string
		objectKey string
		uploadID  string
		state     string
	}
	var expiredLeases []expiredLease
	for leaseRows.Next() {
		var el expiredLease
		if err := leaseRows.Scan(&el.blobID, &el.objectKey, &el.uploadID, &el.state); err == nil {
			expiredLeases = append(expiredLeases, el)
		}
	}
	_ = leaseRows.Close()

	for _, el := range expiredLeases {
		if el.state == LeaseStateUploading {
			if el.uploadID != "" {
				if err := enqueueCleanupJobTx(ctx, tx, CleanupJob{
					Op:            CleanupOpAbortMultipart,
					ObjectKey:     el.objectKey,
					UploadID:      el.uploadID,
					Reason:        "upload_timeout",
					CreatedAtUnix: nowUnix,
					NextRunUnix:   nowUnix,
				}); err != nil {
					return res, err
				}
				res.EnqueuedAborts++
			}
		} else {
			reason := "ttl_expired"
			if el.state == LeaseStateCompleted {
				reason = "unclaimed_timeout"
			}
			addKey(el.objectKey)
			if err := enqueueCleanupJobTx(ctx, tx, CleanupJob{
				Op:            CleanupOpDeleteObject,
				ObjectKey:     el.objectKey,
				Reason:        reason,
				CreatedAtUnix: nowUnix,
				NextRunUnix:   nowUnix,
			}); err != nil {
				return res, err
			}
			res.EnqueuedDeletes++
		}
		if _, err := tx.ExecContext(ctx, `DELETE FROM attachment_leases WHERE blob_id = ?`, el.blobID); err != nil {
			return res, fmt.Errorf("delete expired lease: %w", err)
		}
	}

	// 3. 清理超过 24h 的短期流量计数事件
	delUsage, err := tx.ExecContext(ctx, `DELETE FROM media_usage_events WHERE created_at_unix <= ?`, now.Add(-24*time.Hour).Unix())
	if err != nil {
		return res, fmt.Errorf("delete expired usage events: %w", err)
	}
	res.DeletedUsageEvents, _ = delUsage.RowsAffected()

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

// UpsertPreKeyBundle 保存本机 Signed PreKey、Kyber1024 PreKey 与一批一次性 PreKey。
func (s *SQLiteStore) UpsertPreKeyBundle(ctx context.Context, b PreKeyBundle, oneTimeKeys []OneTimePreKeyInput, now time.Time) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	regID := b.RegistrationID
	if regID == 0 {
		regID = 1
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO prekey_bundles (
			mailbox_id, registration_id, identity_pub, signed_prekey_id, signed_prekey, signed_prekey_sig,
			kyber_prekey_id, kyber_prekey, kyber_prekey_sig, updated_at_unix
		)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(mailbox_id) DO UPDATE SET
			registration_id = excluded.registration_id,
			identity_pub = excluded.identity_pub,
			signed_prekey_id = excluded.signed_prekey_id,
			signed_prekey = excluded.signed_prekey,
			signed_prekey_sig = excluded.signed_prekey_sig,
			kyber_prekey_id = excluded.kyber_prekey_id,
			kyber_prekey = excluded.kyber_prekey,
			kyber_prekey_sig = excluded.kyber_prekey_sig,
			updated_at_unix = excluded.updated_at_unix
	`, b.MailboxID, regID, b.IdentityPubB64, b.SignedPreKeyID, b.SignedPreKeyB64, b.SignedPreKeySig,
		b.KyberPreKeyID, b.KyberPreKeyB64, b.KyberPreKeySigB64, now.Unix()); err != nil {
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
		SELECT mailbox_id, registration_id, identity_pub, signed_prekey_id, signed_prekey, signed_prekey_sig,
		       kyber_prekey_id, kyber_prekey, kyber_prekey_sig
		FROM prekey_bundles WHERE mailbox_id = ?
	`, mailboxID).Scan(&b.MailboxID, &b.RegistrationID, &b.IdentityPubB64, &b.SignedPreKeyID,
		&b.SignedPreKeyB64, &b.SignedPreKeySig, &b.KyberPreKeyID, &b.KyberPreKeyB64, &b.KyberPreKeySigB64)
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

// ReserveAttachmentLease 在单事务内原子校验全局/单邮箱预算并插入 uploading 占位行。
func (s *SQLiteStore) ReserveAttachmentLease(ctx context.Context, l AttachmentLease, limits MediaBudgetLimits, now time.Time) error {
	nowUnix := now.Unix()
	dayAgoUnix := now.Add(-24 * time.Hour).Unix()
	expectedBytes := l.ExpectedCiphertextBytes
	if expectedBytes <= 0 {
		expectedBytes = l.SizeBytes
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	// 只统计尚未过期的活跃租约（与 PurgeExpired 口径一致）
	activeWhere := `expires_at_unix > ? AND NOT (state = 'uploading' AND upload_expires_at_unix > 0 AND upload_expires_at_unix <= ?) AND NOT (state = 'completed' AND claim_expires_at_unix > 0 AND claim_expires_at_unix <= ?)`

	var globalInFlight int
	if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM attachment_leases WHERE state = 'uploading' AND `+activeWhere, nowUnix, nowUnix, nowUnix).Scan(&globalInFlight); err != nil {
		return err
	}
	if globalInFlight >= limits.MaxGlobalInFlight {
		return ErrQuotaExceeded
	}

	var globalBytes int64
	if err := tx.QueryRowContext(ctx, `SELECT
        COALESCE((SELECT SUM(expected_ciphertext_bytes) FROM attachment_leases), 0)
        + COALESCE((SELECT SUM(reserved_bytes) FROM media_cleanup_jobs), 0)`).Scan(&globalBytes); err != nil {
		return err
	}
	if expectedBytes > limits.MaxGlobalTempBytes-globalBytes {
		return ErrQuotaExceeded
	}

	var mbInFlight int
	if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM attachment_leases WHERE owner_mailbox = ? AND state = 'uploading' AND `+activeWhere, l.OwnerMailbox, nowUnix, nowUnix, nowUnix).Scan(&mbInFlight); err != nil {
		return err
	}
	if mbInFlight >= limits.MaxInFlightPerMailbox {
		return ErrQuotaExceeded
	}

	var mbUnackedBytes int64
	if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(expected_ciphertext_bytes), 0) FROM attachment_leases WHERE owner_mailbox = ? AND `+activeWhere, l.OwnerMailbox, nowUnix, nowUnix, nowUnix).Scan(&mbUnackedBytes); err != nil {
		return err
	}
	if mbUnackedBytes+expectedBytes > limits.MaxUnackedBytesPerMailbox {
		return ErrQuotaExceeded
	}

	var mbSettledDaily int64
	if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(size_bytes), 0) FROM media_usage_events WHERE mailbox_id = ? AND created_at_unix > ?`, l.OwnerMailbox, dayAgoUnix).Scan(&mbSettledDaily); err != nil {
		return err
	}
	var mbUploadingBytes int64
	if err := tx.QueryRowContext(ctx, `SELECT COALESCE(SUM(expected_ciphertext_bytes), 0) FROM attachment_leases WHERE owner_mailbox = ? AND state = 'uploading' AND `+activeWhere, l.OwnerMailbox, nowUnix, nowUnix, nowUnix).Scan(&mbUploadingBytes); err != nil {
		return err
	}
	if mbSettledDaily+mbUploadingBytes+expectedBytes > limits.MaxDailyBytesPerMailbox {
		return ErrQuotaExceeded
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO attachment_leases (
			blob_id, object_key, upload_id, owner_mailbox, kind,
			size_bytes, expected_ciphertext_bytes, part_count, state, completed,
			created_at_unix, upload_expires_at_unix, claim_expires_at_unix, expires_at_unix
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, 0, ?)
	`, l.BlobID, l.ObjectKey, l.UploadID, l.OwnerMailbox, l.Kind,
		l.SizeBytes, expectedBytes, l.PartCount, LeaseStateUploading,
		nowUnix, l.UploadExpiresAtUnix, l.ExpiresAtUnix); err != nil {
		return err
	}
	return tx.Commit()
}

// ActivateAttachmentLease 在 R2 InitMultipartUpload 成功后写入 upload_id。
func (s *SQLiteStore) ActivateAttachmentLease(ctx context.Context, blobID, uploadID string) error {
	res, err := s.db.ExecContext(ctx, `
		UPDATE attachment_leases SET upload_id = ? WHERE blob_id = ? AND state = 'uploading'
	`, uploadID, blobID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	return nil
}

// ReleaseAttachmentLease 在 R2 初始化失败时释放预留占位行。
func (s *SQLiteStore) ReleaseAttachmentLease(ctx context.Context, blobID string) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM attachment_leases WHERE blob_id = ? AND state = 'uploading'`, blobID)
	return err
}

// SaveAttachmentLease 记录临时分片上传租约（供测试与直写场景使用）。
func (s *SQLiteStore) SaveAttachmentLease(ctx context.Context, l AttachmentLease, now time.Time) error {
	completedInt := 0
	state := l.State
	if l.Completed {
		completedInt = 1
		if state == "" {
			state = LeaseStateCompleted
		}
	}
	if state == "" {
		state = LeaseStateUploading
	}
	expectedBytes := l.ExpectedCiphertextBytes
	if expectedBytes <= 0 {
		expectedBytes = l.SizeBytes
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO attachment_leases (
			blob_id, object_key, upload_id, owner_mailbox, kind,
			size_bytes, expected_ciphertext_bytes, part_count, state, completed,
			created_at_unix, upload_expires_at_unix, claim_expires_at_unix, claim_token_hash,
			bound_recipient_mailbox, bound_msg_id, expires_at_unix
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`, l.BlobID, l.ObjectKey, l.UploadID, l.OwnerMailbox, l.Kind,
		l.SizeBytes, expectedBytes, l.PartCount, state, completedInt,
		now.Unix(), l.UploadExpiresAtUnix, l.ClaimExpiresAtUnix, l.ClaimTokenHash,
		l.BoundRecipientMailbox, l.BoundMsgID, l.ExpiresAtUnix)
	return err
}

// MarkAttachmentCompleted 标记分片上传合并完成、记录 24h 计费事件并保存一次性 claim_token 哈希。
func (s *SQLiteStore) MarkAttachmentCompleted(ctx context.Context, blobID, ownerMailbox, claimTokenHash string, claimExpiresAt int64, now time.Time) (AttachmentLease, bool, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return AttachmentLease{}, false, err
	}
	defer func() { _ = tx.Rollback() }()

	l, err := scanLeaseRow(tx.QueryRowContext(ctx, `
		SELECT blob_id, object_key, upload_id, owner_mailbox, kind, size_bytes, expected_ciphertext_bytes,
		       part_count, state, completed, created_at_unix, upload_expires_at_unix, claim_expires_at_unix,
		       claim_token_hash, bound_recipient_mailbox, bound_msg_id, expires_at_unix
		FROM attachment_leases WHERE blob_id = ?
	`, blobID))
	if errors.Is(err, sql.ErrNoRows) {
		return AttachmentLease{}, false, ErrNotFound
	}
	if err != nil {
		return AttachmentLease{}, false, err
	}
	if l.OwnerMailbox != ownerMailbox {
		return AttachmentLease{}, false, ErrUnauthorized
	}
	if l.State == LeaseStateBound || l.ExpiresAtUnix <= now.Unix() || (l.State == LeaseStateUploading && l.UploadExpiresAtUnix > 0 && l.UploadExpiresAtUnix <= now.Unix()) {
		return l, false, ErrConflict
	}
	if l.State == LeaseStateCompleted {
		return l, false, nil
	}

	if claimExpiresAt > l.ExpiresAtUnix {
		claimExpiresAt = l.ExpiresAtUnix
	}

	if _, err := tx.ExecContext(ctx, `
		UPDATE attachment_leases
		SET state = ?, completed = 1, claim_token_hash = ?, claim_expires_at_unix = ?
		WHERE blob_id = ? AND state = ?
	`, LeaseStateCompleted, claimTokenHash, claimExpiresAt, blobID, LeaseStateUploading); err != nil {
		return AttachmentLease{}, false, err
	}

	settledBytes := l.ExpectedCiphertextBytes
	if settledBytes <= 0 {
		settledBytes = l.SizeBytes
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO media_usage_events (mailbox_id, size_bytes, created_at_unix)
		VALUES (?, ?, ?)
	`, ownerMailbox, settledBytes, now.Unix()); err != nil {
		return AttachmentLease{}, false, err
	}

	l.State = LeaseStateCompleted
	l.Completed = true
	l.ClaimTokenHash = claimTokenHash
	l.ClaimExpiresAtUnix = claimExpiresAt
	if err := tx.Commit(); err != nil {
		return AttachmentLease{}, false, err
	}
	return l, true, nil
}

// DeleteLeaseAndEnqueueCleanup 在同一事务内删除租约并入队对应的 R2 清理任务。
func (s *SQLiteStore) DeleteLeaseAndEnqueueCleanup(ctx context.Context, blobID, op, reason string, now time.Time) (AttachmentLease, error) {
	nowUnix := now.Unix()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return AttachmentLease{}, err
	}
	defer func() { _ = tx.Rollback() }()

	l, err := scanLeaseRow(tx.QueryRowContext(ctx, `
		SELECT blob_id, object_key, upload_id, owner_mailbox, kind, size_bytes, expected_ciphertext_bytes,
		       part_count, state, completed, created_at_unix, upload_expires_at_unix, claim_expires_at_unix,
		       claim_token_hash, bound_recipient_mailbox, bound_msg_id, expires_at_unix
		FROM attachment_leases WHERE blob_id = ?
	`, blobID))
	if errors.Is(err, sql.ErrNoRows) {
		return AttachmentLease{}, ErrNotFound
	}
	if err != nil {
		return AttachmentLease{}, err
	}
	if l.State != LeaseStateUploading {
		return AttachmentLease{}, ErrConflict
	}
	uploadID := ""
	if op == CleanupOpAbortMultipart {
		uploadID = l.UploadID
	}
	if op == CleanupOpDeleteObject || (op == CleanupOpAbortMultipart && uploadID != "") {
		if err := enqueueCleanupJobTx(ctx, tx, CleanupJob{
			Op:            op,
			ObjectKey:     l.ObjectKey,
			UploadID:      uploadID,
			Reason:        reason,
			CreatedAtUnix: nowUnix,
			NextRunUnix:   nowUnix,
		}); err != nil {
			return AttachmentLease{}, err
		}
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM attachment_leases WHERE blob_id = ?`, blobID); err != nil {
		return AttachmentLease{}, err
	}
	if err := tx.Commit(); err != nil {
		return AttachmentLease{}, err
	}
	return l, nil
}

// AbortAttachmentLease 主动取消未绑定的附件上传/未投递对象，并入队清理任务。
func (s *SQLiteStore) AbortAttachmentLease(ctx context.Context, blobID, ownerMailbox, uploadID string, now time.Time) (AttachmentLease, error) {
	nowUnix := now.Unix()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return AttachmentLease{}, err
	}
	defer func() { _ = tx.Rollback() }()

	l, err := scanLeaseRow(tx.QueryRowContext(ctx, `
		SELECT blob_id, object_key, upload_id, owner_mailbox, kind, size_bytes, expected_ciphertext_bytes,
		       part_count, state, completed, created_at_unix, upload_expires_at_unix, claim_expires_at_unix,
		       claim_token_hash, bound_recipient_mailbox, bound_msg_id, expires_at_unix
		FROM attachment_leases WHERE blob_id = ?
	`, blobID))
	if errors.Is(err, sql.ErrNoRows) {
		return AttachmentLease{}, ErrNotFound
	}
	if err != nil {
		return AttachmentLease{}, err
	}
	if l.OwnerMailbox != ownerMailbox || (l.UploadID != "" && uploadID != "" && l.UploadID != uploadID) {
		return AttachmentLease{}, ErrUnauthorized
	}
	if l.State == LeaseStateBound {
		return AttachmentLease{}, ErrConflict
	}

	if l.State == LeaseStateUploading {
		if l.UploadID != "" {
			if err := enqueueCleanupJobTx(ctx, tx, CleanupJob{
				Op:            CleanupOpAbortMultipart,
				ObjectKey:     l.ObjectKey,
				UploadID:      l.UploadID,
				Reason:        "client_abort",
				CreatedAtUnix: nowUnix,
				NextRunUnix:   nowUnix,
			}); err != nil {
				return AttachmentLease{}, err
			}
		}
	} else {
		if err := enqueueCleanupJobTx(ctx, tx, CleanupJob{
			Op:            CleanupOpDeleteObject,
			ObjectKey:     l.ObjectKey,
			Reason:        "client_abort",
			CreatedAtUnix: nowUnix,
			NextRunUnix:   nowUnix,
		}); err != nil {
			return AttachmentLease{}, err
		}
	}

	if _, err := tx.ExecContext(ctx, `DELETE FROM attachment_leases WHERE blob_id = ?`, blobID); err != nil {
		return AttachmentLease{}, err
	}
	if err := tx.Commit(); err != nil {
		return AttachmentLease{}, err
	}
	return l, nil
}

// GetAttachmentLease 读取未过期的附件租约。
func (s *SQLiteStore) GetAttachmentLease(ctx context.Context, blobID string, now time.Time) (AttachmentLease, error) {
	nowUnix := now.Unix()
	l, err := scanLeaseRow(s.db.QueryRowContext(ctx, `
		SELECT blob_id, object_key, upload_id, owner_mailbox, kind, size_bytes, expected_ciphertext_bytes,
		       part_count, state, completed, created_at_unix, upload_expires_at_unix, claim_expires_at_unix,
		       claim_token_hash, bound_recipient_mailbox, bound_msg_id, expires_at_unix
		FROM attachment_leases
		WHERE blob_id = ?
		  AND expires_at_unix > ?
		  AND NOT (state = 'uploading' AND upload_expires_at_unix > 0 AND upload_expires_at_unix <= ?)
		  AND NOT (state = 'completed' AND claim_expires_at_unix > 0 AND claim_expires_at_unix <= ?)
	`, blobID, nowUnix, nowUnix, nowUnix))
	if errors.Is(err, sql.ErrNoRows) {
		return AttachmentLease{}, ErrNotFound
	}
	if err != nil {
		return AttachmentLease{}, err
	}
	return l, nil
}

// AuthorizeAttachmentDownload 校验当前认证邮箱拥有引用该租约、未过期且未 ACK 的信封。
func (s *SQLiteStore) AuthorizeAttachmentDownload(ctx context.Context, blobID, recipientMailboxID string, now time.Time) (objectKey string, effectiveExpiryUnix int64, err error) {
	nowUnix := now.Unix()
	var leaseExp, envExp int64
	err = s.db.QueryRowContext(ctx, `
		SELECT l.object_key, l.expires_at_unix, e.expires_at_unix
		FROM attachment_leases l
		INNER JOIN envelopes e
		  ON e.attachment_key = l.object_key
		 AND e.recipient_mailbox_id = ?
		WHERE l.blob_id = ?
		  AND l.state = ?
		  AND l.expires_at_unix > ?
		  AND e.expires_at_unix > ?
		LIMIT 1
	`, recipientMailboxID, blobID, LeaseStateBound, nowUnix, nowUnix).Scan(&objectKey, &leaseExp, &envExp)
	if errors.Is(err, sql.ErrNoRows) {
		return "", 0, ErrNotFound
	}
	if err != nil {
		return "", 0, err
	}
	effectiveExpiryUnix = leaseExp
	if envExp < effectiveExpiryUnix {
		effectiveExpiryUnix = envExp
	}
	return objectKey, effectiveExpiryUnix, nil
}

func scanLeaseRow(row *sql.Row) (AttachmentLease, error) {
	var l AttachmentLease
	var completedInt int
	err := row.Scan(
		&l.BlobID, &l.ObjectKey, &l.UploadID, &l.OwnerMailbox, &l.Kind,
		&l.SizeBytes, &l.ExpectedCiphertextBytes, &l.PartCount, &l.State, &completedInt,
		&l.CreatedAtUnix, &l.UploadExpiresAtUnix, &l.ClaimExpiresAtUnix,
		&l.ClaimTokenHash, &l.BoundRecipientMailbox, &l.BoundMsgID, &l.ExpiresAtUnix,
	)
	if err != nil {
		return AttachmentLease{}, err
	}
	l.Completed = completedInt == 1 || l.State == LeaseStateCompleted || l.State == LeaseStateBound
	return l, nil
}

func enqueueCleanupJobTx(ctx context.Context, tx *sql.Tx, job CleanupJob) error {
	if job.ObjectKey == "" || job.Op == "" {
		return nil
	}
	_, err := tx.ExecContext(ctx, `
		INSERT OR IGNORE INTO media_cleanup_jobs (
			op, object_key, upload_id, reason, created_at_unix, attempts, next_run_unix, last_error, reserved_bytes
		) VALUES (?, ?, ?, ?, ?, 0, ?, '', COALESCE((SELECT expected_ciphertext_bytes FROM attachment_leases WHERE object_key = ?), 0))
	`, job.Op, job.ObjectKey, job.UploadID, job.Reason, job.CreatedAtUnix, job.NextRunUnix, job.ObjectKey)
	return err
}

// EnqueueCleanupJob 幂等插入一条 R2 清理发件箱任务。
func (s *SQLiteStore) EnqueueCleanupJob(ctx context.Context, job CleanupJob) error {
	return s.CancelReservation(ctx, "", job)
}

// CancelReservation 将额度和上传标识移交给清理任务后再删除预留行。
func (s *SQLiteStore) CancelReservation(ctx context.Context, blobID string, job CleanupJob) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	if err := enqueueCleanupJobTx(ctx, tx, job); err != nil {
		return err
	}
	if blobID != "" {
		if _, err = tx.ExecContext(ctx, "DELETE FROM attachment_leases WHERE blob_id=? AND object_key=? AND state='uploading'", blobID, job.ObjectKey); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// ListDueCleanupJobs 返回当前到期的待执行清理任务。
func (s *SQLiteStore) ListDueCleanupJobs(ctx context.Context, now time.Time, limit int) ([]CleanupJob, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, op, object_key, upload_id, reason, created_at_unix, attempts, next_run_unix, last_error
		FROM media_cleanup_jobs
		WHERE next_run_unix <= ?
		ORDER BY next_run_unix ASC, id ASC
		LIMIT ?
	`, now.Unix(), limit)
	if err != nil {
		return nil, err
	}
	defer func() { _ = rows.Close() }()
	var out []CleanupJob
	for rows.Next() {
		var j CleanupJob
		if err := rows.Scan(&j.ID, &j.Op, &j.ObjectKey, &j.UploadID, &j.Reason, &j.CreatedAtUnix, &j.Attempts, &j.NextRunUnix, &j.LastError); err != nil {
			return nil, err
		}
		out = append(out, j)
	}
	return out, rows.Err()
}

// MarkCleanupJobSucceeded 确认远端资源已清除后删除发件箱任务。
func (s *SQLiteStore) MarkCleanupJobSucceeded(ctx context.Context, id int64) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM media_cleanup_jobs WHERE id = ?`, id)
	return err
}

// MarkCleanupJobFailed 记录脱敏错误并按指数退避延后重试。
func (s *SQLiteStore) MarkCleanupJobFailed(ctx context.Context, id int64, nextRunUnix int64, sanitizedErr string) error {
	if len(sanitizedErr) > 128 {
		sanitizedErr = sanitizedErr[:128]
	}
	_, err := s.db.ExecContext(ctx, `
		UPDATE media_cleanup_jobs
		SET attempts = attempts + 1, next_run_unix = ?, last_error = ?
		WHERE id = ?
	`, nextRunUnix, sanitizedErr, id)
	return err
}

// CleanupJobStats 返回当前发件箱待办统计指标（不含敏感信息）。
func (s *SQLiteStore) CleanupJobStats(ctx context.Context, now time.Time) (CleanupStats, error) {
	nowUnix := now.Unix()
	var stats CleanupStats
	var oldest sql.NullInt64
	if err := s.db.QueryRowContext(ctx, `
		SELECT COUNT(*), MIN(created_at_unix) FROM media_cleanup_jobs
	`).Scan(&stats.PendingCount, &oldest); err != nil {
		return stats, err
	}
	if oldest.Valid && nowUnix > oldest.Int64 {
		stats.OldestAgeSeconds = nowUnix - oldest.Int64
	}
	if err := s.db.QueryRowContext(ctx, `
		SELECT COUNT(*) FROM media_cleanup_jobs WHERE next_run_unix <= ? AND attempts > 0
	`, nowUnix).Scan(&stats.OverdueCount); err != nil {
		return stats, err
	}
	return stats, nil
}

// RotateClaim replaces a lost credential without extending the lease or charging again.
func (s *SQLiteStore) RotateClaim(ctx context.Context, lease AttachmentLease, newHash string, now time.Time) error {
	result, err := s.db.ExecContext(ctx, `UPDATE attachment_leases SET claim_token_hash=?
 WHERE blob_id=? AND owner_mailbox=? AND upload_id=? AND state='completed'
 AND claim_token_hash=? AND claim_expires_at_unix>? AND expires_at_unix>?`,
		newHash, lease.BlobID, lease.OwnerMailbox, lease.UploadID, lease.ClaimTokenHash, now.Unix(), now.Unix())
	if err != nil {
		return err
	}
	n, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if n != 1 {
		return ErrConflict
	}
	return nil
}
