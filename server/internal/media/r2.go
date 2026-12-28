package media

import (
	"context"
	"fmt"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/s3/types"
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

// InitMultipartUpload 创建分片上传并签发全部分片的短效预签名 PUT URL。
func (r *R2Store) InitMultipartUpload(ctx context.Context, objectKey string, partCount int, presignTTL time.Duration) (MultipartInitResult, error) {
	out, err := r.client.CreateMultipartUpload(ctx, &s3.CreateMultipartUploadInput{
		Bucket: aws.String(r.bucket),
		Key:    aws.String(objectKey),
	})
	if err != nil {
		return MultipartInitResult{}, fmt.Errorf("create R2 multipart upload: %w", err)
	}
	uploadID := aws.ToString(out.UploadId)

	urls := make([]PartURL, 0, partCount)
	for i := 1; i <= partCount; i++ {
		partNum := int32(i)
		req, err := r.presigner.PresignUploadPart(ctx, &s3.UploadPartInput{
			Bucket:     aws.String(r.bucket),
			Key:        aws.String(objectKey),
			UploadId:   aws.String(uploadID),
			PartNumber: aws.Int32(partNum),
		}, s3.WithPresignExpires(presignTTL))
		if err != nil {
			_ = r.AbortMultipartUpload(ctx, objectKey, uploadID)
			return MultipartInitResult{}, fmt.Errorf("presign part %d: %w", i, err)
		}
		urls = append(urls, PartURL{PartNumber: i, URL: req.URL})
	}

	return MultipartInitResult{
		UploadID:  uploadID,
		ObjectKey: objectKey,
		PartCount: partCount,
		PartURLs:  urls,
	}, nil
}

// CompleteMultipartUpload 完成 R2 分片合并。
func (r *R2Store) CompleteMultipartUpload(ctx context.Context, objectKey, uploadID string, parts []CompletedPart) error {
	s3Parts := make([]types.CompletedPart, 0, len(parts))
	for _, p := range parts {
		s3Parts = append(s3Parts, types.CompletedPart{
			PartNumber: aws.Int32(int32(p.PartNumber)),
			ETag:       aws.String(p.ETag),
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
	return err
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
	return err
}
