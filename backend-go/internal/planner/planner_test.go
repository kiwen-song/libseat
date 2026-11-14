package planner_test

import (
	"context"
	"fmt"
	"strconv"
	"testing"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/planner"
)

type school struct {
	search  func(string, int, int, string, string) ([]domain.Seat, error)
	starts  func(string) ([]domain.TimeOption, error)
	ends    func(string, string) ([]domain.TimeOption, error)
	dates   []string
	closing string
	roomMax int
	windows [][2]int
}

func (f *school) Settings(context.Context) (domain.LibrarySettings, error) {
	close := f.closing
	if close == "" {
		close = "22:00"
	}
	return domain.LibrarySettings{MinDurationMinutes: 60, MaxDurationMinutes: 360, BuildingOpenClose: []domain.OpenClose{{BuildingID: "2", Open: "06:00", Close: close}}}, nil
}
func (f *school) Filters(context.Context, domain.SchoolSession) (domain.Filters, error) {
	dates := f.dates
	if dates == nil {
		dates = []string{"2026-11-07", "2026-11-08"}
	}
	return domain.Filters{Dates: dates, Buildings: []domain.Building{{ID: "2", Name: "library"}}, Rooms: []domain.Room{{ID: "29", Name: "room1", BuildingID: "2"}, {ID: "30", Name: "room2", BuildingID: "2"}}}, nil
}
func (f *school) Rooms(context.Context, domain.SchoolSession, string, string) ([]domain.Room, error) {
	return []domain.Room{{ID: "29", MaxDurationMinutes: f.roomMax}}, nil
}
func seat(id, room string) domain.Seat {
	return domain.Seat{ID: id, Name: id, BuildingID: "2", RoomID: room, Enabled: true}
}
func (f *school) SearchSeats(_ context.Context, _ domain.SchoolSession, date string, begin, end int, b, r string) ([]domain.Seat, error) {
	f.windows = append(f.windows, [2]int{begin, end})
	if f.search != nil {
		return f.search(date, begin, end, b, r)
	}
	return []domain.Seat{seat("9", r), seat("12", r)}, nil
}
func (f *school) StartTimes(_ context.Context, _ domain.SchoolSession, id, date string) ([]domain.TimeOption, error) {
	if f.starts != nil {
		return f.starts(id)
	}
	return options(480, 540, 600, 660, 720, 780, 840, 1080, 1140, 1200, 1260, 1320), nil
}
func (f *school) EndTimes(_ context.Context, _ domain.SchoolSession, id, date, start string) ([]domain.TimeOption, error) {
	if f.ends != nil {
		return f.ends(id, start)
	}
	m, _ := strconv.Atoi(start)
	return options(m+60, m+90, m+120, m+180, m+240, m+300, m+360), nil
}
func options(minutes ...int) []domain.TimeOption {
	out := []domain.TimeOption{}
	for _, m := range minutes {
		out = append(out, domain.TimeOption{ID: strconv.Itoa(m), Value: domain.HM(m)})
	}
	return out
}
func arrangement() domain.Arrangement {
	return domain.Arrangement{ProviderAccountID: "account", BookingDate: "2026-11-08", Timezone: "Asia/Shanghai", StartMode: "fixed", StartTime: "08:00", DurationMinutes: 180, Targets: []domain.Target{{BuildingID: "2", RoomID: "29", SeatNames: []string{}}, {BuildingID: "2", RoomID: "30", SeatNames: []string{}}}, Fallback: domain.Fallback{MinDurationMinutes: 60}}
}
func run(f *school, a domain.Arrangement) (domain.Plan, error) {
	return (&planner.Planner{Provider: f, Now: func() time.Time { return time.Date(2026, 11, 7, 10, 0, 0, 0, time.UTC) }}).Plan(context.Background(), domain.SchoolSession{}, a)
}

func TestSeatPriorityRoomBeforeDurationAndNoUnauthorizedExpansion(t *testing.T) {
	f := &school{search: func(_ string, begin, end int, _, room string) ([]domain.Seat, error) {
		if room == "29" && end-begin > 60 {
			return []domain.Seat{}, nil
		}
		return []domain.Seat{seat("12", room), seat("9", room)}, nil
	}}
	a := arrangement()
	a.Fallback.AllowShorter = true
	a.Targets[0].SeatNames = []string{"12", "9", "12"}
	p, e := run(f, a)
	if e != nil {
		t.Fatal(e)
	}
	if p.Actual.RoomID != "29" || p.Actual.SeatName != "12" || p.Actual.EndMinutes-p.Actual.StartMinutes != 60 {
		t.Fatal(p.Actual)
	}
	a.Fallback.AllowShorter = false
	p, e = run(f, a)
	if e != nil {
		t.Fatal(e)
	}
	if p.Actual.RoomID != "30" || p.Actual.EndMinutes-p.Actual.StartMinutes != 180 {
		t.Fatal(p.Actual)
	}
	a.Targets = []domain.Target{{BuildingID: "2", RoomID: "29", SeatNames: []string{"does-not-exist"}}}
	a.Fallback.AllowShorter = true
	if _, e = run(f, a); domain.SafeError(e).Code != "NO_SEATS_AVAILABLE" {
		t.Fatal("seat list expanded", e)
	}
}
func TestLaterStartRequiresAuthorizationAndFreshSearch(t *testing.T) {
	f := &school{starts: func(string) ([]domain.TimeOption, error) { return options(540), nil }}
	a := arrangement()
	if _, e := run(f, a); domain.SafeError(e).Code != "NO_SEATS_AVAILABLE" {
		t.Fatal(e)
	}
	a.Fallback.AllowLaterStart = true
	p, e := run(f, a)
	if e != nil {
		t.Fatal(e)
	}
	if p.Actual.StartTime != "09:00" || p.Actual.EndTime != "12:00" {
		t.Fatal(p.Actual)
	}
	found := false
	for _, w := range f.windows {
		if w == [2]int{540, 720} {
			found = true
		}
	}
	if !found {
		t.Fatal("accepted unsought shifted window", f.windows)
	}
}
func TestDateIsFrozenAndTomorrowDoesNotUseNow(t *testing.T) {
	f := &school{dates: []string{"2026-11-07"}}
	a := arrangement()
	if _, e := run(f, a); domain.SafeError(e).Code != "BOOKING_NOT_OPEN" {
		t.Fatal("changed requested date", e)
	}
	f.dates = nil
	f.starts = func(string) ([]domain.TimeOption, error) {
		return append([]domain.TimeOption{{ID: "now"}}, options(480)...), nil
	}
	p, e := run(f, a)
	if e != nil || p.Actual.StartValue != "480" || p.Actual.BookingDate != "2026-11-08" {
		t.Fatal(p, e)
	}
	a.StartMode = "now"
	if _, e = run(f, a); domain.SafeError(e).Code != "INVALID_ARGUMENT" {
		t.Fatal("future now accepted", e)
	}
}
func TestOccupiedCandidatesContinueButAuthenticationErrorsPropagate(t *testing.T) {
	f := &school{search: func(string, int, int, string, string) ([]domain.Seat, error) {
		values := []domain.Seat{}
		for i := 1; i <= 9; i++ {
			values = append(values, seat(strconv.Itoa(i), "29"))
		}
		return values, nil
	}}
	f.starts = func(id string) ([]domain.TimeOption, error) {
		if id != "9" {
			e := domain.Err(422, "SEAT_UNAVAILABLE", "occupied")
			e.Kind = "occupied"
			return nil, e
		}
		return options(480), nil
	}
	p, e := run(f, arrangement())
	if e != nil || p.Actual.SeatID != "9" {
		t.Fatal(p, e)
	}
	f.starts = func(string) ([]domain.TimeOption, error) {
		e := domain.Err(422, "SCHOOL_AUTH_FAILED", "expired")
		e.Kind = "auth"
		return nil, e
	}
	if _, e = run(f, arrangement()); domain.SafeError(e).Code != "SCHOOL_AUTH_FAILED" {
		t.Fatal(e)
	}
}
func TestClosingDiscreteEndsAndFractionalDurationFallback(t *testing.T) {
	f := &school{closing: "10:00"}
	a := arrangement()
	if _, e := run(f, a); e == nil {
		t.Fatal("ignored closing time")
	}
	a.Fallback.AllowShorter = true
	p, e := run(f, a)
	if e != nil || p.Actual.EndTime != "10:00" {
		t.Fatal(p, e)
	}
	f.closing = "22:00"
	a.DurationMinutes = 90
	f.search = func(_ string, b, e int, _, r string) ([]domain.Seat, error) {
		if e-b == 60 {
			return []domain.Seat{seat("9", r)}, nil
		}
		return []domain.Seat{}, nil
	}
	p, e = run(f, a)
	if e != nil || p.Actual.EndMinutes-p.Actual.StartMinutes != 60 {
		t.Fatal(p, e)
	}
	f.ends = func(string, string) ([]domain.TimeOption, error) { return options(960), nil }
	if _, e = run(f, a); e == nil {
		t.Fatal("accepted illegal longer end")
	}
}

func TestNowUsesLongestLegalWholeHourEndOnlyWithShorterAuthorization(t *testing.T) {
	f := &school{
		starts: func(string) ([]domain.TimeOption, error) { return []domain.TimeOption{{ID: "now"}}, nil },
		ends:   func(string, string) ([]domain.TimeOption, error) { return options(660, 720, 780, 840), nil },
	}
	a := arrangement()
	a.BookingDate, a.StartMode, a.StartTime = "2026-11-07", "now", ""
	a.Fallback.AllowShorter = true
	p := &planner.Planner{Provider: f, Now: func() time.Time { return time.Date(2026, 11, 7, 2, 30, 0, 0, time.UTC) }}
	plan, e := p.Plan(context.Background(), domain.SchoolSession{}, a)
	if e != nil || plan.Actual.StartTime != "10:30" || plan.Actual.EndTime != "13:00" || plan.Actual.StartValue != "-1" {
		t.Fatal(plan.Actual, e)
	}
	if len(plan.Adjustments) != 1 || plan.Adjustments[0].To != "150" {
		t.Fatal("missing duration adjustment", plan.Adjustments)
	}
	a.Fallback.AllowShorter = false
	if _, e = p.Plan(context.Background(), domain.SchoolSession{}, a); domain.SafeError(e).Code != "NO_SEATS_AVAILABLE" {
		t.Fatal("shortened without authorization", e)
	}
	a.Fallback.AllowShorter, a.Fallback.MinDurationMinutes = true, 180
	if _, e = p.Plan(context.Background(), domain.SchoolSession{}, a); domain.SafeError(e).Code != "NO_SEATS_AVAILABLE" {
		t.Fatal("ignored minimum duration", e)
	}
}
func TestTimezoneConversionKeepsOriginalSnapshotAndSchoolValues(t *testing.T) {
	a := arrangement()
	a.Timezone = "UTC"
	a.StartTime = "00:00"
	p, e := run(&school{}, a)
	if e != nil {
		t.Fatal(e)
	}
	if p.ArrangementSnapshot.StartTime != "00:00" || p.ArrangementSnapshot.Timezone != "UTC" || p.Actual.StartTime != "08:00" || p.Actual.StartValue != "480" || p.Actual.Timezone != domain.SchoolTimezone || len(p.Adjustments) != 1 {
		t.Fatalf("conversion missing: %+v", p)
	}
	a.Timezone = "America/New_York"
	a.BookingDate = "2027-03-14"
	a.StartTime = "02:30"
	if _, e = run(&school{}, a); domain.SafeError(e).Code != "INVALID_ARGUMENT" {
		t.Fatal(fmt.Sprint(e))
	}
}
