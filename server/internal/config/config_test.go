package config

import (
	"strings"
	"testing"
	"time"
)

func validTestConfig() Config {
	cfg := Default()
	cfg.TokenSecret = strings.Repeat("a", 32)
	cfg.DevMockR2 = true
	return cfg
}

func TestConfigValidateDefaults(t *testing.T) {
	cfg := validTestConfig()
	if err := cfg.Validate(); err != nil {
		t.Fatalf("expected valid config, got error: %v", err)
	}
	if cfg.MaxTTL != 48*time.Hour {
		t.Fatalf("expected 48h TTL, got %v", cfg.MaxTTL)
	}
	if cfg.MaxVideoBytes != 200*1024*1024 {
		t.Fatalf("unexpected MaxVideoBytes: %d", cfg.MaxVideoBytes)
	}
	if cfg.MaxFileBytes != 50*1024*1024 {
		t.Fatalf("unexpected MaxFileBytes: %d", cfg.MaxFileBytes)
	}
	if cfg.ChunkSizeBytes != 10*1024*1024 {
		t.Fatalf("unexpected ChunkSizeBytes: %d", cfg.ChunkSizeBytes)
	}
	if cfg.R2Bucket != "easychat" {
		t.Fatalf("unexpected R2Bucket: %q", cfg.R2Bucket)
	}
}

func TestConfigRejectsTTLOver48Hours(t *testing.T) {
	cfg := validTestConfig()
	cfg.MaxTTL = 48*time.Hour + time.Second
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error when MaxTTL > 48h")
	}
	cfg.MaxTTL = 0
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error when MaxTTL == 0")
	}
}

func TestConfigRejectsShortSecretAndMissingR2Creds(t *testing.T) {
	cfg := validTestConfig()
	cfg.TokenSecret = "too-short"
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error for short token secret")
	}

	cfg2 := validTestConfig()
	cfg2.DevMockR2 = false
	if err := cfg2.Validate(); err == nil {
		t.Fatal("expected error when R2 credentials missing in production mode")
	}
}

func TestConfigRejectsQuotaDrift(t *testing.T) {
	cfg := validTestConfig()
	cfg.MaxVideoBytes = 201 * 1024 * 1024
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error for drifted MaxVideoBytes")
	}
	cfg = validTestConfig()
	cfg.MaxFileBytes = 51 * 1024 * 1024
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error for drifted MaxFileBytes")
	}
	cfg = validTestConfig()
	cfg.ChunkSizeBytes = 5 * 1024 * 1024
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error for drifted ChunkSizeBytes")
	}
}

func TestConfigTLSPairValidation(t *testing.T) {
	cfg := validTestConfig()
	cfg.TLSCertFile = "/etc/easychat/tls/server.crt"
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error when only TLSCertFile is set")
	}
	cfg.TLSKeyFile = "/etc/easychat/tls/server.key"
	if err := cfg.Validate(); err != nil {
		t.Fatalf("expected valid config when both TLS files set, got %v", err)
	}
}

func TestConfigSecurityBudgetAndTimeoutValidation(t *testing.T) {
	cfg := validTestConfig()
	cfg.UploadTimeout = 49 * time.Hour
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error when UploadTimeout > MaxTTL")
	}
	cfg = validTestConfig()
	cfg.UnclaimedTimeout = 0
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error when UnclaimedTimeout == 0")
	}
	cfg = validTestConfig()
	cfg.MaxInFlightUploadsPerMailbox = 0
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error when MaxInFlightUploadsPerMailbox == 0")
	}
	cfg = validTestConfig()
	cfg.MaxGlobalTempBytes = 0
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error when MaxGlobalTempBytes == 0")
	}
	cfg = validTestConfig()
	cfg.MediaInitRateLimitPerIPPerMin = 0
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error when MediaInitRateLimitPerIPPerMin == 0")
	}
	cfg = validTestConfig()
	cfg.MaxPendingChallenges = 0
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected error when MaxPendingChallenges == 0")
	}
}
