package relay

import (
	"testing"
)

func TestHubRegisterUnregister(t *testing.T) {
	h := NewHub()
	c1 := h.Register("mb-a", nil)
	c2 := h.Register("mb-a", nil)
	if got := h.OnlineCount("mb-a"); got != 2 {
		t.Fatalf("expected 2 connections, got %d", got)
	}
	h.Unregister(c1)
	if got := h.OnlineCount("mb-a"); got != 1 {
		t.Fatalf("expected 1 connection, got %d", got)
	}
	h.Unregister(c2)
	if got := h.OnlineCount("mb-a"); got != 0 {
		t.Fatalf("expected 0 connections, got %d", got)
	}
}
