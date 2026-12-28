package media

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/aws/smithy-go"
	smithyhttp "github.com/aws/smithy-go/transport/http"
)

// R2Store 对接 Cloudflare R2（S3 兼容接口，预签名直传，桶名默认 easychat）。
type R2Store struct {
	bucket    string
	client    *s3.Client
	presigner *s3.PresignClient
}

// NewR2Store 初始化 Cloudflare R2 客户端。
func NewR2Store(ctx context.Context, accountID, accessKeyID, secretAccessKey, bucket string) (*R2Store, error) {
	endpoint := fmt.Sprintf("https://%s.r2.cloudflarestorage.com", accountID)
	awsCfg, err := awsconfig.LoadDefaultConfig(ctx,
		awsconfig.WithRegion("auto"),
		awsconfig.WithCredentialsProvider(credentials.NewStaticCredentialsProvider(accessKeyID, secretAccessKey, "")),
		awsconfig.WithRequestChecksumCalculation(aws.RequestChecksumCalculationWhenRequired),
		awsconfig.WithResponseChecksumValidation(aws.ResponseChecksumValidationWhenRequired),
	)
	if err != nil {
		return nil, fmt.Errorf("load R2 config: %w", err)
	}

	client := s3.NewFromConfig(awsCfg, func(o *s3.Options) {
		o.BaseEndpoint = aws.String(endpoint)
		o.UsePathStyle = true
	})

	return &R2Store{
		bucket:    bucket,
		client:    client,
		presigner: s3.NewPresignClient(client),
	}, nil
}

// InitMultipartUpload 创建分片上传并签发全部分片的短效预签名 PUT URL（绑定每片预期 Content-Length）。
func (r *R2Store) InitMultipartUpload(ctx context.Context, objectKey string, partSizes []int64, presignTTL time.Duration) (MultipartInitResult, error) {
	if len(partSizes) == 0 {
		return MultipartInitResult{}, ErrInvalidMediaSize
	}
	out, err := r.client.CreateMultipartUpload(ctx, &s3.CreateMultipartUploadInput{
		Bucket: aws.String(r.bucket),
		Key:    aws.String(objectKey),
	})
	if err != nil {
		return MultipartInitResult{}, fmt.Errorf("create R2 multipart upload: %w", err)
	}
	uploadID := aws.ToString(out.UploadId)

	urls := make([]PartURL, 0, len(partSizes))
	for i, partLen := range partSizes {
		partNum := int32(i + 1)
		input := &s3.UploadPartInput{
			Bucket:     aws.String(r.bucket),
			Key:        aws.String(objectKey),
			UploadId:   aws.String(uploadID),
			PartNumber: aws.Int32(partNum),
		}
		if partLen > 0 {
			input.ContentLength = aws.Int64(partLen)
		}
		req, err := r.presigner.PresignUploadPart(ctx, input, s3.WithPresignExpires(presignTTL))
		if err != nil {
			_ = r.AbortMultipartUpload(ctx, objectKey, uploadID)
			return MultipartInitResult{}, fmt.Errorf("presign part %d: %w", i+1, err)
		}
		urls = append(urls, PartURL{PartNumber: i + 1, URL: req.URL, ContentLength: partLen})
	}

	return MultipartInitResult{
		UploadID:  uploadID,
		ObjectKey: objectKey,
		PartCount: len(partSizes),
		PartURLs:  urls,
	}, nil
}

// ListParts 列出 R2 未合并分片上传的全部已上传分片（支持分页）。
func (r *R2Store) ListParts(ctx context.Context, objectKey, uploadID string) ([]UploadedPart, error) {
	var all []UploadedPart
	var marker *string
	for {
		out, err := r.client.ListParts(ctx, &s3.ListPartsInput{
			Bucket:           aws.String(r.bucket),
			Key:              aws.String(objectKey),
			UploadId:         aws.String(uploadID),
			PartNumberMarker: marker,
		})
		if err != nil {
			if isS3NotFound(err) {
				return nil, ErrNotFound
			}
			return nil, fmt.Errorf("list R2 parts: %w", err)
		}
		for _, p := range out.Parts {
			all = append(all, UploadedPart{
				PartNumber: int(aws.ToInt32(p.PartNumber)),
				ETag:       NormalizeETag(aws.ToString(p.ETag)),
				Size:       aws.ToInt64(p.Size),
			})
		}
		if !aws.ToBool(out.IsTruncated) {
			break
		}
		marker = out.NextPartNumberMarker
		if marker == nil || *marker == "" {
			break
		}
	}
	return all, nil
}

// CompleteMultipartUpload 完成 R2 分片合并。
func (r *R2Store) CompleteMultipartUpload(ctx context.Context, objectKey, uploadID string, parts []CompletedPart) error {
	s3Parts := make([]types.CompletedPart, 0, len(parts))
	for _, p := range parts {
		s3Parts = append(s3Parts, types.CompletedPart{
			PartNumber: aws.Int32(int32(p.PartNumber)),
			ETag:       aws.String(NormalizeETag(p.ETag)),
		})
	}
	_, err := r.client.CompleteMultipartUpload(ctx, &s3.CompleteMultipartUploadInput{
		Bucket:   aws.String(r.bucket),
		Key:      aws.String(objectKey),
		UploadId: aws.String(uploadID),
		MultipartUpload: &types.CompletedMultipartUpload{
			Parts: s3Parts,
		},
	})
	return err
}

// AbortMultipartUpload 中止未完成的分片上传。
func (r *R2Store) AbortMultipartUpload(ctx context.Context, objectKey, uploadID string) error {
	_, err := r.client.AbortMultipartUpload(ctx, &s3.AbortMultipartUploadInput{
		Bucket:   aws.String(r.bucket),
		Key:      aws.String(objectKey),
		UploadId: aws.String(uploadID),
	})
	if isS3NotFound(err) {
		return ErrNotFound
	}
	return err
}

// HeadObject 检查远端对象是否存在及其真实字节长度。
func (r *R2Store) HeadObject(ctx context.Context, objectKey string) (ObjectInfo, error) {
	out, err := r.client.HeadObject(ctx, &s3.HeadObjectInput{
		Bucket: aws.String(r.bucket),
		Key:    aws.String(objectKey),
	})
	if err != nil {
		if isS3NotFound(err) {
			return ObjectInfo{Exists: false}, nil
		}
		return ObjectInfo{}, fmt.Errorf("head R2 object: %w", err)
	}
	return ObjectInfo{
		Exists: true,
		Size:   aws.ToInt64(out.ContentLength),
		ETag:   NormalizeETag(aws.ToString(out.ETag)),
	}, nil
}

// PresignDownload 签发短效预签名 GET URL 供接收方直下密文。
func (r *R2Store) PresignDownload(ctx context.Context, objectKey string, presignTTL time.Duration) (string, error) {
	req, err := r.presigner.PresignGetObject(ctx, &s3.GetObjectInput{
		Bucket: aws.String(r.bucket),
		Key:    aws.String(objectKey),
	}, s3.WithPresignExpires(presignTTL))
	if err != nil {
		return "", fmt.Errorf("presign download: %w", err)
	}
	return req.URL, nil
}

// DeleteObject 立即物理删除 R2 中的临时密文对象。
func (r *R2Store) DeleteObject(ctx context.Context, objectKey string) error {
	_, err := r.client.DeleteObject(ctx, &s3.DeleteObjectInput{
		Bucket: aws.String(r.bucket),
		Key:    aws.String(objectKey),
	})
	if isS3NotFound(err) {
		return ErrNotFound
	}
	return err
}

func isS3NotFound(err error) bool {
	if err == nil {
		return false
	}
	var noSuchKey *types.NoSuchKey
	if errors.As(err, &noSuchKey) {
		return true
	}
	var noSuchUpload *types.NoSuchUpload
	if errors.As(err, &noSuchUpload) {
		return true
	}
	var notFound *types.NotFound
	if errors.As(err, &notFound) {
		return true
	}
	var respErr *smithyhttp.ResponseError
	if errors.As(err, &respErr) && respErr.HTTPStatusCode() == 404 {
		return true
	}
	var apiErr smithy.APIError
	if errors.As(err, &apiErr) {
		code := apiErr.ErrorCode()
		if code == "NoSuchKey" || code == "NoSuchUpload" || code == "NotFound" {
			return true
		}
	}
	msg := err.Error()
	return strings.Contains(msg, "NoSuchKey") || strings.Contains(msg, "NoSuchUpload")
}
