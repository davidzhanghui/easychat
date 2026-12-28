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

func TestExpectedCiphertextSizeBoundaries(t *testing.T) {
	const chunk = int64(10 * 1024 * 1024)
	cases := []struct {
		name          string
		plaintext     int64
		wantParts     int
		wantTotal     int64
		wantLastSlice int64
	}{
		{"1 byte", 1, 1, 34, 34},
		{"10MiB-1", chunk - 1, 1, chunk - 1 + 33, chunk - 1 + 33},
		{"10MiB exact", chunk, 1, chunk + 33, chunk + 33},
		{"10MiB+1", chunk + 1, 2, chunk + 1 + 66, 1 + 66},
		{"50MiB non-video max", 50 * 1024 * 1024, 5, 52428965, chunk + 5*33},
		{"200MiB video max", 200 * 1024 * 1024, 20, 209715860, chunk + 20*33},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			parts, total, sizes, err := ExpectedCiphertextSize(tc.plaintext, chunk)
			if err != nil {
				t.Fatalf("unexpected err: %v", err)
			}
			if parts != tc.wantParts {
				t.Fatalf("parts: got %d want %d", parts, tc.wantParts)
			}
			if total != tc.wantTotal {
				t.Fatalf("total: got %d want %d", total, tc.wantTotal)
			}
			if len(sizes) != tc.wantParts {
				t.Fatalf("len(sizes): got %d want %d", len(sizes), tc.wantParts)
			}
			var sum int64
			for i, s := range sizes {
				sum += s
				if i < len(sizes)-1 && s != chunk {
					t.Fatalf("non-last part %d size=%d want=%d", i+1, s, chunk)
				}
			}
			if sum != tc.wantTotal {
				t.Fatalf("sum(sizes)=%d want=%d", sum, tc.wantTotal)
			}
			if sizes[len(sizes)-1] != tc.wantLastSlice {
				t.Fatalf("last slice=%d want=%d", sizes[len(sizes)-1], tc.wantLastSlice)
			}
		})
	}
}
