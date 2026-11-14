package httpapi

import (
	"context"
	"encoding/json"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/go-chi/chi/v5"
	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
	"libseat/backend/internal/service"
)

func pageLimit(r *http.Request) int {
	if v := r.URL.Query().Get("limit"); v != "" {
		n, _ := strconv.Atoi(v)
		return n
	}
	return 20
}
func scope(r *http.Request) string {
	q := r.URL.Query()
	q.Del("limit")
	q.Del("cursor")
	return r.URL.Path + "?" + q.Encode()
}
func (a *API) memoryPage(r *http.Request, user string, values []any) (domain.Page, error) {
	type item struct {
		value any
		at    int64
		id    string
	}
	items := []item{}
	for _, value := range values {
		b, _ := json.Marshal(value)
		var fields struct {
			ID        string    `json:"id"`
			CreatedAt time.Time `json:"created_at"`
		}
		if e := json.Unmarshal(b, &fields); e != nil {
			return domain.Page{}, e
		}
		items = append(items, item{value, fields.CreatedAt.UnixMilli(), fields.ID})
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].at == items[j].at {
			return items[i].id > items[j].id
		}
		return items[i].at > items[j].at
	})
	var after *auth.Cursor
	if text := r.URL.Query().Get("cursor"); text != "" {
		c, e := auth.DecodeCursor(a.Service.Config.FingerprintKey, text, user, scope(r))
		if e != nil {
			return domain.Page{}, e
		}
		after = &c
	}
	page := domain.Page{Items: []any{}}
	limit := pageLimit(r)
	for _, v := range items {
		if after != nil && (v.at > after.At || v.at == after.At && v.id >= after.ID) {
			continue
		}
		if len(page.Items) == limit {
			last := itemsFromPage(page.Items[len(page.Items)-1])
			cursor := auth.EncodeCursor(a.Service.Config.FingerprintKey, auth.Cursor{Scope: scope(r), User: user, At: last.at, ID: last.id})
			page.NextCursor = &cursor
			break
		}
		page.Items = append(page.Items, v.value)
	}
	return page, nil
}
func itemsFromPage(value any) struct {
	at int64
	id string
} {
	b, _ := json.Marshal(value)
	var v struct {
		ID        string    `json:"id"`
		CreatedAt time.Time `json:"created_at"`
	}
	json.Unmarshal(b, &v)
	return struct {
		at int64
		id string
	}{v.CreatedAt.UnixMilli(), v.ID}
}
func (a *API) dispatch(r *http.Request, spec Route, p domain.Principal, c sqlite.Command, revision int64, input any) (data any, status int, err error) {
	s := a.Service
	ctx := r.Context()
	q := r.URL.Query()
	param := func(name string) string { return chi.URLParam(r, name) }
	status = spec.Status
	if strings.HasPrefix(spec.ID, "reservation_action_") {
		data, err = s.CreateReservationOperation(ctx, c, param("reservation_id"), strings.TrimPrefix(spec.ID, "reservation_action_"))
		return
	}
	if strings.HasPrefix(spec.ID, "library_") {
		duration, _ := strconv.Atoi(q.Get("duration_minutes"))
		operation := strings.TrimPrefix(spec.ID, "library_")
		operation = mapSlotName(operation)
		data, err = s.Library(ctx, p.UserID, param("account_id"), operation, service.LibraryQuery{Date: q.Get("date"), Building: firstNonempty(param("building_id"), q.Get("building_id")), Floor: q.Get("floor"), Room: firstNonempty(param("room_id"), q.Get("room_id")), Seat: param("seat_id"), Start: q.Get("start_time"), End: q.Get("end_time"), Duration: duration, Limit: pageLimit(r), Cursor: q.Get("cursor"), Refresh: q.Get("refresh") == "true"})
		return
	}
	switch spec.ID {
	case "capabilities":
		data = s.Capabilities()
	case "providers":
		value, e := s.ProviderInfo("lnu")
		if e != nil {
			err = e
			return
		}
		data, err = a.memoryPage(r, "", []any{value})
	case "provider":
		data, err = s.ProviderInfo(param("provider_id"))
	case "challenge_create":
		data, err = s.CreateLoginChallenge(ctx, *input.(*service.ChallengeCreate))
	case "challenge_get":
		data, err = s.GetLoginChallenge(ctx, param("challenge_id"), r.Header.Get("X-Challenge-Token"))
	case "challenge_refresh":
		data, err = s.RefreshLoginChallenge(ctx, param("challenge_id"), r.Header.Get("X-Challenge-Token"))
	case "login":
		data, err = s.Login(ctx, *input.(*service.LoginInput))
	case "refresh":
		data, err = s.Refresh(ctx, *input.(*service.RefreshInput))
	case "logout":
		err = s.DB.Revoke(ctx, p, p.SessionID, false, s.Now())
		data = map[string]bool{"revoked": true}
	case "logout_all":
		err = s.DB.Revoke(ctx, p, "", true, s.Now())
		data = map[string]bool{"revoked": true}
	case "session_delete":
		err = s.DB.Revoke(ctx, p, param("session_id"), false, s.Now())
		data = map[string]bool{"revoked": true}
	case "sessions":
		values, e := s.DB.Sessions(ctx, p)
		if e != nil {
			err = e
			return
		}
		items := []any{}
		for _, v := range values {
			items = append(items, v)
		}
		data, err = a.memoryPage(r, p.UserID, items)
	case "me":
		data, err = s.DB.User(ctx, p.UserID)
	case "me_patch":
		data, err = s.PatchMe(ctx, c, revision, *input.(*service.MePatch))
	case "preferences":
		data, err = s.Get(ctx, p.UserID, "preferences", p.UserID)
	case "preferences_put":
		data, err = s.PutPreferences(ctx, c, revision, *input.(*service.PreferencesInput))
	case "accounts":
		values, e := s.Accounts(ctx, p.UserID)
		if e != nil {
			err = e
			return
		}
		items := []any{}
		for _, v := range values {
			items = append(items, v)
		}
		data, err = a.memoryPage(r, p.UserID, items)
	case "account":
		data, err = s.Account(ctx, p.UserID, param("account_id"))
	case "account_create":
		data, err = s.Bind(ctx, c, *input.(*service.BindInput))
	case "credentials":
		data, err = s.Credentials(ctx, c, param("account_id"), revision, *input.(*service.CredentialsInput))
	case "session_check":
		data, err = s.CheckSchoolSession(ctx, p.UserID, param("account_id"))
	case "session_refresh":
		data, err = s.RefreshSchoolSession(ctx, c, param("account_id"), *input.(*service.SessionRefreshInput))
	case "account_delete":
		data, err = s.DeleteAccount(ctx, c, param("account_id"))
	case "overview":
		data, err = s.Overview(ctx, p.UserID, param("account_id"), q.Get("date"))
	case "plan_create":
		data, err = s.CreatePlan(ctx, p.UserID, *input.(*domain.Arrangement))
	case "plan":
		data, err = s.Get(ctx, p.UserID, "booking_plans", param("plan_id"))
	case "plan_refresh":
		data, err = s.RefreshPlan(ctx, p.UserID, param("plan_id"), revision)
	case "plan_delete":
		data, err = s.DeletePlan(ctx, c, param("plan_id"))
	case "attempt_create":
		data, err = s.CreateAttempt(ctx, c, *input.(*service.AttemptCreate))
	case "attempt":
		data, err = s.Get(ctx, p.UserID, "booking_attempts", param("attempt_id"))
	case "attempt_challenge":
		data, err = s.AttemptChallenge(ctx, p.UserID, param("attempt_id"))
	case "attempt_challenge_refresh":
		data, err = s.RefreshAttemptChallenge(ctx, p.UserID, param("attempt_id"), *input.(*service.ChallengeRefreshInput))
	case "attempt_answer":
		data, err = s.AnswerAttemptChallenge(ctx, c, param("attempt_id"), *input.(*service.ChallengeAnswerInput))
	case "attempt_cancel":
		data, err = s.CancelAttempt(ctx, c, param("attempt_id"))
	case "reservation":
		data, err = s.Get(ctx, p.UserID, "reservations", param("reservation_id"))
	case "reservation_sync":
		data, err = s.SyncReservation(ctx, p.UserID, param("reservation_id"))
	case "reservations", "reservation_history":
		data, err = a.reservations(r, p, spec.ID == "reservation_history")
	case "operation":
		data, err = s.Get(ctx, p.UserID, "reservation_operations", param("operation_id"))
	case "task_create":
		data, err = s.CreateTask(ctx, c, *input.(*service.TaskCreate))
	case "task":
		data, err = s.Get(ctx, p.UserID, "tasks", param("task_id"))
	case "task_patch":
		data, err = s.PatchTask(ctx, c, param("task_id"), revision, *input.(*service.TaskPatch))
	case "task_pause", "task_resume", "task_cancel":
		data, err = s.TaskCommand(ctx, c, param("task_id"), strings.TrimPrefix(spec.ID, "task_"), revision)
	case "task_retry":
		data, err = s.RetryTask(ctx, c, param("task_id"), *input.(*service.TaskRetryInput))
	case "schedule_create":
		data, err = s.CreateSchedule(ctx, c, *input.(*service.ScheduleCreate))
	case "schedule":
		data, err = s.Get(ctx, p.UserID, "schedules", param("schedule_id"))
	case "schedule_patch":
		data, err = s.PatchSchedule(ctx, c, param("schedule_id"), revision, *input.(*service.SchedulePatch))
	case "schedule_delete":
		data, err = s.DeleteSchedule(ctx, c, param("schedule_id"))
	case "event_log", "task_events":
		data, err = a.eventLog(r, p, spec.ID == "task_events")
	case "event_ticket":
		token := auth.Token()
		err = s.DB.EventTicket(ctx, p, token, s.Now())
		data = map[string]any{"ticket": token, "expires_in": 60}
	case "device_create":
		data, err = s.CreateDevice(ctx, c, *input.(*service.DeviceCreate))
	case "device_patch":
		data, err = s.PatchDevice(ctx, c, param("device_id"), *input.(*service.DevicePatch))
	case "device_delete":
		data, err = s.DeleteDevice(ctx, c, param("device_id"))
	case "notification_preferences":
		data, err = s.Get(ctx, p.UserID, "notification_preferences", p.UserID)
	case "notification_preferences_put":
		data, err = s.PutNotificationPreferences(ctx, c, revision, *input.(*service.NotificationPreferencesInput))
	case "notification":
		data, err = s.Get(ctx, p.UserID, "notifications", param("notification_id"))
	case "notification_read":
		data, err = s.ReadNotification(ctx, c, param("notification_id"))
	case "notifications_read_all":
		data, err = s.ReadAllNotifications(ctx, c, *input.(*service.ReadAllInput))
	case "attempts", "operations", "tasks", "schedules", "schedule_tasks", "devices", "notifications":
		kinds := map[string]string{"attempts": "booking_attempts", "operations": "reservation_operations", "tasks": "tasks", "schedules": "schedules", "schedule_tasks": "tasks", "devices": "devices", "notifications": "notifications"}
		kind := kinds[spec.ID]
		f := sqlite.ListQuery{Account: q.Get("account_id"), Status: q.Get("status")}
		if spec.ID == "operations" && q.Get("reservation_id") != "" {
			if _, e := s.Get(ctx, p.UserID, "reservations", q.Get("reservation_id")); e != nil {
				err = e
				return
			}
			f.Parent = q.Get("reservation_id")
		}
		if spec.ID == "tasks" {
			f.RunFrom = q.Get("run_from")
			f.RunUntil = q.Get("run_until")
		}
		if spec.ID == "schedule_tasks" {
			if _, e := s.Get(ctx, p.UserID, "schedules", param("schedule_id")); e != nil {
				err = e
				return
			}
			f.Schedule = param("schedule_id")
		}
		if spec.ID == "schedules" && q.Has("enabled") {
			f.Status = "disabled"
			if q.Get("enabled") == "true" {
				f.Status = "enabled"
			}
		}
		if spec.ID == "devices" {
			f.Status = "active"
		}
		if spec.ID == "notifications" && q.Has("read") {
			f.Status = "unread"
			if q.Get("read") == "true" {
				f.Status = "read"
			}
		}
		data, err = s.List(ctx, p.UserID, kind, f, q.Get("cursor"), pageLimit(r), scope(r))
	case "live":
		data = map[string]any{"status": "alive"}
	case "ready":
		probe, cancel := context.WithTimeout(ctx, 3*time.Second)
		defer cancel()
		db := s.DB.Ping(probe) == nil
		ocr, _ := s.Solver.Health(probe)
		worker := s.WorkerReady.Load()
		ready := db && worker && (!s.Config.OCRRequiredForReady || ocr)
		components := map[string]any{"database": db, "worker": worker, "ocr": ocr, "ocr_required": s.Config.OCRRequiredForReady}
		data = map[string]any{"ready": ready, "components": components}
		if !ready {
			err = domain.Err(503, "NOT_READY", "部分服务组件尚未就绪")
			err.(*domain.Error).Details = components
		}
	default:
		err = domain.NotFound()
	}
	return
}
func mapSlotName(s string) string {
	if s == "slots" {
		return "time-slots"
	}
	return s
}
func firstNonempty(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func (a *API) reservations(r *http.Request, p domain.Principal, history bool) (any, error) {
	s := a.Service
	accounts, e := s.Accounts(r.Context(), p.UserID)
	if e != nil {
		return nil, e
	}
	if id := r.URL.Query().Get("account_id"); id != "" {
		account, e := s.Account(r.Context(), p.UserID, id)
		if e != nil {
			return nil, e
		}
		if account.Deleted {
			return nil, domain.NotFound()
		}
		accounts = []domain.ProviderAccount{account}
	}
	items := []any{}
	for _, account := range accounts {
		values, e := s.SyncReservations(r.Context(), p.UserID, account.ID, history)
		if e != nil {
			return nil, e
		}
		if !history {
			for _, v := range values {
				q := r.URL.Query()
				if q.Get("date") != "" && v.BookingDate != q.Get("date") || q.Get("status") != "" && v.Status != q.Get("status") {
					continue
				}
				record, e := s.DB.Get(r.Context(), "reservations", v.ID, p.UserID)
				if e != nil {
					return nil, e
				}
				var value map[string]any
				json.Unmarshal(record.Data, &value)
				value["created_at"] = record.CreatedAt
				items = append(items, value)
			}
		}
	}
	if history {
		return s.List(r.Context(), p.UserID, "reservations", sqlite.ListQuery{Account: r.URL.Query().Get("account_id")}, r.URL.Query().Get("cursor"), pageLimit(r), scope(r))
	}
	return a.memoryPage(r, p.UserID, items)
}
func (a *API) eventLog(r *http.Request, p domain.Principal, taskPath bool) (any, error) {
	s := a.Service
	q := r.URL.Query()
	task := q.Get("task_id")
	if taskPath {
		task = chi.URLParam(r, "task_id")
	}
	if task != "" {
		if _, e := s.Get(r.Context(), p.UserID, "tasks", task); e != nil {
			return nil, e
		}
	}
	if q.Get("account_id") != "" {
		if _, e := s.Account(r.Context(), p.UserID, q.Get("account_id")); e != nil {
			return nil, e
		}
	}
	f := sqlite.EventQuery{Account: q.Get("account_id"), Task: task, Type: q.Get("type"), Limit: pageLimit(r) + 1}
	if f.Type != "" && !containsString(service.EventTypes, f.Type) {
		return nil, domain.Invalid("未知事件类型")
	}
	if text := q.Get("cursor"); text != "" {
		cursor, e := auth.DecodeCursor(s.Config.FingerprintKey, text, p.UserID, scope(r))
		if e != nil {
			return nil, e
		}
		f.Before = cursor.At
	}
	values, e := s.DB.Events(r.Context(), p.UserID, f)
	if e != nil {
		return nil, e
	}
	limit := pageLimit(r)
	var next *string
	if len(values) > limit {
		last := values[limit-1]
		cursor := auth.EncodeCursor(s.Config.FingerprintKey, auth.Cursor{Scope: scope(r), User: p.UserID, At: last.Sequence, ID: last.EventID})
		next = &cursor
		values = values[:limit]
	}
	if !taskPath {
		return map[string]any{"items": values, "next_cursor": next}, nil
	}
	attempts, e := s.List(r.Context(), p.UserID, "booking_attempts", sqlite.ListQuery{Task: task}, "", 100, "task-attempts:"+task)
	if e != nil {
		return nil, e
	}
	return map[string]any{"items": values, "next_cursor": next, "attempts": attempts.Items}, nil
}
func containsString(v []string, s string) bool {
	for _, x := range v {
		if x == s {
			return true
		}
	}
	return false
}
