package planner

import (
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/task"
)

// A request's local date stays in its immutable snapshot. The actual plan has
// the school date/time and raw minute values, with an explicit adjustment when
// the caller uses another timezone. This is conversion, never date fallback.
func schoolArrangement(a domain.Arrangement, now time.Time) (domain.Arrangement, error) {
	if a.Timezone == domain.SchoolTimezone {
		return a, nil
	}
	loc, e := time.LoadLocation(a.Timezone)
	if e != nil {
		return a, domain.Invalid("timezone 无效")
	}
	school, _ := time.LoadLocation(domain.SchoolTimezone)
	instant := now
	if a.StartMode == "fixed" {
		var exists bool
		instant, exists = task.LocalInstant(a.BookingDate, a.StartTime, loc)
		if !exists {
			return a, domain.Invalid("该时区的预约开始时刻不存在")
		}
	}
	local := instant.In(school)
	a.BookingDate = local.Format("2006-01-02")
	a.Timezone = domain.SchoolTimezone
	if a.StartMode == "fixed" {
		a.StartTime = local.Format("15:04")
	}
	return a, nil
}
