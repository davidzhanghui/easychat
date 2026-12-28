package media

import (
	"errors"
	"testing"

	"easychat/server/internal/config"
)

func TestValidateMediaQuota(t *testing.T) {
	cfg := config.Default()

	cases := []struct {
		name      string
		kind      string
		size      int64
		wantParts int
		wantErr   error
	}{
		{"video 200MiB exact", KindVideo, 200 * 1024 * 1024, 20, nil},
		{"video 200MiB+1B rejected", KindVideo, 200*1024*1024 + 1, 0, ErrMediaQuotaExceeded},
		{"document 50MiB exact", KindDocument, 50 * 1024 * 1024, 5, nil},
		{"document 50MiB+1B rejected", KindDocument, 50*1024*1024 + 1, 0, ErrMediaQuotaExceeded},
		{"image 10MiB+1B two parts", KindImage, 10*1024*1024 + 1, 2, nil},
		{"audio 1B one part", KindAudio, 1, 1, nil},
		{"zero rejected", KindDocument, 0, 0, ErrInvalidMediaSize},
		{"negative rejected", KindVideo, -100, 0, ErrInvalidMediaSize},
		{"unknown kind rejected", "exe", 1024, 0, ErrInvalidMediaKind},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			parts, err := ValidateMediaQuota(tc.kind, tc.size, cfg)
			if tc.wantErr != nil {
				if !errors.Is(err, tc.wantErr) {
					t.Fatalf("expected error %v, got %v", tc.wantErr, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if parts != tc.wantParts {
				t.Fatalf("expected %d parts, got %d", tc.wantParts, parts)
			}
		})
	}
}
