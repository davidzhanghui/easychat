package media

import (
	"context"
	"errors"
	"fmt"
	"time"

	"easychat/server/internal/config"
)

const (
	KindVideo    = "video"
	KindImage    = "image"
	KindAudio    = "audio"
	KindDocument = "document"
)

var (
	// ErrInvalidMediaKind 表示不支持的附件类型。
	ErrInvalidMediaKind = errors.New("invalid media kind")
	// ErrInvalidMediaSize 表示文件大小 <= 0。
	ErrInvalidMediaSize = errors.New("media size must be positive")
	// ErrMediaQuotaExceeded 表示超出视频 200MiB 或非视频 50MiB 上限。
	ErrMediaQuotaExceeded = errors.New("media size exceeds quota")
)

// PartURL 是单个 10MiB 分片的预签名 PUT 上传地址。
type PartURL struct {
	PartNumber int    `json:"part_number"`
	URL        string `json:"url"`
}

// CompletedPart 对应 R2 CompleteMultipartUpload 的分片 ETag。
type CompletedPart struct {
	PartNumber int    `json:"part_number"`
	ETag       string `json:"etag"`
}

// MultipartInitResult 返回预签名直传初始化信息。
type MultipartInitResult struct {
	UploadID  string    `json:"upload_id"`
	ObjectKey string    `json:"object_key"`
	PartCount int       `json:"part_count"`
	PartURLs  []PartURL `json:"part_urls"`
}

// Store 抽象 Cloudflare R2 临时密文对象存储操作。
type Store interface {
	InitMultipartUpload(ctx context.Context, objectKey string, partCount int, presignTTL time.Duration) (MultipartInitResult, error)
	CompleteMultipartUpload(ctx context.Context, objectKey, uploadID string, parts []CompletedPart) error
	AbortMultipartUpload(ctx context.Context, objectKey, uploadID string) error
	PresignDownload(ctx context.Context, objectKey string, presignTTL time.Duration) (string, error)
	DeleteObject(ctx context.Context, objectKey string) error
}

// ValidateMediaQuota 校验附件类型与大小上限，并按固定 10MiB 切片计算分片数。
func ValidateMediaQuota(kind string, sizeBytes int64, cfg config.Config) (partCount int, err error) {
	if sizeBytes <= 0 {
		return 0, ErrInvalidMediaSize
	}

	var maxAllowed int64
	switch kind {
	case KindVideo:
		maxAllowed = cfg.MaxVideoBytes
	case KindImage, KindAudio, KindDocument:
		maxAllowed = cfg.MaxFileBytes
	default:
		return 0, fmt.Errorf("%w: %q", ErrInvalidMediaKind, kind)
	}

	if sizeBytes > maxAllowed {
		return 0, fmt.Errorf("%w: kind=%s size=%d max=%d", ErrMediaQuotaExceeded, kind, sizeBytes, maxAllowed)
	}

	chunk := cfg.ChunkSizeBytes
	parts := (sizeBytes + chunk - 1) / chunk
	return int(parts), nil
}
