package lnu

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/provider"
)

type Effect string

const Read Effect = "read"
const Authenticate Effect = "authenticate"
const Captcha Effect = "captcha"
const Write Effect = "write"

type Options struct {
	BaseURL, HMACSecret, AESKey, AESIV       string
	Timeout, GlobalInterval, AccountInterval time.Duration
	Transport, WriteTransport                http.RoundTripper
	Now                                      func() time.Time
	RequestID                                func() string
	Observe                                  func(Effect, time.Duration, string)
}
type Client struct {
	base            *url.URL
	secret, key, iv string
	read, write     *http.Client
	now             func() time.Time
	id              func() string
	limiter         limiter
	observe         func(Effect, time.Duration, string)
	admission       chan struct{}
	timeout         time.Duration
}
type limiter struct {
	mu              sync.Mutex
	next            time.Time
	accounts        map[string]time.Time
	global, account time.Duration
}

func (l *limiter) wait(ctx context.Context, account string) error {
	l.mu.Lock()
	now := time.Now()
	at := now
	if l.next.After(at) {
		at = l.next
	}
	if _, exists := l.accounts[account]; account != "" && !exists && len(l.accounts) >= 4096 {
		for k, v := range l.accounts {
			if !v.After(now) {
				delete(l.accounts, k)
			}
		}
		if len(l.accounts) >= 4096 {
			l.mu.Unlock()
			return domain.Err(429, "RATE_LIMITED", "学校账号调度队列已满")
		}
	}
	if last := l.accounts[account]; last.After(at) {
		at = last
	}
	l.next = at.Add(l.global)
	if account != "" {
		l.accounts[account] = at.Add(l.account)
	}
	l.mu.Unlock()
	if wait := time.Until(at); wait > 0 {
		timer := time.NewTimer(wait)
		defer timer.Stop()
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-timer.C:
		}
	}
	return ctx.Err()
}

func New(o Options) (*Client, error) {
	u, e := url.Parse(o.BaseURL)
	if e != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return nil, fmt.Errorf("invalid provider origin")
	}
	if len(o.AESKey) != 16 || len(o.AESIV) != 16 || o.HMACSecret == "" {
		return nil, fmt.Errorf("invalid provider protocol configuration")
	}
	if o.Now == nil {
		o.Now = time.Now
	}
	if o.RequestID == nil {
		o.RequestID = func() string { return auth.ID("") }
	}
	if o.Timeout <= 0 {
		o.Timeout = 20 * time.Second
	}
	if o.Transport == nil {
		t := http.DefaultTransport.(*http.Transport).Clone()
		t.MaxIdleConnsPerHost = 4
		o.Transport = t
	}
	if o.WriteTransport == nil {
		t := http.DefaultTransport.(*http.Transport).Clone()
		t.DisableKeepAlives = true
		o.WriteTransport = t
	}
	redirect := func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	return &Client{base: u, secret: o.HMACSecret, key: o.AESKey, iv: o.AESIV, read: &http.Client{Transport: o.Transport, Timeout: o.Timeout, CheckRedirect: redirect}, write: &http.Client{Transport: o.WriteTransport, Timeout: o.Timeout, CheckRedirect: redirect}, now: o.Now, id: o.RequestID, limiter: limiter{accounts: map[string]time.Time{}, global: o.GlobalInterval, account: o.AccountInterval}, observe: o.Observe, admission: make(chan struct{}, 4), timeout: o.Timeout}, nil
}

func Encrypt(plain, key, iv string) (string, error) {
	if len(key) != 16 || len(iv) != 16 {
		return "", fmt.Errorf("invalid AES parameters")
	}
	b, e := aes.NewCipher([]byte(key))
	if e != nil {
		return "", e
	}
	p := []byte(plain)
	n := aes.BlockSize - len(p)%aes.BlockSize
	p = append(p, bytes.Repeat([]byte{byte(n)}, n)...)
	out := make([]byte, len(p))
	cipher.NewCBCEncrypter(b, []byte(iv)).CryptBlocks(out, p)
	return base64.StdEncoding.EncodeToString(out), nil
}
func Signature(secret, id string, date int64, method string) string {
	h := hmac.New(sha256.New, []byte(secret))
	fmt.Fprintf(h, "seat::%s::%d::%s", id, date, strings.ToUpper(method))
	return hex.EncodeToString(h.Sum(nil))
}

type reply map[string]json.RawMessage

func text(raw json.RawMessage) string {
	if len(raw) == 0 || string(raw) == "null" {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s
	}
	var n json.Number
	if json.Unmarshal(raw, &n) == nil {
		return n.String()
	}
	return ""
}
func ok(r reply) bool {
	return string(r["status"]) == "true" || text(r["status"]) == "success" || text(r["status"]) == "OK"
}
func object(raw json.RawMessage) (map[string]json.RawMessage, error) {
	if len(raw) == 0 || string(raw) == "null" {
		return map[string]json.RawMessage{}, nil
	}
	var o map[string]json.RawMessage
	if json.Unmarshal(raw, &o) != nil || o == nil {
		return nil, protocol()
	}
	return o, nil
}
func protocol() *domain.Error {
	e := domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校返回的内容与已知协议不符")
	e.Kind = "protocol"
	return e
}
func rejection(r reply) *domain.Error {
	code := text(r["code"])
	msg := text(r["message"]) + text(r["msg"])
	e := domain.Err(502, "UPSTREAM_REJECTED", "学校明确拒绝此请求")
	e.Kind = "rejected"
	e.Rejected = true
	if len(code) < 24 && code != "" {
		e.Details = map[string]any{"upstream_code": code}
	}
	switch {
	case code == "12":
		e.Code = "SCHOOL_AUTH_FAILED"
		e.HTTPStatus = 422
		e.Message = "学校会话已失效或认证被拒"
		e.Kind = "auth"
	case code == "20":
		e.Code = "UPSTREAM_SIGNATURE_ERROR"
		e.Message = "学校请求签名或服务器时钟校验失败"
		e.Kind = "signature"
	case strings.Contains(msg, "验证码") || strings.Contains(msg, "captcha"):
		e.Code = "CAPTCHA_REJECTED"
		e.Message = "学校未接受验证码"
		e.Kind = "captcha"
	case code == "1" || strings.Contains(msg, "被预约") || strings.Contains(msg, "已被占"):
		e.Code = "SEAT_UNAVAILABLE"
		e.Message = "该座位或时间项已不可用"
		e.Kind = "occupied"
		e.Retryable = true
	case strings.Contains(msg, "未开放") || strings.Contains(msg, "未放开"):
		e.Code = "BOOKING_NOT_OPEN"
		e.Message = "该日期尚未开放预约"
		e.Kind = "not_open"
		e.Retryable = true
	}
	return e
}
func (c *Client) request(ctx context.Context, path, method string, session domain.SchoolSession, query, form url.Values, signed bool, effect Effect) (result reply, err error) {
	ctx, cancel := context.WithTimeout(ctx, c.timeout)
	defer cancel()
	started := time.Now()
	defer func() {
		if c.observe != nil {
			kind := "ok"
			if err != nil {
				kind = domain.SafeError(err).Kind
			}
			c.observe(effect, time.Since(started), kind)
		}
	}()
	select {
	case c.admission <- struct{}{}:
		defer func() { <-c.admission }()
	case <-ctx.Done():
		return nil, notSent(ctx, ctx.Err(), effect)
	}
	if e := c.limiter.wait(ctx, session.AccountID); e != nil {
		return nil, notSent(ctx, e, effect)
	}
	u, e := url.Parse(strings.TrimRight(c.base.String(), "/") + path)
	if e != nil || u.Host != c.base.Host || u.Scheme != c.base.Scheme {
		return nil, protocol()
	}
	q := u.Query()
	for k, values := range query {
		for _, v := range values {
			if v != "" {
				q.Add(k, v)
			}
		}
	}
	if session.Token != "" && !q.Has("token") {
		q.Set("token", session.Token)
	}
	u.RawQuery = q.Encode()
	var body io.Reader
	if form != nil {
		body = strings.NewReader(form.Encode())
	}
	req, e := http.NewRequestWithContext(ctx, method, u.String(), body)
	if e != nil {
		return nil, protocol()
	}
	req.Header.Set("loginType", "PC")
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Accept-Language", "zh-CN,zh;q=0.9")
	req.Header.Set("Referer", strings.TrimRight(c.base.String(), "/")+"/libseat/")
	req.Header.Set("Origin", strings.TrimRight(c.base.String(), "/"))
	req.Header.Set("User-Agent", "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36")
	if session.Token != "" {
		req.Header.Set("Authorization", session.Token)
	}
	if effect == Authenticate {
		req.Header.Set("username", q.Get("username"))
		req.Header.Set("password", q.Get("password"))
	}
	if form != nil {
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded;charset=UTF-8;application/json")
	}
	if signed {
		id := c.id()
		date := c.now().UnixMilli()
		req.Header.Set("X-request-id", id)
		req.Header.Set("X-request-date", strconv.FormatInt(date, 10))
		req.Header.Set("X-hmac-request-key", Signature(c.secret, id, date, method))
	}
	if e := ctx.Err(); e != nil {
		return nil, notSent(ctx, e, effect)
	}
	if effect == Write {
		if e := provider.BeforeSend(ctx); e != nil {
			return nil, notSent(ctx, e, effect)
		}
	}
	client := c.read
	if effect != Read {
		client = c.write
		req.Close = true
		req.GetBody = nil
	}
	res, e := client.Do(req)
	if e != nil {
		failure := network(ctx, e)
		failure.Retryable = effect == Read
		return nil, failure
	}
	defer res.Body.Close()
	if res.StatusCode == http.StatusUnauthorized {
		v := rejection(reply{"code": json.RawMessage(`"12"`)})
		return nil, v
	}
	if res.StatusCode == 429 {
		v := domain.Err(429, "RATE_LIMITED", "学校请求已限流")
		v.Kind = "rate"
		v.Retryable = effect == Read
		return nil, v
	}
	b, e := io.ReadAll(io.LimitReader(res.Body, (4<<20)+1))
	if e != nil {
		return nil, network(ctx, e)
	}
	if len(b) > 4<<20 {
		return nil, protocol()
	}
	var r reply
	if json.Unmarshal(b, &r) != nil || r == nil {
		return nil, protocol()
	}
	if code := text(r["code"]); code == "12" || code == "20" {
		return nil, rejection(r)
	}
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		v := domain.Err(503, "PROVIDER_UNAVAILABLE", "学校服务暂时不可用")
		v.Kind = "network"
		v.Retryable = effect == Read
		return nil, v
	}
	return r, nil
}
func notSent(ctx context.Context, cause error, effect Effect) *domain.Error {
	e := network(ctx, cause)
	if safe := domain.SafeError(cause); safe.Code == "RATE_LIMITED" {
		e = safe
	}
	if effect == Write {
		e.Code, e.Message, e.Rejected = "REQUEST_NOT_SENT", "本次学校写请求在发送前停止，可按预算重试", true
	}
	return e
}
func network(ctx context.Context, e error) *domain.Error {
	status, code := 503, "PROVIDER_UNAVAILABLE"
	if ctx.Err() == context.DeadlineExceeded || strings.Contains(e.Error(), "Timeout") || strings.Contains(e.Error(), "deadline") {
		status, code = 504, "UPSTREAM_TIMEOUT"
	}
	v := domain.Err(status, code, "无法完成学校网络请求")
	v.Kind = "network"
	v.Retryable = true
	return v
}
func (c *Client) data(ctx context.Context, path, method string, s domain.SchoolSession, q, f url.Values, signed bool, effect Effect) (json.RawMessage, error) {
	r, e := c.request(ctx, path, method, s, q, f, signed, effect)
	if e != nil {
		return nil, e
	}
	if !ok(r) {
		return nil, rejection(r)
	}
	return r["data"], nil
}
func segment(s string) string { return url.PathEscape(s) }

func (c *Client) LoginCaptcha(ctx context.Context) (domain.SchoolCaptcha, error) {
	r, e := c.request(ctx, "/auth/createCaptcha", "GET", domain.SchoolSession{}, nil, nil, false, Captcha)
	if e != nil {
		return domain.SchoolCaptcha{}, e
	}
	v := domain.SchoolCaptcha{Token: text(r["captchaId"]), Image: text(r["captchaImage"])}
	if v.Token == "" || v.Image == "" {
		return v, protocol()
	}
	return v, nil
}
func (c *Client) Login(ctx context.Context, username, password, captchaID, answer string) (string, error) {
	u, e := Encrypt(username, c.key, c.iv)
	if e != nil {
		return "", e
	}
	p, e := Encrypt(password, c.key, c.iv)
	if e != nil {
		return "", e
	}
	b, e := c.data(ctx, "/rest/auth", "GET", domain.SchoolSession{}, url.Values{"username": {u + "_encrypt"}, "password": {p + "_encrypt"}, "captchaId": {captchaID}, "answer": {answer}}, nil, true, Authenticate)
	if e != nil {
		safe := domain.SafeError(e)
		if safe.Kind == "rejected" {
			safe.Kind = "auth"
			safe.Code = "SCHOOL_AUTH_FAILED"
			safe.HTTPStatus = 422
			safe.Message = "学校未接受账号或密码"
		}
		return "", safe
	}
	o, e := object(b)
	if e != nil {
		return "", e
	}
	token := text(o["token"])
	if token == "" {
		return "", protocol()
	}
	return token, nil
}
func (c *Client) User(ctx context.Context, s domain.SchoolSession) (domain.SchoolUser, error) {
	b, e := c.data(ctx, "/rest/v2/user", "GET", s, nil, nil, true, Read)
	if e != nil {
		return domain.SchoolUser{}, e
	}
	o, e := object(b)
	if e != nil {
		return domain.SchoolUser{}, e
	}
	u := domain.SchoolUser{ID: text(o["id"]), Username: text(o["username"]), Name: text(o["name"])}
	if u.ID == "" || u.Username == "" {
		return u, protocol()
	}
	return u, nil
}
func (c *Client) Settings(ctx context.Context) (domain.LibrarySettings, error) {
	b, e := c.data(ctx, "/rest/v2/settings", "GET", domain.SchoolSession{}, nil, nil, false, Read)
	if e != nil {
		return domain.LibrarySettings{}, e
	}
	o, e := object(b)
	if e != nil {
		return domain.LibrarySettings{}, e
	}
	s := domain.LibrarySettings{MinDurationMinutes: 60, MaxDurationMinutes: 360, BookingCaptchaRequired: true, LoginCaptchaRequired: true, BuildingOpenClose: []domain.OpenClose{}, CheckedAt: c.now().UTC()}
	if string(o["isCaptchaOpen"]) == "false" {
		s.BookingCaptchaRequired = false
	}
	if h, e := strconv.Atoi(text(o["maxHour"])); e == nil && h > 0 && h*60 < s.MaxDurationMinutes {
		s.MaxDurationMinutes = h * 60
	}
	if h, e := strconv.Atoi(text(o["minHour"])); e == nil && h > 0 && h*60 > s.MinDurationMinutes {
		s.MinDurationMinutes = h * 60
	}
	var windows [][]json.RawMessage
	if len(o["buildingOpenClose"]) > 0 && json.Unmarshal(o["buildingOpenClose"], &windows) != nil {
		return s, protocol()
	}
	for _, w := range windows {
		if len(w) < 3 {
			return s, protocol()
		}
		open, close := text(w[1]), text(w[2])
		a, e := domain.ParseHM(open, false)
		if e != nil {
			return s, protocol()
		}
		z, e := domain.ParseHM(close, true)
		if e != nil || z <= a {
			return s, protocol()
		}
		s.BuildingOpenClose = append(s.BuildingOpenClose, domain.OpenClose{BuildingID: text(w[0]), Open: open, Close: close})
	}
	return s, nil
}
func (c *Client) Filters(ctx context.Context, s domain.SchoolSession) (domain.Filters, error) {
	b, e := c.data(ctx, "/rest/v2/free/filters", "GET", s, nil, nil, true, Read)
	if e != nil {
		return domain.Filters{}, e
	}
	o, e := object(b)
	if e != nil {
		return domain.Filters{}, e
	}
	f := domain.Filters{Dates: []string{}, Buildings: []domain.Building{}, Rooms: []domain.Room{}}
	if raw := o["dates"]; len(raw) > 0 && string(raw) != "null" {
		if json.Unmarshal(raw, &f.Dates) != nil {
			return f, protocol()
		}
	}
	var buildings, rooms [][]json.RawMessage
	if len(o["buildings"]) > 0 && json.Unmarshal(o["buildings"], &buildings) != nil {
		return f, protocol()
	}
	if len(o["rooms"]) > 0 && json.Unmarshal(o["rooms"], &rooms) != nil {
		return f, protocol()
	}
	for _, r := range buildings {
		if len(r) < 2 {
			return f, protocol()
		}
		f.Buildings = append(f.Buildings, domain.Building{ID: text(r[0]), Name: text(r[1])})
	}
	for _, r := range rooms {
		if len(r) < 4 {
			return f, protocol()
		}
		floor, _ := strconv.Atoi(text(r[3]))
		f.Rooms = append(f.Rooms, domain.Room{ID: text(r[0]), Name: text(r[1]), BuildingID: text(r[2]), Floor: floor, MaxDurationMinutes: 360, Statistics: map[string]int{}})
	}
	return f, nil
}
func (c *Client) Floors(ctx context.Context, s domain.SchoolSession, building string) ([]map[string]any, error) {
	b, e := c.data(ctx, "/rest/v2/room/floors/"+segment(building), "POST", s, nil, url.Values{}, true, Read)
	if e != nil {
		return nil, e
	}
	values, e := objects(b)
	if e != nil {
		return nil, e
	}
	out := []map[string]any{}
	for _, v := range values {
		out = append(out, map[string]any{"id": text(v["floorId"]), "name": text(v["floorName"]), "number": number(v["floorNum"]), "building_id": text(v["buildingId"])})
	}
	return out, nil
}
func (c *Client) Rooms(ctx context.Context, s domain.SchoolSession, building, date string) ([]domain.Room, error) {
	b, e := c.data(ctx, "/rest/v2/room/stats2/"+segment(building)+"/"+segment(date), "GET", s, nil, nil, true, Read)
	if e != nil {
		return nil, e
	}
	values, e := objects(b)
	if e != nil {
		return nil, e
	}
	out := []domain.Room{}
	for _, v := range values {
		r := domain.Room{ID: text(v["roomId"]), Name: text(v["room"]), BuildingID: building, Floor: number(v["floor"]), MaxDurationMinutes: 360, Statistics: map[string]int{}}
		if h := number(v["maxHour"]); h > 0 && h*60 < 360 {
			r.MaxDurationMinutes = h * 60
		}
		for _, k := range []string{"reserved", "inUse", "away", "totalSeats", "free", "disableSeat"} {
			if _, yes := v[k]; yes {
				r.Statistics[k] = number(v[k])
			}
		}
		out = append(out, r)
	}
	return out, nil
}
func (c *Client) Layout(ctx context.Context, s domain.SchoolSession, room, date string) (map[string]any, error) {
	b, e := c.data(ctx, "/rest/v2/room/layoutByDate/"+segment(room)+"/"+segment(date), "GET", s, nil, nil, true, Read)
	if e != nil {
		return nil, e
	}
	o, e := object(b)
	if e != nil {
		return nil, e
	}
	l, e := object(o["layout"])
	if e != nil {
		return nil, e
	}
	cells := map[string]any{}
	for k, raw := range l {
		v, e := object(raw)
		if e != nil {
			return nil, e
		}
		cell := map[string]any{}
		for _, f := range []string{"id", "name", "type", "status", "enabled", "direction", "window", "power", "computer", "local", "x", "y"} {
			if b, ok := v[f]; ok {
				var value any
				if json.Unmarshal(b, &value) != nil {
					return nil, protocol()
				}
				if f == "id" {
					value = text(b)
				}
				cell[f] = value
			}
		}
		cells[k] = cell
	}
	return map[string]any{"id": text(o["id"]), "name": text(o["name"]), "cols": number(o["cols"]), "rows": number(o["rows"]), "layout": cells}, nil
}
func number(raw json.RawMessage) int { v, _ := strconv.Atoi(text(raw)); return v }
func objects(raw json.RawMessage) ([]map[string]json.RawMessage, error) {
	if len(raw) == 0 || string(raw) == "null" {
		return []map[string]json.RawMessage{}, nil
	}
	var arr []map[string]json.RawMessage
	if json.Unmarshal(raw, &arr) == nil {
		return arr, nil
	}
	return nil, protocol()
}
func seat(v map[string]json.RawMessage) domain.Seat {
	s := domain.Seat{ID: text(v["id"]), Name: text(v["name"]), RoomID: text(v["roomId"]), RoomName: text(v["roomName"]), BuildingID: text(v["buildingId"]), Enabled: string(v["enabled"]) == "true", Status: text(v["status"]), Window: string(v["window"]) == "true", Power: string(v["power"]) == "true", Computer: string(v["computer"]) == "true"}
	if x, e := strconv.Atoi(text(v["x"])); e == nil {
		s.X = &x
	}
	if y, e := strconv.Atoi(text(v["y"])); e == nil {
		s.Y = &y
	}
	return s
}
func seatValues(raw json.RawMessage) ([]map[string]json.RawMessage, error) {
	if len(raw) == 0 || string(raw) == "null" {
		return []map[string]json.RawMessage{}, nil
	}
	if raw[0] == '[' {
		return objects(raw)
	}
	o, e := object(raw)
	if e != nil {
		return nil, e
	}
	out := []map[string]json.RawMessage{}
	for _, v := range o {
		s, e := object(v)
		if e != nil {
			return nil, e
		}
		out = append(out, s)
	}
	return out, nil
}
func (c *Client) SearchSeats(ctx context.Context, s domain.SchoolSession, date string, begin, end int, building, room string) ([]domain.Seat, error) {
	seen := map[string]bool{}
	accepted := map[string]bool{}
	out := []domain.Seat{}
	const batch = 300
	for page := 1; page <= 100; page++ {
		b, e := c.data(ctx, fmt.Sprintf("/rest/v2/searchSeats/%s/%d/%d", segment(date), begin, end), "GET", s, url.Values{"batch": {strconv.Itoa(batch)}, "page": {strconv.Itoa(page)}, "buildingId": {building}, "roomId": {room}}, nil, true, Read)
		if e != nil {
			return nil, e
		}
		o, e := object(b)
		if e != nil {
			return nil, e
		}
		values, e := seatValues(o["seats"])
		if e != nil {
			return nil, e
		}
		added := 0
		for _, v := range values {
			candidate := seat(v)
			if candidate.ID == "" {
				continue
			}
			if !seen[candidate.ID] {
				seen[candidate.ID] = true
				added++
			}
			if text(v["type"]) != "seat" || !candidate.Enabled {
				continue
			}
			if !accepted[candidate.ID] {
				out = append(out, candidate)
				accepted[candidate.ID] = true
			}
		}
		if len(values) < batch || added == 0 {
			return out, nil
		}
	}
	return nil, protocol()
}
func (c *Client) times(ctx context.Context, s domain.SchoolSession, path, key string) ([]domain.TimeOption, error) {
	b, e := c.data(ctx, path, "GET", s, nil, nil, true, Read)
	if e != nil {
		return nil, e
	}
	o, e := object(b)
	if e != nil {
		return nil, e
	}
	values, e := objects(o[key])
	if e != nil {
		return nil, e
	}
	out := []domain.TimeOption{}
	for _, v := range values {
		out = append(out, domain.TimeOption{ID: text(v["id"]), Value: text(v["value"])})
	}
	return out, nil
}
func (c *Client) StartTimes(ctx context.Context, s domain.SchoolSession, seat, date string) ([]domain.TimeOption, error) {
	return c.times(ctx, s, "/rest/v2/startTimesForSeat/"+segment(seat)+"/"+segment(date), "startTimes")
}
func (c *Client) EndTimes(ctx context.Context, s domain.SchoolSession, seat, date, start string) ([]domain.TimeOption, error) {
	return c.times(ctx, s, "/rest/v2/endTimesForSeat/"+segment(seat)+"/"+segment(date)+"/"+segment(start), "endTimes")
}

func (c *Client) BookingCaptcha(ctx context.Context, s domain.SchoolSession) (domain.SchoolCaptcha, error) {
	r, e := c.request(ctx, "/cap/captcha/"+segment(s.Token), "POST", s, url.Values{"username": {s.Username}}, url.Values{}, true, Captcha)
	if e != nil {
		return domain.SchoolCaptcha{}, e
	}
	if !ok(r) {
		return domain.SchoolCaptcha{}, rejection(r)
	}
	v := domain.SchoolCaptcha{Token: text(r["token"]), Image: text(r["image"]), HintImage: text(r["wordImage"]), RequiredCount: number(r["wordCheckCount"])}
	if v.Token == "" || v.Image == "" || v.HintImage == "" || v.RequiredCount < 1 || v.RequiredCount > 3 {
		return v, protocol()
	}
	return v, nil
}
func (c *Client) CheckBookingCaptcha(ctx context.Context, s domain.SchoolSession, token string, clicks []domain.Click) error {
	b, e := json.Marshal(clicks)
	if e != nil {
		return e
	}
	r, e := c.request(ctx, "/cap/checkCaptcha", "GET", s, url.Values{"a": {base64.StdEncoding.EncodeToString(b)}, "token": {token}, "userId": {s.UserID}, "username": {s.Username}}, nil, true, Captcha)
	if e != nil {
		return e
	}
	if !ok(r) {
		e := rejection(r)
		e.Kind = "captcha"
		e.Code = "CAPTCHA_REJECTED"
		e.Message = "学校未接受验证码"
		return e
	}
	return nil
}
func (c *Client) Book(ctx context.Context, s domain.SchoolSession, a domain.Actual, authid string) error {
	_, e := c.data(ctx, "/rest/v2/freeBook", "POST", s, nil, url.Values{"startTime": {a.StartValue}, "endTime": {a.EndValue}, "seat": {a.SeatID}, "date": {a.BookingDate}, "userId": {s.UserID}, "username": {s.Username}, "authid": {authid}}, true, Write)
	return e
}
func (c *Client) Action(ctx context.Context, s domain.SchoolSession, id, action string) error {
	paths := map[string]string{"check-in": "checkIn", "return": "checkIn", "leave": "leave", "stop": "stop", "cancel": "cancel"}
	p, ok := paths[action]
	if !ok {
		return domain.Err(422, "PROVIDER_CAPABILITY_UNSUPPORTED", "学校不支持该动作")
	}
	_, e := c.data(ctx, "/rest/v2/"+p+"/"+segment(id), "GET", s, nil, nil, true, Write)
	return e
}
