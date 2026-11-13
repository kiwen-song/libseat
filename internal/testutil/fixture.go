// Package testutil implements an isolated synthetic school HTTP protocol and OCR
// endpoint. Production code never imports this package.
package testutil

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/captcha"
	"libseat/backend/internal/config"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/provider/lnu"
	"libseat/backend/internal/repository/sqlite"
	"libseat/backend/internal/service"
)

type Fixture struct {
	mu                                   sync.Mutex
	Server, OCR                          *httptest.Server
	Now                                  func() time.Time
	Dates                                []string
	Tokens                               map[string]string
	ReservationsByUser                   map[string][]map[string]any
	Calls                                map[string]int
	BookCalls, ActionCalls, LoginCalls   int
	BookResponseLost, ActionResponseLost bool
	VisibilityDelay                      int
	RemainingDelay                       int
	CaptchaRejects                       int
	BookRejects                          int
	OCRAbstain                           bool
	CaptchaCount                         int
	SeatNames                            []string
	BookBlock                            <-chan struct{}
	BookEntered                          chan struct{}
}

func Image(width, height int) string {
	im := image.NewRGBA(image.Rect(0, 0, width, height))
	for x := 0; x < width; x++ {
		for y := 0; y < height; y++ {
			im.Set(x, y, color.White)
		}
	}
	var b bytes.Buffer
	png.Encode(&b, im)
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(b.Bytes())
}
func New(t testing.TB) *Fixture {
	t.Helper()
	now := time.Date(2026, 11, 7, 0, 0, 0, 0, time.UTC)
	f := &Fixture{Now: func() time.Time { return now }, Dates: []string{"2026-11-07", "2026-11-08"}, Tokens: map[string]string{}, ReservationsByUser: map[string][]map[string]any{}, Calls: map[string]int{}, CaptchaCount: 1, SeatNames: []string{"64", "65"}}
	f.Server = httptest.NewServer(http.HandlerFunc(f.serve))
	f.OCR = httptest.NewServer(http.HandlerFunc(f.ocr))
	t.Cleanup(f.Server.Close)
	t.Cleanup(f.OCR.Close)
	return f
}
func decrypt(value string) string {
	b, e := base64.StdEncoding.DecodeString(strings.TrimSuffix(value, "_encrypt"))
	if e != nil || len(b) == 0 || len(b)%16 != 0 {
		return ""
	}
	block, _ := aes.NewCipher([]byte("server_date_time"))
	out := make([]byte, len(b))
	cipher.NewCBCDecrypter(block, []byte("client_date_time")).CryptBlocks(out, b)
	n := int(out[len(out)-1])
	if n < 1 || n > 16 {
		return ""
	}
	return string(out[:len(out)-n])
}
func reply(w http.ResponseWriter, data any) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"status": "success", "code": "0", "data": data})
}
func rejected(w http.ResponseWriter, code, msg string) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"status": "fail", "code": code, "message": msg})
}
func (f *Fixture) serve(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	path := r.URL.Path
	f.Calls[path]++
	if path == "/auth/createCaptcha" {
		json.NewEncoder(w).Encode(map[string]any{"captchaId": "synthetic-login-cap", "captchaImage": Image(100, 40)})
		return
	}
	if path == "/rest/v2/settings" {
		reply(w, map[string]any{"isCaptchaOpen": true, "maxHour": 6, "buildingOpenClose": [][]any{{"2", "06:00", "22:00"}}})
		return
	}
	if path == "/rest/auth" {
		f.LoginCalls++
		username := decrypt(r.Header.Get("username"))
		password := decrypt(r.Header.Get("password"))
		if username == "" || password != "pw" || r.URL.Query().Get("answer") != "abcd" {
			rejected(w, "12", "用户名或密码不正确")
			return
		}
		if r.Header.Get("username") != r.URL.Query().Get("username") || r.Header.Get("password") != r.URL.Query().Get("password") {
			rejected(w, "20", "bad header/query encoding")
			return
		}
		token := "school-" + auth.Token()
		f.Tokens[token] = username
		reply(w, map[string]string{"token": token})
		return
	}
	token := r.Header.Get("Authorization")
	username, ok := f.Tokens[token]
	if !ok {
		rejected(w, "12", "expired")
		return
	}
	if !strings.HasPrefix(path, "/cap/checkCaptcha") && r.URL.Query().Get("token") != token {
		rejected(w, "12", "missing query token")
		return
	}
	if r.Header.Get("X-hmac-request-key") != lnu.Signature("synthetic-signing-key", r.Header.Get("X-request-id"), parseInt64(r.Header.Get("X-request-date")), r.Method) {
		rejected(w, "20", "signature")
		return
	}
	switch {
	case path == "/rest/v2/user":
		reply(w, map[string]any{"id": "school-user-" + username, "username": username, "name": "测试读者"})
	case path == "/rest/v2/free/filters":
		reply(w, map[string]any{"dates": f.Dates, "buildings": [][]any{{"2", "崇山校区图书馆"}}, "rooms": [][]any{{"29", "三楼理科书库", "2", 3}, {"30", "三楼智慧研修空间", "2", 3}}})
	case strings.HasPrefix(path, "/rest/v2/room/floors/"):
		reply(w, []map[string]any{{"floorId": "3", "floorNum": 3, "floorName": "3楼层", "buildingId": "2"}})
	case strings.HasPrefix(path, "/rest/v2/room/stats2/"):
		reply(w, []map[string]any{{"roomId": "29", "room": "三楼理科书库", "floor": 3, "maxHour": 6, "free": 100, "totalSeats": 140}, {"roomId": "30", "room": "三楼智慧研修空间", "floor": 3, "maxHour": 6, "free": 60, "totalSeats": 100}})
	case strings.HasPrefix(path, "/rest/v2/room/layoutByDate/"):
		reply(w, map[string]any{"id": "29", "name": "三楼理科书库", "rows": 1, "cols": 2, "layout": map[string]any{"0": map[string]any{"id": "seat-64", "name": "64", "type": "seat", "enabled": true, "status": "FREE"}}})
	case strings.HasPrefix(path, "/rest/v2/searchSeats/"):
		room := r.URL.Query().Get("roomId")
		if room == "" {
			room = "29"
		}
		values := []map[string]any{}
		for _, name := range f.SeatNames {
			values = append(values, map[string]any{"id": "seat-" + name, "name": name, "roomId": room, "roomName": "三楼理科书库", "buildingId": "2", "type": "seat", "enabled": true})
		}
		reply(w, map[string]any{"seats": values})
	case strings.HasPrefix(path, "/rest/v2/startTimesForSeat/"):
		values := []map[string]any{{"id": "now", "value": "现在"}}
		for m := 360; m <= 1260; m += 60 {
			values = append(values, map[string]any{"id": strconv.Itoa(m), "value": domain.HM(m)})
		}
		reply(w, map[string]any{"startTimes": values})
	case strings.HasPrefix(path, "/rest/v2/endTimesForSeat/"):
		parts := strings.Split(path, "/")
		start := parts[len(parts)-1]
		begin, _ := strconv.Atoi(start)
		if start == "now" {
			at := f.Now().In(mustLocation())
			begin = at.Hour()*60 + at.Minute()
		}
		values := []map[string]any{}
		for m := ((begin / 60) + 1) * 60; m <= min(1320, begin+360); m += 60 {
			values = append(values, map[string]any{"id": strconv.Itoa(m), "value": domain.HM(m)})
		}
		reply(w, map[string]any{"endTimes": values})
	case strings.HasPrefix(path, "/cap/captcha/"):
		json.NewEncoder(w).Encode(map[string]any{"status": "OK", "token": "synthetic-book-cap-" + auth.Token(), "wordCheckCount": f.CaptchaCount, "image": Image(330, 160), "wordImage": Image(60, 30)})
	case path == "/cap/checkCaptcha":
		b, e := base64.StdEncoding.DecodeString(r.URL.Query().Get("a"))
		var clicks []domain.Click
		if e != nil || json.Unmarshal(b, &clicks) != nil || len(clicks) != f.CaptchaCount || r.URL.Query().Get("userId") != "school-user-"+username || r.URL.Query().Get("username") != username {
			rejected(w, "1", "验证码不正确")
			return
		}
		if f.CaptchaRejects > 0 {
			f.CaptchaRejects--
			rejected(w, "1", "验证码不正确")
			return
		}
		reply(w, nil)
	case path == "/rest/v2/freeBook":
		f.BookCalls++
		if f.BookRejects > 0 {
			f.BookRejects--
			rejected(w, "1", "座位已被占")
			return
		}
		r.ParseForm()
		if r.PostForm.Get("seat") == "" || r.PostForm.Get("authid") == "" || r.PostForm.Get("username") != username {
			rejected(w, "1", "非法字段")
			return
		}
		if f.BookEntered != nil {
			select {
			case f.BookEntered <- struct{}{}:
			default:
			}
		}
		if f.BookBlock != nil {
			f.mu.Unlock()
			select {
			case <-f.BookBlock:
			case <-r.Context().Done():
			}
			f.mu.Lock()
		}
		begin, _ := strconv.Atoi(r.PostForm.Get("startTime"))
		if begin == -1 {
			at := f.Now().In(mustLocation())
			begin = at.Hour()*60 + at.Minute()
		}
		end, _ := strconv.Atoi(r.PostForm.Get("endTime"))
		name := strings.TrimPrefix(r.PostForm.Get("seat"), "seat-")
		f.ReservationsByUser[username] = append(f.ReservationsByUser[username], map[string]any{"id": fmt.Sprintf("upstream-%s-%d", username, f.BookCalls), "onDate": r.PostForm.Get("date"), "begin": begin, "end": end, "seatId": r.PostForm.Get("seat"), "seatName": name, "roomId": "29", "roomName": "三楼理科书库", "buildingId": "2", "buildingName": "崇山校区图书馆", "status": "RESERVE", "location": "崇山校区图书馆3层三楼理科书库，座位号" + name})
		f.RemainingDelay = f.VisibilityDelay
		if f.BookResponseLost {
			h := w.(http.Hijacker)
			conn, _, _ := h.Hijack()
			conn.Close()
			return
		}
		reply(w, map[string]any{"id": "untrusted-submit-response-id"})
	case path == "/rest/v2/user/reservations":
		if f.RemainingDelay > 0 {
			f.RemainingDelay--
			reply(w, nil)
			return
		}
		values := []map[string]any{}
		for _, v := range f.ReservationsByUser[username] {
			if v["status"] != "CANCELLED" && v["status"] != "STOP" {
				values = append(values, v)
			}
		}
		reply(w, values)
	case strings.HasPrefix(path, "/rest/v2/history/"):
		if f.RemainingDelay > 0 {
			reply(w, nil)
			return
		}
		parts := strings.Split(path, "/")
		if parts[len(parts)-2] != "1" {
			reply(w, nil)
			return
		}
		reply(w, map[string]any{"reservations": f.ReservationsByUser[username]})
	case strings.HasPrefix(path, "/rest/v2/checkIn/") || strings.HasPrefix(path, "/rest/v2/leave/") || strings.HasPrefix(path, "/rest/v2/stop/") || strings.HasPrefix(path, "/rest/v2/cancel/"):
		f.ActionCalls++
		parts := strings.Split(path, "/")
		id := parts[len(parts)-1]
		action := parts[len(parts)-2]
		found := false
		for _, v := range f.ReservationsByUser[username] {
			if v["id"] == id {
				found = true
				v["status"] = map[string]string{"checkIn": "IN_USE", "leave": "AWAY", "stop": "STOP", "cancel": "CANCELLED"}[action]
			}
		}
		if !found {
			rejected(w, "1", "no reservation")
			return
		}
		if f.ActionResponseLost {
			conn, _, _ := w.(http.Hijacker).Hijack()
			conn.Close()
			return
		}
		reply(w, nil)
	default:
		rejected(w, "99", "unknown fixture path")
	}
}
func parseInt64(s string) int64    { n, _ := strconv.ParseInt(s, 10, 64); return n }
func mustLocation() *time.Location { l, _ := time.LoadLocation("Asia/Shanghai"); return l }
func (f *Fixture) ocr(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if r.Header.Get("Authorization") != "Bearer synthetic-internal-token-32-bytes-long" {
		w.WriteHeader(401)
		return
	}
	if r.URL.Path == "/internal/healthz" {
		json.NewEncoder(w).Encode(map[string]any{"ready": true, "model_version": "fixture"})
		return
	}
	var v map[string]any
	json.NewDecoder(r.Body).Decode(&v)
	if f.OCRAbstain {
		json.NewEncoder(w).Encode(map[string]any{"status": "abstained", "reason": "fixture-abstention"})
		return
	}
	if strings.HasSuffix(r.URL.Path, "/login") {
		json.NewEncoder(w).Encode(map[string]any{"status": "solved", "answer": "abcd", "elapsed_ms": 1, "model_version": "fixture"})
		return
	}
	count := int(v["required_count"].(float64))
	clicks := []domain.Click{}
	for i := 0; i < count; i++ {
		clicks = append(clicks, domain.Click{X: 20 + i*30, Y: 30})
	}
	json.NewEncoder(w).Encode(map[string]any{"status": "solved", "clicks": clicks, "elapsed_ms": 1, "model_version": "fixture"})
}
func (f *Fixture) Counts() (int, int, int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.BookCalls, f.ActionCalls, f.LoginCalls
}
func (f *Fixture) Configure(fn func(*Fixture)) { f.mu.Lock(); defer f.mu.Unlock(); fn(f) }

func Service(t testing.TB, f *Fixture) (*service.Service, *sqlite.Store) {
	t.Helper()
	return ServiceAt(t, f, filepath.Join(t.TempDir(), "libseat.db"))
}
func ServiceAt(t testing.TB, f *Fixture, path string) (*service.Service, *sqlite.Store) {
	t.Helper()
	db, e := sqlite.Open(path)
	if e != nil {
		t.Fatal(e)
	}
	if e = db.Migrate(context.Background()); e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { db.Close() })
	cfg := config.Config{DatabasePath: path, Timezone: "Asia/Shanghai", KeyID: "test", Keys: map[string][]byte{"test": bytes.Repeat([]byte{1}, 32)}, FingerprintKey: bytes.Repeat([]byte{2}, 32), OpsToken: "synthetic-ops-token-32-bytes-long", AccessTTL: 15 * time.Minute, RefreshTTL: 30 * 24 * time.Hour, ProviderTimeout: 2 * time.Second, OCRTimeout: 2 * time.Second, LeaseTTL: 6 * time.Second, ScanInterval: 10 * time.Millisecond, ReconcileInterval: 10 * time.Millisecond, MaxTaskWindow: 10 * time.Minute, EventRetention: 30 * 24 * time.Hour, IdempotencyRetention: 30 * 24 * time.Hour, WorkerConcurrency: 2, MaxBodyBytes: 1 << 20}
	crypto, e := auth.NewCipher(cfg.KeyID, cfg.Keys)
	if e != nil {
		t.Fatal(e)
	}
	provider, e := lnu.New(lnu.Options{BaseURL: f.Server.URL, HMACSecret: "synthetic-signing-key", AESKey: "server_date_time", AESIV: "client_date_time", Timeout: 2 * time.Second, Now: f.Now})
	if e != nil {
		t.Fatal(e)
	}
	solver := captcha.New(f.OCR.URL, "synthetic-internal-token-32-bytes-long", 2*time.Second)
	solver.Now = f.Now
	s := service.New(db, provider, solver, crypto, cfg, slog.New(slog.NewJSONHandler(io.Discard, nil)))
	s.Now = f.Now
	return s, db
}
func Login(t testing.TB, s *service.Service, username string, remember bool) domain.AuthTokens {
	t.Helper()
	v, e := s.Login(context.Background(), service.LoginInput{ProviderID: "lnu", SchoolUsername: username, Password: "pw", RememberCredential: remember, Device: domain.DeviceInfo{InstallationID: "phone-" + username, Platform: "android"}, Verification: domain.Verification{Mode: "auto"}})
	if e != nil {
		t.Fatal(e)
	}
	return v
}
func Arrangement(account string) domain.Arrangement {
	return domain.Arrangement{ProviderAccountID: account, BookingDate: "2026-11-07", Timezone: "Asia/Shanghai", StartMode: "fixed", StartTime: "08:00", DurationMinutes: 180, Targets: []domain.Target{{BuildingID: "2", RoomID: "29", SeatNames: []string{"64", "65"}}}, Fallback: domain.Fallback{MinDurationMinutes: 60}}
}
func Command(user, method, path, key string, body any) sqlite.Command {
	b, _ := json.Marshal(body)
	return sqlite.Command{User: user, Method: method, Path: path, Key: key, Fingerprint: auth.Fingerprint(bytes.Repeat([]byte{2}, 32), b)}
}
func TaskInput(account string, now time.Time) service.TaskCreate {
	return service.TaskCreate{Kind: "reservation", ProviderAccountID: account, RunAt: now, DeadlineAt: now.Add(5 * time.Minute), Timezone: "Asia/Shanghai", Arrangement: service.TaskArrangement{BookingDate: "2026-11-07", StartMode: "fixed", StartTime: "08:00", DurationMinutes: 180, Targets: []domain.Target{{BuildingID: "2", RoomID: "29", SeatNames: []string{"64"}}}, Fallback: domain.Fallback{MinDurationMinutes: 60}}}
}
