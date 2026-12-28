package media

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"easychat/server/internal/config"
)

const (
	KindVideo    = "video"
	KindImage    = "image"
	KindAudio    = "audio"
	KindDocument = "document"

	// ChunkOverheadBytes 每个密文块的固定协议封装开销：
	// 4 字节大端长度 + 1 字节 isFinal + 12 字节 GCM nonce + 16 字节 GCM tag = 33 字节。
	ChunkOverheadBytes int64 = 33
)

var (
	// ErrInvalidMediaKind 表示不支持的附件类型。
	ErrInvalidMediaKind = errors.New("invalid media kind")
	// ErrInvalidMediaSize 表示文件大小 <= 0。
	ErrInvalidMediaSize = errors.New("media size must be positive")
	// ErrMediaQuotaExceeded 表示超出视频 200MiB 或非视频 50MiB 上限。
	ErrMediaQuotaExceeded = errors.New("media size exceeds quota")
	// ErrNotFound 表示远端对象或未完成的分片上传不存在。
	ErrNotFound = errors.New("media resource not found")
)

// MediaPlan 描述校验后的分片规划与预期密文长度。
type MediaPlan struct {
	PartCount               int
	ExpectedCiphertextBytes int64
	PartSizes               []int64
}

// PartURL 是单个分片的预签名 PUT 上传地址。
type PartURL struct {
	PartNumber    int    `json:"part_number"`
	URL           string `json:"url"`
	ContentLength int64  `json:"content_length"`
}

// CompletedPart 对应 R2 CompleteMultipartUpload 的分片 ETag。
type CompletedPart struct {
	PartNumber int    `json:"part_number"`
	ETag       string `json:"etag"`
}

// UploadedPart 表示 R2 ListParts 返回的已上传分片元数据。
type UploadedPart struct {
	PartNumber int
	ETag       string
	Size       int64
}

// ObjectInfo 表示 R2 HeadObject 返回的对象存在性与实际字节大小。
type ObjectInfo struct {
	Exists bool
	Size   int64
	ETag   string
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
	InitMultipartUpload(ctx context.Context, objectKey string, partSizes []int64, presignTTL time.Duration) (MultipartInitResult, error)
	ListParts(ctx context.Context, objectKey, uploadID string) ([]UploadedPart, error)
	CompleteMultipartUpload(ctx context.Context, objectKey, uploadID string, parts []CompletedPart) error
	AbortMultipartUpload(ctx context.Context, objectKey, uploadID string) error
	HeadObject(ctx context.Context, objectKey string) (ObjectInfo, error)
	PresignDownload(ctx context.Context, objectKey string, presignTTL time.Duration) (string, error)
	DeleteObject(ctx context.Context, objectKey string) error
}

// NormalizeETag 去除 S3/R2 返回 ETag 的首尾双引号与空白。
func NormalizeETag(etag string) string {
	return strings.Trim(strings.TrimSpace(etag), "\"")
}

// ExpectedCiphertextSize 按当前流式密文协议精确计算分片数、总密文长度及每片预期字节长度。
// 客户端 sliceEncodedStream 将前 N-1 片按 chunkSize 切分，最后一片吸收剩余全部字节（含全部 33B×N 开销）。
func ExpectedCiphertextSize(plaintextBytes, chunkSize int64) (partCount int, totalCipherBytes int64, partSizes []int64, err error) {
	if plaintextBytes <= 0 || chunkSize <= 0 {
		return 0, 0, nil, ErrInvalidMediaSize
	}
	parts64 := (plaintextBytes + chunkSize - 1) / chunkSize
	totalCipherBytes = plaintextBytes + parts64*ChunkOverheadBytes
	partCount = int(parts64)
	partSizes = make([]int64, partCount)
	if partCount == 1 {
		partSizes[0] = totalCipherBytes
		return partCount, totalCipherBytes, partSizes, nil
	}
	for i := 0; i < partCount-1; i++ {
		partSizes[i] = chunkSize
	}
	partSizes[partCount-1] = totalCipherBytes - int64(partCount-1)*chunkSize
	return partCount, totalCipherBytes, partSizes, nil
}

// ValidateAndPlanMedia 校验附件类型与大小上限，返回完整的预期密文大小与分片长度计划。
func ValidateAndPlanMedia(kind string, sizeBytes int64, cfg config.Config) (MediaPlan, error) {
	if sizeBytes <= 0 {
		return MediaPlan{}, ErrInvalidMediaSize
	}

	var maxAllowed int64
	switch kind {
	case KindVideo:
		maxAllowed = cfg.MaxVideoBytes
	case KindImage, KindAudio, KindDocument:
		maxAllowed = cfg.MaxFileBytes
	default:
		return MediaPlan{}, fmt.Errorf("%w: %q", ErrInvalidMediaKind, kind)
	}

	if sizeBytes > maxAllowed {
		return MediaPlan{}, fmt.Errorf("%w: kind=%s size=%d max=%d", ErrMediaQuotaExceeded, kind, sizeBytes, maxAllowed)
	}

	partCount, totalCipher, partSizes, err := ExpectedCiphertextSize(sizeBytes, cfg.ChunkSizeBytes)
	if err != nil {
		return MediaPlan{}, err
	}
	return MediaPlan{
		PartCount:               partCount,
		ExpectedCiphertextBytes: totalCipher,
		PartSizes:               partSizes,
	}, nil
}

// ValidateMediaQuota 校验附件类型与大小上限，并按固定 10MiB 切片计算分片数。
func ValidateMediaQuota(kind string, sizeBytes int64, cfg config.Config) (partCount int, err error) {
	plan, err := ValidateAndPlanMedia(kind, sizeBytes, cfg)
	if err != nil {
		return 0, err
	}
	return plan.PartCount, nil
}

// IsNotFound 判断存储错误是否表示对象或分片上传已不存在（可用于幂等清理）。
func IsNotFound(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, ErrNotFound) {
		return true
	}
	return isS3NotFound(err)
}
