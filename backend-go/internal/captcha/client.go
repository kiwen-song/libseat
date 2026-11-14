package captcha

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"libseat/backend/internal/domain"
)

type Solver interface {
	Available() bool
	Health(context.Context) (bool, error)
	Login(context.Context, string, time.Time, string) (string, error)
	Booking(context.Context, domain.Challenge, string) ([]domain.Click, error)
}
type Client struct {
	URL, Token string
	HTTP       *http.Client
	Now        func() time.Time
	Observe    func(string, time.Duration, string)
	slots      chan struct{}
	mu         sync.Mutex
	failures   int
	openUntil  time.Time
}

func New(origin, token string, timeout time.Duration) *Client {
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	return &Client{URL: strings.TrimRight(origin, "/"), Token: token, Now: time.Now, HTTP: &http.Client{Timeout: timeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, slots: make(chan struct{}, 1)}
}
func (c *Client) clock() time.Time { return c.Now().UTC() }
func (c *Client) Available() bool  { return c.URL != "" && c.Token != "" }
func unavailable() *domain.Error {
	e := domain.Err(503, "OCR_UNAVAILABLE", "自动验证码识别服务不可用")
	e.Kind = "ocr"
	e.Retryable = true
	return e
}

type Result struct {
	Status       string         `json:"status"`
	Answer       string         `json:"answer"`
	Clicks       []domain.Click `json:"clicks"`
	Reason       string         `json:"reason"`
	ElapsedMS    int            `json:"elapsed_ms"`
	ModelVersion string         `json:"model_version"`
}

func ImageBytes(value string) ([]byte, int, int, error) {
	if strings.HasPrefix(value, "data:") {
		i := strings.Index(value, ",")
		if i < 0 || i > 64 || (!strings.HasPrefix(value, "data:image/png;base64,") && !strings.HasPrefix(value, "data:image/jpeg;base64,") && !strings.HasPrefix(value, "data:image/jpg;base64,")) {
			return nil, 0, 0, domain.Invalid("验证码图片格式无效")
		}
		value = value[i+1:]
	}
	if len(value) > 700000 {
		return nil, 0, 0, domain.Invalid("验证码图片过大")
	}
	b, e := base64.StdEncoding.Strict().DecodeString(value)
	if e != nil || len(b) > 512<<10 {
		return nil, 0, 0, domain.Invalid("验证码图片编码无效")
	}
	c, format, e := image.DecodeConfig(bytes.NewReader(b))
	if e != nil || (format != "png" && format != "jpeg") || c.Width < 1 || c.Height < 1 || c.Width > 2048 || c.Height > 2048 || c.Width*c.Height > 1<<20 {
		return nil, 0, 0, domain.Invalid("验证码图片尺寸或格式无效")
	}
	return b, c.Width, c.Height, nil
}
func ValidateClicks(ch domain.Challenge, clicks []domain.Click, now time.Time) error {
	if !now.Before(ch.ExpiresAt) {
		return domain.Err(410, "CHALLENGE_EXPIRED", "验证码本地预算已过期")
	}
	if ch.RequiredCount < 1 || ch.RequiredCount > 3 || len(clicks) != ch.RequiredCount {
		return domain.Invalid("点选数量必须与提示一致")
	}
	seen := map[domain.Click]bool{}
	for _, p := range clicks {
		if p.X < 0 || p.Y < 0 || p.X >= ch.ImageWidth || p.Y >= ch.ImageHeight || seen[p] {
			return domain.Invalid("点选坐标越界或重复")
		}
		seen[p] = true
	}
	return nil
}
func (c *Client) Health(ctx context.Context) (bool, error) {
	if !c.Available() {
		return false, unavailable()
	}
	req, e := http.NewRequestWithContext(ctx, "GET", c.URL+"/internal/healthz", nil)
	if e != nil {
		return false, unavailable()
	}
	req.Header.Set("Authorization", "Bearer "+c.Token)
	r, e := c.HTTP.Do(req)
	if e != nil {
		return false, unavailable()
	}
	defer r.Body.Close()
	var v struct {
		Ready bool `json:"ready"`
	}
	if r.StatusCode != 200 || json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&v) != nil || !v.Ready {
		return false, unavailable()
	}
	return true, nil
}
func (c *Client) solve(ctx context.Context, path string, payload any) (Result, error) {
	var result Result
	if !c.Available() {
		return result, unavailable()
	}
	c.mu.Lock()
	open := time.Now().Before(c.openUntil)
	c.mu.Unlock()
	if open {
		return result, unavailable()
	}
	select {
	case c.slots <- struct{}{}:
		defer func() { <-c.slots }()
	case <-ctx.Done():
		return result, unavailable()
	}
	b, e := json.Marshal(payload)
	if e != nil {
		return result, domain.Invalid("识别请求无效")
	}
	req, e := http.NewRequestWithContext(ctx, "POST", c.URL+path, bytes.NewReader(b))
	if e != nil {
		return result, unavailable()
	}
	req.Header.Set("Authorization", "Bearer "+c.Token)
	req.Header.Set("Content-Type", "application/json")
	r, e := c.HTTP.Do(req)
	success := false
	if e == nil {
		defer r.Body.Close()
		if r.StatusCode == 200 && json.NewDecoder(io.LimitReader(r.Body, 16384)).Decode(&result) == nil {
			success = true
		}
	}
	c.mu.Lock()
	if success {
		c.failures = 0
		c.openUntil = time.Time{}
	} else {
		c.failures++
		if c.failures >= 3 {
			c.openUntil = time.Now().Add(30 * time.Second)
		}
	}
	c.mu.Unlock()
	if !success {
		return result, unavailable()
	}
	if result.Status != "solved" {
		e := domain.Err(422, "CAPTCHA_ABSTAINED", "自动识别证据不足，已放弃此图")
		e.Kind = "captcha"
		e.Retryable = true
		return result, e
	}
	return result, nil
}
func (c *Client) Login(ctx context.Context, value string, deadline time.Time, id string) (string, error) {
	started := time.Now()
	kind := "failed"
	defer func() {
		if c.Observe != nil {
			c.Observe("login", time.Since(started), kind)
		}
	}()
	b, _, _, e := ImageBytes(value)
	if e != nil {
		return "", e
	}
	deadline = minDeadline(deadline, c.clock().Add(min(c.HTTP.Timeout, 30*time.Second)))
	work, cancel := context.WithTimeout(ctx, deadline.Sub(c.clock()))
	defer cancel()
	r, e := c.solve(work, "/internal/v1/solve/login", map[string]any{"image_base64": base64.StdEncoding.EncodeToString(b), "request_id": id, "deadline": deadline.UTC().Format(time.RFC3339Nano)})
	if e != nil {
		if domain.SafeError(e).Code == "CAPTCHA_ABSTAINED" {
			kind = "abstained"
		}
		return "", e
	}
	if len(r.Answer) != 4 {
		return "", domain.Invalid("识别器返回了非法登录答案")
	}
	for _, s := range r.Answer {
		if !(s >= 'a' && s <= 'z' || s >= 'A' && s <= 'Z' || s >= '0' && s <= '9') {
			return "", domain.Invalid("识别器返回了非法登录答案")
		}
	}
	kind = "solved"
	return r.Answer, nil
}
func (c *Client) Booking(ctx context.Context, ch domain.Challenge, id string) ([]domain.Click, error) {
	started := time.Now()
	kind := "failed"
	defer func() {
		if c.Observe != nil {
			c.Observe("booking", time.Since(started), kind)
		}
	}()
	b, _, _, e := ImageBytes(ch.Image)
	if e != nil {
		return nil, e
	}
	hint, _, _, e := ImageBytes(ch.HintImage)
	if e != nil {
		return nil, e
	}
	if ch.ExpiresAt.Sub(c.clock()) < 2*time.Second {
		return nil, domain.Err(410, "CHALLENGE_EXPIRED", "验证码剩余预算不足")
	}
	deadline := minDeadline(ch.ExpiresAt, c.clock().Add(min(c.HTTP.Timeout, 30*time.Second)))
	work, cancel := context.WithTimeout(ctx, deadline.Sub(c.clock()))
	defer cancel()
	r, e := c.solve(work, "/internal/v1/solve/booking", map[string]any{"image_base64": base64.StdEncoding.EncodeToString(b), "hint_image_base64": base64.StdEncoding.EncodeToString(hint), "required_count": ch.RequiredCount, "request_id": id, "deadline": deadline.UTC().Format(time.RFC3339Nano)})
	if e != nil {
		if domain.SafeError(e).Code == "CAPTCHA_ABSTAINED" {
			kind = "abstained"
		}
		return nil, e
	}
	if e = ValidateClicks(ch, r.Clicks, c.clock()); e != nil {
		return nil, e
	}
	kind = "solved"
	return r.Clicks, nil
}
func minDeadline(a, b time.Time) time.Time {
	if a.Before(b) {
		return a
	}
	return b
}
