package relay

import (
	"context"
	"encoding/json"
	"sync"
	"time"

	"github.com/coder/websocket"

	"easychat/server/internal/storage"
)

// ClientConn 表示一个已鉴权的在线 WebSocket 连接。
type ClientConn struct {
	MailboxID string
	conn      *websocket.Conn
	writeMu   sync.Mutex
}

// SendJSON 并发安全地发送 JSON 控制帧。
func (c *ClientConn) SendJSON(ctx context.Context, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()

	wctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return c.conn.Write(wctx, websocket.MessageText, data)
}

// Hub 维护在线信箱到 WebSocket 连接的映射表。
// 推送失败不会丢失消息：密文已先行持久化至 SQLite，客户端重连后通过 PullSince 补拉。
type Hub struct {
	mu    sync.RWMutex
	conns map[string]map[*ClientConn]struct{}
}

// NewHub 创建在线连接注册表。
func NewHub() *Hub {
	return &Hub{
		conns: make(map[string]map[*ClientConn]struct{}),
	}
}

// Register 注册一个新的 WebSocket 连接。
func (h *Hub) Register(mailboxID string, conn *websocket.Conn) *ClientConn {
	cc := &ClientConn{
		MailboxID: mailboxID,
		conn:      conn,
	}
	h.mu.Lock()
	if h.conns[mailboxID] == nil {
		h.conns[mailboxID] = make(map[*ClientConn]struct{})
	}
	h.conns[mailboxID][cc] = struct{}{}
	h.mu.Unlock()
	return cc
}

// Unregister 移除连接。
func (h *Hub) Unregister(cc *ClientConn) {
	h.mu.Lock()
	if set, ok := h.conns[cc.MailboxID]; ok {
		delete(set, cc)
		if len(set) == 0 {
			delete(h.conns, cc.MailboxID)
		}
	}
	h.mu.Unlock()
}

// OnlineCount 返回指定信箱当前的在线连接数。
func (h *Hub) OnlineCount(mailboxID string) int {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return len(h.conns[mailboxID])
}

// PushEnvelope 尝试向接收方所有在线连接实时推送新密文信封。
func (h *Hub) PushEnvelope(ctx context.Context, env storage.Envelope) int {
	h.mu.RLock()
	set := h.conns[env.RecipientMailboxID]
	targets := make([]*ClientConn, 0, len(set))
	for cc := range set {
		targets = append(targets, cc)
	}
	h.mu.RUnlock()

	frame := map[string]any{
		"type":     "push",
		"envelope": env,
	}
	delivered := 0
	for _, cc := range targets {
		if err := cc.SendJSON(ctx, frame); err == nil {
			delivered++
		}
	}
	return delivered
}
