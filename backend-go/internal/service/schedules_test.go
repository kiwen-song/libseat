package service_test

import (
	"context"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
	"libseat/backend/internal/service"
	"libseat/backend/internal/task"
	"libseat/backend/internal/testutil"
)

func TestSchoolOpeningScheduleSurvivesRestartAndBooksTheSelectedDay(t *testing.T) {
	ctx := context.Background()
	f := testutil.New(t)
	clock := mutableClock(f)
	evening, _ := time.Parse(time.RFC3339, "2026-11-06T23:00:00+08:00")
	clock.Store(evening.UnixMilli())
	path := filepath.Join(t.TempDir(), "opening.db")
	s, db := testutil.ServiceAt(t, f, path)
	u := testutil.Login(t, s, "alice", true)
	in := service.ScheduleCreate{
		ProviderAccountID: u.ProviderAccount.ID,
		TimingMode:        task.TimingSchoolOpening,
		Timezone:          "America/New_York", Weekdays: []int{1, 2, 3, 4, 5, 6, 7},
		Times: []string{"21:00"}, BookingDateOffsetDays: 1,
		Arrangement: domain.ArrangementTemplate{
			StartMode: "fixed", StartTime: "08:00", DurationMinutes: 180,
			Targets:  []domain.Target{{BuildingID: "2", RoomID: "29", SeatNames: []string{"64"}}},
			Fallback: domain.Fallback{MinDurationMinutes: 60},
		},
	}
	out, e := s.CreateSchedule(ctx, testutil.Command(u.User.ID, "POST", "schedules", "opening", in), in)
	if e != nil {
		t.Fatal(e)
	}
	schedule := value[domain.Schedule](t, out)
	if schedule.Timezone != "Asia/Shanghai" || schedule.BookingDateOffsetDays != 0 || len(schedule.Times) != 0 || schedule.NextRunAt == nil {
		t.Fatal("client-controlled times overrode the school policy", schedule)
	}
	if e = db.Close(); e != nil {
		t.Fatal(e)
	}
	s, db = testutil.ServiceAt(t, f, path)
	restored := resource[domain.Schedule](t, s, u.User.ID, "schedules", schedule.ID)
	if !reflect.DeepEqual(restored, schedule) {
		t.Fatal("saved recurring rule changed after restart", restored)
	}
	clock.Store(schedule.NextRunAt.UnixMilli())
	for i := 0; i < 3; i++ {
		if e = s.MaterializeSchedules(ctx); e != nil {
			t.Fatal(e)
		}
	}
	page, e := s.List(ctx, u.User.ID, "tasks", sqlite.ListQuery{Schedule: schedule.ID}, "", 100, "opening_tasks")
	if e != nil || len(page.Items) != 1 {
		t.Fatal("recurring task was lost or duplicated", page, e)
	}
	generated := value[domain.Task](t, page.Items[0])
	if generated.ArrangementSnapshot.BookingDate != "2026-11-07" || !generated.RunAt.Equal(*schedule.NextRunAt) {
		t.Fatal("task did not book its selected school day", generated)
	}
	if e = s.Execute(ctx, "tasks", generated.ID, "opening_worker"); e != nil {
		t.Fatal(e)
	}
	completed := resource[domain.Task](t, s, u.User.ID, "tasks", generated.ID)
	if completed.Status != "succeeded" || completed.ReservationID == nil {
		t.Fatal("automatic reservation did not complete", completed)
	}
	r := resource[domain.Reservation](t, s, u.User.ID, "reservations", *completed.ReservationID)
	if r.BookingDate != "2026-11-07" || r.SeatName != "64" || r.StartTime != "08:00" || r.EndTime != "11:00" {
		t.Fatal("confirmed result omitted or changed seat/time", r)
	}
	// Edit the next recurring rule; the completed day's task remains a snapshot.
	latest := resource[domain.Schedule](t, s, u.User.ID, "schedules", schedule.ID)
	changed := in.Arrangement
	changed.StartTime, changed.DurationMinutes = "09:00", 360
	patch := service.SchedulePatch{Weekdays: []int{1, 3, 5}, Arrangement: &changed}
	out, e = s.PatchSchedule(ctx, testutil.Command(u.User.ID, "PATCH", "schedule", "edit", patch), schedule.ID, latest.Revision, patch)
	if e != nil {
		t.Fatal(e)
	}
	edited := value[domain.Schedule](t, out)
	if edited.Arrangement.StartTime != "09:00" || edited.Arrangement.DurationMinutes != 360 || !reflect.DeepEqual(edited.Weekdays, []int{1, 3, 5}) {
		t.Fatal("saved recurring rule cannot be edited", edited)
	}
	if current := resource[domain.Task](t, s, u.User.ID, "tasks", generated.ID); current.ArrangementSnapshot.StartTime != "08:00" || current.ArrangementSnapshot.DurationMinutes != 180 {
		t.Fatal("editing changed an already generated booking", current)
	}
	books, _, _ := f.Counts()
	if books != 1 {
		t.Fatal("same recurring occurrence booked more than once", books)
	}
}
