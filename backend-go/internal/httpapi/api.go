package httpapi

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/go-chi/chi/v5"
	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/observability"
	"libseat/backend/internal/repository/sqlite"
	"libseat/backend/internal/service"
)

type API struct {
	Service *service.Service
	Metrics *observability.Metrics
	limiter rateLimiter
}
type requestIDKey struct{}
type bucket struct {
	at    time.Time
	count int
}
type rateLimiter struct {
	mu      sync.Mutex
	buckets map[string]bucket
}

func (l *rateLimiter) allow(key string, limit int) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := time.Now()
	b, exists := l.buckets[key]
	if !exists && len(l.buckets) >= 4096 {
		for k, v := range l.buckets {
			if now.Sub(v.at) >= time.Minute {
				delete(l.buckets, k)
			}
		}
		if len(l.buckets) >= 4096 {
			return false
		}
	}
	if now.Sub(b.at) >= time.Minute {
		b = bucket{at: now}
	}
	b.count++
	l.buckets[key] = b
	return b.count <= limit
}

var requestIDPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)
var idemPattern = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)

func New(s *service.Service, m *observability.Metrics) *chi.Mux {
	if m == nil {
		m = s.Metrics
	}
	a := &API{Service: s, Metrics: m, limiter: rateLimiter{buckets: map[string]bucket{}}}
	router := chi.NewRouter()
	router.Use(a.middleware)
	for _, spec := range Routes() {
		path := spec.Path
		if !strings.HasPrefix(path, "/health/") && path != "/metrics" {
			path = "/api/v1" + path
		}
		router.Method(spec.Method, path, a.handler(spec))
	}
	router.NotFound(func(w http.ResponseWriter, r *http.Request) { a.failure(w, r, domain.NotFound()) })
	router.MethodNotAllowed(func(w http.ResponseWriter, r *http.Request) {
		a.failure(w, r, domain.Err(405, "METHOD_NOT_ALLOWED", "此接口不支持该 HTTP 方法"))
	})
	return router
}
func (a *API) middleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := r.Header.Get("X-Request-ID")
		if id == "" {
			id = auth.ID("req_")
		}
		if !requestIDPattern.MatchString(id) {
			id = auth.ID("req_")
			r = r.WithContext(context.WithValue(r.Context(), requestIDKey{}, id))
			a.failure(w, r, domain.Invalid("X-Request-ID 格式无效"))
			return
		}
		r = r.WithContext(context.WithValue(r.Context(), requestIDKey{}, id))
		w.Header().Set("X-Request-ID", id)
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Cache-Control", "no-store")
		defer func() {
			if recover() != nil {
				if a.Service.Log != nil {
					a.Service.Log.Error("HTTP handler panic recovered", "request_id", id)
				}
				a.failure(w, r, domain.Err(500, "INTERNAL_ERROR", "服务暂时无法完成请求"))
			}
		}()
		if origin := r.Header.Get("Origin"); origin != "" {
			allowed := false
			for _, v := range a.Service.Config.AllowedOrigins {
				if v == origin {
					allowed = true
				}
			}
			if !allowed {
				a.failure(w, r, domain.Err(403, "ACCESS_DENIED", "请求来源未配置"))
				return
			}
			w.Header().Set("Access-Control-Allow-Origin", origin)
			w.Header().Add("Vary", "Origin")
			w.Header().Set("Access-Control-Expose-Headers", "ETag,X-Request-ID,Retry-After")
			if r.Method == "OPTIONS" {
				w.Header().Set("Access-Control-Allow-Methods", "GET,POST,PUT,PATCH,DELETE,OPTIONS")
				w.Header().Set("Access-Control-Allow-Headers", "Authorization,Content-Type,Idempotency-Key,If-Match,X-Challenge-Token,Last-Event-ID,X-Request-ID")
				w.WriteHeader(204)
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

type envelope struct {
	OK         bool          `json:"ok"`
	Data       any           `json:"data,omitempty"`
	Error      *domain.Error `json:"error,omitempty"`
	RequestID  string        `json:"request_id"`
	ServerTime time.Time     `json:"server_time"`
}

func (a *API) send(w http.ResponseWriter, r *http.Request, status int, data any) {
	if data != nil {
		encoded, _ := json.Marshal(data)
		var fields map[string]json.RawMessage
		if json.Unmarshal(encoded, &fields) == nil {
			var revision int64
			if json.Unmarshal(fields["revision"], &revision) == nil && revision > 0 {
				etag := fmt.Sprintf("\"%d\"", revision)
				w.Header().Set("ETag", etag)
				if r.Method == "GET" && r.Header.Get("If-None-Match") == etag {
					w.WriteHeader(304)
					return
				}
			}
		}
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(envelope{OK: true, Data: data, RequestID: r.Context().Value(requestIDKey{}).(string), ServerTime: a.Service.Now().UTC()})
}
func (a *API) failure(w http.ResponseWriter, r *http.Request, err error) {
	e := domain.SafeError(err)
	status := e.HTTPStatus
	if status < 400 {
		status = 500
	}
	if status == 429 {
		seconds := 60
		if e.Details != nil {
			switch n := e.Details["retry_after_seconds"].(type) {
			case int:
				seconds = n
			case int64:
				seconds = int(n)
			}
		}
		w.Header().Set("Retry-After", strconv.Itoa(seconds))
	}
	id, _ := r.Context().Value(requestIDKey{}).(string)
	if id == "" {
		id = auth.ID("req_")
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(envelope{OK: false, Error: e, RequestID: id, ServerTime: a.Service.Now().UTC()})
}
func (a *API) principal(r *http.Request, spec Route) (domain.Principal, error) {
	if spec.Auth == "public" || spec.Auth == "challenge" {
		return domain.Principal{}, nil
	}
	value := r.Header.Get("Authorization")
	if len(r.Header.Values("Authorization")) > 1 || len(value) > 512 {
		return domain.Principal{}, domain.Err(401, "UNAUTHENTICATED", "认证头无效")
	}
	if spec.Auth == "ops" {
		if !auth.Equal(value, "Bearer "+a.Service.Config.OpsToken) {
			return domain.Principal{}, domain.Err(401, "UNAUTHENTICATED", "运维认证失败")
		}
		return domain.Principal{}, nil
	}
	if spec.Auth == "event" && r.URL.Query().Get("ticket") != "" {
		if value != "" {
			return domain.Principal{}, domain.Invalid("SSE ticket 与 Bearer 二选一")
		}
		return a.Service.DB.ConsumeEventTicket(r.Context(), r.URL.Query().Get("ticket"), a.Service.Now())
	}
	if !strings.HasPrefix(value, "Bearer ") || len(value) < 40 {
		return domain.Principal{}, domain.Err(401, "UNAUTHENTICATED", "需要 App Bearer access token")
	}
	return a.Service.DB.AuthAccess(r.Context(), strings.TrimPrefix(value, "Bearer "), a.Service.Now())
}
func revisionHeader(value string, required bool) (int64, error) {
	if value == "" {
		if required {
			return 0, domain.Err(428, "REVISION_REQUIRED", "请提供 If-Match")
		}
		return 0, nil
	}
	if len(value) < 3 || value[0] != '"' || value[len(value)-1] != '"' {
		return 0, domain.Invalid("If-Match 使用带双引号的 revision")
	}
	n, e := strconv.ParseInt(value[1:len(value)-1], 10, 64)
	if e != nil || n < 1 {
		return 0, domain.Invalid("If-Match 版本无效")
	}
	return n, nil
}
func validateQuery(r *http.Request, spec Route) error {
	allowed := map[string]Parameter{}
	for _, q := range spec.Query {
		allowed[q.Name] = q
	}
	for key, values := range r.URL.Query() {
		p, ok := allowed[key]
		if !ok || len(values) != 1 || len(values[0]) > 4096 {
			return domain.Invalid("查询参数未知、重复或过长")
		}
		v := values[0]
		if p.Type == "integer" {
			if _, e := strconv.Atoi(v); e != nil {
				return domain.Invalid("查询参数须为整数")
			}
		}
		if p.Type == "boolean" && v != "true" && v != "false" {
			return domain.Invalid("查询布尔值须为 true 或 false")
		}
		if len(p.Enum) > 0 && !containsString(p.Enum, v) {
			return domain.Invalid("查询参数枚举值无效")
		}
		switch key {
		case "date":
			date, e := time.Parse("2006-01-02", v)
			if e != nil || date.Format("2006-01-02") != v {
				return domain.Invalid("date 须为 YYYY-MM-DD")
			}
		case "run_from", "run_until":
			if _, e := time.Parse(time.RFC3339, v); e != nil {
				return domain.Invalid("运行窗口过滤须为带时区 RFC3339")
			}
		case "start_time", "end_time":
			if key == "start_time" && v == "now" && spec.ID == "library_slots" {
				break
			}
			if _, e := domain.ParseHM(v, key == "end_time"); e != nil {
				return e
			}
		case "account_id", "building_id", "room_id", "reservation_id", "task_id":
			if !domain.ValidID(v) {
				return domain.Invalid("查询资源 ID 无效")
			}
		case "duration_minutes":
			n, _ := strconv.Atoi(v)
			if n < 60 || n > 360 {
				return domain.Invalid("duration_minutes 须为 60–360")
			}
		case "floor":
			n, _ := strconv.Atoi(v)
			if n < -20 || n > 200 {
				return domain.Invalid("floor 超出允许范围")
			}
		}
	}
	for _, p := range spec.Query {
		if p.Required && r.URL.Query().Get(p.Name) == "" {
			return domain.Invalid("缺少必填查询参数 " + p.Name)
		}
	}
	if v := r.URL.Query().Get("limit"); v != "" {
		n, _ := strconv.Atoi(v)
		if n < 1 || n > 100 {
			return domain.Invalid("limit 须为 1–100")
		}
	}
	if from, until := r.URL.Query().Get("run_from"), r.URL.Query().Get("run_until"); from != "" && until != "" {
		start, _ := time.Parse(time.RFC3339, from)
		end, _ := time.Parse(time.RFC3339, until)
		if start.After(end) {
			return domain.Invalid("run_from 不得晚于 run_until")
		}
	}
	return nil
}

func (a *API) handler(spec Route) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		started := time.Now()
		defer func() {
			a.Metrics.Observe("http_"+strings.ReplaceAll(spec.ID, "-", "_")+"_duration", time.Since(started))
		}()
		if e := validateQuery(r, spec); e != nil {
			a.failure(w, r, e)
			return
		}
		for _, parameter := range chi.RouteContext(r.Context()).URLParams.Keys {
			if !domain.ValidID(chi.URLParam(r, parameter)) {
				a.failure(w, r, domain.Invalid("路径 ID 无效"))
				return
			}
		}
		p, e := a.principal(r, spec)
		if e != nil {
			a.failure(w, r, e)
			return
		}
		key := p.UserID
		limit := 120
		if key == "" {
			key = "public:" + clientIP(r, a.Service.Config.TrustedProxies)
			limit = 240
			if spec.ID == "login" || strings.HasPrefix(spec.ID, "challenge_") {
				limit = 30
			}
		}
		if spec.Auth != "ops" && spec.ID != "live" && !a.limiter.allow(key, limit) {
			a.failure(w, r, domain.Err(429, "RATE_LIMITED", "App 请求过于频繁"))
			return
		}
		if spec.ID == "events" {
			a.events(w, r, p)
			return
		}
		if spec.ID == "metrics" {
			a.metrics(w, r)
			return
		}
		revision, e := revisionHeader(r.Header.Get("If-Match"), spec.Revision)
		if e != nil {
			a.failure(w, r, e)
			return
		}
		input, canonical, e := body(w, r, spec, a.Service.Config.MaxBodyBytes)
		if e != nil {
			a.failure(w, r, e)
			return
		}
		command := sqlite.Command{User: p.UserID, Method: spec.Method, Path: r.URL.Path, Key: r.Header.Get("Idempotency-Key")}
		if spec.Idempotency && command.Key == "" {
			a.failure(w, r, domain.Invalid("需要 Idempotency-Key"))
			return
		}
		if command.Key != "" && !idemPattern.MatchString(command.Key) {
			a.failure(w, r, domain.Invalid("Idempotency-Key 格式无效"))
			return
		}
		if command.Key != "" && spec.Method != "GET" && p.UserID != "" {
			fingerprint, _ := json.Marshal([]any{json.RawMessage(canonical), r.Header.Get("If-Match")})
			command.Fingerprint = auth.Fingerprint(a.Service.Config.FingerprintKey, fingerprint)
			var replay *sqlite.Replay
			e = a.Service.DB.Transaction(r.Context(), func(t *sqlite.Tx) error { v, e := t.Replay(r.Context(), command); replay = v; return e })
			if e != nil {
				a.failure(w, r, e)
				return
			}
			if replay != nil {
				data, e := a.replay(r.Context(), p.UserID, *replay)
				if e != nil {
					a.failure(w, r, e)
					return
				}
				w.Header().Set("Idempotency-Replayed", "true")
				a.send(w, r, replay.Status, data)
				return
			}
		}
		data, status, e := a.dispatch(r, spec, p, command, revision, input)
		if e != nil {
			a.Metrics.Add("http_errors_total", 1)
			if domain.SafeError(e).HTTPStatus >= 500 && a.Service.Log != nil {
				a.Service.Log.Warn("HTTP request deferred", "operation", spec.ID, "request_id", r.Context().Value(requestIDKey{}), "error_code", domain.SafeError(e).Code)
			}
			a.failure(w, r, e)
			return
		}
		a.send(w, r, status, data)
	})
}
func (a *API) replay(ctx context.Context, user string, p sqlite.Replay) (any, error) {
	if p.Kind == "provider_accounts" {
		return a.Service.Account(ctx, user, p.ID)
	}
	if p.Kind != "" {
		return a.Service.Get(ctx, user, p.Kind, p.ID)
	}
	var value map[string]any
	if e := json.Unmarshal(p.Response, &value); e != nil {
		return nil, e
	}
	if data, ok := value["error"]; ok {
		b, _ := json.Marshal(data)
		var e domain.Error
		json.Unmarshal(b, &e)
		e.HTTPStatus = p.Status
		return nil, &e
	}
	return value, nil
}
