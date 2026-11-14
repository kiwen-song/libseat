package task_test

import (
	"fmt"
	"testing"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/task"
)

func TestDSTMissingTimesSkipAndRepeatedTimesUseEarlierOffset(t *testing.T) {
	loc, e := time.LoadLocation("America/New_York")
	if e != nil {
		t.Fatal(e)
	}
	if _, exists := task.LocalInstant("2027-03-14", "02:30", loc); exists {
		t.Fatal("nonexistent local time accepted")
	}
	at, exists := task.LocalInstant("2026-11-01", "01:30", loc)
	if !exists || at.Format(time.RFC3339) != "2026-11-01T05:30:00Z" {
		t.Fatal(at, exists)
	}
	s := domain.Schedule{ID: "schedule", Timezone: "America/New_York", Weekdays: []int{7}, Times: []string{"02:30"}}
	occ, skips, e := task.Next(s, time.Date(2027, 3, 14, 0, 0, 0, 0, loc))
	if e != nil {
		t.Fatal(e)
	}
	if occ.LocalDate != "2027-03-21" || len(skips) != 1 || skips[0].LocalDate != "2027-03-14" {
		t.Fatal(occ, skips)
	}
	s.Times = []string{"01:30"}
	occ, _, e = task.Next(s, at)
	if e != nil || occ.LocalDate != "2026-11-08" {
		t.Fatal("duplicate repeated occurrence", occ, e)
	}
}

func TestSchoolOpeningUsesSelectedWeekdaysAndStableDailyJitter(t *testing.T) {
	loc, _ := time.LoadLocation("Asia/Shanghai")
	s := domain.Schedule{ID: "school_schedule", TimingMode: task.TimingSchoolOpening, Timezone: "Asia/Shanghai", Weekdays: []int{1, 3}, Arrangement: domain.ArrangementTemplate{StartTime: "08:00"}}
	after := time.Date(2026, 11, 8, 23, 0, 0, 0, loc)
	occ, _, e := task.Next(s, after)
	if e != nil || occ.LocalDate != "2026-11-09" || occ.Key != "school_schedule|2026-11-09|school_opening" {
		t.Fatal(occ, e)
	}
	again, _, e := task.Next(s, after)
	if e != nil || again != occ {
		t.Fatal("re-reading or restarting changed the execution point", again, e)
	}
	next, _, e := task.Next(s, occ.RunAt)
	if e != nil || next.LocalDate != "2026-11-11" {
		t.Fatal("created another task for the same school day", next, e)
	}
	seconds := map[int]bool{}
	s.Weekdays = []int{1, 2, 3, 4, 5, 6, 7}
	for i := 0; i < 30; i++ {
		day := after.AddDate(0, 0, i)
		occ, _, e = task.Next(s, day)
		if e != nil {
			t.Fatal(e)
		}
		local := occ.RunAt.In(loc)
		second := (local.Hour()*60+local.Minute()-(6*60+30))*60 + local.Second()
		if second < 0 || second >= 1800 {
			t.Fatalf("execution outside school opening window: %s", local)
		}
		seconds[second] = true
	}
	if len(seconds) < 2 {
		t.Fatal("all booking days use the same execution point")
	}
}

func TestSchoolOpeningRunsBeforeAnEarlyStudyStart(t *testing.T) {
	loc, _ := time.LoadLocation("Asia/Shanghai")
	for _, start := range []string{"06:30", "06:40"} {
		for i := 0; i < 20; i++ {
			s := domain.Schedule{ID: fmt.Sprintf("early_%d", i), TimingMode: task.TimingSchoolOpening, Timezone: "Asia/Shanghai", Weekdays: []int{1}, Arrangement: domain.ArrangementTemplate{StartTime: start}}
			occ, _, e := task.Next(s, time.Date(2026, 11, 8, 23, 0, 0, 0, loc))
			study, _ := task.LocalInstant("2026-11-09", start, loc)
			if e != nil || occ.RunAt.After(study) {
				t.Fatal("execution begins after studying", occ, e)
			}
		}
	}
}
func TestMidnightOccurrenceIsStableAndStrictlyAdvances(t *testing.T) {
	s := domain.Schedule{ID: "s", Timezone: "Asia/Shanghai", Weekdays: []int{1, 2, 3, 4, 5, 6, 7}, Times: []string{"00:00"}}
	now := time.Date(2026, 11, 6, 15, 59, 59, 0, time.UTC)
	occ, _, e := task.Next(s, now)
	if e != nil || occ.Key != "s|2026-11-07|00:00" {
		t.Fatal(occ, e)
	}
	next, _, e := task.Next(s, occ.RunAt)
	if e != nil || next.LocalDate != "2026-11-08" {
		t.Fatal(next, e)
	}
}
