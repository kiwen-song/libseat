package service_test

import (
	"context"
	"fmt"
	"testing"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
	"libseat/backend/internal/service"
	"libseat/backend/internal/testutil"
)

func TestKnownRejectionRetriesButNeverChangesFrozenDate(t *testing.T) {
	f := testutil.New(t)
	clock := mutableClock(f)
	f.BookRejects = 1
	s, _ := testutil.Service(t, f)
	u := testutil.Login(t, s, "alice", true)
	task := createTask(t, s, u, "create")
	if e := s.Execute(context.Background(), "tasks", task.ID, "first"); e != nil {
		t.Fatal(e)
	}
	v := resource[domain.Task](t, s, u.User.ID, "tasks", task.ID)
	if v.Status != "retry_wait" || v.NextAttemptAt == nil {
		t.Fatalf("explicit rejection not retried: %+v", v)
	}
	clock.Store(v.NextAttemptAt.UnixMilli())
	if e := s.Execute(context.Background(), "tasks", task.ID, "second"); e != nil {
		t.Fatal(e)
	}
	v = resource[domain.Task](t, s, u.User.ID, "tasks", task.ID)
	if v.Status != "succeeded" || v.AttemptCount != 2 || v.ArrangementSnapshot.BookingDate != task.ArrangementSnapshot.BookingDate {
		t.Fatalf("invalid retry result: %+v", v)
	}
	books, _, _ := f.Counts()
	if books != 2 {
		t.Fatal(books)
	}
}

func TestRecoverPlanningAndAutoRestoreExpiredSchoolSession(t *testing.T) {
	f := testutil.New(t)
	s, db := testutil.Service(t, f)
	u := testutil.Login(t, s, "alice", true)
	task := createTask(t, s, u, "create")
	if e := db.Transaction(context.Background(), func(tx *sqlite.Tx) error {
		r, e := tx.Get(context.Background(), "tasks", task.ID, u.User.ID)
		if e != nil {
			return e
		}
		r.Status = "planning"
		return tx.Update(context.Background(), &r, s.Now())
	}); e != nil {
		t.Fatal(e)
	}
	f.Configure(func(f *testutil.Fixture) { f.Tokens = map[string]string{} })
	if e := s.Execute(context.Background(), "tasks", task.ID, "recover"); e != nil {
		t.Fatal(e)
	}
	v := resource[domain.Task](t, s, u.User.ID, "tasks", task.ID)
	if v.Status != "succeeded" || v.LoginAttempts != 1 {
		t.Fatalf("recover planning: %+v", v)
	}
	_, _, logins := f.Counts()
	if logins != 2 {
		t.Fatal(logins)
	}
}

func TestExplicitSessionRefreshRecoversUncertainReservationAction(t *testing.T) {
	f := testutil.New(t)
	s, db := testutil.Service(t, f)
	u := testutil.Login(t, s, "alice", true)
	task := createTask(t, s, u, "create")
	if e := s.Execute(context.Background(), "tasks", task.ID, "booking"); e != nil {
		t.Fatal(e)
	}
	v := resource[domain.Task](t, s, u.User.ID, "tasks", task.ID)
	in := testutil.Command(u.User.ID, "POST", "/action", "action", nil)
	opAny, e := s.CreateReservationOperation(context.Background(), in, *v.ReservationID, "cancel")
	if e != nil {
		t.Fatal(e)
	}
	op := value[domain.ReservationOperation](t, opAny)
	f.Configure(func(f *testutil.Fixture) { f.ActionResponseLost = true })
	// This persisted checkpoint models a crash after school accepted cancel.
	lease, e := db.Claim(context.Background(), "reservation_operations", op.ID, "crashed", s.Now(), s.Config.LeaseTTL)
	if e != nil {
		t.Fatal(e)
	}
	r := resource[domain.Reservation](t, s, u.User.ID, "reservations", *v.ReservationID)
	e = db.Transaction(context.Background(), func(tx *sqlite.Tx) error {
		record, e := tx.Get(context.Background(), "reservation_operations", op.ID, u.User.ID)
		if e != nil {
			return e
		}
		record.Status = "running"
		if e = tx.Update(context.Background(), &record, s.Now()); e != nil {
			return e
		}
		return tx.StartLedger(context.Background(), lease, sqlite.Ledger{ID: "crash-ledger", UserID: u.User.ID, AccountID: u.ProviderAccount.ID, ResourceKind: "reservation_operations", ResourceID: op.ID, AccountGeneration: 1, Snapshot: []byte(fmt.Sprintf(`{"upstream_reservation_id":%q,"action":"cancel"}`, r.UpstreamReservationID))}, s.Now())
	})
	if e != nil {
		t.Fatal(e)
	}
	var session domain.SchoolSession
	f.Configure(func(f *testutil.Fixture) {
		for token, name := range f.Tokens {
			if name == "alice" {
				session = domain.SchoolSession{Token: token, Username: name, UserID: "school-user-alice", AccountID: u.ProviderAccount.ID}
			}
		}
	})
	_ = s.Provider.Action(context.Background(), session, r.UpstreamReservationID, "cancel")
	if e = db.Yield(context.Background(), lease, false); e != nil {
		t.Fatal(e)
	}
	f.Configure(func(f *testutil.Fixture) { f.Tokens = map[string]string{} })
	if e = s.Execute(context.Background(), "reservation_operations", op.ID, "first-recovery"); e != nil {
		t.Fatal(e)
	}
	if current := resource[domain.ReservationOperation](t, s, u.User.ID, "reservation_operations", op.ID); current.Status != "reconciling" {
		t.Fatal(current)
	}
	refresh := service.SessionRefreshInput{Verification: domain.Verification{Mode: "auto"}}
	if _, e = s.RefreshSchoolSession(context.Background(), testutil.Command(u.User.ID, "POST", "refresh", "restore", refresh), u.ProviderAccount.ID, refresh); e != nil {
		t.Fatal(e)
	}
	if e = s.Execute(context.Background(), "reservation_operations", op.ID, "final-recovery"); e != nil {
		t.Fatal(e)
	}
	if current := resource[domain.ReservationOperation](t, s, u.User.ID, "reservation_operations", op.ID); current.Status != "succeeded" {
		t.Fatal(current)
	}
	_, actions, _ := f.Counts()
	if actions != 1 {
		t.Fatal("cancel was resent", actions)
	}
}

func TestChallengeProofRotationExpiryAndCredentialRemoval(t *testing.T) {
	f := testutil.New(t)
	clock := mutableClock(f)
	s, _ := testutil.Service(t, f)
	ch, e := s.CreateLoginChallenge(context.Background(), service.ChallengeCreate{ProviderID: "lnu", SchoolUsername: "alice"})
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.GetLoginChallenge(context.Background(), ch.ID, "incorrect"); domain.SafeError(e).Code != "UNAUTHENTICATED" {
		t.Fatal(e)
	}
	next, e := s.RefreshLoginChallenge(context.Background(), ch.ID, ch.ChallengeTicket)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.GetLoginChallenge(context.Background(), ch.ID, ch.ChallengeTicket); domain.SafeError(e).Code != "UNAUTHENTICATED" {
		t.Fatal("old proof reused", e)
	}
	input := service.LoginInput{ProviderID: "lnu", SchoolUsername: "bob", Password: "pw", Device: domain.DeviceInfo{InstallationID: "test", Platform: "android"}, Verification: domain.Verification{Mode: "manual", ChallengeID: next.ID, ChallengeVersion: next.Version, ChallengeTicket: next.ChallengeTicket, Answer: "abcd"}}
	if _, e = s.Login(context.Background(), input); domain.SafeError(e).Code != "UNAUTHENTICATED" {
		t.Fatal("proof applied to another identity", e)
	}
	clock.Store(next.ExpiresAt.Add(time.Millisecond).UnixMilli())
	if _, e = s.GetLoginChallenge(context.Background(), next.ID, next.ChallengeTicket); domain.SafeError(e).Code != "CHALLENGE_EXPIRED" {
		t.Fatal(e)
	}
	u := testutil.Login(t, s, "alice", true)
	u2 := testutil.Login(t, s, "alice", false)
	if !u2.ProviderAccount.CredentialsStored {
		t.Fatal("false implicitly deleted saved credential")
	}
	task := createTask(t, s, u2, "task")
	no := false
	credentials := service.CredentialsInput{RememberCredential: &no}
	out, e := s.Credentials(context.Background(), testutil.Command(u.User.ID, "PATCH", "credentials", "remove", credentials), u.ProviderAccount.ID, u2.ProviderAccount.Revision, credentials)
	if e != nil {
		t.Fatal(e)
	}
	if value[domain.ProviderAccount](t, out).CredentialsStored {
		t.Fatal("credential grant retained")
	}
	if current := resource[domain.Task](t, s, u.User.ID, "tasks", task.ID); current.Status != "cancelled" {
		t.Fatal(current)
	}
}

func TestPausedTaskExpiresAndSchedulesGenerateOnceAcrossRestart(t *testing.T) {
	f := testutil.New(t)
	clock := mutableClock(f)
	s, db := testutil.Service(t, f)
	u := testutil.Login(t, s, "alice", true)
	task := createTask(t, s, u, "create")
	if _, e := s.TaskCommand(context.Background(), testutil.Command(u.User.ID, "POST", "pause", "pause", nil), task.ID, "pause", task.Revision); e != nil {
		t.Fatal(e)
	}
	clock.Store(task.DeadlineAt.Add(time.Second).UnixMilli())
	if e := s.Maintain(context.Background()); e != nil {
		t.Fatal(e)
	}
	if current := resource[domain.Task](t, s, u.User.ID, "tasks", task.ID); current.Status != "expired" {
		t.Fatal(current)
	}
	clock.Store(task.RunAt.UnixMilli())
	template := domain.ArrangementTemplate{StartMode: "fixed", StartTime: "10:00", DurationMinutes: 180, Targets: []domain.Target{{BuildingID: "2", RoomID: "29", SeatNames: []string{}}}, Fallback: domain.Fallback{MinDurationMinutes: 60}}
	in := service.ScheduleCreate{ProviderAccountID: u.ProviderAccount.ID, Timezone: "Asia/Shanghai", Weekdays: []int{6}, Times: []string{"08:00"}, BookingDateOffsetDays: 1, Arrangement: template}
	out, e := s.CreateSchedule(context.Background(), testutil.Command(u.User.ID, "POST", "schedules", "schedule", in), in)
	if e != nil {
		t.Fatal(e)
	}
	schedule := value[domain.Schedule](t, out)
	for i := 0; i < 3; i++ {
		if e = s.MaterializeSchedules(context.Background()); e != nil {
			t.Fatal(e)
		}
	}
	var count int
	if e = db.Row(context.Background(), "SELECT count(*) FROM schedule_occurrences WHERE schedule_id=?", schedule.ID).Scan(&count); e != nil || count != 1 {
		t.Fatal(count, e)
	}
	p, e := s.List(context.Background(), u.User.ID, "tasks", sqlite.ListQuery{Schedule: schedule.ID}, "", 100, "schedule-tasks")
	if e != nil {
		t.Fatal(e)
	}
	generated := value[domain.Task](t, p.Items[0])
	if generated.ArrangementSnapshot.BookingDate != "2026-11-08" {
		t.Fatal("date interpreted again", generated)
	}
	if _, e = s.DeleteSchedule(context.Background(), testutil.Command(u.User.ID, "DELETE", "schedule", "delete", nil), schedule.ID); e != nil {
		t.Fatal(e)
	}
	if current := resource[domain.Task](t, s, u.User.ID, "tasks", generated.ID); current.Status != "scheduled" {
		t.Fatal("delete cancelled an existing task", current)
	}
}
