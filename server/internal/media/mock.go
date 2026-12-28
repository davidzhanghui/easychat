package media

import (
	"context"
	"fmt"
	"sync"
	"time"
)

// MockStore 是线程安全的内存 R2 模拟实现，用于单元测试和端到端集成测试。
type MockStore struct {
	mu                sync.Mutex
	Bucket            string
	Uploads           map[string]int
	UploadKeys        map[string]string
	ExpectedPartSizes map[string][]int64
	UploadedParts     map[string][]UploadedPart
	Objects           map[string]bool
	ObjectSizes       map[string]int64
	Deleted           []string
	Aborted           []string
	LastDownloadTTL   time.Duration

	// 可注入错误字段（供故障恢复测试使用）
	InitErr     error
	ListErr     error
	CompleteErr error
	AbortErr    error
	HeadErr     error
	DeleteErr   error
}

// NewMockStore 创建模拟 R2 存储。
func NewMockStore(bucket string) *MockStore {
	return &MockStore{
		Bucket:            bucket,
		Uploads:           make(map[string]int),
		UploadKeys:        make(map[string]string),
		ExpectedPartSizes: make(map[string][]int64),
		UploadedParts:     make(map[string][]UploadedPart),
		Objects:           make(map[string]bool),
		ObjectSizes:       make(map[string]int64),
	}
}

func (m *MockStore) InitMultipartUpload(_ context.Context, objectKey string, partSizes []int64, _ time.Duration) (MultipartInitResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.InitErr != nil {
		return MultipartInitResult{}, m.InitErr
	}
	uploadID := fmt.Sprintf("mock-upload-%s", objectKey)
	copiedSizes := make([]int64, len(partSizes))
	copy(copiedSizes, partSizes)
	m.Uploads[uploadID] = len(partSizes)
	m.UploadKeys[uploadID] = objectKey
	m.ExpectedPartSizes[uploadID] = copiedSizes

	urls := make([]PartURL, 0, len(partSizes))
	parts := make([]UploadedPart, 0, len(partSizes))
	for i, sz := range partSizes {
		urls = append(urls, PartURL{
			PartNumber:    i + 1,
			URL:           fmt.Sprintf("https://mock-r2.local/%s/%s?uploadId=%s&partNumber=%d", m.Bucket, objectKey, uploadID, i+1),
			ContentLength: sz,
		})
		parts = append(parts, UploadedPart{
			PartNumber: i + 1,
			ETag:       fmt.Sprintf("etag-%d", i+1),
			Size:       sz,
		})
	}
	m.UploadedParts[uploadID] = parts
	return MultipartInitResult{
		UploadID:  uploadID,
		ObjectKey: objectKey,
		PartCount: len(partSizes),
		PartURLs:  urls,
	}, nil
}

// SetUploadedParts 允许测试篡改已上传的分片列表，模拟客户端提交不一致尺寸或 ETag。
func (m *MockStore) SetUploadedParts(uploadID string, parts []UploadedPart) {
	m.mu.Lock()
	defer m.mu.Unlock()
	copied := make([]UploadedPart, len(parts))
	copy(copied, parts)
	m.UploadedParts[uploadID] = copied
}

// SetObjectSize 允许测试直接设置已合并对象大小（模拟合并后长度异常或远端残留对象）。
func (m *MockStore) SetObjectSize(objectKey string, size int64) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.Objects[objectKey] = true
	m.ObjectSizes[objectKey] = size
}

func (m *MockStore) ListParts(_ context.Context, _ string, uploadID string) ([]UploadedPart, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.ListErr != nil {
		return nil, m.ListErr
	}
	parts, ok := m.UploadedParts[uploadID]
	if !ok {
		return nil, ErrNotFound
	}
	out := make([]UploadedPart, len(parts))
	copy(out, parts)
	return out, nil
}

func (m *MockStore) CompleteMultipartUpload(_ context.Context, objectKey, uploadID string, parts []CompletedPart) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.CompleteErr != nil {
		return m.CompleteErr
	}
	expected, ok := m.Uploads[uploadID]
	if !ok {
		return ErrNotFound
	}
	if len(parts) != expected {
		return fmt.Errorf("part count mismatch: got %d want %d", len(parts), expected)
	}
	var total int64
	if up, has := m.UploadedParts[uploadID]; has {
		for _, p := range up {
			total += p.Size
		}
	}
	delete(m.Uploads, uploadID)
	delete(m.UploadKeys, uploadID)
	delete(m.UploadedParts, uploadID)
	m.Objects[objectKey] = true
	m.ObjectSizes[objectKey] = total
	return nil
}

func (m *MockStore) AbortMultipartUpload(_ context.Context, _ string, uploadID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.AbortErr != nil {
		return m.AbortErr
	}
	if _, ok := m.Uploads[uploadID]; !ok {
		return ErrNotFound
	}
	delete(m.Uploads, uploadID)
	delete(m.UploadKeys, uploadID)
	delete(m.UploadedParts, uploadID)
	m.Aborted = append(m.Aborted, uploadID)
	return nil
}

func (m *MockStore) HeadObject(_ context.Context, objectKey string) (ObjectInfo, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.HeadErr != nil {
		return ObjectInfo{}, m.HeadErr
	}
	if !m.Objects[objectKey] {
		return ObjectInfo{Exists: false}, nil
	}
	return ObjectInfo{
		Exists: true,
		Size:   m.ObjectSizes[objectKey],
		ETag:   "mock-merged-etag",
	}, nil
}

func (m *MockStore) PresignDownload(_ context.Context, objectKey string, presignTTL time.Duration) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.LastDownloadTTL = presignTTL
	return fmt.Sprintf("https://mock-r2.local/%s/%s?download=1", m.Bucket, objectKey), nil
}

func (m *MockStore) DeleteObject(_ context.Context, objectKey string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.DeleteErr != nil {
		return m.DeleteErr
	}
	delete(m.Objects, objectKey)
	delete(m.ObjectSizes, objectKey)
	m.Deleted = append(m.Deleted, objectKey)
	return nil
}

// DeletedKeys 返回已触发删除的对象键副本。
func (m *MockStore) DeletedKeys() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]string, len(m.Deleted))
	copy(out, m.Deleted)
	return out
}

// AbortedUploads 返回已触发中止的 uploadID 副本。
func (m *MockStore) AbortedUploads() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]string, len(m.Aborted))
	copy(out, m.Aborted)
	return out
}

// HasUpload 返回指定 uploadID 是否仍处于未完成状态。
func (m *MockStore) HasUpload(uploadID string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	_, ok := m.Uploads[uploadID]
	return ok
}

// HasObject 返回指定对象是否仍存在于模拟桶中。
func (m *MockStore) HasObject(objectKey string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.Objects[objectKey]
}

// SetErrors 线程安全地设置/清除可注入错误。
func (m *MockStore) SetDeleteError(err error) {
	m.mu.Lock()
	m.DeleteErr = err
	m.mu.Unlock()
}

func (m *MockStore) SetAbortError(err error) {
	m.mu.Lock()
	m.AbortErr = err
	m.mu.Unlock()
}

func (m *MockStore) GetLastDownloadTTL() time.Duration {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.LastDownloadTTL
}
