package service

import (
	"context"
	"fmt"
	"sort"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
	"libseat/backend/internal/task"
)

func (s *Service) validateSchedule(v *domain.Schedule) error {
	if v.TimingMode == "" {
		v.TimingMode = task.TimingClock
	}
	switch v.TimingMode {
	case task.TimingClock:
		if len(v.Times) == 0 || len(v.Times) > 8 {
			return domain.Invalid("times 须有 1–8 项")
		}
	case task.TimingSchoolOpening:
		v.Timezone = "Asia/Shanghai"
		v.Times = []string{}
		v.BookingDateOffsetDays = 0
		start, e := domain.ParseHM(v.Arrangement.StartTime, false)
		if e != nil || start < 6*60+30 {
			return domain.Invalid("自动预约开始时间不能早于 06:30")
		}
		if start+v.Arrangement.DurationMinutes > 24*60 {
			return domain.Invalid("预约结束时间不能跨日")
		}
	default:
		return domain.Invalid("timing_mode 须为 clock 或 school_opening")
	}
	if v.Timezone == "" {
		v.Timezone = s.Config.Timezone
	}
	if _, e := time.LoadLocation(v.Timezone); e != nil {
		return domain.Invalid("timezone 无效")
	}
	if len(v.Weekdays) == 0 || len(v.Weekdays) > 7 {
		return domain.Invalid("weekdays 须有 1–7 项")
	}
	seen := map[int]bool{}
	days := []int{}
	for _, d := range v.Weekdays {
		if d < 1 || d > 7 {
			return domain.Invalid("weekdays 使用 1=周一，7=周日")
		}
		if !seen[d] {
			days = append(days, d)
			seen[d] = true
		}
	}
	sort.Ints(days)
	v.Weekdays = days
	clockSeen := map[string]bool{}
	times := []string{}
	for _, clock := range v.Times {
		if _, e := domain.ParseHM(clock, false); e != nil {
			return e
		}
		if !clockSeen[clock] {
			times = append(times, clock)
			clockSeen[clock] = true
		}
	}
	sort.Strings(times)
	v.Times = times
	if v.BookingDateOffsetDays != 0 && v.BookingDateOffsetDays != 1 {
		return domain.Invalid("booking_date_offset_days 仅支持 0 或 1")
	}
	if v.WindowSeconds == 0 {
		v.WindowSeconds = 300
	}
	if v.WindowSeconds < 1 || time.Duration(v.WindowSeconds)*time.Second > s.Config.MaxTaskWindow {
		return domain.Invalid("window_seconds 超过服务器窗口上限")
	}
	if e := domain.ValidateTemplate(v.Arrangement, true); e != nil {
		return e
	}
	if e := domain.NormalizeRetry(&v.RetryPolicy); e != nil {
		return e
	}
	return nil
}
func (s *Service) scheduleNext(v *domain.Schedule, after time.Time) ([]task.Skipped, error) {
	if !v.Enabled || v.Deleted {
		v.NextRunAt = nil
		return nil, nil
	}
	next, skipped, e := task.Next(*v, after)
	if e != nil {
		return nil, e
	}
	v.NextRunAt = &next.RunAt
	return skipped, nil
}
func (s *Service) recordSkipped(ctx context.Context, tx *sqlite.Tx, user, account, id string, skips []task.Skipped) error {
	for _, skip := range skips {
		key := fmt.Sprintf("%s|%s|%s", id, skip.LocalDate, skip.LocalTime)
		res, e := tx.Exec(ctx, "INSERT OR IGNORE INTO skipped_schedule_occurrences(occurrence_key,schedule_id,reason) VALUES(?,?,?)", key, id, skip.Reason)
		if e != nil {
			return e
		}
		n, _ := res.RowsAffected()
		if n > 0 {
			if e = s.emit(ctx, tx, user, account, "", id, "schedule.skipped", map[string]any{"schedule_id": id, "local_date": skip.LocalDate, "local_time": skip.LocalTime, "reason": skip.Reason}); e != nil {
				return e
			}
		}
	}
	return nil
}
func (s *Service) CreateSchedule(ctx context.Context, c sqlite.Command, in ScheduleCreate) (any, error) {
	now := s.clock()
	enabled := true
	if in.Enabled != nil {
		enabled = *in.Enabled
	}
	v := domain.Schedule{ID: auth.ID("sch_"), Revision: 1, ProviderAccountID: in.ProviderAccountID, Timezone: in.Timezone, Weekdays: in.Weekdays, TimingMode: in.TimingMode, Times: in.Times, BookingDateOffsetDays: in.BookingDateOffsetDays, Arrangement: in.Arrangement, WindowSeconds: in.WindowSeconds, RetryPolicy: in.RetryPolicy.Policy(), Enabled: enabled, CreatedAt: now}
	if e := s.validateSchedule(&v); e != nil {
		return nil, e
	}
	a, e := s.unattendedAccount(ctx, c.User, in.ProviderAccountID)
	if e != nil {
		return nil, e
	}
	skips, e := s.scheduleNext(&v, now.Add(-time.Nanosecond))
	if e != nil {
		return nil, e
	}
	return s.mutate(ctx, c, 201, func(tx *sqlite.Tx) (sqlite.Record, error) {
		status := "disabled"
		if enabled {
			status = "enabled"
		}
		r := sqlite.NewRecord("schedules", v.ID, c.User, a.ID, status, v, now)
		r.Generation = a.Generation
		r.NextAt = v.NextRunAt
		if e := tx.Insert(ctx, &r); e != nil {
			return r, e
		}
		if e = s.recordSkipped(ctx, tx, c.User, a.ID, v.ID, skips); e != nil {
			return r, e
		}
		return r, s.emit(ctx, tx, c.User, a.ID, "", v.ID, "schedule.created", map[string]any{"schedule_id": v.ID})
	})
}
func (s *Service) PatchSchedule(ctx context.Context, c sqlite.Command, id string, revision int64, in SchedulePatch) (any, error) {
	return s.mutate(ctx, c, 200, func(tx *sqlite.Tx) (sqlite.Record, error) {
		r, e := tx.Get(ctx, "schedules", id, c.User)
		if e != nil {
			return r, e
		}
		if e = domain.Revision(r.Revision, revision); e != nil {
			return r, e
		}
		var v domain.Schedule
		if e = r.Decode(&v); e != nil {
			return r, e
		}
		if v.Deleted {
			return r, domain.NotFound()
		}
		if in.Timezone != nil {
			v.Timezone = *in.Timezone
		}
		if in.Weekdays != nil {
			v.Weekdays = in.Weekdays
		}
		if in.TimingMode != nil {
			v.TimingMode = *in.TimingMode
		}
		if in.Times != nil {
			v.Times = in.Times
		}
		if in.BookingDateOffsetDays != nil {
			v.BookingDateOffsetDays = *in.BookingDateOffsetDays
		}
		if in.Arrangement != nil {
			v.Arrangement = *in.Arrangement
		}
		if in.WindowSeconds != nil {
			v.WindowSeconds = *in.WindowSeconds
		}
		if in.RetryPolicy != nil {
			v.RetryPolicy = in.RetryPolicy.Policy()
		}
		if in.Enabled != nil {
			v.Enabled = *in.Enabled
		}
		if e = s.validateSchedule(&v); e != nil {
			return r, e
		}
		a, e := tx.Account(ctx, r.AccountID, c.User)
		if e != nil {
			return r, e
		}
		if v.Enabled && (a.Deleted || !a.CredentialsStored) {
			return r, domain.Err(422, "CREDENTIAL_REQUIRED", "启用周期规则需要保存凭证")
		}
		skips, e := s.scheduleNext(&v, s.clock().Add(-time.Nanosecond))
		if e != nil {
			return r, e
		}
		r.Status = "disabled"
		if v.Enabled {
			r.Status = "enabled"
		}
		r.NextAt = v.NextRunAt
		r.Set(v)
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return r, e
		}
		if e = s.recordSkipped(ctx, tx, c.User, r.AccountID, id, skips); e != nil {
			return r, e
		}
		return r, s.emit(ctx, tx, c.User, r.AccountID, "", id, "schedule.updated", map[string]any{"schedule_id": id, "revision": r.Revision})
	})
}
func (s *Service) DeleteSchedule(ctx context.Context, c sqlite.Command, id string) (any, error) {
	return s.mutate(ctx, c, 200, func(tx *sqlite.Tx) (sqlite.Record, error) {
		r, e := tx.Get(ctx, "schedules", id, c.User)
		if e != nil {
			return r, e
		}
		var v domain.Schedule
		if e = r.Decode(&v); e != nil {
			return r, e
		}
		if v.Deleted {
			return r, nil
		}
		v.Deleted = true
		v.Enabled = false
		v.NextRunAt = nil
		if e = tx.Row(ctx, "SELECT count(*) FROM tasks WHERE schedule_id=? AND user_id=?", id, c.User).Scan(&v.ExistingTaskCount); e != nil {
			return r, e
		}
		r.Status = "deleted"
		r.NextAt = nil
		r.Set(v)
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return r, e
		}
		return r, s.emit(ctx, tx, c.User, r.AccountID, "", id, "schedule.deleted", map[string]any{"schedule_id": id, "existing_task_count": v.ExistingTaskCount})
	})
}

// MaterializeSchedules is restart compensation. Occurrence and independent task
// are inserted in the same transaction that advances the persisted next time.
func (s *Service) MaterializeSchedules(ctx context.Context) error {
	ids, e := s.DB.Due(ctx, "schedules", s.clock(), 100)
	if e != nil {
		return e
	}
	for _, id := range ids {
		if e = s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
			r, e := tx.Get(ctx, "schedules", id, "")
			if e != nil {
				return e
			}
			var v domain.Schedule
			if e = r.Decode(&v); e != nil {
				return e
			}
			if !v.Enabled || v.Deleted || v.NextRunAt == nil {
				return nil
			}
			for generated := 0; generated < 100 && v.NextRunAt != nil && !v.NextRunAt.After(s.clock()); generated++ {
				at := *v.NextRunAt
				loc, _ := time.LoadLocation(v.Timezone)
				local := at.In(loc)
				date := time.Date(local.Year(), local.Month(), local.Day()+v.BookingDateOffsetDays, 12, 0, 0, 0, loc).Format("2006-01-02")
				key := task.OccurrenceKey(v, local.Format("2006-01-02"), local.Format("15:04"))
				var exists int
				if e = tx.Row(ctx, "SELECT count(*) FROM schedule_occurrences WHERE occurrence_key=?", key).Scan(&exists); e != nil {
					return e
				}
				if exists == 0 {
					now := s.clock()
					taskValue := domain.Task{ID: auth.ID("tsk_"), Revision: 1, Kind: "reservation", ProviderAccountID: r.AccountID, RunAt: at, DeadlineAt: at.Add(time.Duration(v.WindowSeconds) * time.Second), Timezone: v.Timezone, ArrangementSnapshot: v.Arrangement.For(r.AccountID, date, v.Timezone), RetryPolicy: v.RetryPolicy, Status: "scheduled", ScheduleID: &id, CreatedAt: now, UpdatedAt: now}
					if !now.Before(taskValue.DeadlineAt) {
						taskValue.Status = "expired"
						taskValue.LastError = domain.Err(410, "TASK_EXPIRED", "恢复时本次窗口已经过期")
					}
					a, e := tx.Account(ctx, r.AccountID, r.UserID)
					if e != nil {
						return e
					}
					record := s.taskRecord(r.UserID, taskValue, a.Generation)
					if taskValue.Status == "expired" {
						record.NextAt = nil
					}
					if e = tx.Insert(ctx, &record); e != nil {
						return e
					}
					if _, e = tx.Exec(ctx, "INSERT INTO schedule_occurrences(occurrence_key,schedule_id,task_id,run_at) VALUES(?,?,?,?)", key, id, record.ID, at.UnixMilli()); e != nil {
						return e
					}
					if e = s.emit(ctx, tx, r.UserID, r.AccountID, record.ID, record.ID, "task.created", map[string]any{"task_id": record.ID, "schedule_id": id}); e != nil {
						return e
					}
					if taskValue.Status == "expired" {
						if e = s.emit(ctx, tx, r.UserID, r.AccountID, record.ID, record.ID, "task.expired", map[string]any{"task_id": record.ID}); e != nil {
							return e
						}
					}
				}
				skips, e := s.scheduleNext(&v, at)
				if e != nil {
					return e
				}
				if e = s.recordSkipped(ctx, tx, r.UserID, r.AccountID, id, skips); e != nil {
					return e
				}
			}
			r.NextAt = v.NextRunAt
			r.Set(v)
			return tx.Update(ctx, &r, s.clock())
		}); e != nil {
			return e
		}
	}
	return nil
}
