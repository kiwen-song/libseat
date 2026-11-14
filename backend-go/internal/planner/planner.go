package planner

import (
	"context"
	"errors"
	"sort"
	"strconv"
	"strings"
	"time"

	"libseat/backend/internal/domain"
)

type Provider interface {
	Settings(context.Context) (domain.LibrarySettings, error)
	Filters(context.Context, domain.SchoolSession) (domain.Filters, error)
	Rooms(context.Context, domain.SchoolSession, string, string) ([]domain.Room, error)
	SearchSeats(context.Context, domain.SchoolSession, string, int, int, string, string) ([]domain.Seat, error)
	StartTimes(context.Context, domain.SchoolSession, string, string) ([]domain.TimeOption, error)
	EndTimes(context.Context, domain.SchoolSession, string, string, string) ([]domain.TimeOption, error)
}
type Planner struct {
	Provider Provider
	Now      func() time.Time
}

func occupied(err error) bool { var e *domain.Error; return errors.As(err, &e) && e.Kind == "occupied" }
func seatNumber(s string) int {
	digits := ""
	for _, r := range s {
		if r >= '0' && r <= '9' {
			digits += string(r)
		}
	}
	n, e := strconv.Atoi(digits)
	if e != nil {
		return 1 << 30
	}
	return n
}
func Rank(seats []domain.Seat, target domain.Target) []domain.Seat {
	out := []domain.Seat{}
	order := map[string]int{}
	for i, name := range target.SeatNames {
		key := strings.TrimSpace(name)
		if _, ok := order[key]; !ok {
			order[key] = i
		}
	}
	for _, s := range seats {
		if s.RoomID != target.RoomID || !s.Enabled || (s.BuildingID != "" && s.BuildingID != target.BuildingID) {
			continue
		}
		if len(order) > 0 {
			if _, ok := order[strings.TrimSpace(s.Name)]; !ok {
				continue
			}
		}
		out = append(out, s)
	}
	sort.SliceStable(out, func(i, j int) bool {
		if len(order) > 0 {
			a, b := order[strings.TrimSpace(out[i].Name)], order[strings.TrimSpace(out[j].Name)]
			if a != b {
				return a < b
			}
		} else {
			a, b := seatNumber(out[i].Name), seatNumber(out[j].Name)
			if a != b {
				return a < b
			}
		}
		return out[i].ID < out[j].ID
	})
	return out
}
func (p *Planner) clock() time.Time {
	if p.Now != nil {
		return p.Now()
	}
	return time.Now()
}

func (p *Planner) Plan(ctx context.Context, s domain.SchoolSession, a domain.Arrangement) (domain.Plan, error) {
	now := p.clock()
	if e := domain.ValidateArrangement(&a, now, false); e != nil {
		return domain.Plan{}, e
	}
	snapshot := a
	var e error
	a, e = schoolArrangement(a, now)
	if e != nil {
		return domain.Plan{}, e
	}
	loc, _ := time.LoadLocation(a.Timezone)
	local := now.In(loc)
	today := local.Format("2006-01-02")
	nowMinutes := local.Hour()*60 + local.Minute()
	f, e := p.Provider.Filters(ctx, s)
	if e != nil {
		return domain.Plan{}, e
	}
	openDate := false
	for _, date := range f.Dates {
		if date == a.BookingDate {
			openDate = true
			break
		}
	}
	if !openDate {
		v := domain.Err(422, "BOOKING_NOT_OPEN", "请求的日期尚未开放预约")
		v.Kind = "not_open"
		v.Retryable = true
		return domain.Plan{}, v
	}
	settings, e := p.Provider.Settings(ctx)
	if e != nil {
		return domain.Plan{}, e
	}
	minDuration := max(60, settings.MinDurationMinutes, a.Fallback.MinDurationMinutes)
	maxDuration := min(360, settings.MaxDurationMinutes)
	if minDuration > maxDuration || a.DurationMinutes < minDuration {
		return domain.Plan{}, domain.Invalid("预约时长不符合学校的最短时长规则")
	}
	if a.DurationMinutes > maxDuration && !a.Fallback.AllowShorter {
		return domain.Plan{}, domain.Invalid("需求超过学校最长时长，请明确允许缩短")
	}
	wanted := nowMinutes
	if a.StartMode == "fixed" {
		wanted, _ = domain.ParseHM(a.StartTime, false)
	}
	begin := wanted
	if a.BookingDate == today && begin < nowMinutes {
		if !a.Fallback.AllowLaterStart {
			return domain.Plan{}, domain.Err(422, "START_TIME_PASSED", "开始时间已过去且未授权顺延")
		}
		begin = nowMinutes
	}
	known := map[string]domain.Room{}
	buildings := map[string]string{}
	for _, b := range f.Buildings {
		buildings[b.ID] = b.Name
	}
	for _, room := range f.Rooms {
		known[room.ID] = room
	}
	statsCache := map[string][]domain.Room{}
	seatCache := map[string][]domain.Seat{}
	for _, target := range a.Targets {
		room, yes := known[target.RoomID]
		if !yes || room.BuildingID != target.BuildingID {
			return domain.Plan{}, domain.Invalid("targets 中的房间不属于指定楼馆")
		}
		stats, yes := statsCache[target.BuildingID]
		if !yes {
			stats, e = p.Provider.Rooms(ctx, s, target.BuildingID, a.BookingDate)
			if e != nil {
				return domain.Plan{}, e
			}
			statsCache[target.BuildingID] = stats
		}
		roomMax := maxDuration
		for _, r := range stats {
			if r.ID == room.ID && r.MaxDurationMinutes > 0 {
				roomMax = min(roomMax, r.MaxDurationMinutes)
			}
		}
		open, close := 0, 1440
		for _, w := range settings.BuildingOpenClose {
			if w.BuildingID == target.BuildingID {
				open, _ = domain.ParseHM(w.Open, false)
				close, _ = domain.ParseHM(w.Close, true)
			}
		}
		first := begin
		if first < open {
			if !a.Fallback.AllowLaterStart {
				continue
			}
			first = open
		}
		durations := []int{a.DurationMinutes}
		if a.Fallback.AllowShorter {
			for d := a.DurationMinutes - 60; d > minDuration; d -= 60 {
				durations = append(durations, d)
			}
			if a.DurationMinutes != minDuration {
				durations = append(durations, minDuration)
			}
		}
		for _, duration := range durations {
			if duration > roomMax {
				if !a.Fallback.AllowShorter {
					continue
				}
				duration = roomMax
			}
			if duration < minDuration {
				continue
			}
			windows := []int{first}
			tried := map[int]bool{}
			for len(windows) > 0 {
				windowBegin := windows[0]
				windows = windows[1:]
				if tried[windowBegin] {
					continue
				}
				tried[windowBegin] = true
				end := windowBegin + duration
				if end > close {
					if !a.Fallback.AllowShorter {
						continue
					}
					end = close
				}
				if end-windowBegin < minDuration || windowBegin < 0 || end > 1440 {
					continue
				}
				key := target.BuildingID + "|" + target.RoomID + "|" + strconv.Itoa(windowBegin) + "|" + strconv.Itoa(end)
				seats, yes := seatCache[key]
				if !yes {
					seats, e = p.Provider.SearchSeats(ctx, s, a.BookingDate, windowBegin, end, target.BuildingID, target.RoomID)
					if e != nil {
						return domain.Plan{}, e
					}
					seatCache[key] = seats
				}
				for _, candidate := range Rank(seats, target) {
					starts, e := p.Provider.StartTimes(ctx, s, candidate.ID, a.BookingDate)
					if e != nil {
						if occupied(e) {
							continue
						}
						return domain.Plan{}, e
					}
					slot, e := p.exact(ctx, s, a, candidate.ID, windowBegin, end, minDuration, starts)
					if e != nil {
						return domain.Plan{}, e
					}
					if slot != nil {
						slot.Timezone = domain.SchoolTimezone
						slot.BookingDate = a.BookingDate
						slot.BuildingID = target.BuildingID
						slot.BuildingName = buildings[target.BuildingID]
						slot.RoomID = room.ID
						slot.RoomName = room.Name
						slot.Floor = room.Floor
						slot.SeatID = candidate.ID
						slot.SeatName = strings.TrimSpace(candidate.Name)
						adjustments := []domain.Adjustment{}
						if snapshot.Timezone != a.Timezone {
							adjustments = append(adjustments, domain.Adjustment{Reason: "按请求时区换算为学校当地日期与时间", From: snapshot.BookingDate + " " + snapshot.StartTime + " " + snapshot.Timezone, To: slot.BookingDate + " " + slot.StartTime + " " + domain.SchoolTimezone})
						}
						if slot.StartMinutes != wanted {
							adjustments = append(adjustments, domain.Adjustment{Reason: "学校合法时间项或开馆时间要求顺延", From: domain.HM(wanted), To: slot.StartTime})
						}
						if slot.EndMinutes-slot.StartMinutes != a.DurationMinutes {
							adjustments = append(adjustments, domain.Adjustment{Reason: "学校时长、闭馆或空闲窗口限制，按授权缩短", From: strconv.Itoa(a.DurationMinutes), To: strconv.Itoa(slot.EndMinutes - slot.StartMinutes)})
						}
						checked := p.clock().UTC()
						return domain.Plan{Revision: 1, ExpiresAt: checked.Add(2 * time.Minute), ArrangementSnapshot: snapshot, Actual: *slot, Adjustments: adjustments, AvailabilityCheckedAt: checked}, nil
					}
					if a.Fallback.AllowLaterStart {
						for _, start := range starts {
							m, e := strconv.Atoi(start.ID)
							if e == nil && m > windowBegin && m+minDuration <= close && !tried[m] {
								windows = append(windows, m)
							}
						}
						sort.Ints(windows)
					}
				}
			}
		}
	}
	v := domain.Err(422, "NO_SEATS_AVAILABLE", "授权的房间、座位及时间范围内没有合法预约方案")
	v.Kind = "no_seats"
	v.Retryable = true
	return domain.Plan{}, v
}

func (p *Planner) exact(ctx context.Context, s domain.SchoolSession, a domain.Arrangement, seat string, begin, end, minDuration int, starts []domain.TimeOption) (*domain.Actual, error) {
	loc, _ := time.LoadLocation(a.Timezone)
	local := p.clock().In(loc)
	nowMinutes := local.Hour()*60 + local.Minute()
	type option struct {
		value   string
		minutes int
	}
	options := []option{}
	for _, start := range starts {
		m, e := strconv.Atoi(start.ID)
		value := start.ID
		if start.ID == "now" {
			if a.StartMode != "now" || a.BookingDate != local.Format("2006-01-02") {
				continue
			}
			m = nowMinutes
			e = nil
			value = "-1"
		}
		if e != nil || m < begin || m > 1439 || m+minDuration > end {
			continue
		}
		if m != begin && !a.Fallback.AllowLaterStart {
			continue
		}
		options = append(options, option{value, m})
	}
	sort.SliceStable(options, func(i, j int) bool {
		if options[i].minutes == options[j].minutes {
			return options[i].value == "-1"
		}
		return options[i].minutes < options[j].minutes
	})
	for _, start := range options {
		queryStart := start.value
		if queryStart == "-1" {
			queryStart = "now"
		}
		ends, e := p.Provider.EndTimes(ctx, s, seat, a.BookingDate, queryStart)
		if e != nil {
			if occupied(e) {
				continue
			}
			return nil, e
		}
		// 学校可能只给整点结束项，而 now 精确到分钟。明确允许缩短时，
		// 取已经检索过的空闲窗口内最长的合法结束项，仍然遵守最短时长。
		ends = append([]domain.TimeOption(nil), ends...)
		sort.SliceStable(ends, func(i, j int) bool {
			a, _ := strconv.Atoi(ends[i].ID)
			b, _ := strconv.Atoi(ends[j].ID)
			return a > b
		})
		for _, finish := range ends {
			m, e := strconv.Atoi(finish.ID)
			if e != nil || m > end || (m != end && !a.Fallback.AllowShorter) || m-start.minutes < minDuration || m-start.minutes > 360 {
				continue
			}
			// 顺延后的窗口必须另行查询，不能沿用之前的空闲结果。
			if start.minutes != begin {
				continue
			}
			return &domain.Actual{StartTime: domain.HM(start.minutes), EndTime: domain.HM(m), StartMinutes: start.minutes, EndMinutes: m, StartValue: start.value, EndValue: finish.ID}, nil
		}
	}
	return nil, nil
}
