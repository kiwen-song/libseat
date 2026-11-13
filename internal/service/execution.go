package service

import (
	"context"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/planner"
	"libseat/backend/internal/repository/sqlite"
)

func (s *Service) Execute(ctx context.Context, kind, id, owner string) error {
	lease, e := s.DB.Claim(ctx, kind, id, owner, s.clock(), s.Config.LeaseTTL)
	if e != nil {
		if domain.SafeError(e).Code == "ACCOUNT_BUSY" {
			s.Metrics.Add("account_busy_total", 1)
		}
		return e
	}
	if s.Log != nil {
		s.Log.Info("operation claimed", "operation_id", id, "resource_kind", kind)
	}
	work, cancel := context.WithCancel(ctx)
	heartbeatDone := make(chan struct{})
	go func() {
		defer close(heartbeatDone)
		timer := time.NewTicker(s.Config.LeaseTTL / 3)
		defer timer.Stop()
		for {
			select {
			case <-work.Done():
				return
			case <-timer.C:
				if e := s.DB.Renew(work, lease, s.clock(), s.Config.LeaseTTL); e != nil {
					cancel()
					return
				}
			}
		}
	}()
	defer func() {
		cancel()
		<-heartbeatDone
		cleanup, done := context.WithTimeout(context.Background(), 5*time.Second)
		defer done()
		r, e := s.DB.Get(cleanup, kind, id, "")
		release := e == nil && (domain.Terminal(r.Status) || r.Status == "paused" || r.Status == "retry_wait")
		_ = s.DB.Yield(cleanup, lease, release)
	}()
	switch kind {
	case "tasks":
		return s.executeTask(work, lease)
	case "booking_attempts":
		return s.executeAttempt(work, lease, id, 3)
	case "reservation_operations":
		return s.executeOperation(work, lease)
	}
	return domain.Invalid("未知执行资源")
}
func (s *Service) guardedRecord(ctx context.Context, l sqlite.Lease, kind, id string, fn func(*sqlite.Tx, *sqlite.Record) error) error {
	return s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		r, e := tx.Get(ctx, kind, id, l.UserID)
		if e != nil {
			return e
		}
		if e = fn(tx, &r); e != nil {
			return e
		}
		return tx.Update(ctx, &r, s.clock())
	})
}
func (s *Service) taskStatus(ctx context.Context, l sqlite.Lease, status string) error {
	return s.guardedRecord(ctx, l, "tasks", l.ID, func(_ *sqlite.Tx, r *sqlite.Record) error {
		if e := domain.Transition("tasks", r.Status, status); e != nil {
			return e
		}
		r.Status = status
		return nil
	})
}
func (s *Service) checkpointTask(ctx context.Context, l sqlite.Lease) (bool, error) {
	stopped := false
	e := s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		r, e := tx.Get(ctx, "tasks", l.ID, l.UserID)
		if e != nil {
			return e
		}
		var t domain.Task
		if e = r.Decode(&t); e != nil {
			return e
		}
		if r.Status == "reconciling" {
			return nil
		}
		if r.Status == "submitting" {
			if t.BookingAttemptID == nil {
				return nil
			}
			var status string
			if e = tx.Row(ctx, "SELECT status FROM school_operations WHERE resource_id=?", *t.BookingAttemptID).Scan(&status); e != nil {
				return e
			}
			if status != "failed" {
				return nil
			}
		}
		status := ""
		if t.CancelRequested {
			status = "cancelled"
		} else if t.PauseRequested {
			status = "paused"
		} else if !s.clock().Before(t.DeadlineAt) {
			status = "expired"
		}
		if status == "" {
			return nil
		}
		if e = domain.Transition("tasks", r.Status, status); e != nil {
			return e
		}
		t.Status = status
		if status == "expired" {
			t.LastError = domain.Err(410, "TASK_EXPIRED", "任务窗口已结束")
		}
		r.Status = status
		r.NextAt = nil
		r.Set(t)
		if e = s.abandonTaskAttempt(ctx, tx, t, r); e != nil {
			return e
		}
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return e
		}
		stopped = true
		return s.emit(ctx, tx, l.UserID, l.AccountID, l.ID, l.ID, "task."+status, map[string]any{"task_id": l.ID, "status": status})
	})
	return stopped, e
}
func (s *Service) executeTask(ctx context.Context, l sqlite.Lease) error {
	r, e := s.DB.Get(ctx, "tasks", l.ID, l.UserID)
	if e != nil {
		return e
	}
	var task domain.Task
	if e = r.Decode(&task); e != nil {
		return e
	}
	if task.BookingAttemptID != nil {
		ledger, err := s.DB.Ledger(ctx, *task.BookingAttemptID)
		if err == nil && (ledger.Status == "submitting" || ledger.Status == "reconciling") {
			if task.Status != "reconciling" {
				if e = s.taskStatus(ctx, l, "reconciling"); e != nil {
					return e
				}
			}
			return s.reconcileAttempt(ctx, l, *task.BookingAttemptID)
		}
		if err != nil && !isNotFound(err) {
			return err
		}
	}
	if stopped, e := s.checkpointTask(ctx, l); e != nil || stopped {
		return e
	}
	if task.Status == "scheduled" || task.Status == "retry_wait" {
		if e = s.taskStatus(ctx, l, "waiting_open"); e != nil {
			return e
		}
		if task.Status == "scheduled" {
			if e = s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
				if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
					return e
				}
				return s.emit(ctx, tx, l.UserID, l.AccountID, l.ID, l.ID, "task.started", map[string]any{"task_id": l.ID})
			}); e != nil {
				return e
			}
			s.Metrics.Observe("task_start_delay", max(0, s.clock().Sub(task.RunAt)))
		}
	}
	phase, cancel := context.WithTimeout(ctx, task.DeadlineAt.Sub(s.clock()))
	defer cancel()
	if task.BookingAttemptID != nil {
		ar, e := s.DB.Get(ctx, "booking_attempts", *task.BookingAttemptID, l.UserID)
		if e != nil {
			return e
		}
		if !domain.Terminal(ar.Status) {
			return s.executeAttempt(ctx, l, ar.ID, task.RetryPolicy.MaxCaptchaRefreshesPerAttempt)
		}
		if task.Status == "verifying" || task.Status == "submitting" {
			var failed domain.BookingAttempt
			if e = ar.Decode(&failed); e != nil {
				return e
			}
			cause := failed.LastError
			if cause == nil {
				cause = domain.Err(422, "ATTEMPT_INTERRUPTED", "本次预约尝试已终结")
			}
			return s.retryOrFailTask(ctx, l, cause)
		}
	}
	if task.Status != "planning" {
		if e = s.taskStatus(phase, l, "authenticating"); e != nil {
			return e
		}
	}
	account, session, e := s.executionSession(phase, l, true)
	if e != nil {
		return s.retryOrFailTask(ctx, l, e)
	}
	if stopped, e := s.checkpointTask(ctx, l); e != nil || stopped {
		return e
	}
	if e = s.taskStatus(phase, l, "planning"); e != nil {
		return e
	}
	p, e := (&planner.Planner{Provider: s.Provider, Now: s.Now}).Plan(phase, session, task.ArrangementSnapshot)
	if e != nil {
		return s.retryOrFailTask(ctx, l, e)
	}
	if stopped, e := s.checkpointTask(ctx, l); e != nil || stopped {
		return e
	}
	var attemptID string
	e = s.DB.Transaction(phase, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(phase, l, s.clock()); e != nil {
			return e
		}
		current, e := tx.Get(phase, "tasks", l.ID, l.UserID)
		if e != nil {
			return e
		}
		var t domain.Task
		if e = current.Decode(&t); e != nil {
			return e
		}
		if t.CancelRequested || t.PauseRequested || !s.clock().Before(t.DeadlineAt) {
			return domain.Conflict("任务在安全检查点停止")
		}
		if t.AttemptCount >= t.RetryPolicy.MaxBookingAttempts {
			return domain.Err(422, "RETRY_BUDGET_EXHAUSTED", "预约尝试预算已耗尽")
		}
		p.ID = auth.ID("pln_")
		planRecord := sqlite.NewRecord("booking_plans", p.ID, l.UserID, l.AccountID, "active", p, s.clock())
		planRecord.Generation = account.Generation
		data := executionData{StartValue: p.Actual.StartValue, EndValue: p.Actual.EndValue}
		planRecord.Private = marshal(data)
		if e = tx.Insert(phase, &planRecord); e != nil {
			return e
		}
		now := s.clock()
		a := domain.BookingAttempt{ID: auth.ID("bat_"), PlanID: p.ID, PlanRevision: 1, PlanSnapshot: p, VerificationMode: "auto", Status: "queued", TaskID: &l.ID, CreatedAt: now, UpdatedAt: now}
		attemptRecord := sqlite.NewRecord("booking_attempts", a.ID, l.UserID, l.AccountID, "queued", a, now)
		attemptRecord.ParentID = p.ID
		attemptRecord.TaskID = l.ID
		attemptRecord.Generation = account.Generation
		attemptRecord.Private = marshal(data)
		attemptRecord.DeadlineAt = &t.DeadlineAt
		if e = tx.Insert(phase, &attemptRecord); e != nil {
			return e
		}
		if e = domain.Transition("tasks", current.Status, "verifying"); e != nil {
			return e
		}
		t.AttemptCount++
		t.BookingAttemptID = &a.ID
		t.Status = "verifying"
		current.ParentID = a.ID
		current.Status = "verifying"
		current.Generation = account.Generation
		current.Set(t)
		if e = tx.Update(phase, &current, now); e != nil {
			return e
		}
		attemptID = a.ID
		return nil
	})
	if e != nil {
		if stopped, stopError := s.checkpointTask(ctx, l); stopped || stopError != nil {
			return stopError
		}
		return s.retryOrFailTask(ctx, l, e)
	}
	return s.executeAttempt(ctx, l, attemptID, task.RetryPolicy.MaxCaptchaRefreshesPerAttempt)
}

func (s *Service) executionSession(ctx context.Context, l sqlite.Lease, allowRestore bool) (domain.ProviderAccount, domain.SchoolSession, error) {
	account, e := s.account(ctx, l.UserID, l.AccountID, false)
	if e != nil {
		return account, domain.SchoolSession{}, e
	}
	session, e := s.schoolSession(ctx, account)
	if e == nil {
		info, err := s.Provider.User(ctx, session)
		if err == nil {
			if info.ID != account.SchoolUserID || info.Username != account.Username {
				return account, session, domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校会话身份不一致")
			}
			return account, session, nil
		}
		e = err
	}
	if !allowRestore || domain.SafeError(e).Kind != "auth" && domain.SafeError(e).Code != "CREDENTIAL_REQUIRED" {
		return account, session, e
	}
	var t domain.Task
	if l.Kind != "tasks" {
		return account, session, e
	}
	r, e := s.DB.Get(ctx, "tasks", l.ID, l.UserID)
	if e != nil {
		return account, session, e
	}
	if e = r.Decode(&t); e != nil {
		return account, session, e
	}
	if t.LoginAttempts >= t.RetryPolicy.MaxLoginAttempts {
		return account, session, domain.Err(422, "CREDENTIAL_REQUIRED", "自动重登预算已耗尽，需要手动恢复学校会话")
	}
	b, e := s.DB.Credential(ctx, account.ID, "password")
	if e != nil {
		return account, session, e
	}
	password, e := s.Cipher.Open(b, auth.AAD(account.UserID, account.ID, account.ProviderID, "password"))
	if e != nil {
		return account, session, e
	}
	if e = s.guardedRecord(ctx, l, "tasks", l.ID, func(_ *sqlite.Tx, r *sqlite.Record) error {
		var t domain.Task
		if e := r.Decode(&t); e != nil {
			return e
		}
		t.LoginAttempts++
		return r.Set(t)
	}); e != nil {
		return account, session, e
	}
	token, info, holder, e := s.guardedAuthentication(ctx, account.ProviderID, account.Username, password, domain.Verification{Mode: "auto"}, &account, &l)
	if e != nil {
		return account, session, e
	}
	defer s.finishAuthentication(account.ProviderID, account.Username, holder, nil)
	e = s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		_, updated, e := s.verifiedAccount(ctx, tx, l.UserID, account.ProviderID, account.Username, password, token, info, false, false, holder, &l)
		if e != nil {
			return e
		}
		account = updated
		current, e := tx.Get(ctx, "tasks", l.ID, l.UserID)
		if e != nil {
			return e
		}
		current.Generation = account.Generation
		return tx.Update(ctx, &current, s.clock())
	})
	if e != nil {
		return account, session, e
	}
	session = domain.SchoolSession{Token: token, Username: account.Username, UserID: info.ID, AccountID: account.ID, Generation: account.Generation}
	return account, session, nil
}

func (s *Service) retryOrFailTask(ctx context.Context, l sqlite.Lease, cause error) error {
	if stopped, e := s.checkpointTask(ctx, l); stopped || e != nil {
		return e
	}
	safe := domain.SafeError(cause)
	retried := false
	e := s.guardedRecord(ctx, l, "tasks", l.ID, func(tx *sqlite.Tx, r *sqlite.Record) error {
		var t domain.Task
		if e := r.Decode(&t); e != nil {
			return e
		}
		if t.Status == "reconciling" {
			return domain.Uncertain()
		}
		if t.Status == "submitting" {
			if t.BookingAttemptID == nil {
				return domain.Uncertain()
			}
			var ledgerStatus string
			if e := tx.Row(ctx, "SELECT status FROM school_operations WHERE resource_id=?", *t.BookingAttemptID).Scan(&ledgerStatus); e != nil {
				return e
			}
			if ledgerStatus != "failed" {
				return domain.Uncertain()
			}
		}
		retryable := safe.Kind == "no_seats" || safe.Kind == "not_open" || safe.Kind == "occupied" || safe.Kind == "captcha" || safe.Kind == "network" || safe.Kind == "ocr" || safe.Code == "REQUEST_NOT_SENT"
		status := "failed"
		t.LastError = safe
		next := s.clock().Add(time.Duration(t.RetryPolicy.MinIntervalMS) * time.Millisecond)
		if t.AttemptCount > 0 {
			factor := 1 << min(t.AttemptCount, 4)
			delay := min(30*time.Second, time.Duration(t.RetryPolicy.MinIntervalMS*factor)*time.Millisecond)
			next = s.clock().Add(delay + time.Duration(s.clock().UnixMilli()%250)*time.Millisecond)
		}
		if retryable && t.AttemptCount < t.RetryPolicy.MaxBookingAttempts && next.Before(t.DeadlineAt) {
			status = "retry_wait"
			r.NextAt = &next
		} else {
			r.NextAt = nil
			if !s.clock().Before(t.DeadlineAt) || retryable && !next.Before(t.DeadlineAt) {
				status = "expired"
			}
		}
		if e := domain.Transition("tasks", r.Status, status); e != nil {
			return e
		}
		t.Status = status
		r.Status = status
		r.Set(t)
		kind := "task." + status
		if status == "retry_wait" {
			retried = true
			kind = "task.retry_scheduled"
		}
		return s.emit(ctx, tx, l.UserID, l.AccountID, l.ID, l.ID, kind, map[string]any{"task_id": l.ID, "status": status, "error_code": safe.Code})
	})
	if e == nil && retried {
		s.Metrics.Add("task_retries_total", 1)
	}
	return e
}

func (s *Service) beforeWrite(ctx context.Context, tx *sqlite.Tx, l sqlite.Lease, attempt sqlite.Record) error {
	if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
		return e
	}
	if attempt.Status != "verifying" {
		return domain.Conflict("尝试已离开可提交状态")
	}
	account, e := tx.Account(ctx, l.AccountID, l.UserID)
	if e != nil {
		return e
	}
	if account.Deleted || account.Generation != attempt.Generation {
		return domain.Err(410, "PLAN_EXPIRED", "学校会话变化使本次计划失效")
	}
	if l.Kind == "tasks" {
		r, e := tx.Get(ctx, "tasks", l.ID, l.UserID)
		if e != nil {
			return e
		}
		var t domain.Task
		if e = r.Decode(&t); e != nil {
			return e
		}
		if t.CancelRequested || t.PauseRequested || !s.clock().Before(t.DeadlineAt) {
			return domain.Conflict("任务在提交前安全检查点停止")
		}
	} else if attempt.DeadlineAt != nil && !s.clock().Before(*attempt.DeadlineAt) {
		return domain.Err(410, "PLAN_EXPIRED", "预约提交预算已过期")
	}
	return nil
}
