package httpapi_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"strings"
	"testing"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/httpapi"
	"libseat/backend/internal/service"
	"libseat/backend/internal/testutil"
)

type harness struct {
	t             *testing.T
	s             *service.Service
	h             http.Handler
	access, proof string
	covered       map[string]bool
	serial        int
}

func newHarness(t *testing.T) (*harness, *testutil.Fixture) {
	f := testutil.New(t)
	s, _ := testutil.Service(t, f)
	s.WorkerReady.Store(true)
	return &harness{t: t, s: s, h: httpapi.New(s, nil), covered: map[string]bool{}}, f
}

func TestAnonymousRateLimitWithTrustedProxy(t *testing.T) {
	x, _ := newHarness(t)
	x.s.Config.TrustedProxies = []netip.Prefix{netip.MustParsePrefix("127.0.0.1/32")}
	call := func(peer, forwarded string) int {
		req := httptest.NewRequest("GET", "/api/v1/capabilities", nil)
		req.RemoteAddr = peer
		req.Header.Set("X-Real-IP", forwarded)
		rr := httptest.NewRecorder()
		x.h.ServeHTTP(rr, req)
		return rr.Code
	}
	for i := 0; i < 240; i++ {
		if got := call("127.0.0.1:50000", "198.51.100.1"); got != 200 {
			t.Fatalf("request %d: status %d", i+1, got)
		}
	}
	if got := call("127.0.0.1:50001", "198.51.100.1"); got != 429 {
		t.Fatalf("exhausted client: status %d", got)
	}
	if got := call("127.0.0.1:50002", "198.51.100.2"); got != 200 {
		t.Fatalf("independent client: status %d", got)
	}
	for i := 0; i < 240; i++ {
		if got := call("203.0.113.1:50000", fmt.Sprintf("192.0.2.%d", i%200+1)); got != 200 {
			t.Fatalf("direct request %d: status %d", i+1, got)
		}
	}
	if got := call("203.0.113.1:50001", "192.0.2.250"); got != 429 {
		t.Fatalf("spoofed header bypassed quota: status %d", got)
	}
}
func decode[T any](t testing.TB, v any) T {
	t.Helper()
	b, e := json.Marshal(v)
	if e != nil {
		t.Fatal(e)
	}
	var out T
	if e = json.Unmarshal(b, &out); e != nil {
		t.Fatal(e)
	}
	return out
}
func spec(id string) httpapi.Route {
	for _, r := range httpapi.Routes() {
		if r.ID == id {
			return r
		}
	}
	panic("missing route " + id)
}
func (x *harness) call(id string, params map[string]string, query string, input any, headers map[string]string) any {
	x.t.Helper()
	r := spec(id)
	path := r.Path
	for key, value := range params {
		path = strings.ReplaceAll(path, "{"+key+"}", value)
	}
	if !strings.HasPrefix(path, "/health/") && path != "/metrics" {
		path = "/api/v1" + path
	}
	if query != "" {
		path += "?" + query
	}
	body := []byte(`{}`)
	if input != nil {
		var e error
		body, e = json.Marshal(input)
		if e != nil {
			x.t.Fatal(e)
		}
	}
	req := httptest.NewRequest(r.Method, path, bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Request-ID", "http-contract-test")
	if r.Auth == "ops" {
		req.Header.Set("Authorization", "Bearer "+x.s.Config.OpsToken)
	} else if r.Auth == "app" || r.Auth == "event" {
		req.Header.Set("Authorization", "Bearer "+x.access)
	} else if r.Auth == "challenge" {
		req.Header.Set("X-Challenge-Token", x.proof)
	}
	x.serial++
	if r.Idempotency {
		req.Header.Set("Idempotency-Key", fmt.Sprintf("contract-%d", x.serial))
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rr := httptest.NewRecorder()
	x.h.ServeHTTP(rr, req)
	if rr.Code != r.Status {
		x.t.Fatalf("%s %s: status=%d body=%s", r.Method, path, rr.Code, rr.Body.String())
	}
	x.covered[id] = true
	if id == "metrics" {
		if !strings.Contains(rr.Body.String(), "libseat_worker_ready 1") {
			x.t.Fatal("metrics missing")
		}
		return nil
	}
	var out struct {
		OK         bool      `json:"ok"`
		Data       any       `json:"data"`
		RequestID  string    `json:"request_id"`
		ServerTime time.Time `json:"server_time"`
	}
	if e := json.Unmarshal(rr.Body.Bytes(), &out); e != nil || !out.OK || out.RequestID != "http-contract-test" || out.ServerTime.IsZero() {
		x.t.Fatalf("bad envelope %s: %v", rr.Body.String(), e)
	}
	if strings.Contains(rr.Body.String(), "school-") || strings.Contains(rr.Body.String(), "synthetic-signing-key") || strings.Contains(rr.Body.String(), `"password"`) {
		x.t.Fatalf("secret leaked in %s", id)
	}
	return out.Data
}
func version(n int64) map[string]string {
	return map[string]string{"If-Match": fmt.Sprintf("\"%d\"", n)}
}
func loginInput(name string) service.LoginInput {
	return service.LoginInput{ProviderID: "lnu", SchoolUsername: name, Password: "pw", RememberCredential: true, Device: domain.DeviceInfo{InstallationID: "phone-" + name, Platform: "android"}, Verification: domain.Verification{Mode: "auto"}}
}
func (x *harness) login(name string) domain.AuthTokens {
	x.t.Helper()
	out := decode[domain.AuthTokens](x.t, x.call("login", nil, "", loginInput(name), nil))
	x.access = out.AccessToken
	return out
}
func (x *harness) execute(kind, id string) {
	x.t.Helper()
	if e := x.s.Execute(context.Background(), kind, id, "contract-worker"); e != nil {
		x.t.Fatal(e)
	}
}

func TestAllRoutesHaveRealSuccessfulServiceContracts(t *testing.T) {
	x, f := newHarness(t)
	ch := decode[domain.Challenge](t, x.call("challenge_create", nil, "", service.ChallengeCreate{ProviderID: "lnu", SchoolUsername: "alice"}, nil))
	x.proof = ch.ChallengeTicket
	x.call("challenge_get", map[string]string{"challenge_id": ch.ID}, "", nil, nil)
	ch = decode[domain.Challenge](t, x.call("challenge_refresh", map[string]string{"challenge_id": ch.ID}, "", nil, nil))
	x.proof = ch.ChallengeTicket
	manual := loginInput("alice")
	manual.Verification = domain.Verification{Mode: "manual", ChallengeID: ch.ID, ChallengeVersion: ch.Version, ChallengeTicket: ch.ChallengeTicket, Answer: "abcd"}
	u := decode[domain.AuthTokens](t, x.call("login", nil, "", manual, nil))
	x.access = u.AccessToken
	u = decode[domain.AuthTokens](t, x.call("refresh", nil, "", service.RefreshInput{RefreshToken: u.RefreshToken}, nil))
	x.access = u.AccessToken
	account := map[string]string{"account_id": u.ProviderAccount.ID}
	for _, id := range []string{"capabilities", "providers", "me", "accounts", "sessions", "live", "ready", "metrics"} {
		x.call(id, nil, "", nil, nil)
	}
	x.call("provider", map[string]string{"provider_id": "lnu"}, "", nil, nil)
	x.call("account", account, "", nil, nil)
	name := "App测试读者"
	x.call("me_patch", nil, "", service.MePatch{DisplayName: &name}, version(u.User.Revision))
	pref := decode[domain.Preferences](t, x.call("preferences", nil, "", nil, nil))
	x.call("preferences_put", nil, "", service.PreferencesInput{Providers: pref.Providers}, version(pref.Revision))
	other := decode[domain.ProviderAccount](t, x.call("account_create", nil, "", service.BindInput{ProviderID: "lnu", SchoolUsername: "alice2", Password: "pw", RememberCredential: true, Verification: domain.Verification{Mode: "auto"}}, nil))
	otherParam := map[string]string{"account_id": other.ID}
	yes := true
	other = decode[domain.ProviderAccount](t, x.call("credentials", otherParam, "", service.CredentialsInput{Password: "pw", RememberCredential: &yes, Verification: domain.Verification{Mode: "auto"}}, version(other.Revision)))
	x.call("session_check", otherParam, "", nil, nil)
	x.call("session_refresh", otherParam, "", service.SessionRefreshInput{Verification: domain.Verification{Mode: "auto"}}, nil)
	x.call("account_delete", otherParam, "", nil, nil)
	for _, item := range []struct {
		id, q string
		p     map[string]string
	}{
		{"library_settings", "", account}, {"library_filters", "", account}, {"library_buildings", "limit=1", account},
		{"library_floors", "", map[string]string{"account_id": u.ProviderAccount.ID, "building_id": "2"}},
		{"library_rooms", "building_id=2&floor=3&date=2026-11-07", account},
		{"library_room", "date=2026-11-07", map[string]string{"account_id": u.ProviderAccount.ID, "room_id": "29"}},
		{"library_layout", "date=2026-11-07", map[string]string{"account_id": u.ProviderAccount.ID, "room_id": "29"}},
		{"library_seats", "date=2026-11-07&start_time=08%3A00&end_time=11%3A00&room_id=29", account},
		{"library_slots", "date=2026-11-07&start_time=08%3A00", map[string]string{"account_id": u.ProviderAccount.ID, "seat_id": "seat-64"}},
		{"library_availability", "date=2026-11-07&start_time=08%3A00&duration_minutes=180", account},
		{"overview", "date=2026-11-07", account},
	} {
		x.call(item.id, item.p, item.q, nil, nil)
	}
	plan := decode[domain.Plan](t, x.call("plan_create", nil, "", testutil.Arrangement(u.ProviderAccount.ID), nil))
	planParam := map[string]string{"plan_id": plan.ID}
	x.call("plan", planParam, "", nil, nil)
	plan = decode[domain.Plan](t, x.call("plan_refresh", planParam, "", nil, version(plan.Revision)))
	attemptInput := service.AttemptCreate{PlanID: plan.ID, PlanRevision: plan.Revision, VerificationMode: "manual"}
	a := decode[domain.BookingAttempt](t, x.call("attempt_create", nil, "", attemptInput, nil))
	ap := map[string]string{"attempt_id": a.ID}
	x.call("attempt_cancel", ap, "", nil, nil)
	a = decode[domain.BookingAttempt](t, x.call("attempt_create", nil, "", attemptInput, nil))
	ap["attempt_id"] = a.ID
	x.execute("booking_attempts", a.ID)
	ch = decode[domain.Challenge](t, x.call("attempt_challenge", ap, "", nil, nil))
	ch = decode[domain.Challenge](t, x.call("attempt_challenge_refresh", ap, "", service.ChallengeRefreshInput{ChallengeVersion: ch.Version}, nil))
	x.call("attempt_answer", ap, "", service.ChallengeAnswerInput{ChallengeID: ch.ID, ChallengeVersion: ch.Version, Clicks: []domain.Click{{X: 20, Y: 30}}}, nil)
	x.execute("booking_attempts", a.ID)
	a = decode[domain.BookingAttempt](t, x.call("attempt", ap, "", nil, nil))
	x.call("attempts", nil, "account_id="+u.ProviderAccount.ID, nil, nil)
	if a.Status != "succeeded" || a.ReservationID == nil {
		t.Fatal(a)
	}
	x.call("plan_delete", planParam, "", nil, nil)
	rp := map[string]string{"reservation_id": *a.ReservationID}
	for _, id := range []string{"reservations", "reservation_history"} {
		x.call(id, nil, "account_id="+u.ProviderAccount.ID, nil, nil)
	}
	x.call("reservation", rp, "", nil, nil)
	x.call("reservation_sync", rp, "", nil, nil)
	for _, action := range []string{"check-in", "leave", "return", "stop"} {
		op := decode[domain.ReservationOperation](t, x.call("reservation_action_"+action, rp, "", nil, nil))
		x.execute("reservation_operations", op.ID)
		result := decode[domain.ReservationOperation](t, x.call("operation", map[string]string{"operation_id": op.ID}, "", nil, nil))
		if result.Status != "succeeded" {
			t.Fatal(result)
		}
	}
	x.call("operations", nil, "reservation_id="+*a.ReservationID, nil, nil)
	// Cancel operates on a new real reservation, never a fabricated success.
	plan = decode[domain.Plan](t, x.call("plan_create", nil, "", testutil.Arrangement(u.ProviderAccount.ID), nil))
	a = decode[domain.BookingAttempt](t, x.call("attempt_create", nil, "", service.AttemptCreate{PlanID: plan.ID, PlanRevision: plan.Revision, VerificationMode: "auto"}, nil))
	x.execute("booking_attempts", a.ID)
	a = decode[domain.BookingAttempt](t, x.call("attempt", map[string]string{"attempt_id": a.ID}, "", nil, nil))
	op := decode[domain.ReservationOperation](t, x.call("reservation_action_cancel", map[string]string{"reservation_id": *a.ReservationID}, "", nil, nil))
	x.execute("reservation_operations", op.ID)
	// Task commands exercise state transitions and a fresh retry resource.
	in := testutil.TaskInput(u.ProviderAccount.ID, x.s.Now())
	one := 1
	in.RetryPolicy.MaxBookingAttempts = &one
	task := decode[domain.Task](t, x.call("task_create", nil, "", in, nil))
	tp := map[string]string{"task_id": task.ID}
	start := in.Arrangement
	start.StartTime = "09:00"
	task = decode[domain.Task](t, x.call("task_patch", tp, "", service.TaskPatch{Arrangement: &start}, version(task.Revision)))
	task = decode[domain.Task](t, x.call("task_pause", tp, "", nil, version(task.Revision)))
	task = decode[domain.Task](t, x.call("task_resume", tp, "", nil, version(task.Revision)))
	f.Configure(func(f *testutil.Fixture) { f.BookRejects = 1 })
	x.execute("tasks", task.ID)
	task = decode[domain.Task](t, x.call("task", tp, "", nil, nil))
	if task.Status != "failed" {
		t.Fatal(task)
	}
	x.call("tasks", nil, "status=failed", nil, nil)
	x.call("task_events", tp, "", nil, nil)
	retry := decode[domain.Task](t, x.call("task_retry", tp, "", service.TaskRetryInput{RunAt: x.s.Now(), DeadlineAt: x.s.Now().Add(5 * time.Minute)}, nil))
	x.call("task_cancel", map[string]string{"task_id": retry.ID}, "", nil, nil)
	template := domain.ArrangementTemplate{StartMode: "fixed", StartTime: "10:00", DurationMinutes: 180, Targets: []domain.Target{{BuildingID: "2", RoomID: "29", SeatNames: []string{}}}, Fallback: domain.Fallback{MinDurationMinutes: 60}}
	schedule := decode[domain.Schedule](t, x.call("schedule_create", nil, "", service.ScheduleCreate{ProviderAccountID: u.ProviderAccount.ID, Timezone: "Asia/Shanghai", Weekdays: []int{1, 2, 3, 4, 5, 6, 7}, Times: []string{"09:00"}, Arrangement: template}, nil))
	sp := map[string]string{"schedule_id": schedule.ID}
	x.call("schedules", nil, "enabled=true", nil, nil)
	x.call("schedule", sp, "", nil, nil)
	x.call("schedule_tasks", sp, "", nil, nil)
	no := false
	x.call("schedule_patch", sp, "", service.SchedulePatch{Enabled: &no}, version(schedule.Revision))
	x.call("schedule_delete", sp, "", nil, nil)
	device := decode[domain.Device](t, x.call("device_create", nil, "", service.DeviceCreate{InstallationID: "push-install", Platform: "android", PushProvider: "fcm", PushToken: "synthetic-push-credential"}, nil))
	dp := map[string]string{"device_id": device.ID}
	x.call("devices", nil, "", nil, nil)
	x.call("device_patch", dp, "", service.DevicePatch{Enabled: &no}, nil)
	x.call("device_delete", dp, "", nil, nil)
	np := decode[domain.NotificationPreferences](t, x.call("notification_preferences", nil, "", nil, nil))
	x.call("notification_preferences_put", nil, "", service.NotificationPreferencesInput{EventTypes: []string{}, Timezone: "Asia/Shanghai"}, version(np.Revision))
	if _, e := x.s.DB.DeliverOutbox(context.Background(), x.s.Now(), 100); e != nil {
		t.Fatal(e)
	}
	notifications := decode[struct {
		Items []domain.Notification `json:"items"`
	}](t, x.call("notifications", nil, "", nil, nil))
	if len(notifications.Items) == 0 {
		t.Fatal("notifications missing")
	}
	n := notifications.Items[0]
	nparam := map[string]string{"notification_id": n.ID}
	x.call("notification", nparam, "", nil, nil)
	x.call("notification_read", nparam, "", nil, nil)
	x.call("notifications_read_all", nil, "", service.ReadAllInput{ThroughEventID: n.EventID}, nil)
	events := decode[struct {
		Items []domain.Event `json:"items"`
	}](t, x.call("event_log", nil, "", nil, nil))
	if len(events.Items) == 0 {
		t.Fatal("events missing")
	}
	ticket := decode[struct {
		Ticket string `json:"ticket"`
	}](t, x.call("event_ticket", nil, "", nil, nil))
	x.stream(ticket.Ticket, events.Items[len(events.Items)-1].EventID)
	// Device revocation is checked with a separate valid App session.
	previous := x.access
	x.login("alice")
	sessions := decode[struct {
		Items []domain.Session `json:"items"`
	}](t, x.call("sessions", nil, "", nil, nil))
	for _, session := range sessions.Items {
		if !session.IsCurrent && !session.Revoked {
			x.call("session_delete", map[string]string{"session_id": session.ID}, "", nil, nil)
			break
		}
	}
	if _, e := x.s.DB.AuthAccess(context.Background(), previous, x.s.Now()); e == nil {
		t.Fatal("device revocation did not invalidate access token")
	}
	x.call("logout", nil, "", nil, nil)
	x.login("alice")
	x.call("logout_all", nil, "", nil, nil)
	for _, route := range httpapi.Routes() {
		if !x.covered[route.ID] {
			t.Errorf("route not exercised successfully: %s %s", route.Method, route.Path)
		}
	}
}

func (x *harness) stream(ticket, last string) {
	x.t.Helper()
	server := httptest.NewServer(x.h)
	defer server.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "GET", server.URL+"/api/v1/events?ticket="+url.QueryEscape(ticket), nil)
	req.Header.Set("Last-Event-ID", last)
	r, e := server.Client().Do(req)
	if e != nil {
		x.t.Fatal(e)
	}
	defer r.Body.Close()
	if r.StatusCode != 200 || r.Header.Get("X-Accel-Buffering") != "no" {
		x.t.Fatal(r.StatusCode)
	}
	reader := bufio.NewReader(r.Body)
	line, e := reader.ReadString('\n')
	if e != nil || line != ": connected\n" {
		x.t.Fatal(line, e)
	}
	x.covered["events"] = true
	for i := 0; i < 12; i++ {
		line, e = reader.ReadString('\n')
		if e != nil {
			x.t.Fatal(e)
		}
		if strings.HasPrefix(line, "id: ") {
			return
		}
	}
	x.t.Fatal("persisted SSE event not replayed")
}

func TestEveryProtectedRouteRejectsUnauthenticatedClients(t *testing.T) {
	x, _ := newHarness(t)
	for _, route := range httpapi.Routes() {
		if route.Auth == "public" || route.Auth == "challenge" {
			continue
		}
		t.Run(route.ID, func(t *testing.T) {
			path := route.Path
			for _, key := range []string{"provider_id", "account_id", "building_id", "room_id", "seat_id", "plan_id", "attempt_id", "reservation_id", "operation_id", "task_id", "schedule_id", "device_id", "notification_id", "session_id"} {
				path = strings.ReplaceAll(path, "{"+key+"}", "unknown")
			}
			if !strings.HasPrefix(path, "/health/") && path != "/metrics" {
				path = "/api/v1" + path
			}
			q := url.Values{}
			for _, p := range route.Query {
				if p.Required {
					switch p.Name {
					case "date":
						q.Set(p.Name, "2026-11-07")
					case "start_time":
						q.Set(p.Name, "08:00")
					case "end_time":
						q.Set(p.Name, "11:00")
					case "duration_minutes":
						q.Set(p.Name, "180")
					}
				}
			}
			if len(q) > 0 {
				path += "?" + q.Encode()
			}
			rr := httptest.NewRecorder()
			x.h.ServeHTTP(rr, httptest.NewRequest(route.Method, path, strings.NewReader(`{}`)))
			if rr.Code != 401 {
				t.Fatalf("got %d %s", rr.Code, rr.Body.String())
			}
		})
	}
}

func TestStrictJSONRevisionsPaginationAndCrossUserIDs(t *testing.T) {
	x, f := newHarness(t)
	u := x.login("alice")
	for _, body := range []string{`{"display_name":"one","display_name":"two"}`, `{"user_id":"bob"}`, `{"display_name":false}`, `{"display_name":null}`, `[]`, `{} {}`, `{"timezone":{"unknown":true}}`} {
		r := httptest.NewRequest("PATCH", "/api/v1/me", strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer "+x.access)
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("If-Match", "\"1\"")
		rr := httptest.NewRecorder()
		x.h.ServeHTTP(rr, r)
		if rr.Code != 400 {
			t.Fatalf("body %s accepted: %d", body, rr.Code)
		}
	}
	for _, item := range []struct {
		header string
		status int
	}{{"", 428}, {"\"999\"", 412}} {
		r := httptest.NewRequest("PATCH", "/api/v1/me", strings.NewReader(`{"display_name":"new"}`))
		r.Header.Set("Authorization", "Bearer "+x.access)
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("If-Match", item.header)
		rr := httptest.NewRecorder()
		x.h.ServeHTTP(rr, r)
		if rr.Code != item.status {
			t.Fatal(rr.Code)
		}
	}
	r := httptest.NewRequest("PATCH", "/api/v1/me", strings.NewReader(strings.Repeat(" ", int(x.s.Config.MaxBodyBytes))+`{}`))
	r.Header.Set("Authorization", "Bearer "+x.access)
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set("If-Match", "\"1\"")
	rr := httptest.NewRecorder()
	x.h.ServeHTTP(rr, r)
	if rr.Code != 413 {
		t.Fatal(rr.Code)
	}
	params := map[string]string{"account_id": u.ProviderAccount.ID}
	page := decode[domain.Page](t, x.call("library_rooms", params, "limit=1&date=2026-11-07", nil, nil))
	if len(page.Items) != 1 || page.NextCursor == nil {
		t.Fatal("rooms pagination missing", page)
	}
	second := decode[domain.Page](t, x.call("library_rooms", params, "limit=1&date=2026-11-07&cursor="+url.QueryEscape(*page.NextCursor), nil, nil))
	if len(second.Items) != 1 || second.NextCursor != nil {
		t.Fatal(second)
	}
	b := testutil.Login(t, x.s, "bob", true)
	for _, path := range []string{"/api/v1/provider-accounts/" + u.ProviderAccount.ID, "/api/v1/provider-accounts/" + u.ProviderAccount.ID + "/library/rooms"} {
		r = httptest.NewRequest("GET", path, nil)
		r.Header.Set("Authorization", "Bearer "+b.AccessToken)
		rr = httptest.NewRecorder()
		x.h.ServeHTTP(rr, r)
		if rr.Code != 404 {
			t.Fatal("cross-user resource accessible", rr.Code)
		}
	}
	for _, query := range []string{"status=made_up", "status=scheduled&status=failed", "run_from=tomorrow", "limit=101"} {
		r = httptest.NewRequest("GET", "/api/v1/tasks?"+query, nil)
		r.Header.Set("Authorization", "Bearer "+x.access)
		rr = httptest.NewRecorder()
		x.h.ServeHTTP(rr, r)
		if rr.Code != 400 {
			t.Fatal(query, rr.Code)
		}
	}
	books, actions, _ := f.Counts()
	if books != 0 || actions != 0 {
		t.Fatal("read/validation test caused school writes")
	}
}
