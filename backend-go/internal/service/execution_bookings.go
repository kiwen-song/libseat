package service

import (
	"context"
	"encoding/json"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/captcha"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/provider"
	"libseat/backend/internal/repository/sqlite"
)

func (s *Service) validateSlot(ctx context.Context, session domain.SchoolSession, a domain.BookingAttempt) error {
	actual := a.PlanSnapshot.Actual
	loc, _ := time.LoadLocation(domain.SchoolTimezone)
	local := s.clock().In(loc)
	minute := local.Hour()*60 + local.Minute()
	if actual.BookingDate == local.Format("2006-01-02") && actual.StartValue != "-1" && actual.StartMinutes < minute {
		return slotGone()
	}
	starts, e := s.Provider.StartTimes(ctx, session, actual.SeatID, actual.BookingDate)
	if e != nil {
		return e
	}
	start := actual.StartValue
	if start == "-1" {
		start = "now"
		if actual.BookingDate != local.Format("2006-01-02") || actual.EndMinutes-minute < max(60, a.PlanSnapshot.ArrangementSnapshot.Fallback.MinDurationMinutes) {
			return slotGone()
		}
	}
	valid := false
	for _, v := range starts {
		if v.ID == start {
			valid = true
		}
	}
	if !valid {
		return slotGone()
	}
	ends, e := s.Provider.EndTimes(ctx, session, actual.SeatID, actual.BookingDate, start)
	if e != nil {
		return e
	}
	for _, v := range ends {
		if v.ID == actual.EndValue {
			return nil
		}
	}
	return slotGone()
}
func slotGone() *domain.Error {
	e := domain.Err(422, "SEAT_UNAVAILABLE", "计划中的座位或起止项已失效，需要重新查询")
	e.Kind = "occupied"
	e.Retryable = true
	return e
}

func (s *Service) executeAttempt(ctx context.Context, l sqlite.Lease, id string, maxCaptchas int) error {
	if ledger, e := s.DB.Ledger(ctx, id); e == nil && (ledger.Status == "submitting" || ledger.Status == "reconciling") {
		return s.reconcileAttempt(ctx, l, id)
	} else if e != nil && !isNotFound(e) {
		return e
	}
	r, e := s.DB.Get(ctx, "booking_attempts", id, l.UserID)
	if e != nil {
		return e
	}
	a, data, e := decodeAttempt(r)
	if e != nil {
		return e
	}
	if domain.Terminal(r.Status) {
		return nil
	}
	if l.Kind == "tasks" {
		if stopped, e := s.checkpointTask(ctx, l); stopped || e != nil {
			return e
		}
	}
	networkCtx := ctx
	var cancel context.CancelFunc
	if r.DeadlineAt != nil {
		networkCtx, cancel = context.WithTimeout(ctx, r.DeadlineAt.Sub(s.clock()))
		defer cancel()
	}
	account, e := s.account(networkCtx, l.UserID, l.AccountID, false)
	if e != nil {
		return s.rejectAttempt(ctx, l, id, e, false)
	}
	if account.Generation != r.Generation {
		return s.rejectAttempt(ctx, l, id, domain.Err(410, "PLAN_EXPIRED", "学校会话已变化，请重新查询"), false)
	}
	session, e := s.schoolSession(networkCtx, account)
	if e != nil {
		return s.rejectAttempt(ctx, l, id, e, false)
	}
	if e = s.validateSlot(networkCtx, session, a); e != nil {
		return s.rejectAttempt(ctx, l, id, e, false)
	}
	settings, e := s.Provider.Settings(networkCtx)
	if e != nil {
		return s.rejectAttempt(ctx, l, id, e, false)
	}
	if e = s.guardedRecord(ctx, l, "booking_attempts", id, func(_ *sqlite.Tx, r *sqlite.Record) error {
		if e := domain.Transition(r.Kind, r.Status, "verifying"); e != nil {
			return e
		}
		r.Status = "verifying"
		return nil
	}); e != nil {
		return e
	}
	if !settings.BookingCaptchaRequired {
		return s.submitAttempt(ctx, networkCtx, l, id, session, "")
	}
	if a.VerificationMode == "none" {
		return s.rejectAttempt(ctx, l, id, domain.Err(422, "PROVIDER_CAPABILITY_UNSUPPORTED", "学校预约需要验证码"), false)
	}
	if a.VerificationMode == "manual" {
		if len(data.Clicks) == 0 || data.CheckingStarted {
			return s.awaitManualChallenge(ctx, networkCtx, l, id, account, session)
		}
		ch, e := s.DB.Challenge(networkCtx, data.ChallengeID)
		if e != nil {
			return s.rejectAttempt(ctx, l, id, e, false)
		}
		if ch.UserID != l.UserID || ch.AttemptID != id || ch.Generation != r.Generation || ch.Challenge.Version != data.ChallengeVersion {
			return s.rejectAttempt(ctx, l, id, domain.Conflict("验证码绑定已变化"), false)
		}
		if e = captcha.ValidateClicks(ch.Challenge, data.Clicks, s.clock()); e != nil {
			return s.awaitManualChallenge(ctx, networkCtx, l, id, account, session)
		}
		authid, e := s.checkAttemptCaptcha(ctx, networkCtx, l, id, ch, data.Clicks, session)
		if e != nil {
			if domain.SafeError(e).Kind == "captcha" {
				return s.awaitManualChallenge(ctx, networkCtx, l, id, account, session)
			}
			return s.rejectAttempt(ctx, l, id, e, false)
		}
		return s.submitAttempt(ctx, networkCtx, l, id, session, authid)
	}
	if a.VerificationMode != "auto" {
		return s.rejectAttempt(ctx, l, id, domain.Invalid("验证模式无效"), false)
	}
	for {
		if l.Kind == "tasks" {
			if stopped, e := s.checkpointTask(ctx, l); stopped || e != nil {
				return e
			}
		}
		r, e = s.DB.Get(ctx, "booking_attempts", id, l.UserID)
		if e != nil {
			return e
		}
		a, data, e = decodeAttempt(r)
		if e != nil {
			return e
		}
		var ch sqlite.ChallengeRecord
		reuse := false
		if a.ChallengeID != nil && !data.CheckingStarted {
			old, e := s.DB.Challenge(ctx, *a.ChallengeID)
			if e == nil && old.Status == "active" && old.Generation == r.Generation && s.clock().Add(3*time.Second).Before(old.Challenge.ExpiresAt) {
				ch = old
				reuse = true
			}
		}
		if !reuse {
			if a.CaptchaRefreshes >= maxCaptchas {
				return s.rejectAttempt(ctx, l, id, domain.Err(422, "CAPTCHA_BUDGET_EXHAUSTED", "本次验证码图片预算已耗尽"), false)
			}
			ch, e = s.newAttemptChallenge(ctx, networkCtx, l, id, account, session, false)
			if e != nil {
				return s.rejectAttempt(ctx, l, id, e, false)
			}
		}
		clicks, e := s.Solver.Booking(networkCtx, ch.Challenge, auth.ID("ocr_"))
		if e != nil {
			if domain.SafeError(e).Code == "CAPTCHA_ABSTAINED" || domain.SafeError(e).Code == "CHALLENGE_EXPIRED" {
				if e = s.discardChallenge(ctx, l, id, ch.Challenge.ID); e != nil {
					return e
				}
				continue
			}
			return s.rejectAttempt(ctx, l, id, e, false)
		}
		if e = captcha.ValidateClicks(ch.Challenge, clicks, s.clock()); e != nil {
			if e = s.discardChallenge(ctx, l, id, ch.Challenge.ID); e != nil {
				return e
			}
			continue
		}
		authid, e := s.checkAttemptCaptcha(ctx, networkCtx, l, id, ch, clicks, session)
		if e != nil {
			if domain.SafeError(e).Kind == "captcha" {
				continue
			}
			return s.rejectAttempt(ctx, l, id, e, false)
		}
		return s.submitAttempt(ctx, networkCtx, l, id, session, authid)
	}
}
func (s *Service) discardChallenge(ctx context.Context, l sqlite.Lease, id, challengeID string) error {
	return s.guardedRecord(ctx, l, "booking_attempts", id, func(tx *sqlite.Tx, r *sqlite.Record) error {
		a, data, e := decodeAttempt(*r)
		if e != nil {
			return e
		}
		a.ChallengeID = nil
		data.CheckingStarted = false
		data.Clicks = nil
		data.ChallengeID = ""
		r.Private = marshal(data)
		r.Set(a)
		_, e = tx.Exec(ctx, "UPDATE challenges SET status='consumed' WHERE id=?", challengeID)
		return e
	})
}
func (s *Service) newAttemptChallenge(ctx, networkCtx context.Context, l sqlite.Lease, id string, account domain.ProviderAccount, session domain.SchoolSession, manual bool) (sqlite.ChallengeRecord, error) {
	r, e := s.DB.Get(ctx, "booking_attempts", id, l.UserID)
	if e != nil {
		return sqlite.ChallengeRecord{}, e
	}
	a, _, e := decodeAttempt(r)
	if e != nil {
		return sqlite.ChallengeRecord{}, e
	}
	ch, e := s.makeBookingChallenge(networkCtx, account, session, a, int64(a.CaptchaRefreshes+1))
	if e != nil {
		return ch, e
	}
	e = s.guardedRecord(ctx, l, "booking_attempts", id, func(tx *sqlite.Tx, r *sqlite.Record) error {
		current, data, e := decodeAttempt(*r)
		if e != nil {
			return e
		}
		if account.Generation != r.Generation {
			return domain.Conflict("学校会话已变化")
		}
		if _, e = tx.Exec(ctx, "UPDATE challenges SET status='consumed' WHERE attempt_id=? AND status IN ('active','busy')", id); e != nil {
			return e
		}
		if e = tx.InsertChallenge(ctx, ch, s.clock()); e != nil {
			return e
		}
		current.ChallengeID = &ch.Challenge.ID
		current.CaptchaRefreshes++
		data.ChallengeID = ch.Challenge.ID
		data.ChallengeVersion = ch.Challenge.Version
		data.Clicks = nil
		data.CheckingStarted = false
		r.Private = marshal(data)
		status := "verifying"
		if manual {
			status = "awaiting_challenge"
		}
		if e = domain.Transition(r.Kind, r.Status, status); e != nil {
			return e
		}
		current.Status = status
		r.Status = status
		r.NextAt = nil
		r.Set(current)
		if manual {
			return s.emit(ctx, tx, l.UserID, l.AccountID, "", id, "booking.challenge_required", map[string]any{"booking_attempt_id": id, "challenge_id": ch.Challenge.ID, "version": ch.Challenge.Version})
		}
		return nil
	})
	return ch, e
}
func (s *Service) awaitManualChallenge(ctx, networkCtx context.Context, l sqlite.Lease, id string, account domain.ProviderAccount, session domain.SchoolSession) error {
	r, e := s.DB.Get(ctx, "booking_attempts", id, l.UserID)
	if e != nil {
		return e
	}
	a, _, e := decodeAttempt(r)
	if e != nil {
		return e
	}
	if a.CaptchaRefreshes >= 5 {
		return s.rejectAttempt(ctx, l, id, domain.Err(422, "CAPTCHA_BUDGET_EXHAUSTED", "人工验证换图预算已耗尽"), false)
	}
	_, e = s.newAttemptChallenge(ctx, networkCtx, l, id, account, session, true)
	if e != nil {
		return s.rejectAttempt(ctx, l, id, e, false)
	}
	return nil
}
func (s *Service) checkAttemptCaptcha(ctx, networkCtx context.Context, l sqlite.Lease, id string, ch sqlite.ChallengeRecord, clicks []domain.Click, session domain.SchoolSession) (string, error) {
	if e := captcha.ValidateClicks(ch.Challenge, clicks, s.clock()); e != nil {
		return "", e
	}
	if !s.clock().Add(2 * time.Second).Before(ch.Challenge.ExpiresAt) {
		return "", domain.Err(410, "CHALLENGE_EXPIRED", "验证码剩余预算不足")
	}
	secret, e := s.openChallenge(ch)
	if e != nil {
		return "", e
	}
	e = s.guardedRecord(ctx, l, "booking_attempts", id, func(tx *sqlite.Tx, r *sqlite.Record) error {
		a, data, e := decodeAttempt(*r)
		if e != nil {
			return e
		}
		if a.ChallengeID == nil || *a.ChallengeID != ch.Challenge.ID || r.Generation != ch.Generation {
			return domain.Conflict("验证码状态已变化")
		}
		if data.CheckingStarted {
			return domain.Conflict("验证码校验已开始，不能再次消费")
		}
		var status string
		var version int64
		if e = tx.Row(ctx, "SELECT status,version FROM challenges WHERE id=?", ch.Challenge.ID).Scan(&status, &version); e != nil {
			return e
		}
		if (status != "active" && status != "busy") || version != ch.Challenge.Version {
			return domain.Conflict("验证码已经使用或刷新")
		}
		data.CheckingStarted = true
		data.Clicks = clicks
		r.Private = marshal(data)
		_, e = tx.Exec(ctx, "UPDATE challenges SET status='consumed' WHERE id=? AND version=?", ch.Challenge.ID, ch.Challenge.Version)
		return e
	})
	if e != nil {
		return "", e
	}
	if e = s.Provider.CheckBookingCaptcha(networkCtx, session, secret.Token, clicks); e != nil {
		return "", e
	}
	if !s.clock().Add(time.Second).Before(ch.Challenge.ExpiresAt) {
		return "", domain.Err(410, "CHALLENGE_EXPIRED", "验证码剩余提交预算不足")
	}
	return secret.Token, nil
}

func (s *Service) submitAttempt(ctx, networkCtx context.Context, l sqlite.Lease, id string, session domain.SchoolSession, authid string) error {
	r, e := s.DB.Get(ctx, "booking_attempts", id, l.UserID)
	if e != nil {
		return e
	}
	a, data, e := decodeAttempt(r)
	if e != nil {
		return e
	}
	if e = s.validateSlot(networkCtx, session, a); e != nil {
		return s.rejectAttempt(ctx, l, id, e, false)
	}
	baseline, e := s.Provider.Reservations(networkCtx, session)
	if e != nil {
		return s.rejectAttempt(ctx, l, id, e, false)
	}
	data.BaselineIDs = []string{}
	for _, v := range baseline {
		data.BaselineIDs = append(data.BaselineIDs, v.UpstreamReservationID)
	}
	if r.DeadlineAt != nil && !s.clock().Add(time.Second).Before(*r.DeadlineAt) {
		return s.rejectAttempt(ctx, l, id, domain.Err(410, "PLAN_EXPIRED", "剩余提交预算不足"), false)
	}
	now := s.clock()
	data.SubmittedAt = &now
	data.ReconcileCount = 0
	actual := a.PlanSnapshot.Actual
	e = s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		current, e := tx.Get(ctx, "booking_attempts", id, l.UserID)
		if e != nil {
			return e
		}
		if e = s.beforeWrite(ctx, tx, l, current); e != nil {
			return e
		}
		attempt, _, e := decodeAttempt(current)
		if e != nil {
			return e
		}
		attempt.Status = "submitting"
		current.Status = "submitting"
		current.Private = marshal(data)
		current.Set(attempt)
		if e = tx.Update(ctx, &current, now); e != nil {
			return e
		}
		if l.Kind == "tasks" {
			taskRecord, e := tx.Get(ctx, "tasks", l.ID, l.UserID)
			if e != nil {
				return e
			}
			if e = domain.Transition("tasks", taskRecord.Status, "submitting"); e != nil {
				return e
			}
			taskRecord.Status = "submitting"
			if e = tx.Update(ctx, &taskRecord, now); e != nil {
				return e
			}
		}
		ledger := sqlite.Ledger{ID: auth.ID("led_"), UserID: l.UserID, AccountID: l.AccountID, ResourceKind: "booking_attempts", ResourceID: id, AccountGeneration: session.Generation, Snapshot: marshal(ledgerSnapshot{Actual: actual, Data: data})}
		return tx.StartLedger(ctx, l, ledger, now)
	})
	if e != nil {
		if l.Kind == "tasks" {
			if stopped, e := s.checkpointTask(ctx, l); stopped || e != nil {
				return e
			}
		}
		return s.rejectAttempt(ctx, l, id, e, false)
	}
	// This is the only call site that sends freeBook. Recovery always finds the
	// already-committed ledger and goes straight to reconciliation.
	if e = s.checkSubmissionAllowed(ctx, l, id); e != nil {
		if domain.SafeError(e).Code == "REQUEST_NOT_SENT" {
			return s.rejectAttempt(ctx, l, id, e, true)
		}
		return e
	}
	sendCtx := provider.WithBeforeSend(networkCtx, func(context.Context) error { return s.checkSubmissionAllowed(ctx, l, id) })
	e = s.Provider.Book(sendCtx, session, actual, authid)
	if e != nil && domain.SafeError(e).Rejected {
		return s.rejectAttempt(ctx, l, id, e, true)
	}
	uncertain := e != nil
	if e = s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		attemptRecord, e := tx.Get(ctx, "booking_attempts", id, l.UserID)
		if e != nil {
			return e
		}
		if e = domain.Transition(attemptRecord.Kind, attemptRecord.Status, "reconciling"); e != nil {
			return e
		}
		attemptRecord.Status = "reconciling"
		if e = tx.Update(ctx, &attemptRecord, s.clock()); e != nil {
			return e
		}
		if e = tx.FinishLedger(ctx, id, "reconciling", s.clock()); e != nil {
			return e
		}
		if l.Kind == "tasks" {
			taskRecord, e := tx.Get(ctx, "tasks", l.ID, l.UserID)
			if e != nil {
				return e
			}
			if e = domain.Transition("tasks", taskRecord.Status, "reconciling"); e != nil {
				return e
			}
			taskRecord.Status = "reconciling"
			if e = tx.Update(ctx, &taskRecord, s.clock()); e != nil {
				return e
			}
		}
		kind := "booking.confirming"
		if uncertain {
			kind = "booking.result_uncertain"
		}
		return s.emit(ctx, tx, l.UserID, l.AccountID, taskID(l), id, kind, map[string]any{"booking_attempt_id": id})
	}); e != nil {
		return e
	}
	return s.reconcileAttempt(ctx, l, id)
}

func (s *Service) checkSubmissionAllowed(ctx context.Context, l sqlite.Lease, id string) error {
	return s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		if l.Kind != "tasks" {
			return nil
		}
		r, e := tx.Get(ctx, "tasks", l.ID, l.UserID)
		if e != nil {
			return e
		}
		var task domain.Task
		if e = r.Decode(&task); e != nil {
			return e
		}
		if task.BookingAttemptID == nil || *task.BookingAttemptID != id {
			return domain.Uncertain()
		}
		if task.CancelRequested || task.PauseRequested || !s.clock().Before(task.DeadlineAt) {
			e := domain.Err(409, "REQUEST_NOT_SENT", "任务在学校请求发送前的安全检查点停止")
			e.Rejected = true
			return e
		}
		return nil
	})
}
func taskID(l sqlite.Lease) string {
	if l.Kind == "tasks" {
		return l.ID
	}
	return ""
}

func (s *Service) rejectAttempt(ctx context.Context, l sqlite.Lease, id string, cause error, ledgerRejected bool) error {
	safe := domain.SafeError(cause)
	e := s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		r, e := tx.Get(ctx, "booking_attempts", id, l.UserID)
		if e != nil {
			return e
		}
		if domain.Terminal(r.Status) {
			return nil
		}
		if r.Status == "reconciling" || r.Status == "submitting" && !ledgerRejected {
			return domain.Uncertain()
		}
		if e = domain.Transition(r.Kind, r.Status, "failed"); e != nil {
			return e
		}
		a, _, e := decodeAttempt(r)
		if e != nil {
			return e
		}
		a.Status = "failed"
		a.LastError = safe
		r.Status = "failed"
		r.NextAt = nil
		r.Set(a)
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return e
		}
		if ledgerRejected {
			if e = tx.FinishLedger(ctx, id, "failed", s.clock()); e != nil {
				return e
			}
		}
		if _, e = tx.Exec(ctx, "UPDATE challenges SET status='consumed' WHERE attempt_id=? AND status IN ('active','busy')", id); e != nil {
			return e
		}
		return s.emit(ctx, tx, l.UserID, l.AccountID, taskID(l), id, "booking.failed", map[string]any{"booking_attempt_id": id, "error_code": safe.Code})
	})
	if e != nil {
		return e
	}
	if l.Kind == "tasks" {
		if safe.Code == "CAPTCHA_BUDGET_EXHAUSTED" {
			safe.Kind = "captcha"
		}
		return s.retryOrFailTask(ctx, l, safe)
	}
	return nil
}

func (s *Service) reconcileAttempt(ctx context.Context, l sqlite.Lease, id string) error {
	s.Metrics.Add("booking_reconciliation_checks_total", 1)
	ledger, e := s.DB.Ledger(ctx, id)
	if e != nil {
		return e
	}
	var snap ledgerSnapshot
	if e = json.Unmarshal(ledger.Snapshot, &snap); e != nil {
		return e
	}
	snap.Actual.StartValue = snap.Data.StartValue
	snap.Actual.EndValue = snap.Data.EndValue
	account, session, e := s.executionSession(ctx, l, l.Kind == "tasks")
	if e != nil {
		return s.parkReconciliation(ctx, l, id, e)
	}
	values, e := s.readRecentReservations(ctx, session)
	if e != nil {
		return s.parkReconciliation(ctx, l, id, e)
	}
	for _, v := range values {
		if !matchReservation(snap.Actual, v, snap.Data) {
			continue
		}
		return s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
			if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
				return e
			}
			attemptRecord, e := tx.Get(ctx, "booking_attempts", id, l.UserID)
			if e != nil {
				return e
			}
			a, _, e := decodeAttempt(attemptRecord)
			if e != nil {
				return e
			}
			if v.SeatID == "" {
				v.SeatID = snap.Actual.SeatID
			}
			if v.RoomID == "" {
				v.RoomID = snap.Actual.RoomID
			}
			if v.BuildingID == "" {
				v.BuildingID = snap.Actual.BuildingID
			}
			reservation, e := s.upsertReservation(ctx, tx, l.UserID, account, v)
			if e != nil {
				return e
			}
			if attemptRecord.Status == "submitting" {
				attemptRecord.Status = "reconciling"
			}
			if e = domain.Transition(attemptRecord.Kind, attemptRecord.Status, "succeeded"); e != nil {
				return e
			}
			a.Status = "succeeded"
			a.ReservationID = &reservation.ID
			a.LastError = nil
			attemptRecord.Status = "succeeded"
			attemptRecord.NextAt = nil
			attemptRecord.Set(a)
			if e = tx.Update(ctx, &attemptRecord, s.clock()); e != nil {
				return e
			}
			if e = tx.FinishLedger(ctx, id, "succeeded", s.clock()); e != nil {
				return e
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
				if r.Status == "submitting" {
					r.Status = "reconciling"
				}
				if e = domain.Transition("tasks", r.Status, "succeeded"); e != nil {
					return e
				}
				t.Status = "succeeded"
				t.ReservationID = &reservation.ID
				t.LastError = nil
				if t.CancelRequested {
					t.ResultMessage = "取消请求到达时学校已收到预约，现已核验成功"
				}
				r.Status = "succeeded"
				r.NextAt = nil
				r.Set(t)
				if e = tx.Update(ctx, &r, s.clock()); e != nil {
					return e
				}
				if e = s.emit(ctx, tx, l.UserID, l.AccountID, l.ID, l.ID, "task.succeeded", map[string]any{"task_id": l.ID, "reservation_id": reservation.ID, "cancel_requested": t.CancelRequested}); e != nil {
					return e
				}
			}
			return s.emit(ctx, tx, l.UserID, l.AccountID, taskID(l), id, "booking.succeeded", map[string]any{"booking_attempt_id": id, "reservation_id": reservation.ID})
		})
	}
	return s.parkReconciliation(ctx, l, id, domain.Uncertain())
}
func (s *Service) parkReconciliation(ctx context.Context, l sqlite.Lease, id string, cause error) error {
	return s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		r, e := tx.Get(ctx, "booking_attempts", id, l.UserID)
		if e != nil {
			return e
		}
		a, data, e := decodeAttempt(r)
		if e != nil {
			return e
		}
		if r.Status == "submitting" {
			if e = domain.Transition(r.Kind, r.Status, "reconciling"); e != nil {
				return e
			}
			r.Status = "reconciling"
		}
		if r.Status != "reconciling" {
			return domain.Conflict("核验资源状态已变化")
		}
		a.Status = "reconciling"
		a.LastError = domain.SafeError(cause)
		a.LastError.Retryable = false
		data.ReconcileCount++
		delay := min(time.Minute, s.Config.ReconcileInterval*time.Duration(1<<min(data.ReconcileCount-1, 4)))
		next := s.clock().Add(delay)
		r.NextAt = &next
		r.Private = marshal(data)
		r.Set(a)
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return e
		}
		if e = tx.FinishLedger(ctx, id, "reconciling", s.clock()); e != nil {
			return e
		}
		if l.Kind == "tasks" {
			r, e := tx.Get(ctx, "tasks", l.ID, l.UserID)
			if e != nil {
				return e
			}
			var task domain.Task
			if e = r.Decode(&task); e != nil {
				return e
			}
			if r.Status == "submitting" {
				r.Status = "reconciling"
			}
			task.Status = "reconciling"
			task.LastError = a.LastError
			r.Status = "reconciling"
			r.NextAt = &next
			r.Set(task)
			return tx.Update(ctx, &r, s.clock())
		}
		return nil
	})
}
