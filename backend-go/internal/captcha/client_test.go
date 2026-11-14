package captcha_test

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/jpeg"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"libseat/backend/internal/captcha"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/testutil"
)

func TestSchoolJPEGDataURL(t *testing.T) {
	var b bytes.Buffer
	if e := jpeg.Encode(&b, image.NewRGBA(image.Rect(0, 0, 330, 160)), nil); e != nil {
		t.Fatal(e)
	}
	for _, mime := range []string{"image/jpg", "image/jpeg"} {
		data := "data:" + mime + ";base64," + base64.StdEncoding.EncodeToString(b.Bytes())
		decoded, w, h, e := captcha.ImageBytes(data)
		if e != nil || w != 330 || h != 160 || !bytes.Equal(decoded, b.Bytes()) {
			t.Fatalf("%s: size=%dx%d error=%v", mime, w, h, e)
		}
	}
}

func TestGoOCRDeadlineBudgetAndCoordinatesRechecked(t *testing.T) {
	var bad atomic.Bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			Deadline  time.Time `json:"deadline"`
			Image     string    `json:"image_base64"`
			Hint      string    `json:"hint_image_base64"`
			Count     int       `json:"required_count"`
			RequestID string    `json:"request_id"`
		}
		if e := json.NewDecoder(r.Body).Decode(&in); e != nil {
			t.Error(e)
		}
		left := time.Until(in.Deadline)
		if left <= 0 || left > 10*time.Second {
			t.Errorf("Python rejects budget %v", left)
		}
		clicks := []domain.Click{{X: 20, Y: 30}}
		if bad.Load() {
			clicks[0].X = 330
		}
		json.NewEncoder(w).Encode(map[string]any{"status": "solved", "clicks": clicks})
	}))
	defer server.Close()
	c := captcha.New(server.URL, "synthetic-ocr-token", 10*time.Second)
	ch := domain.Challenge{Image: testutil.Image(330, 160), HintImage: testutil.Image(60, 30), RequiredCount: 1, ImageWidth: 330, ImageHeight: 160, ExpiresAt: time.Now().Add(45 * time.Second)}
	if _, e := c.Booking(context.Background(), ch, "operation"); e != nil {
		t.Fatal(e)
	}
	bad.Store(true)
	if _, e := c.Booking(context.Background(), ch, "operation"); domain.SafeError(e).Code != "INVALID_ARGUMENT" {
		t.Fatal("bad solver coordinate accepted", e)
	}
}
func TestImageAndClickLimits(t *testing.T) {
	for _, v := range []string{"invalid$", testutil.Image(2049, 1), "data:image/svg+xml;base64,AA=="} {
		if _, _, _, e := captcha.ImageBytes(v); e == nil {
			t.Fatal("invalid image accepted")
		}
	}
	ch := domain.Challenge{RequiredCount: 2, ImageWidth: 330, ImageHeight: 160, ExpiresAt: time.Now().Add(time.Minute)}
	for _, clicks := range [][]domain.Click{{{X: 1, Y: 1}}, {{X: 1, Y: 1}, {X: 1, Y: 1}}, {{X: -1, Y: 0}, {X: 2, Y: 2}}, {{X: 330, Y: 0}, {X: 2, Y: 2}}} {
		if e := captcha.ValidateClicks(ch, clicks, time.Now()); e == nil {
			t.Fatal("invalid clicks accepted")
		}
	}
}
