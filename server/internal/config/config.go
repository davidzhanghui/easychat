package config

import (
	"errors"
	"fmt"
	"os"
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
	MaxVideoBytes      int64
	MaxFileBytes       int64
	ChunkSizeBytes     int64
	MaxRequestBodySize int64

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
		ListenAddr:         "127.0.0.1:8080",
		SQLitePath:         "relay.db",
		TokenTTL:           24 * time.Hour,
		ChallengeTTL:       2 * time.Minute,
		PairCodeTTL:        10 * time.Minute,
		MaxTTL:             HardMaxTTL,
		PurgeInterval:      10 * time.Minute,
		MaxVideoBytes:      DefaultMaxVideoBytes,
		MaxFileBytes:       DefaultMaxFileBytes,
		ChunkSizeBytes:     DefaultChunkSizeBytes,
		MaxRequestBodySize: DefaultMaxRequestBodyBytes,
		R2Bucket:           DefaultR2Bucket,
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

	if v := os.Getenv("EASYCHAT_MAX_TTL"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil {
			return Config{}, fmt.Errorf("invalid EASYCHAT_MAX_TTL: %w", err)
		}
		cfg.MaxTTL = d
	}
	if v := os.Getenv("EASYCHAT_PURGE_INTERVAL"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil {
			return Config{}, fmt.Errorf("invalid EASYCHAT_PURGE_INTERVAL: %w", err)
		}
		cfg.PurgeInterval = d
	}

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
	if c.MaxVideoBytes != DefaultMaxVideoBytes {
		return fmt.Errorf("max video bytes must be %d (200 MiB), got %d", DefaultMaxVideoBytes, c.MaxVideoBytes)
	}
	if c.MaxFileBytes != DefaultMaxFileBytes {
		return fmt.Errorf("max non-video file bytes must be %d (50 MiB), got %d", DefaultMaxFileBytes, c.MaxFileBytes)
	}
	if c.ChunkSizeBytes != DefaultChunkSizeBytes {
		return fmt.Errorf("chunk size bytes must be %d (10 MiB), got %d", DefaultChunkSizeBytes, c.ChunkSizeBytes)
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
