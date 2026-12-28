package media

import (
	"context"
	"fmt"
	"sync"
	"time"
)

// MockStore 是线程安全的内存 R2 模拟实现，用于单元测试和端到端集成测试。
type MockStore struct {
	mu      sync.Mutex
	Bucket  string
	Uploads map[string]int
	Objects map[string]bool
	Deleted []string
}

// NewMockStore 创建模拟 R2 存储。
func NewMockStore(bucket string) *MockStore {
	return &MockStore{
		Bucket:  bucket,
		Uploads: make(map[string]int),
		Objects: make(map[string]bool),
	}
}

func (m *MockStore) InitMultipartUpload(_ context.Context, objectKey string, partCount int, _ time.Duration) (MultipartInitResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	uploadID := fmt.Sprintf("mock-upload-%s", objectKey)
	m.Uploads[uploadID] = partCount
	urls := make([]PartURL, 0, partCount)
	for i := 1; i <= partCount; i++ {
		urls = append(urls, PartURL{
			PartNumber: i,
			URL:        fmt.Sprintf("https://mock-r2.local/%s/%s?uploadId=%s&partNumber=%d", m.Bucket, objectKey, uploadID, i),
		})
	}
	return MultipartInitResult{
		UploadID:  uploadID,
		ObjectKey: objectKey,
		PartCount: partCount,
		PartURLs:  urls,
	}, nil
}

func (m *MockStore) CompleteMultipartUpload(_ context.Context, objectKey, uploadID string, parts []CompletedPart) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	expected, ok := m.Uploads[uploadID]
	if !ok {
		return fmt.Errorf("upload not found: %s", uploadID)
	}
	if len(parts) != expected {
		return fmt.Errorf("part count mismatch: got %d want %d", len(parts), expected)
	}
	delete(m.Uploads, uploadID)
	m.Objects[objectKey] = true
	return nil
}

func (m *MockStore) AbortMultipartUpload(_ context.Context, _ string, uploadID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.Uploads, uploadID)
	return nil
}

func (m *MockStore) PresignDownload(_ context.Context, objectKey string, _ time.Duration) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return fmt.Sprintf("https://mock-r2.local/%s/%s?download=1", m.Bucket, objectKey), nil
}

func (m *MockStore) DeleteObject(_ context.Context, objectKey string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.Objects, objectKey)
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
