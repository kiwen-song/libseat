package task

import (
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"sort"
	"time"

	"libseat/backend/internal/domain"
)

type Occurrence struct {
	RunAt                     time.Time
	LocalDate, LocalTime, Key string
}
type Skipped struct{ LocalDate, LocalTime, Reason string }

const (
	TimingClock         = "clock"
	TimingSchoolOpening = "school_opening"
)

// A school's opening occurrence belongs to the booking day, even if the
// selected study start changes. Keep its key independent of the chosen second.
func OccurrenceKey(schedule domain.Schedule, date, clock string) string {
	if schedule.TimingMode == TimingSchoolOpening {
		clock = TimingSchoolOpening
	}
	return fmt.Sprintf("%s|%s|%s", schedule.ID, date, clock)
}

// The random schedule ID seeds a different second for each school day. This is
// stable across restarts and repeated queries, so Next cannot create another
// occurrence on the same day. An early study start narrows the opening window.
func schoolOpeningInstant(schedule domain.Schedule, date string, loc *time.Location) (time.Time, bool) {
	at, exists := LocalInstant(date, "06:30", loc)
	if !exists {
		return time.Time{}, false
	}
	start, e := domain.ParseHM(schedule.Arrangement.StartTime, false)
	if e != nil || start < 6*60+30 {
		return time.Time{}, false
	}
	seconds := max(1, min(30*60, (start-(6*60+30))*60))
	seed := sha256.Sum256([]byte(OccurrenceKey(schedule, date, "")))
	jitter := binary.BigEndian.Uint64(seed[:8]) % uint64(seconds)
	return at.Add(time.Duration(jitter) * time.Second), true
}

// Matching UTC instants are searched around time.Date rather than trusting its
// DST choice. Nonexistent times yield no match; ambiguous times use the first.
func LocalInstant(date, clock string, loc *time.Location) (time.Time, bool) {
	d, e := time.Parse("2006-01-02", date)
	if e != nil {
		return time.Time{}, false
	}
	minutes, e := domain.ParseHM(clock, false)
	if e != nil {
		return time.Time{}, false
	}
	candidate := time.Date(d.Year(), d.Month(), d.Day(), minutes/60, minutes%60, 0, 0, loc)
	for utc := candidate.Add(-3 * time.Hour); !utc.After(candidate.Add(3 * time.Hour)); utc = utc.Add(time.Minute) {
		v := utc.In(loc)
		if v.Format("2006-01-02") == date && v.Format("15:04") == clock {
			return utc.UTC(), true
		}
	}
	return time.Time{}, false
}
func Next(schedule domain.Schedule, after time.Time) (Occurrence, []Skipped, error) {
	loc, e := time.LoadLocation(schedule.Timezone)
	if e != nil {
		return Occurrence{}, nil, domain.Invalid("timezone 无效")
	}
	local := after.In(loc)
	day := time.Date(local.Year(), local.Month(), local.Day(), 0, 0, 0, 0, time.UTC)
	times := append([]string(nil), schedule.Times...)
	sort.Strings(times)
	weekdays := map[int]bool{}
	for _, d := range schedule.Weekdays {
		weekdays[d] = true
	}
	skipped := []Skipped{}
	for i := 0; i < 370; i++ {
		date := day.AddDate(0, 0, i)
		weekday := int(date.Weekday())
		if weekday == 0 {
			weekday = 7
		}
		if !weekdays[weekday] {
			continue
		}
		label := date.Format("2006-01-02")
		if schedule.TimingMode == TimingSchoolOpening {
			at, exists := schoolOpeningInstant(schedule, label, loc)
			if !exists {
				return Occurrence{}, skipped, domain.Invalid("自动预约开始时间不能早于 06:30")
			}
			if at.After(after) {
				return Occurrence{RunAt: at, LocalDate: label, LocalTime: at.In(loc).Format("15:04:05"), Key: OccurrenceKey(schedule, label, "")}, skipped, nil
			}
			continue
		}
		for _, clock := range times {
			at, exists := LocalInstant(label, clock, loc)
			if !exists {
				skipped = append(skipped, Skipped{label, clock, "nonexistent_local_time"})
				continue
			}
			if !at.After(after) {
				continue
			}
			return Occurrence{RunAt: at, LocalDate: label, LocalTime: clock, Key: OccurrenceKey(schedule, label, clock)}, skipped, nil
		}
	}
	return Occurrence{}, skipped, domain.Invalid("周期规则在未来一年内没有有效执行时间")
}
