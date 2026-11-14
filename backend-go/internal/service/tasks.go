package service

import (
	"context"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
)

func (s *Service) validateTask(t *domain.Task, now time.Time) error {
	if t.Kind != "reservation" {
		return domain.Invalid("kind 目前仅支持 reservation")
	}
	if t.Timezone == "" {
		t.Timezone = s.Config.Timezone
	}
	t.ArrangementSnapshot.Timezone = t.Timezone
	t.ArrangementSnapshot.ProviderAccountID = t.ProviderAccountID
	if e := domain.ValidateArrangement(&t.ArrangementSnapshot, now, true); e != nil {
		return e
	}
	if e := domain.NormalizeRetry(&t.RetryPolicy); e != nil {
		return e
	}
	if t.RunAt.IsZero() || t.DeadlineAt.IsZero() || !t.RunAt.Before(t.DeadlineAt) || t.DeadlineAt.Sub(t.RunAt) > s.Config.MaxTaskWindow {
		return domain.Invalid("run_at 必须早于 deadline_at，且窗口不得超过服务器上限")
	}
	if !now.Before(t.DeadlineAt) {
		return domain.Err(410, "TASK_EXPIRED", "任务窗口已过期")
	}
	if t.RunAt.After(now.Add(90 * 24 * time.Hour)) {
		return domain.Invalid("任务不能安排到 90 天以后")
	}
	if len(t.ClientReference) > 128 {
		return domain.Invalid("client_reference 过长")
	}
	t.RunAt = t.RunAt.UTC()
	t.DeadlineAt = t.DeadlineAt.UTC()
	return nil
}
func (s *Service) unattendedAccount(ctx context.Context, user, id string) (domain.ProviderAccount, error) {
	a, e := s.account(ctx, user, id, false)
	if e != nil {
		return a, e
	}
	if !a.CredentialsStored {
		return a, domain.Err(422, "CREDENTIAL_REQUIRED", "自动任务需要明确授权保存学校密码，以便会话失效后恢复")
	}
	if !s.Solver.Available() {
		return a, domain.Err(503, "OCR_UNAVAILABLE", "自动任务需要配置本地 OCR 服务")
	}
	return a, nil
}
func (s *Service) taskRecord(user string, t domain.Task, generation int64) sqlite.Record {
	r := sqlite.NewRecord("tasks", t.ID, user, t.ProviderAccountID, t.Status, t, s.clock())
	r.Generation = generation
	r.RunAt = &t.RunAt
	r.DeadlineAt = &t.DeadlineAt
	r.NextAt = &t.RunAt
	if t.ScheduleID != nil {
		r.ScheduleID = *t.ScheduleID
	}
	return r
}
func (s *Service) CreateTask(ctx context.Context, c sqlite.Command, in TaskCreate) (any, error) {
	now := s.clock()
	t := domain.Task{ID: auth.ID("tsk_"), Revision: 1, Kind: in.Kind, ProviderAccountID: in.ProviderAccountID, RunAt: in.RunAt, DeadlineAt: in.DeadlineAt, Timezone: in.Timezone, ArrangementSnapshot: in.Arrangement.For(in.ProviderAccountID, in.Timezone), RetryPolicy: in.RetryPolicy.Policy(), Status: "scheduled", ClientReference: in.ClientReference, CreatedAt: now, UpdatedAt: now}
	return s.mutate(ctx, c, 201, func(tx *sqlite.Tx) (sqlite.Record, error) {
		if e := s.validateTask(&t, now); e != nil {
			return sqlite.Record{}, e
		}
		current, e := tx.Account(ctx, t.ProviderAccountID, c.User)
		if e != nil {
			return sqlite.Record{}, e
		}
		if current.Deleted || !current.CredentialsStored {
			return sqlite.Record{}, domain.Err(422, "CREDENTIAL_REQUIRED", "账号已删除保存凭证的授权")
		}
		if !s.Solver.Available() {
			return sqlite.Record{}, domain.Err(503, "OCR_UNAVAILABLE", "自动任务需要配置本地 OCR 服务")
		}
		r := s.taskRecord(c.User, t, current.Generation)
		if e = tx.Insert(ctx, &r); e != nil {
			return r, e
		}
		return r, s.emit(ctx, tx, c.User, current.ID, t.ID, t.ID, "task.created", map[string]any{"task_id": t.ID, "run_at": t.RunAt})
	})
}
func (s *Service) PatchTask(ctx context.Context, c sqlite.Command, id string, revision int64, in TaskPatch) (any, error) {
	return s.mutate(ctx, c, 200, func(tx *sqlite.Tx) (sqlite.Record, error) {
		r, e := tx.Get(ctx, "tasks", id, c.User)
		if e != nil {
			return r, e
		}
		if e = domain.Revision(r.Revision, revision); e != nil {
			return r, e
		}
		if (r.Status != "scheduled" && r.Status != "paused") || r.LeaseUntil > s.clock().UnixMilli() {
			return r, domain.Conflict("仅未执行的 scheduled/paused 任务可修改")
		}
		var t domain.Task
		if e = r.Decode(&t); e != nil {
			return r, e
		}
		if in.RunAt != nil {
			t.RunAt = *in.RunAt
		}
		if in.DeadlineAt != nil {
			t.DeadlineAt = *in.DeadlineAt
		}
		if in.Timezone != nil {
			t.Timezone = *in.Timezone
		}
		if in.Arrangement != nil {
			t.ArrangementSnapshot = in.Arrangement.For(t.ProviderAccountID, t.Timezone)
		}
		if in.RetryPolicy != nil {
			t.RetryPolicy = in.RetryPolicy.Policy()
		}
		if e = s.validateTask(&t, s.clock()); e != nil {
			return r, e
		}
		r.RunAt = &t.RunAt
		r.DeadlineAt = &t.DeadlineAt
		if t.Status == "scheduled" {
			r.NextAt = &t.RunAt
		}
		r.Set(t)
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return r, e
		}
		return r, s.emit(ctx, tx, c.User, r.AccountID, id, id, "task.updated", map[string]any{"task_id": id, "revision": r.Revision})
	})
}
func (s *Service) TaskCommand(ctx context.Context, c sqlite.Command, id, action string, revision int64) (any, error) {
	return s.mutate(ctx, c, 200, func(tx *sqlite.Tx) (sqlite.Record, error) {
		r, e := tx.Get(ctx, "tasks", id, c.User)
		if e != nil {
			return r, e
		}
		var t domain.Task
		if e = r.Decode(&t); e != nil {
			return r, e
		}
		if action != "cancel" {
			if e = domain.Revision(r.Revision, revision); e != nil {
				return r, e
			}
		}
		now := s.clock()
		kind := "task." + action + "_requested"
		switch action {
		case "pause":
			if t.Status == "submitting" || t.Status == "reconciling" || domain.Terminal(t.Status) {
				return r, domain.Conflict("不能暂停已提交操作的核验或终态任务")
			}
			if t.Status == "paused" {
				return r, nil
			}
			t.PauseRequested = true
			if r.LeaseUntil <= now.UnixMilli() {
				if e = domain.Transition("tasks", r.Status, "paused"); e != nil {
					return r, e
				}
				t.Status = "paused"
				r.Status = "paused"
				r.NextAt = nil
				kind = "task.paused"
			}
		case "resume":
			if t.Status != "paused" {
				return r, domain.Conflict("只能恢复 paused 任务")
			}
			if !now.Before(t.DeadlineAt) {
				return r, domain.Err(410, "TASK_EXPIRED", "过期任务不能恢复，请创建新任务")
			}
			t.PauseRequested = false
			t.Status = "scheduled"
			r.Status = "scheduled"
			next := maxTime(now, t.RunAt)
			r.NextAt = &next
			kind = "task.resumed"
		case "cancel":
			if t.Status == "cancelled" {
				return r, nil
			}
			if domain.Terminal(t.Status) {
				return r, domain.Conflict("任务已结束，取消不会退掉学校预约")
			}
			t.CancelRequested = true
			if t.Status != "submitting" && t.Status != "reconciling" && r.LeaseUntil <= now.UnixMilli() {
				if e = domain.Transition("tasks", r.Status, "cancelled"); e != nil {
					return r, e
				}
				t.Status = "cancelled"
				r.Status = "cancelled"
				r.NextAt = nil
				kind = "task.cancelled"
			}
		default:
			return r, domain.Invalid("任务动作无效")
		}
		r.Set(t)
		if e = tx.Update(ctx, &r, now); e != nil {
			return r, e
		}
		if t.Status == "paused" || t.Status == "cancelled" {
			if e = s.abandonTaskAttempt(ctx, tx, t, r); e != nil {
				return r, e
			}
			if e = tx.ReleaseAccount(ctx, r.AccountID, id); e != nil {
				return r, e
			}
		}
		return r, s.emit(ctx, tx, c.User, r.AccountID, id, id, kind, map[string]any{"task_id": id, "status": t.Status})
	})
}
func maxTime(a, b time.Time) time.Time {
	if a.After(b) {
		return a
	}
	return b
}
func (s *Service) abandonTaskAttempt(ctx context.Context, tx *sqlite.Tx, t domain.Task, parent sqlite.Record) error {
	if t.BookingAttemptID == nil {
		return nil
	}
	r, e := tx.Get(ctx, "booking_attempts", *t.BookingAttemptID, parent.UserID)
	if e != nil {
		return e
	}
	if domain.Terminal(r.Status) {
		return nil
	}
	if r.Status == "submitting" || r.Status == "reconciling" {
		return domain.Uncertain()
	}
	a, _, e := decodeAttempt(r)
	if e != nil {
		return e
	}
	r.Status = "cancelled"
	a.Status = "cancelled"
	r.NextAt = nil
	r.Set(a)
	if e = tx.Update(ctx, &r, s.clock()); e != nil {
		return e
	}
	_, e = tx.Exec(ctx, "UPDATE challenges SET status='expired' WHERE attempt_id=? AND status IN ('active','busy')", r.ID)
	return e
}
func (s *Service) RetryTask(ctx context.Context, c sqlite.Command, id string, in TaskRetryInput) (any, error) {
	old, e := s.DB.Get(ctx, "tasks", id, c.User)
	if e != nil {
		return nil, e
	}
	var task domain.Task
	if e = old.Decode(&task); e != nil {
		return nil, e
	}
	if task.Status != "failed" && task.Status != "expired" {
		return nil, domain.Conflict("只有已确认失败或过期的任务可以创建重试任务")
	}
	if task.BookingAttemptID != nil {
		if ledger, e := s.DB.Ledger(ctx, *task.BookingAttemptID); e == nil && ledger.Status != "failed" {
			return nil, domain.Uncertain()
		} else if e != nil && !isNotFound(e) {
			return nil, e
		}
	}
	newTask := task
	now := s.clock()
	newTask.ID = auth.ID("tsk_")
	newTask.Revision = 1
	newTask.RunAt = in.RunAt
	newTask.DeadlineAt = in.DeadlineAt
	newTask.Status = "scheduled"
	newTask.CreatedAt = now
	newTask.UpdatedAt = now
	newTask.AttemptCount = 0
	newTask.LoginAttempts = 0
	newTask.BookingAttemptID = nil
	newTask.ReservationID = nil
	newTask.LastError = nil
	newTask.NextAttemptAt = nil
	newTask.ScheduleID = nil
	newTask.CancelRequested = false
	newTask.PauseRequested = false
	newTask.ResultMessage = ""
	if e = s.validateTask(&newTask, now); e != nil {
		return nil, e
	}
	a, e := s.unattendedAccount(ctx, c.User, task.ProviderAccountID)
	if e != nil {
		return nil, e
	}
	return s.mutate(ctx, c, 201, func(tx *sqlite.Tx) (sqlite.Record, error) {
		r := s.taskRecord(c.User, newTask, a.Generation)
		if e := tx.Insert(ctx, &r); e != nil {
			return r, e
		}
		return r, s.emit(ctx, tx, c.User, a.ID, r.ID, r.ID, "task.created", map[string]any{"task_id": r.ID, "retry_of": id})
	})
}
