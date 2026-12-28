package config

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"time"
)

const (
	// HardMaxTTL 服务端允许的离线密文与临时附件最大留存时长（2 天 / 48 小时）。
	HardMaxTTL = 48 * time.Hour

	// DefaultMaxVideoBytes 单个视频文件上限（200 MiB）。
	DefaultMaxVideoBytes int64 = 200 * 1024 * 1024

	// DefaultMaxFileBytes 单个非视频文件上限（50 MiB）。
	DefaultMaxFileBytes int64 = 50 * 1024 * 1024

	// DefaultChunkSizeBytes Cloudflare R2 分片切片固定大小（10 MiB）。
	DefaultChunkSizeBytes int64 = 10 * 1024 * 1024

	// DefaultR2Bucket 默认 Cloudflare R2 存储桶名称。
	DefaultR2Bucket = "easychat"

	// DefaultMaxRequestBodyBytes 控制面 HTTP 请求体上限（1 MiB）。
	DefaultMaxRequestBodyBytes int64 = 1 * 1024 * 1024

	// DefaultUploadTimeout 未完成分片上传超时时间。
	DefaultUploadTimeout = 1 * time.Hour

	// DefaultUnclaimedTimeout 已完成但未投递附件的保留超时时间。
	DefaultUnclaimedTimeout = 1 * time.Hour

	// DefaultCleanupInterval 持久化清理任务扫描间隔。
	DefaultCleanupInterval = 30 * time.Second

	// DefaultMaxInFlightUploadsPerMailbox 每邮箱并发在途上传上限。
	DefaultMaxInFlightUploadsPerMailbox = 5

	// DefaultMaxDailyUploadBytesPerMailbox 每邮箱滚动 24 小时上传字节上限（2 GiB）。
	DefaultMaxDailyUploadBytesPerMailbox int64 = 2 * 1024 * 1024 * 1024

	// DefaultMaxUnackedBytesPerMailbox 每邮箱未签收临时附件上限（1 GiB）。
	DefaultMaxUnackedBytesPerMailbox int64 = 1 * 1024 * 1024 * 1024

	// DefaultMaxGlobalInFlightUploads 全局并发在途上传上限。
	DefaultMaxGlobalInFlightUploads = 100

	// DefaultMaxGlobalTempBytes 全局临时存储上限（20 GiB）。
	DefaultMaxGlobalTempBytes int64 = 20 * 1024 * 1024 * 1024

	// DefaultMediaInitRateLimitPerIPPerMin 每 IP 每分钟初始化上传次数上限。
	DefaultMediaInitRateLimitPerIPPerMin = 20

	// DefaultMaxPendingChallenges 内存中允许的未消费鉴权挑战上限。
	DefaultMaxPendingChallenges = 10000
)

// Config 定义 EasyChat 盲化中转服务运行参数。
type Config struct {
	ListenAddr         string
	SQLitePath         string
	TokenSecret        string
	TokenTTL           time.Duration
	ChallengeTTL       time.Duration
	PairCodeTTL        time.Duration
	MaxTTL             time.Duration
	PurgeInterval      time.Duration
	UploadTimeout      time.Duration
	UnclaimedTimeout   time.Duration
	CleanupInterval    time.Duration
	MaxVideoBytes      int64
	MaxFileBytes       int64
	ChunkSizeBytes     int64
	MaxRequestBodySize int64

	MaxInFlightUploadsPerMailbox  int
	MaxDailyUploadBytesPerMailbox int64
	MaxUnackedBytesPerMailbox     int64
	MaxGlobalInFlightUploads      int
	MaxGlobalTempBytes            int64
	MediaInitRateLimitPerIPPerMin int
	TrustProxyHeaders             bool
	MaxPendingChallenges          int

	R2AccountID       string
	R2AccessKeyID     string
	R2SecretAccessKey string
	R2Bucket          string
	DevMockR2         bool

	TLSCertFile string
	TLSKeyFile  string
}

// Default 返回符合 EasyChat 红线的默认配置（未含密钥）。
func Default() Config {
	return Config{
		ListenAddr:                    "127.0.0.1:8080",
		SQLitePath:                    "relay.db",
		TokenTTL:                      24 * time.Hour,
		ChallengeTTL:                  2 * time.Minute,
		PairCodeTTL:                   10 * time.Minute,
		MaxTTL:                        HardMaxTTL,
		PurgeInterval:                 10 * time.Minute,
		UploadTimeout:                 DefaultUploadTimeout,
		UnclaimedTimeout:              DefaultUnclaimedTimeout,
		CleanupInterval:               DefaultCleanupInterval,
		MaxVideoBytes:                 DefaultMaxVideoBytes,
		MaxFileBytes:                  DefaultMaxFileBytes,
		ChunkSizeBytes:                DefaultChunkSizeBytes,
		MaxRequestBodySize:            DefaultMaxRequestBodyBytes,
		MaxInFlightUploadsPerMailbox:  DefaultMaxInFlightUploadsPerMailbox,
		MaxDailyUploadBytesPerMailbox: DefaultMaxDailyUploadBytesPerMailbox,
		MaxUnackedBytesPerMailbox:     DefaultMaxUnackedBytesPerMailbox,
		MaxGlobalInFlightUploads:      DefaultMaxGlobalInFlightUploads,
		MaxGlobalTempBytes:            DefaultMaxGlobalTempBytes,
		MediaInitRateLimitPerIPPerMin: DefaultMediaInitRateLimitPerIPPerMin,
		TrustProxyHeaders:             false,
		MaxPendingChallenges:          DefaultMaxPendingChallenges,
		R2Bucket:                      DefaultR2Bucket,
	}
}

// LoadFromEnv 从环境变量加载并校验配置。
func LoadFromEnv() (Config, error) {
	cfg := Default()

	if v := os.Getenv("EASYCHAT_LISTEN_ADDR"); v != "" {
		cfg.ListenAddr = v
	}
	if v := os.Getenv("EASYCHAT_SQLITE_PATH"); v != "" {
		cfg.SQLitePath = v
	}
	cfg.TokenSecret = os.Getenv("EASYCHAT_TOKEN_SECRET")

	if err := loadDurationEnv("EASYCHAT_MAX_TTL", &cfg.MaxTTL); err != nil {
		return Config{}, err
	}
	if err := loadDurationEnv("EASYCHAT_PURGE_INTERVAL", &cfg.PurgeInterval); err != nil {
		return Config{}, err
	}
	if err := loadDurationEnv("EASYCHAT_UPLOAD_TIMEOUT", &cfg.UploadTimeout); err != nil {
		return Config{}, err
	}
	if err := loadDurationEnv("EASYCHAT_UNCLAIMED_TIMEOUT", &cfg.UnclaimedTimeout); err != nil {
		return Config{}, err
	}
	if err := loadDurationEnv("EASYCHAT_CLEANUP_INTERVAL", &cfg.CleanupInterval); err != nil {
		return Config{}, err
	}
	if err := loadIntEnv("EASYCHAT_MAX_INFLIGHT_PER_MAILBOX", &cfg.MaxInFlightUploadsPerMailbox); err != nil {
		return Config{}, err
	}
	if err := loadInt64Env("EASYCHAT_MAX_DAILY_BYTES_PER_MAILBOX", &cfg.MaxDailyUploadBytesPerMailbox); err != nil {
		return Config{}, err
	}
	if err := loadInt64Env("EASYCHAT_MAX_UNACKED_BYTES_PER_MAILBOX", &cfg.MaxUnackedBytesPerMailbox); err != nil {
		return Config{}, err
	}
	if err := loadIntEnv("EASYCHAT_MAX_GLOBAL_INFLIGHT", &cfg.MaxGlobalInFlightUploads); err != nil {
		return Config{}, err
	}
	if err := loadInt64Env("EASYCHAT_MAX_GLOBAL_TEMP_BYTES", &cfg.MaxGlobalTempBytes); err != nil {
		return Config{}, err
	}
	if err := loadIntEnv("EASYCHAT_MEDIA_INIT_RATE_PER_IP_MIN", &cfg.MediaInitRateLimitPerIPPerMin); err != nil {
		return Config{}, err
	}
	if err := loadIntEnv("EASYCHAT_MAX_PENDING_CHALLENGES", &cfg.MaxPendingChallenges); err != nil {
		return Config{}, err
	}
	cfg.TrustProxyHeaders = os.Getenv("EASYCHAT_TRUST_PROXY_HEADERS") == "1"

	cfg.R2AccountID = os.Getenv("EASYCHAT_R2_ACCOUNT_ID")
	cfg.R2AccessKeyID = os.Getenv("EASYCHAT_R2_ACCESS_KEY_ID")
	cfg.R2SecretAccessKey = os.Getenv("EASYCHAT_R2_SECRET_ACCESS_KEY")
	if v := os.Getenv("EASYCHAT_R2_BUCKET"); v != "" {
		cfg.R2Bucket = v
	}
	cfg.DevMockR2 = os.Getenv("EASYCHAT_DEV_MOCK_R2") == "1"
	cfg.TLSCertFile = os.Getenv("EASYCHAT_TLS_CERT_FILE")
	cfg.TLSKeyFile = os.Getenv("EASYCHAT_TLS_KEY_FILE")

	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

func loadDurationEnv(name string, dst *time.Duration) error {
	v := os.Getenv(name)
	if v == "" {
		return nil
	}
	d, err := time.ParseDuration(v)
	if err != nil {
		return fmt.Errorf("invalid %s: %w", name, err)
	}
	*dst = d
	return nil
}

func loadIntEnv(name string, dst *int) error {
	v := os.Getenv(name)
	if v == "" {
		return nil
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return fmt.Errorf("invalid %s: %w", name, err)
	}
	*dst = n
	return nil
}

func loadInt64Env(name string, dst *int64) error {
	v := os.Getenv(name)
	if v == "" {
		return nil
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil {
		return fmt.Errorf("invalid %s: %w", name, err)
	}
	*dst = n
	return nil
}

// Validate 执行强约束校验，任何越界配置都会拒绝启动。
func (c Config) Validate() error {
	if c.ListenAddr == "" {
		return errors.New("listen address must not be empty")
	}
	if c.SQLitePath == "" {
		return errors.New("sqlite path must not be empty")
	}
	if len(c.TokenSecret) < 32 {
		return errors.New("EASYCHAT_TOKEN_SECRET must be at least 32 characters")
	}
	if c.MaxTTL <= 0 || c.MaxTTL > HardMaxTTL {
		return fmt.Errorf("max TTL must be in (0, %s], got %s", HardMaxTTL, c.MaxTTL)
	}
	if c.PurgeInterval <= 0 {
		return errors.New("purge interval must be positive")
	}
	if c.UploadTimeout <= 0 || c.UploadTimeout > c.MaxTTL {
		return fmt.Errorf("upload timeout must be in (0, %s], got %s", c.MaxTTL, c.UploadTimeout)
	}
	if c.UnclaimedTimeout <= 0 || c.UnclaimedTimeout > c.MaxTTL {
		return fmt.Errorf("unclaimed timeout must be in (0, %s], got %s", c.MaxTTL, c.UnclaimedTimeout)
	}
	if c.CleanupInterval <= 0 {
		return errors.New("cleanup interval must be positive")
	}
	if c.MaxVideoBytes != DefaultMaxVideoBytes {
		return fmt.Errorf("max video bytes must be %d (200 MiB), got %d", DefaultMaxVideoBytes, c.MaxVideoBytes)
	}
	if c.MaxFileBytes != DefaultMaxFileBytes {
		return fmt.Errorf("max non-video file bytes must be %d (50 MiB), got %d", DefaultMaxFileBytes, c.MaxFileBytes)
	}
	if c.ChunkSizeBytes != DefaultChunkSizeBytes {
		return fmt.Errorf("chunk size bytes must be %d (10 MiB), got %d", DefaultChunkSizeBytes, c.ChunkSizeBytes)
	}
	if c.MaxInFlightUploadsPerMailbox <= 0 || c.MaxDailyUploadBytesPerMailbox <= 0 || c.MaxUnackedBytesPerMailbox <= 0 {
		return errors.New("per-mailbox media budget limits must be positive")
	}
	if c.MaxGlobalInFlightUploads <= 0 || c.MaxGlobalTempBytes <= 0 {
		return errors.New("global media budget limits must be positive")
	}
	if c.MediaInitRateLimitPerIPPerMin <= 0 {
		return errors.New("media init IP rate limit must be positive")
	}
	if c.MaxPendingChallenges <= 0 {
		return errors.New("max pending challenges must be positive")
	}
	if c.R2Bucket == "" {
		return errors.New("R2 bucket must not be empty")
	}
	if !c.DevMockR2 {
		if c.R2AccountID == "" || c.R2AccessKeyID == "" || c.R2SecretAccessKey == "" {
			return errors.New("R2 credentials (account id, access key id, secret access key) are required when EASYCHAT_DEV_MOCK_R2 != 1")
		}
	}
	if (c.TLSCertFile == "") != (c.TLSKeyFile == "") {
		return errors.New("EASYCHAT_TLS_CERT_FILE and EASYCHAT_TLS_KEY_FILE must both be set or both be empty")
	}
	return nil
}
