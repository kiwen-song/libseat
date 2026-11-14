package service_test

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
	"libseat/backend/internal/service"
	"libseat/backend/internal/testutil"
)

func value[T any](t testing.TB, v any) T {
	t.Helper()
	var out T
	b, e := json.Marshal(v)
	if e != nil {
		t.Fatal(e)
	}
	if e = json.Unmarshal(b, &out); e != nil {
		t.Fatal(e)
	}
	return out
}
func resource[T any](t testing.TB, s *service.Service, user, kind, id string) T {
	t.Helper()
	v, e := s.Get(context.Background(), user, kind, id)
	if e != nil {
		t.Fatal(e)
	}
	return value[T](t, v)
}
func createTask(t testing.TB, s *service.Service, u domain.AuthTokens, key string) domain.Task {
	t.Helper()
	in := testutil.TaskInput(u.ProviderAccount.ID, s.Now())
	v, e := s.CreateTask(context.Background(), testutil.Command(u.User.ID, "POST", "/api/v1/tasks", key, in), in)
	if e != nil {
		t.Fatal(e)
	}
	return value[domain.Task](t, v)
}
func createAttempt(t testing.TB, s *service.Service, u domain.AuthTokens, mode string) domain.BookingAttempt {
	t.Helper()
	p, e := s.CreatePlan(context.Background(), u.User.ID, testutil.Arrangement(u.ProviderAccount.ID))
	if e != nil {
		t.Fatal(e)
	}
	in := service.AttemptCreate{PlanID: p.ID, PlanRevision: p.Revision, VerificationMode: mode}
	v, e := s.CreateAttempt(context.Background(), testutil.Command(u.User.ID, "POST", "/api/v1/booking-attempts", "attempt", in), in)
	if e != nil {
		t.Fatal(e)
	}
	return value[domain.BookingAttempt](t, v)
}
func mutableClock(f *testutil.Fixture) *atomic.Int64 {
	c := &atomic.Int64{}
	c.Store(f.Now().UnixMilli())
	f.Now = func() time.Time { return time.UnixMilli(c.Load()).UTC() }
	return c
}

func TestAutomaticTaskUsesRealProtocolAndConfirmsReservation(t *testing.T) {
	for _, lost := range []bool{false, true} {
		t.Run(fmt.Sprintf("lost_response_%v", lost), func(t *testing.T) {
			f := testutil.New(t)
			f.BookResponseLost = lost
			s, db := testutil.Service(t, f)
			u := testutil.Login(t, s, "alice", true)
			task := createTask(t, s, u, "create")
			if e := s.Execute(context.Background(), "tasks", task.ID, "worker-1"); e != nil {
				t.Fatal(e)
			}
			result := resource[domain.Task](t, s, u.User.ID, "tasks", task.ID)
			if result.Status != "succeeded" || result.ReservationID == nil || result.AttemptCount != 1 {
				t.Fatalf("unexpected task: %+v", result)
			}
			r := resource[domain.Reservation](t, s, u.User.ID, "reservations", *result.ReservationID)
			if r.UpstreamReservationID != "upstream-alice-1" || r.SeatID != "seat-64" || r.StartTime != "08:00" || r.EndTime != "11:00" {
				t.Fatalf("unverified reservation: %+v", r)
			}
			books, _, _ := f.Counts()
			if books != 1 {
				t.Fatalf("sent %d bookings", books)
			}
			if busy, e := db.AccountBusy(context.Background(), u.ProviderAccount.ID); e != nil || busy {
				t.Fatal("completed account lock retained", e)
			}
			if _, e := db.DeliverOutbox(context.Background(), s.Now(), 100); e != nil {
				t.Fatal(e)
			}
			p, e := s.List(context.Background(), u.User.ID, "notifications", sqlite.ListQuery{}, "", 100, "notifications")
			if e != nil || len(p.Items) == 0 {
				t.Fatal("completion notification missing", e)
			}
		})
	}
}

func TestDelayedVisibilityRestartAndDeadlineNeverResend(t *testing.T) {
	f := testutil.New(t)
	clock := mutableClock(f)
	f.BookResponseLost, f.VisibilityDelay = true, 2
	path := filepath.Join(t.TempDir(), "restart.db")
	s, db := testutil.ServiceAt(t, f, path)
	u := testutil.Login(t, s, "alice", true)
	task := createTask(t, s, u, "task")
	if e := s.Execute(context.Background(), "tasks", task.ID, "before-restart"); e != nil {
		t.Fatal(e)
	}
	v := resource[domain.Task](t, s, u.User.ID, "tasks", task.ID)
	if v.Status != "reconciling" {
		t.Fatalf("got %s", v.Status)
	}
	if _, e := s.CreatePlan(context.Background(), u.User.ID, testutil.Arrangement(u.ProviderAccount.ID)); domain.SafeError(e).Code != "ACCOUNT_BUSY" {
		t.Fatalf("unknown result allowed new plan: %v", e)
	}
	if e := db.Close(); e != nil {
		t.Fatal(e)
	}
	s, _ = testutil.ServiceAt(t, f, path)
	clock.Store(task.DeadlineAt.Add(time.Second).UnixMilli())
	for i := 0; i < 3; i++ {
		if resource[domain.Task](t, s, u.User.ID, "tasks", task.ID).Status == "succeeded" {
			break
		}
		if e := s.Execute(context.Background(), "tasks", task.ID, fmt.Sprintf("recovery-%d", i)); e != nil {
			t.Fatal(e)
		}
	}
	v = resource[domain.Task](t, s, u.User.ID, "tasks", task.ID)
	if v.Status != "succeeded" {
		t.Fatalf("post-deadline reconciliation lost: %+v", v)
	}
	books, _, _ := f.Counts()
	if books != 1 {
		t.Fatalf("recovery resent %d writes", books)
	}
	in := testutil.TaskInput(u.ProviderAccount.ID, task.RunAt)
	// Replay remains valid even though the original window has now expired.
	vAny, e := s.CreateTask(context.Background(), testutil.Command(u.User.ID, "POST", "/api/v1/tasks", "task", in), in)
	if e != nil || value[domain.Task](t, vAny).ID != task.ID {
		t.Fatalf("restart replay: %v", e)
	}
}

func TestManualChallengeRefreshVersionConsumptionAndImmutablePlan(t *testing.T) {
	f := testutil.New(t)
	s, _ := testutil.Service(t, f)
	u := testutil.Login(t, s, "alice", true)
	a := createAttempt(t, s, u, "manual")
	if e := s.Execute(context.Background(), "booking_attempts", a.ID, "manual-worker"); e != nil {
		t.Fatal(e)
	}
	old, e := s.AttemptChallenge(context.Background(), u.User.ID, a.ID)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.RefreshPlan(context.Background(), u.User.ID, a.PlanID, a.PlanRevision); e == nil {
		t.Fatal("active plan was replaced")
	}
	if _, e = s.DeletePlan(context.Background(), testutil.Command(u.User.ID, "DELETE", "plan", "delete", nil), a.PlanID); e == nil {
		t.Fatal("active plan was deleted")
	}
	next, e := s.RefreshAttemptChallenge(context.Background(), u.User.ID, a.ID, service.ChallengeRefreshInput{ChallengeVersion: old.Version})
	if e != nil || next.ID == old.ID || next.Version <= old.Version {
		t.Fatal("challenge not rotated", e)
	}
	in := service.ChallengeAnswerInput{ChallengeID: old.ID, ChallengeVersion: old.Version, Clicks: []domain.Click{{X: 20, Y: 30}}}
	if _, e = s.AnswerAttemptChallenge(context.Background(), testutil.Command(u.User.ID, "POST", "answer", "stale", in), a.ID, in); e == nil {
		t.Fatal("stale challenge accepted")
	}
	in.ChallengeID, in.ChallengeVersion = next.ID, next.Version
	c := testutil.Command(u.User.ID, "POST", "answer", "answer", in)
	if _, e = s.AnswerAttemptChallenge(context.Background(), c, a.ID, in); e != nil {
		t.Fatal(e)
	}
	if _, e = s.AnswerAttemptChallenge(context.Background(), c, a.ID, in); e != nil {
		t.Fatal("same answer replay failed", e)
	}
	if _, e = s.AnswerAttemptChallenge(context.Background(), testutil.Command(u.User.ID, "POST", "answer", "duplicate", in), a.ID, in); e == nil {
		t.Fatal("challenge consumed twice")
	}
	if e = s.Execute(context.Background(), "booking_attempts", a.ID, "answer-worker"); e != nil {
		t.Fatal(e)
	}
	result := resource[domain.BookingAttempt](t, s, u.User.ID, "booking_attempts", a.ID)
	if result.Status != "succeeded" {
		t.Fatalf("manual result %+v", result)
	}
	books, _, _ := f.Counts()
	if books != 1 {
		t.Fatal("manual replay resent booking", books)
	}
}

func TestCancelWhileSchoolWriteInFlightKeepsReconciliation(t *testing.T) {
	f := testutil.New(t)
	gate, entered := make(chan struct{}), make(chan struct{}, 1)
	f.BookBlock, f.BookEntered = gate, entered
	s, _ := testutil.Service(t, f)
	u := testutil.Login(t, s, "alice", true)
	task := createTask(t, s, u, "create")
	done := make(chan error, 1)
	go func() { done <- s.Execute(context.Background(), "tasks", task.ID, "worker") }()
	select {
	case <-entered:
	case <-time.After(3 * time.Second):
		t.Fatal("school write not reached")
	}
	v, e := s.TaskCommand(context.Background(), testutil.Command(u.User.ID, "POST", "cancel", "cancel", nil), task.ID, "cancel", 0)
	if e != nil {
		t.Fatal(e)
	}
	if result := value[domain.Task](t, v); !result.CancelRequested || result.Status != "submitting" {
		t.Fatalf("cancel discarded responsibility: %+v", result)
	}
	current := resource[domain.Task](t, s, u.User.ID, "tasks", task.ID)
	if _, e = s.TaskCommand(context.Background(), testutil.Command(u.User.ID, "POST", "pause", "pause", nil), task.ID, "pause", current.Revision); e == nil {
		t.Fatal("paused in-flight reconciliation")
	}
	close(gate)
	if e = <-done; e != nil {
		t.Fatal(e)
	}
	current = resource[domain.Task](t, s, u.User.ID, "tasks", task.ID)
	if current.Status != "succeeded" || !current.CancelRequested || current.ResultMessage == "" {
		t.Fatalf("unexpected cancellation race result: %+v", current)
	}
	books, actions, _ := f.Counts()
	if books != 1 || actions != 0 {
		t.Fatalf("unsafe side effects: books=%d actions=%d", books, actions)
	}
}

func TestRefreshRotationReuseAndUserIsolation(t *testing.T) {
	f := testutil.New(t)
	s, db := testutil.Service(t, f)
	a := testutil.Login(t, s, "alice", true)
	b := testutil.Login(t, s, "bob", true)
	task := createTask(t, s, a, "alice-task")
	for _, check := range []func() error{
		func() error { _, e := s.Get(context.Background(), b.User.ID, "tasks", task.ID); return e },
		func() error { _, e := s.Account(context.Background(), b.User.ID, a.ProviderAccount.ID); return e },
		func() error {
			_, e := s.List(context.Background(), b.User.ID, "tasks", sqlite.ListQuery{Account: a.ProviderAccount.ID}, "", 20, "list")
			return e
		},
	} {
		if domain.SafeError(check()).Code != "RESOURCE_NOT_FOUND" {
			t.Fatal("cross-user access")
		}
	}
	events, e := db.Events(context.Background(), a.User.ID, sqlite.EventQuery{Limit: 100})
	if e != nil {
		t.Fatal(e)
	}
	if _, _, e = db.EventPosition(context.Background(), b.User.ID, events[0].EventID); domain.SafeError(e).Code != "RESOURCE_NOT_FOUND" {
		t.Fatal("cross-user event cursor")
	}
	var wg sync.WaitGroup
	results := make(chan error, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, e := s.Refresh(context.Background(), service.RefreshInput{RefreshToken: a.RefreshToken})
			results <- e
		}()
	}
	wg.Wait()
	close(results)
	success, reuse := 0, 0
	for e := range results {
		if e == nil {
			success++
		} else if domain.SafeError(e).Code == "REFRESH_TOKEN_REUSED" {
			reuse++
		} else {
			t.Fatal(e)
		}
	}
	if success != 1 || reuse != 1 {
		t.Fatal(success, reuse)
	}
	if _, e = db.AuthAccess(context.Background(), a.AccessToken, s.Now()); e == nil {
		t.Fatal("reused family still active")
	}
	if _, e = db.AuthAccess(context.Background(), b.AccessToken, s.Now()); e != nil {
		t.Fatal("unrelated user revoked", e)
	}
}

func TestAtomicIdempotentTaskCreationAndExplicitInvalidRetry(t *testing.T) {
	f := testutil.New(t)
	s, db := testutil.Service(t, f)
	u := testutil.Login(t, s, "alice", true)
	in := testutil.TaskInput(u.ProviderAccount.ID, s.Now())
	c := testutil.Command(u.User.ID, "POST", "tasks", "same", in)
	var wg sync.WaitGroup
	results := make(chan any, 12)
	errs := make(chan error, 12)
	for i := 0; i < 12; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); v, e := s.CreateTask(context.Background(), c, in); results <- v; errs <- e }()
	}
	wg.Wait()
	close(results)
	close(errs)
	for e := range errs {
		if e != nil {
			t.Fatal(e)
		}
	}
	id := ""
	for v := range results {
		task := value[domain.Task](t, v)
		if id != "" && task.ID != id {
			t.Fatal("duplicate resources")
		}
		id = task.ID
	}
	var count int
	if e := db.Row(context.Background(), "SELECT count(*) FROM tasks").Scan(&count); e != nil || count != 1 {
		t.Fatal(count, e)
	}
	in.Arrangement.StartTime = "09:00"
	if _, e := s.CreateTask(context.Background(), testutil.Command(u.User.ID, "POST", "tasks", "same", in), in); domain.SafeError(e).Code != "IDEMPOTENCY_CONFLICT" {
		t.Fatal(e)
	}
	zero := 0
	in.RetryPolicy.MaxBookingAttempts = &zero
	if _, e := s.CreateTask(context.Background(), testutil.Command(u.User.ID, "POST", "tasks", "zero", in), in); domain.SafeError(e).Code != "INVALID_ARGUMENT" {
		t.Fatal("explicit zero accepted", e)
	}
}
