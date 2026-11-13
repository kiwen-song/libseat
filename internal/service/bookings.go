package service

import (
	"context"
	"encoding/json"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/captcha"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/planner"
	"libseat/backend/internal/repository/sqlite"
)

type executionData struct {
	StartValue       string         `json:"start_value,omitempty"`
	EndValue         string         `json:"end_value,omitempty"`
	Clicks           []domain.Click `json:"clicks,omitempty"`
	ChallengeID      string         `json:"challenge_id,omitempty"`
	ChallengeVersion int64          `json:"challenge_version,omitempty"`
	CheckingStarted  bool           `json:"checking_started,omitempty"`
	BaselineIDs      []string       `json:"baseline_ids,omitempty"`
	SubmittedAt      *time.Time     `json:"submitted_at,omitempty"`
	ReconcileCount   int            `json:"reconcile_count,omitempty"`
}

func decodePlan(r sqlite.Record) (domain.Plan, error) {
	var p domain.Plan
	if e := r.Decode(&p); e != nil {
		return p, e
	}
	var v executionData
	if e := json.Unmarshal(r.Private, &v); e != nil {
		return p, e
	}
	p.Actual.StartValue = v.StartValue
	p.Actual.EndValue = v.EndValue
	return p, nil
}
func decodeAttempt(r sqlite.Record) (domain.BookingAttempt, executionData, error) {
	var a domain.BookingAttempt
	var v executionData
	if e := r.Decode(&a); e != nil {
		return a, v, e
	}
	if e := json.Unmarshal(r.Private, &v); e != nil {
		return a, v, e
	}
	a.PlanSnapshot.Actual.StartValue = v.StartValue
	a.PlanSnapshot.Actual.EndValue = v.EndValue
	return a, v, nil
}
func (s *Service) CreatePlan(ctx context.Context, user string, in domain.Arrangement) (domain.Plan, error) {
	if e := domain.ValidateArrangement(&in, s.clock(), false); e != nil {
		return domain.Plan{}, e
	}
	account, e := s.account(ctx, user, in.ProviderAccountID, false)
	if e != nil {
		return domain.Plan{}, e
	}
	if busy, e := s.DB.AccountBusy(ctx, account.ID); e != nil {
		return domain.Plan{}, e
	} else if busy {
		return domain.Plan{}, domain.Busy()
	}
	session, e := s.schoolSession(ctx, account)
	if e != nil {
		return domain.Plan{}, e
	}
	p, e := (&planner.Planner{Provider: s.Provider, Now: s.Now}).Plan(ctx, session, in)
	if e != nil {
		return p, e
	}
	p.ID = auth.ID("pln_")
	e = s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		a, e := t.Account(ctx, account.ID, user)
		if e != nil {
			return e
		}
		if a.Deleted || a.Generation != account.Generation {
			return domain.Conflict("学校会话已变化，请重新查询计划")
		}
		var n int
		if e = t.Row(ctx, "SELECT count(*) FROM account_execution_leases WHERE account_id=?", account.ID).Scan(&n); e != nil {
			return e
		}
		if n > 0 {
			return domain.Busy()
		}
		r := sqlite.NewRecord("booking_plans", p.ID, user, account.ID, "active", p, s.clock())
		r.Generation = account.Generation
		r.Private = marshal(executionData{StartValue: p.Actual.StartValue, EndValue: p.Actual.EndValue})
		return t.Insert(ctx, &r)
	})
	return p, e
}
func activePlanAttempt(ctx context.Context, t *sqlite.Tx, id string) error {
	var n int
	e := t.Row(ctx, "SELECT count(*) FROM booking_attempts WHERE parent_id=? AND status NOT IN ('succeeded','failed','cancelled','expired')", id).Scan(&n)
	if e != nil {
		return e
	}
	if n > 0 {
		return domain.Conflict("计划有尚未结束的预约尝试")
	}
	return nil
}
func (s *Service) RefreshPlan(ctx context.Context, user, id string, revision int64) (domain.Plan, error) {
	r, e := s.DB.Get(ctx, "booking_plans", id, user)
	if e != nil {
		return domain.Plan{}, e
	}
	if e = domain.Revision(r.Revision, revision); e != nil {
		return domain.Plan{}, e
	}
	if r.Status == "deleted" {
		return domain.Plan{}, domain.NotFound()
	}
	old, e := decodePlan(r)
	if e != nil {
		return old, e
	}
	e = s.DB.Transaction(ctx, func(t *sqlite.Tx) error { return activePlanAttempt(ctx, t, id) })
	if e != nil {
		return old, e
	}
	a, e := s.account(ctx, user, r.AccountID, false)
	if e != nil {
		return old, e
	}
	session, e := s.schoolSession(ctx, a)
	if e != nil {
		return old, e
	}
	p, e := (&planner.Planner{Provider: s.Provider, Now: s.Now}).Plan(ctx, session, old.ArrangementSnapshot)
	if e != nil {
		return old, e
	}
	p.ID = id
	e = s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		current, e := t.Get(ctx, "booking_plans", id, user)
		if e != nil {
			return e
		}
		if e = domain.Revision(current.Revision, revision); e != nil {
			return e
		}
		if e = activePlanAttempt(ctx, t, id); e != nil {
			return e
		}
		account, e := t.Account(ctx, a.ID, user)
		if e != nil {
			return e
		}
		if account.Generation != a.Generation || account.Deleted {
			return domain.Conflict("学校会话已变化")
		}
		p.Revision = current.Revision
		current.Set(p)
		current.Generation = a.Generation
		current.Private = marshal(executionData{StartValue: p.Actual.StartValue, EndValue: p.Actual.EndValue})
		if e = t.Update(ctx, &current, s.clock()); e != nil {
			return e
		}
		p.Revision = current.Revision
		return nil
	})
	return p, e
}
func (s *Service) DeletePlan(ctx context.Context, c sqlite.Command, id string) (any, error) {
	return s.mutate(ctx, c, 200, func(t *sqlite.Tx) (sqlite.Record, error) {
		r, e := t.Get(ctx, "booking_plans", id, c.User)
		if e != nil {
			return r, e
		}
		if r.Status == "deleted" {
			return r, nil
		}
		if e = activePlanAttempt(ctx, t, id); e != nil {
			return r, e
		}
		var p domain.Plan
		r.Decode(&p)
		p.Deleted = true
		r.Status = "deleted"
		r.Set(p)
		e = t.Update(ctx, &r, s.clock())
		return r, e
	})
}
func (s *Service) CreateAttempt(ctx context.Context, c sqlite.Command, in AttemptCreate) (any, error) {
	if !domain.ValidID(in.PlanID) || in.PlanRevision < 1 || len(in.ClientReference) > 128 {
		return nil, domain.Invalid("plan_id、plan_revision 或 client_reference 无效")
	}
	if in.VerificationMode != "auto" && in.VerificationMode != "manual" && in.VerificationMode != "none" {
		return nil, domain.Invalid("verification_mode 无效")
	}
	if in.VerificationMode == "auto" && !s.Solver.Available() {
		return nil, domain.Err(503, "OCR_UNAVAILABLE", "自动识别服务未配置")
	}
	return s.mutate(ctx, c, 202, func(t *sqlite.Tx) (sqlite.Record, error) {
		r, e := t.Get(ctx, "booking_plans", in.PlanID, c.User)
		if e != nil {
			return r, e
		}
		if e = domain.Revision(r.Revision, in.PlanRevision); e != nil {
			return r, e
		}
		p, e := decodePlan(r)
		if e != nil {
			return r, e
		}
		if r.Status == "deleted" || !s.clock().Before(p.ExpiresAt) {
			return r, domain.Err(410, "PLAN_EXPIRED", "计划已过期，请重新查询")
		}
		account, e := t.Account(ctx, r.AccountID, c.User)
		if e != nil {
			return r, e
		}
		if account.Deleted || account.Generation != r.Generation {
			return r, domain.Err(410, "PLAN_EXPIRED", "学校会话变化使计划失效")
		}
		if e = activePlanAttempt(ctx, t, r.ID); e != nil {
			return r, e
		}
		now := s.clock()
		a := domain.BookingAttempt{ID: auth.ID("bat_"), PlanID: r.ID, PlanRevision: r.Revision, PlanSnapshot: p, VerificationMode: in.VerificationMode, Status: "queued", ClientReference: in.ClientReference, CreatedAt: now, UpdatedAt: now}
		out := sqlite.NewRecord("booking_attempts", a.ID, c.User, r.AccountID, "queued", a, now)
		out.ParentID = r.ID
		out.Generation = r.Generation
		out.NextAt = &now
		out.DeadlineAt = &p.ExpiresAt
		out.Private = r.Private
		if e = t.ReserveAccount(ctx, r.AccountID, "booking_attempts", a.ID); e != nil {
			return out, e
		}
		if e = t.Insert(ctx, &out); e != nil {
			if sqlite.IsConstraint(e) {
				return out, domain.Conflict("计划已有预约尝试")
			}
			return out, e
		}
		return out, s.emit(ctx, t, c.User, r.AccountID, "", a.ID, "booking.created", map[string]any{"booking_attempt_id": a.ID})
	})
}
func (s *Service) CancelAttempt(ctx context.Context, c sqlite.Command, id string) (any, error) {
	return s.mutate(ctx, c, 200, func(t *sqlite.Tx) (sqlite.Record, error) {
		r, e := t.Get(ctx, "booking_attempts", id, c.User)
		if e != nil {
			return r, e
		}
		a, _, e := decodeAttempt(r)
		if e != nil {
			return r, e
		}
		if a.TaskID != nil {
			return r, domain.Conflict("由任务控制的尝试请通过任务取消接口操作")
		}
		if r.Status == "submitting" || r.Status == "reconciling" || r.Status == "succeeded" {
			return r, domain.Uncertain()
		}
		if domain.Terminal(r.Status) {
			return r, nil
		}
		if e = domain.Transition(r.Kind, r.Status, "cancelled"); e != nil {
			return r, e
		}
		r.Status = "cancelled"
		r.NextAt = nil
		a.Status = "cancelled"
		r.Set(a)
		if e = t.Update(ctx, &r, s.clock()); e != nil {
			return r, e
		}
		if _, e = t.Exec(ctx, "UPDATE challenges SET status='expired' WHERE attempt_id=? AND status IN ('active','busy')", id); e != nil {
			return r, e
		}
		if e = t.ReleaseAccount(ctx, r.AccountID, id); e != nil {
			return r, e
		}
		return r, s.emit(ctx, t, c.User, r.AccountID, "", id, "booking.cancelled", map[string]any{"booking_attempt_id": id})
	})
}

func (s *Service) makeBookingChallenge(ctx context.Context, a domain.ProviderAccount, session domain.SchoolSession, attempt domain.BookingAttempt, version int64) (sqlite.ChallengeRecord, error) {
	cap, e := s.Provider.BookingCaptcha(ctx, session)
	if e != nil {
		return sqlite.ChallengeRecord{}, e
	}
	_, w, h, e := captcha.ImageBytes(cap.Image)
	if e != nil {
		return sqlite.ChallengeRecord{}, domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校预约验证码图片无效")
	}
	if _, _, _, e = captcha.ImageBytes(cap.HintImage); e != nil {
		return sqlite.ChallengeRecord{}, domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校预约提示图无效")
	}
	now := s.clock()
	r := sqlite.ChallengeRecord{Provider: a.ProviderID, Identity: s.identity(a.ProviderID, a.Username), UserID: a.UserID, AccountID: a.ID, AttemptID: attempt.ID, Generation: a.Generation, PlanRevision: attempt.PlanRevision, Status: "active", ProofHash: auth.Hash(auth.Token()), Challenge: domain.Challenge{ID: auth.ID("chl_"), Version: version, Type: "booking", Image: cap.Image, HintImage: cap.HintImage, ImageWidth: w, ImageHeight: h, RequiredCount: cap.RequiredCount, ExpiresAt: now.Add(45 * time.Second), ServerTime: now}}
	if r.Challenge.RequiredCount < 1 || r.Challenge.RequiredCount > 3 {
		return r, domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校验证码目标数量无效")
	}
	r.Secret, e = s.sealChallenge(r, challengeSecret{Username: a.Username, Token: cap.Token})
	return r, e
}
func (s *Service) AttemptChallenge(ctx context.Context, user, id string) (domain.Challenge, error) {
	r, e := s.DB.Get(ctx, "booking_attempts", id, user)
	if e != nil {
		return domain.Challenge{}, e
	}
	a, _, e := decodeAttempt(r)
	if e != nil {
		return domain.Challenge{}, e
	}
	if a.Status != "awaiting_challenge" || a.ChallengeID == nil {
		return domain.Challenge{}, domain.Conflict("预约尝试当前不等待人工验证")
	}
	ch, e := s.DB.Challenge(ctx, *a.ChallengeID)
	if e != nil {
		return domain.Challenge{}, e
	}
	if ch.UserID != user || ch.AttemptID != id {
		return domain.Challenge{}, domain.NotFound()
	}
	if ch.Status != "active" {
		return domain.Challenge{}, domain.Conflict("验证码正在处理或已经使用")
	}
	if !s.clock().Before(ch.Challenge.ExpiresAt) {
		return domain.Challenge{}, domain.Err(410, "CHALLENGE_EXPIRED", "验证码本地预算已过期")
	}
	ch.Challenge.ServerTime = s.clock()
	return ch.Challenge, nil
}
func (s *Service) RefreshAttemptChallenge(ctx context.Context, user, id string, in ChallengeRefreshInput) (domain.Challenge, error) {
	if _, e := s.AttemptChallenge(ctx, user, id); e != nil {
		return domain.Challenge{}, e
	}
	lease, e := s.DB.Claim(ctx, "booking_attempts", id, auth.ID("http_"), s.clock(), s.Config.LeaseTTL)
	if e != nil {
		return domain.Challenge{}, e
	}
	defer func() { _ = s.DB.Yield(context.Background(), lease, false) }()
	r, e := s.DB.Get(ctx, "booking_attempts", id, user)
	if e != nil {
		return domain.Challenge{}, e
	}
	attempt, _, e := decodeAttempt(r)
	if e != nil {
		return domain.Challenge{}, e
	}
	if attempt.TaskID != nil {
		return domain.Challenge{}, domain.Conflict("自动任务不接受人工刷新")
	}
	if attempt.CaptchaRefreshes >= 5 {
		return domain.Challenge{}, domain.Conflict("本次人工尝试已达到换图预算")
	}
	old, e := s.DB.Challenge(ctx, *attempt.ChallengeID)
	if e != nil {
		return domain.Challenge{}, e
	}
	if in.ChallengeVersion != old.Challenge.Version {
		return domain.Challenge{}, domain.Conflict("验证码版本已变化")
	}
	e = s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		if e := t.CheckLease(ctx, lease, s.clock()); e != nil {
			return e
		}
		return t.ConsumeChallenge(ctx, old.Challenge.ID, in.ChallengeVersion, "busy", s.clock())
	})
	if e != nil {
		return domain.Challenge{}, e
	}
	account, e := s.account(ctx, user, r.AccountID, false)
	if e != nil {
		return domain.Challenge{}, e
	}
	session, e := s.schoolSession(ctx, account)
	if e != nil {
		return domain.Challenge{}, e
	}
	next, e := s.makeBookingChallenge(ctx, account, session, attempt, in.ChallengeVersion+1)
	if e != nil {
		s.restoreChallenge(old.Challenge.ID, in.ChallengeVersion)
		return domain.Challenge{}, e
	}
	e = s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		if e := t.CheckLease(ctx, lease, s.clock()); e != nil {
			return e
		}
		current, e := t.Get(ctx, "booking_attempts", id, user)
		if e != nil {
			return e
		}
		a, _, e := decodeAttempt(current)
		if e != nil {
			return e
		}
		if a.Status != "awaiting_challenge" || a.ChallengeID == nil || *a.ChallengeID != old.Challenge.ID {
			return domain.Conflict("预约状态已变化")
		}
		if account.Generation != current.Generation {
			return domain.Conflict("学校会话已变化")
		}
		if _, e = t.Exec(ctx, "UPDATE challenges SET status='consumed' WHERE id=? AND status='busy'", old.Challenge.ID); e != nil {
			return e
		}
		if e = t.InsertChallenge(ctx, next, s.clock()); e != nil {
			return e
		}
		a.ChallengeID = &next.Challenge.ID
		a.CaptchaRefreshes++
		current.Set(a)
		return t.Update(ctx, &current, s.clock())
	})
	return next.Challenge, e
}
func (s *Service) AnswerAttemptChallenge(ctx context.Context, c sqlite.Command, id string, in ChallengeAnswerInput) (any, error) {
	return s.mutate(ctx, c, 202, func(t *sqlite.Tx) (sqlite.Record, error) {
		r, e := t.Get(ctx, "booking_attempts", id, c.User)
		if e != nil {
			return r, e
		}
		a, data, e := decodeAttempt(r)
		if e != nil {
			return r, e
		}
		if a.Status != "awaiting_challenge" || a.VerificationMode != "manual" || a.ChallengeID == nil || *a.ChallengeID != in.ChallengeID {
			return r, domain.Conflict("此尝试不等待该验证码")
		}
		ch, e := t.Challenge(ctx, in.ChallengeID)
		if e != nil {
			return r, e
		}
		if ch.UserID != c.User || ch.AttemptID != id || ch.Generation != r.Generation || ch.PlanRevision != a.PlanRevision {
			return r, domain.NotFound()
		}
		if ch.Challenge.Version != in.ChallengeVersion {
			return r, domain.Conflict("验证码版本已变化")
		}
		if e = captcha.ValidateClicks(ch.Challenge, in.Clicks, s.clock()); e != nil {
			return r, e
		}
		if e = t.ConsumeChallenge(ctx, ch.Challenge.ID, in.ChallengeVersion, "busy", s.clock()); e != nil {
			return r, e
		}
		data.Clicks = in.Clicks
		data.ChallengeID = in.ChallengeID
		data.ChallengeVersion = in.ChallengeVersion
		data.CheckingStarted = false
		r.Private = marshal(data)
		a.Status = "verifying"
		r.Status = "verifying"
		now := s.clock()
		r.NextAt = &now
		r.Set(a)
		if e = t.Update(ctx, &r, now); e != nil {
			return r, e
		}
		return r, s.emit(ctx, t, c.User, r.AccountID, "", id, "booking.answer_received", map[string]any{"booking_attempt_id": id})
	})
}
