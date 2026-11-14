package httpapi

import (
	"bytes"
	"encoding/json"
	"fmt"
	"reflect"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/service"
)

// The OpenAPI document and docs/api.md are generated from Routes() and the
// request/response Go types, so the executable route table, the contract and
// the Markdown reference cannot silently drift apart. Run `go run ./cmd/apidoc`
// after changing routes or DTOs; TestGeneratedAPIDocumentsAreCurrent fails
// when the committed files are stale.

type kv struct {
	k string
	v any
}

// obj is an insertion-ordered JSON/YAML object.
type obj []kv

func o(pairs ...any) obj {
	out := obj{}
	for i := 0; i+1 < len(pairs); i += 2 {
		out = append(out, kv{pairs[i].(string), pairs[i+1]})
	}
	return out
}
func (m obj) get(k string) (any, bool) {
	for _, p := range m {
		if p.k == k {
			return p.v, true
		}
	}
	return nil, false
}
func (m obj) MarshalJSON() ([]byte, error) {
	var b strings.Builder
	b.WriteByte('{')
	for i, p := range m {
		if i > 0 {
			b.WriteByte(',')
		}
		key, _ := marshalPlain(p.k)
		value, e := marshalPlain(p.v)
		if e != nil {
			return nil, e
		}
		b.Write(key)
		b.WriteByte(':')
		b.Write(value)
	}
	b.WriteByte('}')
	return []byte(b.String()), nil
}

func marshalPlain(v any) ([]byte, error) {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	if e := enc.Encode(v); e != nil {
		return nil, e
	}
	return bytes.TrimRight(b.Bytes(), "\n"), nil
}

var plainKey = regexp.MustCompile(`^[A-Za-z_/][A-Za-z0-9_./{}-]*$`)

func yamlKey(k string) string {
	if plainKey.MatchString(k) && k != "true" && k != "false" && k != "null" && k != "yes" && k != "no" {
		return k
	}
	return strconv.Quote(k)
}
func yamlScalar(v any) (string, bool) {
	switch x := v.(type) {
	case nil:
		return "null", true
	case string:
		return strconv.Quote(x), true
	case bool:
		return strconv.FormatBool(x), true
	case int:
		return strconv.Itoa(x), true
	case int64:
		return strconv.FormatInt(x, 10), true
	case float64:
		return strconv.FormatFloat(x, 'f', -1, 64), true
	case obj:
		if len(x) == 0 {
			return "{}", true
		}
	case []any:
		if len(x) == 0 {
			return "[]", true
		}
	case []string:
		if len(x) == 0 {
			return "[]", true
		}
	}
	return "", false
}
func yamlWrite(b *strings.Builder, v any, indent int) {
	pad := strings.Repeat(" ", indent)
	switch x := v.(type) {
	case obj:
		for _, p := range x {
			b.WriteString(pad + yamlKey(p.k) + ":")
			if s, ok := yamlScalar(p.v); ok {
				b.WriteString(" " + s + "\n")
				continue
			}
			b.WriteString("\n")
			yamlWrite(b, p.v, indent+2)
		}
	case []string:
		items := make([]any, len(x))
		for i, s := range x {
			items[i] = s
		}
		yamlWrite(b, items, indent)
	case []any:
		for _, item := range x {
			if s, ok := yamlScalar(item); ok {
				b.WriteString(pad + "- " + s + "\n")
				continue
			}
			var nested strings.Builder
			yamlWrite(&nested, item, indent+2)
			text := nested.String()
			b.WriteString(pad + "- " + strings.TrimPrefix(text, pad+"  "))
		}
	default:
		panic(fmt.Sprintf("unsupported YAML value %T", v))
	}
}

// ---------------------------------------------------------------------------
// Schema generation

type generator struct {
	components map[string]obj
	order      []string
	inputs     map[string]bool
}

func newGenerator() *generator {
	return &generator{components: map[string]obj{}, inputs: map[string]bool{}}
}

var enumValues = map[string][]string{
	"Task.status":                      {"scheduled", "paused", "waiting_open", "authenticating", "planning", "verifying", "submitting", "reconciling", "retry_wait", "succeeded", "failed", "cancelled", "expired"},
	"BookingAttempt.status":            {"queued", "planning", "awaiting_challenge", "verifying", "submitting", "reconciling", "succeeded", "failed", "cancelled", "expired"},
	"BookingAttempt.verification_mode": {"auto", "manual", "none"},
	"AttemptCreate.verification_mode":  {"auto", "manual", "none"},
	"ReservationOperation.status":      {"queued", "running", "reconciling", "succeeded", "failed"},
	"ReservationOperation.action":      {"check-in", "leave", "return", "stop", "cancel"},
	"Reservation.status":               {"reserved", "in_use", "away", "completed", "cancelled", "missed", "unknown"},
	"Reservation.sync_state":           {"synced", "not_found"},
	"ProviderAccount.session_status":   {"active", "expired", "unknown", "deleted"},
	"Verification.mode":                {"auto", "manual", "none"},
	"DeviceInfo.platform":              {"ios", "android", "web", "other"},
	"DeviceCreate.platform":            {"ios", "android", "web", "other"},
	"Device.platform":                  {"ios", "android", "web", "other"},
	"DeviceCreate.push_provider":       {"none", "apns", "fcm"},
	"DevicePatch.push_provider":        {"none", "apns", "fcm"},
	"Device.push_provider":             {"none", "apns", "fcm"},
	"ArrangementTemplate.start_mode":   {"fixed", "now"},
	"Arrangement.start_mode":           {"fixed", "now"},
	"TaskArrangement.start_mode":       {"fixed"},
	"Schedule.timing_mode":             {"clock", "school_opening"},
	"ScheduleCreate.timing_mode":       {"clock", "school_opening"},
	"SchedulePatch.timing_mode":        {"clock", "school_opening"},
	"TaskCreate.kind":                  {"reservation"},
	"Task.kind":                        {"reservation"},
	"Challenge.type":                   {"login", "booking"},
	"ChallengeCreate.provider_id":      {"lnu"},
	"LoginInput.provider_id":           {"lnu"},
	"BindInput.provider_id":            {"lnu"},
	"AuthTokens.token_type":            {"Bearer"},
}

type fieldInfo struct {
	Name, Type, Doc string
	Required        bool
	Nullable        bool
	Enum            []string
}

func jsonName(f reflect.StructField) (string, bool) {
	tag := f.Tag.Get("json")
	if tag == "-" || !f.IsExported() {
		return "", false
	}
	name := strings.Split(tag, ",")[0]
	if name == "" {
		name = f.Name
	}
	return name, true
}
func omitEmpty(f reflect.StructField) bool {
	return strings.Contains(f.Tag.Get("json"), ",omitempty")
}

// isInput reports whether a struct is an App-writable type. Input types carry
// `doc` tags; their required fields follow the request validation rules.
func isInput(t reflect.Type) bool {
	for i := 0; i < t.NumField(); i++ {
		if t.Field(i).Tag.Get("doc") != "" {
			return true
		}
	}
	return false
}

// requiredOverrides records request fields whose service validation differs
// from the generic rule below (zero value accepted as a default, or a field
// whose doc mentions a default for a related limit).
var requiredOverrides = map[string]bool{
	"TaskCreate.deadline_at":                   true,
	"TaskCreate.retry_policy":                  false,
	"ScheduleCreate.retry_policy":              false,
	"Fallback.min_duration_minutes":            false,
	"Arrangement.fallback":                     false,
	"ArrangementTemplate.fallback":             false,
	"TaskArrangement.fallback":                 false,
	"NotificationPreferencesInput.timezone":    false,
	"NotificationPreferencesInput.quiet_start": false,
	"NotificationPreferencesInput.quiet_end":   false,
}

func fieldRequired(t reflect.Type, f reflect.StructField) bool {
	if name, ok := jsonName(f); ok {
		if v, ok := requiredOverrides[t.Name()+"."+name]; ok {
			return v
		}
	}
	if omitEmpty(f) {
		return false
	}
	if !isInput(t) {
		return true
	}
	if f.Type.Kind() == reflect.Pointer || f.Type.Kind() == reflect.Bool {
		return false
	}
	doc := f.Tag.Get("doc")
	return !strings.Contains(doc, "默认") && !strings.Contains(doc, "可选")
}

var timeType = reflect.TypeOf(time.Time{})

func (g *generator) schema(t reflect.Type) any {
	switch {
	case t == timeType:
		return o("type", "string", "format", "date-time")
	case t.Kind() == reflect.Pointer:
		return nullable(g.schema(t.Elem()))
	case t.Kind() == reflect.String:
		return o("type", "string")
	case t.Kind() == reflect.Bool:
		return o("type", "boolean")
	case t.Kind() == reflect.Int64:
		return o("type", "integer", "format", "int64")
	case t.Kind() >= reflect.Int && t.Kind() <= reflect.Int32:
		return o("type", "integer")
	case t.Kind() == reflect.Float64 || t.Kind() == reflect.Float32:
		return o("type", "number")
	case t.Kind() == reflect.Slice:
		return o("type", "array", "items", g.schema(t.Elem()))
	case t.Kind() == reflect.Map:
		if t.Elem().Kind() == reflect.Interface {
			return o("type", "object", "additionalProperties", true)
		}
		return o("type", "object", "additionalProperties", g.schema(t.Elem()))
	case t.Kind() == reflect.Interface:
		return obj{}
	case t.Kind() == reflect.Struct:
		return g.ref(t)
	}
	panic("unsupported schema type " + t.String())
}
func nullable(s any) any {
	if m, ok := s.(obj); ok {
		if _, isRef := m.get("$ref"); !isRef {
			if kind, ok := m.get("type"); ok {
				out := obj{}
				for _, p := range m {
					if p.k == "type" {
						out = append(out, kv{"type", []any{kind, "null"}})
					} else {
						out = append(out, p)
					}
				}
				return out
			}
		}
	}
	return o("oneOf", []any{s, o("type", "null")})
}
func ref(name string) obj { return o("$ref", "#/components/schemas/"+name) }

func (g *generator) ref(t reflect.Type) obj {
	name := t.Name()
	if name == "" {
		panic("anonymous struct in API contract")
	}
	if _, ok := g.components[name]; !ok {
		g.components[name] = nil // reserve against recursion
		g.order = append(g.order, name)
		g.components[name] = g.structSchema(t)
		if isInput(t) {
			g.inputs[name] = true
		}
	}
	return ref(name)
}
func (g *generator) fields(t reflect.Type) []fieldInfo {
	out := []fieldInfo{}
	for i := 0; i < t.NumField(); i++ {
		f := t.Field(i)
		name, ok := jsonName(f)
		if !ok {
			continue
		}
		out = append(out, fieldInfo{Name: name, Type: typeLabel(f.Type), Doc: f.Tag.Get("doc"), Required: fieldRequired(t, f), Nullable: f.Type.Kind() == reflect.Pointer, Enum: enumValues[t.Name()+"."+name]})
	}
	return out
}
func (g *generator) structSchema(t reflect.Type) obj {
	properties := obj{}
	required := []any{}
	for i := 0; i < t.NumField(); i++ {
		f := t.Field(i)
		name, ok := jsonName(f)
		if !ok {
			continue
		}
		s := g.schema(f.Type)
		if values := enumValues[t.Name()+"."+name]; len(values) > 0 {
			enum := []any{}
			for _, v := range values {
				enum = append(enum, v)
			}
			if m, ok := s.(obj); ok {
				if _, isRef := m.get("$ref"); !isRef {
					s = append(append(obj{}, m...), kv{"enum", enum})
				}
			}
		}
		if doc := f.Tag.Get("doc"); doc != "" {
			if m, ok := s.(obj); ok {
				if _, isRef := m.get("$ref"); isRef {
					s = o("allOf", []any{m}, "description", doc)
				} else {
					s = append(append(obj{}, m...), kv{"description", doc})
				}
			}
		}
		properties = append(properties, kv{name, s})
		if fieldRequired(t, f) {
			required = append(required, name)
		}
	}
	out := o("type", "object")
	if len(required) > 0 {
		out = append(out, kv{"required", required})
	}
	out = append(out, kv{"properties", properties})
	if isInput(t) {
		out = append(out, kv{"additionalProperties", false})
	}
	return out
}
func typeLabel(t reflect.Type) string {
	switch {
	case t == timeType:
		return "string(date-time)"
	case t.Kind() == reflect.Pointer:
		return typeLabel(t.Elem())
	case t.Kind() == reflect.Slice:
		return typeLabel(t.Elem()) + "[]"
	case t.Kind() == reflect.Map:
		return "map<string," + typeLabel(t.Elem()) + ">"
	case t.Kind() == reflect.Struct:
		return t.Name()
	case t.Kind() == reflect.Interface:
		return "any"
	case t.Kind() == reflect.Bool:
		return "boolean"
	case t.Kind() == reflect.String:
		return "string"
	case t.Kind() >= reflect.Int && t.Kind() <= reflect.Int64:
		return "integer"
	}
	return t.Kind().String()
}

// ---------------------------------------------------------------------------
// Hand-described responses whose service values are maps.

func str(desc string) obj     { return o("type", "string", "description", desc) }
func integer(desc string) obj { return o("type", "integer", "description", desc) }
func boolean(desc string) obj { return o("type", "boolean", "description", desc) }
func datetime(desc string) obj {
	return o("type", "string", "format", "date-time", "description", desc)
}
func array(items any) obj { return o("type", "array", "items", items) }
func stringList(desc string) obj {
	return o("type", "array", "items", o("type", "string"), "description", desc)
}
func freeform(desc string) obj {
	return o("type", "object", "additionalProperties", true, "description", desc)
}
func closed(props obj, req ...string) obj {
	r := []any{}
	for _, v := range req {
		r = append(r, v)
	}
	if len(r) == 0 {
		for _, p := range props {
			r = append(r, p.k)
		}
	}
	return o("type", "object", "required", r, "properties", props)
}

func freshness() obj {
	return o("checked_at", datetime("服务器从学校读取数据的时刻"), "stale", boolean("是否为允许陈旧的缓存数据；当前实现总是实时读取并返回 false"))
}
func page(item any, extra obj) obj {
	props := o("items", array(item), "next_cursor", o("type", []any{"string", "null"}, "description", "下一页的不透明游标；null 表示没有更多"))
	props = append(props, extra...)
	return closed(props)
}
func libraryPage(item any, extra obj) obj {
	e := append(freshness(), kv{"timezone", str("学校日期与时刻所用的 IANA 时区，固定 Asia/Shanghai")})
	return page(item, append(e, extra...))
}
func timeOption() obj {
	return closed(o("value", str("App 提交与展示用的 HH:MM，或当天开始项 now"), "label", str("学校返回的显示文字")))
}

func (g *generator) responses() map[string]any {
	t := func(v any) obj { return g.ref(reflect.TypeOf(v)) }
	window := o("date", str("YYYY-MM-DD"), "start_time", str("HH:MM"), "end_time", str("HH:MM 或 24:00"))
	return map[string]any{
		"Capabilities": closed(o(
			"api_version", str("固定 v1"),
			"verification_modes", stringList("可用验证模式；OCR 未配置时只有 manual"),
			"notifications", closed(o("in_app", boolean("站内通知"), "sse", boolean("SSE 事件流"), "native_push", boolean("原生推送；当前版本未接入任何推送服务，总是 false"))),
			"limits", closed(o("min_duration_minutes", integer("最短时长"), "max_duration_minutes", integer("最长时长"), "max_task_window_seconds", integer("任务窗口上限秒数"), "max_targets", integer("单个安排最多房间数"), "max_captcha_count", integer("点选验证码最多字数"), "max_page_size", integer("分页上限"))),
			"event_types", stringList("全部事件类型"))),
		"Provider": closed(o(
			"id", str("provider_id"), "name", str("学校名称"),
			"capabilities", closed(o("login_captcha", boolean("登录需要验证码"), "booking_captcha", boolean("预约需要点选验证码"), "reservation_actions", stringList("支持的预约动作"))),
			"validation_scope", o("type", "object", "additionalProperties", o("type", "string"), "description", "真实验证范围的如实说明"))),
		"ProviderPage":    page(ref("Provider"), nil),
		"Acknowledgement": closed(o("revoked", boolean("会话已撤销"))),
		"SessionPage":     page(t(domain.Session{}), nil),
		"AccountPage":     page(t(domain.ProviderAccount{}), nil),
		"LibraryFilters":  closed(append(o("dates", stringList("学校当前开放的日期"), "buildings", array(t(domain.Building{})), "rooms", array(t(domain.Room{}))), freshness()...)),
		"BuildingPage":    libraryPage(t(domain.Building{}), nil),
		"FloorPage":       libraryPage(freeform("学校楼层对象，至少包含字符串 id"), nil),
		"RoomPage":        libraryPage(t(domain.Room{}), o("date", str("查询日期"), "statistics_scope", str("固定 current_school_room_statistics：统计为学校房间当前统计，不是所选时段"))),
		"RoomResult":      closed(append(o("room", t(domain.Room{})), freshness()...)),
		"LayoutResult":    closed(append(o("layout", freeform("学校座位图原始结构（已去除凭证）"), "date", str("查询日期")), freshness()...)),
		"SeatPage":        libraryPage(t(domain.Seat{}), window),
		"TimeSlots": closed(append(o("date", str("查询日期"), "seat_id", str("座位 ID"),
			"start_options", array(timeOption()), "end_options", o("type", "array", "items", timeOption(), "description", "仅在请求 start_time 时返回合法结束项，否则为空数组")), freshness()...)),
		"RoomAvailability": closed(o("room_id", str("房间 ID"), "room_name", str("房间名称"), "building_id", str("楼馆 ID"), "available_seats", integer("指定窗口内实际可用座位数"))),
		"AvailabilityPage": libraryPage(ref("RoomAvailability"), window),
		"Overview": closed(append(o(
			"date", str("查询日期"),
			"current_reservations", array(t(domain.Reservation{})),
			"future_reservations", array(t(domain.Reservation{})),
			"default_preferences", t(domain.Preferences{}),
			"available_dates", stringList("学校开放日期"),
			"tasks", array(t(domain.Task{})),
			"recent_events", array(t(domain.Event{}))), freshness()...)),
		"AttemptPage":      page(t(domain.BookingAttempt{}), nil),
		"ReservationPage":  page(t(domain.Reservation{}), nil),
		"OperationPage":    page(t(domain.ReservationOperation{}), nil),
		"TaskPage":         page(t(domain.Task{}), nil),
		"SchedulePage":     page(t(domain.Schedule{}), nil),
		"DevicePage":       page(t(domain.Device{}), nil),
		"NotificationPage": page(t(domain.Notification{}), nil),
		"EventPage": o("type", "object", "required", []any{"items", "next_cursor"}, "properties", o(
			"items", array(t(domain.Event{})),
			"next_cursor", o("type", []any{"string", "null"}),
			"attempts", o("type", "array", "items", t(domain.BookingAttempt{}), "description", "仅 /tasks/{task_id}/events 返回：任务产生的预约尝试摘要"))),
		"EventTicket":   closed(o("ticket", str("一次性 SSE 票据"), "expires_in", integer("有效秒数，固定 60"))),
		"ReadAllResult": closed(o("marked_read", integer("本次标记的通知数"), "through_event_id", str("边界事件 ID"))),
		"Liveness":      closed(o("status", str("固定 alive"))),
		"Readiness": closed(o("ready", boolean("全部必需组件就绪"), "components", closed(o(
			"database", boolean("数据库可用"), "worker", boolean("任务执行器已启动"), "ocr", boolean("OCR 健康检查通过"), "ocr_required", boolean("OCR 是否计入就绪"))))),
	}
}

// ---------------------------------------------------------------------------
// Failure catalogue

type failure struct {
	Status int
	Code   string
}

func routeFailures(r Route) []failure {
	f := []failure{{400, "INVALID_ARGUMENT"}}
	add := func(status int, codes ...string) {
		for _, c := range codes {
			f = append(f, failure{status, c})
		}
	}
	switch r.Auth {
	case "app":
		add(401, "UNAUTHENTICATED", "APP_SESSION_EXPIRED")
	case "challenge":
		add(401, "UNAUTHENTICATED")
	case "ops":
		add(401, "UNAUTHENTICATED")
	case "event":
		add(401, "UNAUTHENTICATED")
	}
	if strings.Contains(r.Path, "{") && r.Auth != "ops" {
		add(404, "RESOURCE_NOT_FOUND")
	}
	if r.Idempotency {
		add(409, "IDEMPOTENCY_CONFLICT", "COMMAND_IN_PROGRESS")
	}
	if r.Revision {
		add(412, "REVISION_CONFLICT")
		add(428, "REVISION_REQUIRED")
	}
	if r.Method != "GET" && r.Method != "DELETE" {
		add(413, "REQUEST_TOO_LARGE")
		add(415, "JSON_REQUIRED")
	}
	upstream := func() {
		add(502, "UPSTREAM_PROTOCOL_ERROR", "UPSTREAM_REJECTED")
		add(503, "PROVIDER_UNAVAILABLE")
	}
	id := r.ID
	switch {
	case id == "challenge_create":
		upstream()
	case id == "challenge_get" || id == "challenge_refresh":
		add(409, "CHALLENGE_STATE_CONFLICT")
		add(410, "CHALLENGE_EXPIRED")
		if id == "challenge_refresh" {
			upstream()
		}
	case id == "login" || id == "account_create" || id == "credentials" || id == "session_refresh":
		add(409, "ACCOUNT_ALREADY_BOUND", "CHALLENGE_STATE_CONFLICT")
		add(410, "CHALLENGE_EXPIRED")
		add(422, "SCHOOL_AUTH_FAILED", "CAPTCHA_ABSTAINED")
		add(503, "OCR_UNAVAILABLE", "KEY_UNAVAILABLE")
		upstream()
		if id == "session_refresh" || id == "credentials" {
			add(409, "ACCOUNT_BUSY", "RESULT_UNCERTAIN")
			add(422, "CREDENTIAL_REQUIRED")
		}
	case id == "refresh":
		add(401, "UNAUTHENTICATED", "REFRESH_TOKEN_REUSED", "APP_SESSION_EXPIRED")
	case id == "session_check":
		upstream()
	case id == "account_delete":
		add(409, "RESULT_UNCERTAIN", "ACCOUNT_BUSY")
	case strings.HasPrefix(id, "library_") || id == "overview":
		add(422, "BOOKING_NOT_OPEN", "CREDENTIAL_REQUIRED", "SCHOOL_AUTH_FAILED")
		upstream()
	case id == "plan_create" || id == "plan_refresh":
		add(409, "TASK_STATE_CONFLICT")
		add(422, "BOOKING_NOT_OPEN", "NO_SEATS_AVAILABLE", "START_TIME_PASSED", "CREDENTIAL_REQUIRED")
		upstream()
	case id == "plan_delete":
		add(409, "TASK_STATE_CONFLICT")
	case id == "attempt_create":
		add(409, "ACCOUNT_BUSY", "TASK_STATE_CONFLICT")
		add(410, "PLAN_EXPIRED")
		add(503, "OCR_UNAVAILABLE")
	case id == "attempt_challenge" || id == "attempt_challenge_refresh" || id == "attempt_answer":
		add(409, "CHALLENGE_STATE_CONFLICT", "TASK_STATE_CONFLICT")
		add(410, "CHALLENGE_EXPIRED")
		if id == "attempt_challenge_refresh" {
			add(422, "CAPTCHA_BUDGET_EXHAUSTED")
			upstream()
		}
	case id == "attempt_cancel":
		add(409, "RESULT_UNCERTAIN", "TASK_STATE_CONFLICT")
	case id == "reservations" || id == "reservation_history" || id == "reservation_sync":
		add(422, "CREDENTIAL_REQUIRED")
		upstream()
	case strings.HasPrefix(id, "reservation_action_"):
		add(409, "ACCOUNT_BUSY", "RESULT_UNCERTAIN", "TASK_STATE_CONFLICT")
		add(422, "PROVIDER_CAPABILITY_UNSUPPORTED")
	case id == "task_create" || id == "schedule_create":
		add(422, "CREDENTIAL_REQUIRED")
		add(503, "OCR_UNAVAILABLE")
	case id == "task_patch" || id == "task_pause" || id == "task_resume" || id == "task_cancel":
		add(409, "TASK_STATE_CONFLICT")
		add(410, "TASK_EXPIRED")
	case id == "task_retry":
		add(409, "TASK_STATE_CONFLICT", "RESULT_UNCERTAIN")
		add(422, "CREDENTIAL_REQUIRED")
	case id == "schedule_patch":
		add(422, "CREDENTIAL_REQUIRED")
	case id == "events":
		add(500, "STREAM_UNAVAILABLE")
	case id == "ready":
		add(503, "NOT_READY")
	}
	if r.Auth != "ops" && r.ID != "live" {
		add(429, "RATE_LIMITED")
	}
	seen := map[string]bool{}
	out := []failure{}
	for _, x := range f {
		key := strconv.Itoa(x.Status) + x.Code
		if !seen[key] {
			seen[key] = true
			out = append(out, x)
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Status < out[j].Status })
	return out
}

// ---------------------------------------------------------------------------
// OpenAPI

func fullPath(path string) string {
	if strings.HasPrefix(path, "/health/") || path == "/metrics" {
		return path
	}
	return "/api/v1" + path
}

var pathParam = regexp.MustCompile(`\{([a-z_]+)\}`)

func pathParams(path string) []string {
	out := []string{}
	for _, m := range pathParam.FindAllStringSubmatch(path, -1) {
		out = append(out, m[1])
	}
	return out
}
func tagOf(r Route) string {
	p := strings.TrimPrefix(r.Path, "/")
	switch {
	case strings.HasPrefix(p, "health") || p == "metrics":
		return "ops"
	case strings.Contains(p, "/library/") || strings.HasSuffix(p, "/overview"):
		return "library"
	case strings.HasPrefix(p, "me/notification") || strings.HasPrefix(p, "notifications") || strings.HasPrefix(p, "devices"):
		return "notifications"
	case strings.HasPrefix(p, "event"):
		return "events"
	case strings.HasPrefix(p, "auth"):
		return "auth"
	case strings.HasPrefix(p, "me"):
		return "users"
	case strings.HasPrefix(p, "provider-accounts"):
		return "provider-accounts"
	case strings.HasPrefix(p, "providers") || p == "capabilities":
		return "meta"
	case strings.HasPrefix(p, "booking-"):
		return "booking"
	case strings.HasPrefix(p, "reservation"):
		return "reservations"
	case strings.HasPrefix(p, "tasks"):
		return "tasks"
	case strings.HasPrefix(p, "schedules"):
		return "schedules"
	}
	return "misc"
}

var tagNames = []struct{ Name, Description string }{
	{"meta", "能力与学校"}, {"auth", "登录挑战与 App 会话"}, {"users", "用户与默认偏好"}, {"provider-accounts", "学校账号绑定与会话"},
	{"library", "楼馆、房间、座位与首页聚合"}, {"booking", "即时预约计划与尝试"}, {"reservations", "学校预约与预约动作"},
	{"tasks", "一次性自动任务"}, {"schedules", "周期规则"}, {"events", "事件补偿与 SSE"}, {"notifications", "设备与站内通知"}, {"ops", "运维"},
}

func bodyType(r Route) reflect.Type {
	if r.Body == nil {
		return nil
	}
	t := reflect.TypeOf(r.Body).Elem()
	if t == reflect.TypeOf(service.Empty{}) {
		return nil
	}
	return t
}

func (g *generator) operation(r Route) obj {
	params := []any{}
	for _, p := range pathParams(r.Path) {
		params = append(params, o("name", p, "in", "path", "required", true, "schema", ref("ID")))
	}
	for _, q := range r.Query {
		s := o("type", q.Type)
		if len(q.Enum) > 0 {
			enum := []any{}
			for _, v := range q.Enum {
				enum = append(enum, v)
			}
			s = append(s, kv{"enum", enum})
		}
		params = append(params, o("name", q.Name, "in", "query", "required", q.Required, "description", q.Description, "schema", s))
	}
	params = append(params, o("$ref", "#/components/parameters/RequestID"))
	if r.Idempotency {
		params = append(params, o("$ref", "#/components/parameters/IdempotencyKeyRequired"))
	} else if r.Method != "GET" && r.Auth == "app" {
		params = append(params, o("$ref", "#/components/parameters/IdempotencyKeyOptional"))
	}
	if r.Revision {
		params = append(params, o("$ref", "#/components/parameters/IfMatch"))
	}
	if r.ID == "events" {
		params = append(params, o("name", "Last-Event-ID", "in", "header", "required", false, "description", "最后处理的 event_id；超过保留期时流返回 events.reset_required", "schema", ref("ID")))
	}
	description := r.Notes
	if description == "" {
		description = r.Summary
	}
	op := o("operationId", r.ID, "tags", []any{tagOf(r)}, "summary", r.Summary, "description", description)
	switch r.Auth {
	case "public":
		op = append(op, kv{"security", []any{}})
	case "challenge":
		op = append(op, kv{"security", []any{o("challengeToken", []any{})}})
	case "ops":
		op = append(op, kv{"security", []any{o("opsBearer", []any{})}})
	case "event":
		op = append(op, kv{"security", []any{o("appBearer", []any{}), o("eventTicket", []any{})}})
	default:
		op = append(op, kv{"security", []any{o("appBearer", []any{})}})
	}
	op = append(op, kv{"parameters", params})
	if t := bodyType(r); t != nil {
		op = append(op, kv{"requestBody", o("required", true, "content", o("application/json", o("schema", g.ref(t), "example", g.requestExample(t))))})
	}
	responses := obj{}
	success := strconv.Itoa(r.Status)
	switch r.Response {
	case "EventStream":
		responses = append(responses, kv{success, o("description", "text/event-stream；每条事件含 id、event、data(JSON Event)", "content", o("text/event-stream", o("schema", o("type", "string"))))})
	case "Metrics":
		responses = append(responses, kv{success, o("description", "Prometheus 文本格式", "content", o("text/plain", o("schema", o("type", "string"))))})
	default:
		envelope := closed(o("ok", o("const", true), "data", ref(r.Response), "request_id", o("type", "string"), "server_time", o("type", "string", "format", "date-time")))
		ok := o("description", r.Summary, "content", o("application/json", o("schema", envelope, "example", o("ok", true, "data", g.example(ref(r.Response), r.Response, 0), "request_id", "req_demo", "server_time", "2026-11-06T12:00:00Z"))))
		if r.Response != "Readiness" && hasRevision(g, r.Response) {
			ok = append(ok, kv{"headers", o("ETag", o("description", "带双引号的 revision，可用于 If-Match / If-None-Match", "schema", o("type", "string")))})
		}
		responses = append(responses, kv{success, ok})
		if r.Method == "GET" && hasRevision(g, r.Response) {
			responses = append(responses, kv{"304", o("description", "If-None-Match 与当前 ETag 相同")})
		}
	}
	byStatus := map[int][]string{}
	statuses := []int{}
	for _, f := range routeFailures(r) {
		if _, ok := byStatus[f.Status]; !ok {
			statuses = append(statuses, f.Status)
		}
		byStatus[f.Status] = append(byStatus[f.Status], f.Code)
	}
	for _, s := range statuses {
		responses = append(responses, kv{strconv.Itoa(s), o("description", strings.Join(byStatus[s], " / "), "content", o("application/json", o("schema", ref("ErrorEnvelope"))))})
	}
	op = append(op, kv{"responses", responses})
	return op
}
func hasRevision(g *generator, name string) bool {
	s, ok := g.components[name]
	if !ok {
		return false
	}
	props, ok := s.get("properties")
	if !ok {
		return false
	}
	_, ok = props.(obj).get("revision")
	return ok
}

func (g *generator) build() (obj, []Route) {
	routes := Routes()
	// shared schemas
	g.components["ID"] = o("type", "string", "pattern", "^[A-Za-z0-9_-]{1,128}$", "description", "不可预测的字符串 ID；学校 ID 也映射为字符串")
	g.order = append(g.order, "ID")
	g.ref(reflect.TypeOf(domain.Error{}))
	g.components["ErrorEnvelope"] = closed(o("ok", o("const", false), "error", ref("Error"), "request_id", o("type", "string"), "server_time", o("type", "string", "format", "date-time")))
	g.order = append(g.order, "ErrorEnvelope")
	named := g.responses()
	names := make([]string, 0, len(named))
	for k := range named {
		names = append(names, k)
	}
	sort.Strings(names)
	for _, k := range names {
		g.components[k] = named[k].(obj)
		g.order = append(g.order, k)
	}
	for _, r := range routes {
		if r.Response == "EventStream" || r.Response == "Metrics" {
			continue
		}
		if _, ok := g.components[r.Response]; !ok {
			g.ref(reflect.TypeOf(responseTypes[r.Response]))
		}
		if t := bodyType(r); t != nil {
			g.ref(t)
		}
	}
	paths := obj{}
	index := map[string]int{}
	for _, r := range routes {
		p := fullPath(r.Path)
		i, ok := index[p]
		if !ok {
			index[p] = len(paths)
			paths = append(paths, kv{p, obj{}})
			i = len(paths) - 1
		}
		paths[i].v = append(paths[i].v.(obj), kv{strings.ToLower(r.Method), g.operation(r)})
	}
	tags := []any{}
	for _, t := range tagNames {
		tags = append(tags, o("name", t.Name, "description", t.Description))
	}
	sort.Strings(g.order)
	schemas := obj{}
	for _, name := range g.order {
		schemas = append(schemas, kv{name, g.components[name]})
	}
	doc := o(
		"openapi", "3.1.0",
		"info", o("title", "座约 libseat App API", "version", "1.0.0", "description", "由 internal/httpapi.Routes() 与 Go DTO 生成（go run ./cmd/apidoc）。业务说明见 docs/api.md。"),
		"servers", []any{o("url", "/", "description", "同源部署；生产须经 HTTPS 反向代理")},
		"tags", tags,
		"paths", paths,
		"components", o(
			"securitySchemes", o(
				"appBearer", o("type", "http", "scheme", "bearer", "description", "App access token"),
				"challengeToken", o("type", "apiKey", "in", "header", "name", "X-Challenge-Token", "description", "创建登录挑战时一次性返回的 challenge_ticket"),
				"eventTicket", o("type", "apiKey", "in", "query", "name", "ticket", "description", "POST /api/v1/events/tickets 签发的一次性 SSE 票据"),
				"opsBearer", o("type", "http", "scheme", "bearer", "description", "OPS_TOKEN，独立于 App 用户认证")),
			"parameters", o(
				"RequestID", o("name", "X-Request-ID", "in", "header", "required", false, "description", "可选请求 ID，^[A-Za-z0-9_-]{1,64}$；响应回显", "schema", o("type", "string")),
				"IdempotencyKeyRequired", o("name", "Idempotency-Key", "in", "header", "required", true, "description", "^[A-Za-z0-9._:-]{1,128}$；同键同参重放原结果，异参 409", "schema", o("type", "string")),
				"IdempotencyKeyOptional", o("name", "Idempotency-Key", "in", "header", "required", false, "description", "可选幂等键，规则同上", "schema", o("type", "string")),
				"IfMatch", o("name", "If-Match", "in", "header", "required", true, "description", "带双引号的当前 revision，例如 \"3\"", "schema", o("type", "string"))),
			"schemas", schemas),
	)
	return doc, routes
}

var responseTypes = map[string]any{
	"Challenge": domain.Challenge{}, "AuthTokens": domain.AuthTokens{}, "User": domain.User{}, "Preferences": domain.Preferences{},
	"ProviderAccount": domain.ProviderAccount{}, "LibrarySettings": domain.LibrarySettings{}, "Plan": domain.Plan{},
	"BookingAttempt": domain.BookingAttempt{}, "Reservation": domain.Reservation{}, "ReservationOperation": domain.ReservationOperation{},
	"Task": domain.Task{}, "Schedule": domain.Schedule{}, "Device": domain.Device{}, "NotificationPreferences": domain.NotificationPreferences{},
	"Notification": domain.Notification{},
}

// OpenAPIYAML renders api/openapi.yaml.
func OpenAPIYAML() string {
	g := newGenerator()
	doc, _ := g.build()
	var b strings.Builder
	b.WriteString("# Code generated by go run ./cmd/apidoc; DO NOT EDIT.\n")
	yamlWrite(&b, doc, 0)
	return b.String()
}

// ---------------------------------------------------------------------------
// Examples

const exampleTime = "2026-11-06T22:00:00+08:00"

func (g *generator) resolve(s any) (obj, string) {
	m, _ := s.(obj)
	if r, ok := m.get("$ref"); ok {
		name := strings.TrimPrefix(r.(string), "#/components/schemas/")
		return g.components[name], name
	}
	if all, ok := m.get("allOf"); ok {
		return g.resolve(all.([]any)[0])
	}
	if one, ok := m.get("oneOf"); ok {
		return g.resolve(one.([]any)[0])
	}
	return m, ""
}

var stringExamples = map[string]string{
	"provider_id": "lnu", "school_username": "20240001", "school_username_masked": "2024****01", "password": "<school-password>",
	"access_token": "<access-token>", "refresh_token": "<refresh-token>", "token_type": "Bearer", "challenge_ticket": "<challenge-ticket>",
	"ticket": "<event-ticket>", "booking_date": "2026-11-07", "date": "2026-11-07", "start_time": "08:00", "end_time": "12:00",
	"timezone": "Asia/Shanghai", "installation_id": "ins_demo", "name": "示例", "display_name": "同学", "answer": "a1b2",
	"image": "data:image/png;base64,<image>", "hint_image": "data:image/png;base64,<hint>", "building_id": "1", "room_id": "101",
	"seat_id": "2001", "seat_name": "A012", "room_name": "二楼自习室", "building_name": "崇山图书馆", "location": "崇山图书馆 二楼自习室 A012",
	"upstream_reservation_id": "88001", "provider_account_id": "acc_demo", "task_id": "tsk_demo", "booking_attempt_id": "att_demo",
	"reservation_id": "rsv_demo", "schedule_id": "sch_demo", "plan_id": "pln_demo", "challenge_id": "chl_demo", "upstream_status": "1", "client_reference": "app-local-1", "reason": "shortened",
	"from": "08:00-12:00", "to": "08:00-11:00", "message": "说明文字", "code": "TASK_STATE_CONFLICT", "title": "预约成功",
	"type": "task.succeeded", "result": "confirmed", "result_message": "", "open": "07:00", "close": "22:00",
	"quiet_start": "23:00", "quiet_end": "07:00", "through_event_id": "evt_demo", "event_id": "evt_demo", "resource_id": "tsk_demo",
	"value": "08:00", "label": "08:00", "status": "alive", "api_version": "v1", "device_id": "dev_demo", "push_token": "<push-token>",
	"booking_release_time": "", "statistics_scope": "current_school_room_statistics",
}
var idPrefix = map[string]string{
	"User": "usr", "ProviderAccount": "acc", "Session": "ses", "Plan": "pln", "BookingAttempt": "att", "Challenge": "chl",
	"Reservation": "rsv", "ReservationOperation": "op", "Task": "tsk", "Schedule": "sch", "Device": "dev", "Notification": "ntf",
}

func idExample(component string) string {
	switch component {
	case "Building":
		return "1"
	case "Room":
		return "101"
	case "Seat":
		return "2001"
	case "Provider":
		return "lnu"
	case "":
		return "id_demo"
	}
	return idPrefix[component] + "_demo"
}

var timeExamples = map[string]any{
	"run_at": "2026-11-07T06:59:30+08:00", "deadline_at": "2026-11-07T07:05:00+08:00", "next_run_at": "2026-11-07T06:59:30+08:00",
	"expires_at": "2026-11-06T22:02:00+08:00", "next_attempt_at": nil, "session_checked_at": "2026-11-06T21:58:00+08:00",
	"check_in_deadline": "2026-11-07T08:30:00+08:00", "return_deadline": nil,
}
var intExamples = map[string]int{
	"duration_minutes": 240, "min_duration_minutes": 120, "max_duration_minutes": 360, "revision": 1, "plan_revision": 1,
	"challenge_version": 1, "version": 1, "expires_in": 900, "refresh_expires_in": 2592000, "image_width": 310, "image_height": 155,
	"required_count": 1, "x": 120, "y": 48, "window_seconds": 300, "booking_date_offset_days": 1, "floor": 2,
	"start_minutes": 480, "end_minutes": 720, "max_booking_attempts": 3, "max_captcha_refreshes_per_attempt": 3,
	"max_login_attempts": 1, "min_interval_ms": 1000, "available_seats": 12, "marked_read": 3, "attempt_count": 0, "login_attempts": 0,
	"captcha_refreshes": 0, "existing_task_count": 0,
}

func (g *generator) example(s any, field string, depth int) any {
	m, comp := g.resolve(s)
	if depth > 6 || m == nil {
		return nil
	}
	if enum, ok := m.get("enum"); ok {
		return enum.([]any)[0]
	}
	if c, ok := m.get("const"); ok {
		return c
	}
	kind, _ := m.get("type")
	if list, ok := kind.([]any); ok {
		kind = list[0]
	}
	switch kind {
	case "object":
		props, ok := m.get("properties")
		if !ok {
			if ap, ok := m.get("additionalProperties"); ok && ap != true {
				if field == "providers" {
					return o("lnu", g.example(ap, "", depth+1))
				}
				return o("key", g.example(ap, "", depth+1))
			}
			return obj{}
		}
		out := obj{}
		for _, p := range props.(obj) {
			if p.k == "challenge_ticket" && comp == "Challenge" {
				continue
			}
			if p.k == "id" {
				out = append(out, kv{p.k, idExample(comp)})
				continue
			}
			if pm, ok := p.v.(obj); ok {
				if one, ok := pm.get("oneOf"); ok && len(one.([]any)) == 2 {
					out = append(out, kv{p.k, nil}) // nullable object: absent in a typical response
					continue
				}
			}
			out = append(out, kv{p.k, g.example(p.v, p.k, depth+1)})
		}
		return out
	case "array":
		items, _ := m.get("items")
		switch field {
		case "weekdays":
			return []any{1, 2, 3, 4, 5}
		case "times":
			return []any{"21:00"}
		case "event_types", "allowed_actions", "reservation_actions", "verification_modes", "dates", "available_dates", "seat_names":
			if field == "seat_names" {
				return []any{"A012", "A013"}
			}
			if field == "allowed_actions" {
				return []any{"check-in", "cancel"}
			}
			if field == "verification_modes" {
				return []any{"manual", "auto"}
			}
			if field == "dates" || field == "available_dates" {
				return []any{"2026-11-06", "2026-11-07"}
			}
			return []any{"task.succeeded"}
		case "adjustments", "recent_events", "attempts", "end_options", "building_open_close":
			if field != "end_options" {
				return []any{}
			}
		case "clicks":
			return []any{o("x", 120, "y", 48)}
		}
		return []any{g.example(items, field, depth+1)}
	case "string":
		if f, ok := m.get("format"); ok && f == "date-time" {
			if v, ok := timeExamples[field]; ok {
				return v
			}
			return exampleTime
		}
		if v, ok := stringExamples[field]; ok {
			return v
		}
		if field == "id" || strings.HasSuffix(field, "_id") {
			prefix := strings.TrimSuffix(field, "_id")
			if field == "id" {
				prefix = strings.ToLower(comp)
			}
			if prefix == "" {
				prefix = "res"
			}
			return prefix + "_demo"
		}
		return "string"
	case "integer":
		if v, ok := intExamples[field]; ok {
			return v
		}
		return 1
	case "number":
		return 1
	case "boolean":
		switch field {
		case "remember_credential", "credentials_stored", "auto_login_available", "enabled", "in_app", "sse", "ready", "database", "worker", "is_current", "booking_captcha_required", "login_captcha_required", "revoked", "login_captcha", "booking_captcha":
			return true
		}
		return false
	}
	return obj{}
}

func (g *generator) requestExample(t reflect.Type) any {
	switch t {
	case reflect.TypeOf(service.LoginInput{}):
		return o("provider_id", "lnu", "school_username", "20240001", "password", "<school-password>", "remember_credential", true,
			"device", o("installation_id", "ins_demo", "platform", "ios", "name", "iPhone"), "verification", o("mode", "auto"))
	case reflect.TypeOf(service.BindInput{}):
		return o("provider_id", "lnu", "school_username", "20240001", "password", "<school-password>", "remember_credential", true, "verification", o("mode", "auto"))
	case reflect.TypeOf(service.CredentialsInput{}):
		return o("remember_credential", false)
	case reflect.TypeOf(service.SessionRefreshInput{}):
		return o("verification", o("mode", "auto"))
	case reflect.TypeOf(service.MePatch{}):
		return o("display_name", "同学")
	case reflect.TypeOf(service.TaskPatch{}):
		return o("run_at", "2026-11-07T06:59:30+08:00", "deadline_at", "2026-11-07T07:05:00+08:00")
	case reflect.TypeOf(service.SchedulePatch{}):
		return o("enabled", false)
	case reflect.TypeOf(service.ScheduleCreate{}):
		return o("provider_account_id", "acc_demo", "timezone", "Asia/Shanghai", "weekdays", []any{1, 2, 3, 4, 5},
			"timing_mode", "school_opening", "enabled", true,
			"arrangement", o("start_mode", "fixed", "start_time", "08:00", "duration_minutes", 180,
				"targets", []any{o("building_id", "2", "room_id", "29", "seat_names", []any{"64"})},
				"fallback", o("allow_shorter", false, "min_duration_minutes", 60, "allow_later_start", false)))
	case reflect.TypeOf(service.DevicePatch{}):
		return o("enabled", false)
	case reflect.TypeOf(service.TaskRetryInput{}):
		return o("run_at", "2026-11-07T07:10:00+08:00", "deadline_at", "2026-11-07T07:15:00+08:00")
	case reflect.TypeOf(service.TaskCreate{}):
		return o("kind", "reservation", "provider_account_id", "acc_demo", "run_at", "2026-11-07T06:59:30+08:00", "deadline_at", "2026-11-07T07:05:00+08:00", "timezone", "Asia/Shanghai",
			"arrangement", o("booking_date", "2026-11-07", "start_mode", "fixed", "start_time", "08:00", "duration_minutes", 240,
				"targets", []any{o("building_id", "1", "room_id", "101", "seat_names", []any{"A012", "A013"})},
				"fallback", o("allow_shorter", true, "min_duration_minutes", 120, "allow_later_start", false)),
			"retry_policy", o("max_booking_attempts", 3), "client_reference", "app-local-1")
	case reflect.TypeOf(service.NotificationPreferencesInput{}):
		return o("event_types", []any{}, "quiet_start", "23:00", "quiet_end", "07:00", "timezone", "Asia/Shanghai")
	}
	return g.example(g.ref(t), "", 0)
}

// ---------------------------------------------------------------------------
// Markdown

func mdEscape(s string) string {
	return strings.ReplaceAll(strings.ReplaceAll(s, "|", "\\|"), "\n", " ")
}

func authLabel(a string) string {
	switch a {
	case "public":
		return "Public（无需 App 登录，按 IP 限流）"
	case "challenge":
		return "Challenge（`X-Challenge-Token`）"
	case "ops":
		return "Ops（`Authorization: Bearer <OPS_TOKEN>`）"
	case "event":
		return "App Bearer，或一次性 `?ticket=`（二选一）"
	}
	return "App（`Authorization: Bearer <access_token>`）"
}

func (g *generator) fieldTable(b *strings.Builder, t reflect.Type, prefix string, seen map[reflect.Type]bool) {
	for i := 0; i < t.NumField(); i++ {
		f := t.Field(i)
		name, ok := jsonName(f)
		if !ok {
			continue
		}
		req := "否"
		if fieldRequired(t, f) {
			req = "是"
		}
		doc := f.Tag.Get("doc")
		if values := enumValues[t.Name()+"."+name]; len(values) > 0 {
			doc += "；取值 `" + strings.Join(values, "` `") + "`"
		}
		if f.Type.Kind() == reflect.Pointer {
			doc += "；可为 null"
		}
		fmt.Fprintf(b, "| `%s%s` | %s | %s | %s |\n", prefix, name, typeLabel(f.Type), req, mdEscape(strings.TrimPrefix(doc, "；")))
		inner := f.Type
		for inner.Kind() == reflect.Pointer || inner.Kind() == reflect.Slice || inner.Kind() == reflect.Map {
			inner = inner.Elem()
		}
		if inner.Kind() == reflect.Struct && inner != timeType && !seen[inner] {
			seen[inner] = true
			sep := "."
			if f.Type.Kind() == reflect.Slice {
				sep = "[]."
			} else if f.Type.Kind() == reflect.Map {
				sep = ".<key>."
			}
			g.fieldTable(b, inner, prefix+name+sep, seen)
			delete(seen, inner)
		}
	}
}

func (g *generator) schemaTable(b *strings.Builder, name string) {
	s := g.components[name]
	props, ok := s.get("properties")
	if !ok {
		return
	}
	required := map[string]bool{}
	if r, ok := s.get("required"); ok {
		for _, v := range r.([]any) {
			required[v.(string)] = true
		}
	}
	b.WriteString("| 字段 | 类型 | 总是返回 | 说明 |\n|---|---|---|---|\n")
	for _, p := range props.(obj) {
		desc := ""
		m, _ := p.v.(obj)
		if d, ok := m.get("description"); ok {
			desc = d.(string)
		}
		if e, ok := m.get("enum"); ok {
			vals := []string{}
			for _, v := range e.([]any) {
				vals = append(vals, fmt.Sprint(v))
			}
			desc += " 取值 `" + strings.Join(vals, "` `") + "`"
		}
		yes := "否"
		if required[p.k] {
			yes = "是"
		}
		fmt.Fprintf(b, "| `%s` | %s | %s | %s |\n", p.k, schemaLabel(p.v), yes, mdEscape(strings.TrimSpace(desc)))
	}
	b.WriteString("\n")
}
func schemaLabel(s any) string {
	m, _ := s.(obj)
	if r, ok := m.get("$ref"); ok {
		name := strings.TrimPrefix(r.(string), "#/components/schemas/")
		return "[" + name + "](#schema-" + strings.ToLower(name) + ")"
	}
	for _, k := range []string{"allOf", "oneOf"} {
		if v, ok := m.get(k); ok {
			label := schemaLabel(v.([]any)[0])
			if k == "oneOf" {
				label += "\\|null"
			}
			return label
		}
	}
	if c, ok := m.get("const"); ok {
		return fmt.Sprintf("const %v", c)
	}
	kind, _ := m.get("type")
	null := ""
	if list, ok := kind.([]any); ok {
		kind = list[0]
		null = "\\|null"
	}
	switch kind {
	case "array":
		items, _ := m.get("items")
		return schemaLabel(items) + "[]" + null
	case "string":
		if f, ok := m.get("format"); ok {
			return "string(" + f.(string) + ")" + null
		}
	case "object":
		if _, ok := m.get("properties"); !ok {
			return "object" + null
		}
		return "object" + null
	case nil:
		return "any"
	}
	return fmt.Sprint(kind) + null
}

func jsonBlock(v any) string {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	_ = enc.Encode(v)
	return "```json\n" + b.String() + "```\n"
}

// MarkdownReference renders docs/api.md.
func MarkdownReference() string {
	g := newGenerator()
	_, routes := g.build()
	var b strings.Builder
	b.WriteString("<!-- Code generated by go run ./cmd/apidoc; DO NOT EDIT. 修改 internal/httpapi/apidoc_intro.go、routes.go 或 DTO 后重新生成。 -->\n\n")
	b.WriteString(apiIntro)
	b.WriteString("\n## 接口目录\n\n| 方法 | 路径 | 鉴权 | 说明 |\n|---|---|---|---|\n")
	for _, tag := range tagNames {
		for _, r := range routes {
			if tagOf(r) == tag.Name {
				fmt.Fprintf(&b, "| %s | [`%s`](#%s) | %s | %s |\n", r.Method, fullPath(r.Path), r.ID, r.Auth, mdEscape(r.Summary))
			}
		}
	}
	for _, tag := range tagNames {
		fmt.Fprintf(&b, "\n## %s\n", tag.Description)
		for _, r := range routes {
			if tagOf(r) != tag.Name {
				continue
			}
			fmt.Fprintf(&b, "\n<a id=\"%s\"></a>\n### %s `%s`\n\n%s\n\n", r.ID, r.Method, fullPath(r.Path), r.Summary)
			if r.Notes != "" {
				fmt.Fprintf(&b, "%s\n\n", r.Notes)
			}
			fmt.Fprintf(&b, "- 鉴权：%s\n", authLabel(r.Auth))
			headers := []string{}
			if r.Idempotency {
				headers = append(headers, "`Idempotency-Key`（必填）")
			} else if r.Method != "GET" && r.Auth == "app" {
				headers = append(headers, "`Idempotency-Key`（可选）")
			}
			if r.Revision {
				headers = append(headers, "`If-Match: \"<revision>\"`（必填）")
			}
			if r.ID == "events" {
				headers = append(headers, "`Last-Event-ID`（可选）")
			}
			if bodyType(r) != nil {
				headers = append(headers, "`Content-Type: application/json`")
			}
			headers = append(headers, "`X-Request-ID`（可选）")
			fmt.Fprintf(&b, "- 请求头：%s\n", strings.Join(headers, "、"))
			fmt.Fprintf(&b, "- 成功：HTTP %d，`data` 为 [%s](#schema-%s)\n", r.Status, r.Response, strings.ToLower(r.Response))
			if r.Idempotency {
				b.WriteString("- 幂等：同键同参数重放原结果并返回 `Idempotency-Replayed: true`，不会再次调用学校；同键不同参数返回 409 `IDEMPOTENCY_CONFLICT`\n")
			}
			if len(r.Query) > 0 && r.Query[0].Name == "limit" {
				b.WriteString("- 分页：`limit` 1–100（默认 20）+ 不透明 `cursor`；排序稳定，游标绑定用户和查询条件\n")
			}
			if strings.HasPrefix(r.ID, "library_") || r.ID == "overview" {
				b.WriteString("- 缓存：实时读取学校并返回 `checked_at`；`stale=false`。不缓存开放检测相关日期数据\n")
			}
			if params := pathParams(r.Path); len(params) > 0 {
				b.WriteString("\n路径参数：")
				for i, p := range params {
					if i > 0 {
						b.WriteString("、")
					}
					fmt.Fprintf(&b, "`%s`", p)
				}
				b.WriteString("（字符串 ID，`^[A-Za-z0-9_-]{1,128}$`，非本人资源返回 404）\n")
			}
			if len(r.Query) > 0 {
				b.WriteString("\n查询参数：\n\n| 参数 | 类型 | 必填 | 说明 |\n|---|---|---|---|\n")
				for _, q := range r.Query {
					req := "否"
					if q.Required {
						req = "是"
					}
					desc := q.Description
					if len(q.Enum) > 0 {
						desc += "；取值 `" + strings.Join(q.Enum, "` `") + "`"
					}
					fmt.Fprintf(&b, "| `%s` | %s | %s | %s |\n", q.Name, q.Type, req, mdEscape(desc))
				}
			}
			if t := bodyType(r); t != nil {
				fmt.Fprintf(&b, "\n请求体 `%s`（未知字段、重复键、null 非空字段均返回 400）：\n\n| 字段 | 类型 | 必填 | 说明 |\n|---|---|---|---|\n", t.Name())
				g.fieldTable(&b, t, "", map[reflect.Type]bool{t: true})
				b.WriteString("\n请求示例：\n\n" + jsonBlock(g.requestExample(t)))
			}
			switch r.Response {
			case "EventStream":
				b.WriteString("\n响应示例（`text/event-stream`）：\n\n```text\n: connected\n\nid: evt_demo\nevent: task.succeeded\ndata: {\"event_id\":\"evt_demo\",\"type\":\"task.succeeded\",...}\n\n: heartbeat\n```\n")
			case "Metrics":
				b.WriteString("\n响应示例（`text/plain`）：\n\n```text\nlibseat_queue_tasks_reconciling 0\nlibseat_worker_ready 1\n```\n")
			default:
				b.WriteString("\n成功响应示例：\n\n" + jsonBlock(o("ok", true, "data", g.example(ref(r.Response), r.Response, 0), "request_id", "req_demo", "server_time", "2026-11-06T12:00:00Z")))
			}
			b.WriteString("\n主要失败：\n\n| HTTP | code |\n|---|---|\n")
			for _, f := range routeFailures(r) {
				fmt.Fprintf(&b, "| %d | `%s` |\n", f.Status, f.Code)
			}
		}
	}
	b.WriteString("\n## 数据结构\n\n以下结构为响应 `data` 及其嵌套对象。“总是返回”表示字段总会出现（可空字段以 `null` 出现）。\n")
	names := append([]string(nil), g.order...)
	sort.Strings(names)
	for _, name := range names {
		if g.inputs[name] || name == "ErrorEnvelope" || name == "ID" {
			continue
		}
		fmt.Fprintf(&b, "\n<a id=\"schema-%s\"></a>\n### %s\n\n", strings.ToLower(name), name)
		g.schemaTable(&b, name)
	}
	return b.String()
}
