package service

import (
	"context"
	"encoding/json"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/provider"
	"libseat/backend/internal/repository/sqlite"
)

func (s *Service) executeOperation(ctx context.Context, l sqlite.Lease) error {
	if ledger, e := s.DB.Ledger(ctx, l.ID); e == nil && (ledger.Status == "submitting" || ledger.Status == "reconciling") {
		return s.reconcileOperation(ctx, l)
	} else if e != nil && !isNotFound(e) {
		return e
	}
	r, e := s.DB.Get(ctx, "reservation_operations", l.ID, l.UserID)
	if e != nil {
		return e
	}
	var op domain.ReservationOperation
	if e = r.Decode(&op); e != nil {
		return e
	}
	if domain.Terminal(r.Status) {
		return nil
	}
	account, session, e := s.executionSession(ctx, l, false)
	if e != nil {
		return s.rejectOperation(ctx, l, e, false)
	}
	reservationRecord, e := s.DB.Get(ctx, "reservations", op.ReservationID, l.UserID)
	if e != nil {
		return s.rejectOperation(ctx, l, e, false)
	}
	var reservation domain.Reservation
	if e = reservationRecord.Decode(&reservation); e != nil {
		return e
	}
	values, e := s.readRecentReservations(ctx, session)
	if e != nil {
		return s.rejectOperation(ctx, l, e, false)
	}
	var fresh *domain.Reservation
	for _, v := range values {
		if v.UpstreamReservationID == reservation.UpstreamReservationID {
			fresh = ptr(v)
			break
		}
	}
	if fresh == nil || !contains(fresh.AllowedActions, op.Action) {
		return s.rejectOperation(ctx, l, domain.Conflict("学校当前预约状态不允许该操作"), false)
	}
	e = s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		current, e := tx.Get(ctx, "reservation_operations", l.ID, l.UserID)
		if e != nil {
			return e
		}
		if current.Status != "queued" {
			return domain.Conflict("此操作已开始，不能再次发送")
		}
		a, e := tx.Account(ctx, l.AccountID, l.UserID)
		if e != nil {
			return e
		}
		if a.Deleted || a.Generation != account.Generation {
			return domain.Conflict("学校会话已变化")
		}
		if _, e = s.upsertReservation(ctx, tx, l.UserID, account, *fresh); e != nil {
			return e
		}
		if e = domain.Transition(current.Kind, current.Status, "running"); e != nil {
			return e
		}
		current.Status = "running"
		if e = tx.Update(ctx, &current, s.clock()); e != nil {
			return e
		}
		ledger := sqlite.Ledger{ID: auth.ID("led_"), UserID: l.UserID, AccountID: l.AccountID, ResourceKind: l.Kind, ResourceID: l.ID, AccountGeneration: session.Generation, Snapshot: marshal(ledgerSnapshot{UpstreamReservationID: reservation.UpstreamReservationID, Action: op.Action})}
		return tx.StartLedger(ctx, l, ledger, s.clock())
	})
	if e != nil {
		return e
	}
	// GET is a school protocol detail; the Go API exposes only POST and the
	// provider uses a transport that never retries these side effects.
	sendCtx := provider.WithBeforeSend(ctx, func(callCtx context.Context) error {
		return s.DB.Transaction(callCtx, func(tx *sqlite.Tx) error { return tx.CheckLease(callCtx, l, s.clock()) })
	})
	e = s.Provider.Action(sendCtx, session, reservation.UpstreamReservationID, op.Action)
	if e != nil && domain.SafeError(e).Rejected {
		return s.rejectOperation(ctx, l, e, true)
	}
	uncertain := e != nil
	e = s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		r, e := tx.Get(ctx, l.Kind, l.ID, l.UserID)
		if e != nil {
			return e
		}
		if e = domain.Transition(l.Kind, r.Status, "reconciling"); e != nil {
			return e
		}
		r.Status = "reconciling"
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return e
		}
		if e = tx.FinishLedger(ctx, l.ID, "reconciling", s.clock()); e != nil {
			return e
		}
		kind := "reservation.operation_confirming"
		if uncertain {
			kind = "reservation.operation_uncertain"
		}
		return s.emit(ctx, tx, l.UserID, l.AccountID, "", l.ID, kind, map[string]any{"operation_id": l.ID, "reservation_id": op.ReservationID})
	})
	if e != nil {
		return e
	}
	return s.reconcileOperation(ctx, l)
}
func (s *Service) rejectOperation(ctx context.Context, l sqlite.Lease, cause error, ledgerRejected bool) error {
	return s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		r, e := tx.Get(ctx, l.Kind, l.ID, l.UserID)
		if e != nil {
			return e
		}
		if domain.Terminal(r.Status) {
			return nil
		}
		if r.Status != "queued" && !ledgerRejected {
			return domain.Uncertain()
		}
		if e = domain.Transition(l.Kind, r.Status, "failed"); e != nil {
			return e
		}
		var op domain.ReservationOperation
		if e = r.Decode(&op); e != nil {
			return e
		}
		op.Status = "failed"
		op.LastError = domain.SafeError(cause)
		r.Status = "failed"
		r.NextAt = nil
		r.Set(op)
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return e
		}
		if ledgerRejected {
			if e = tx.FinishLedger(ctx, l.ID, "failed", s.clock()); e != nil {
				return e
			}
		}
		return s.emit(ctx, tx, l.UserID, l.AccountID, "", l.ID, "reservation.operation_failed", map[string]any{"operation_id": l.ID, "error_code": op.LastError.Code})
	})
}
func (s *Service) reconcileOperation(ctx context.Context, l sqlite.Lease) error {
	s.Metrics.Add("action_reconciliation_checks_total", 1)
	ledger, e := s.DB.Ledger(ctx, l.ID)
	if e != nil {
		return e
	}
	var snapshot ledgerSnapshot
	if e = json.Unmarshal(ledger.Snapshot, &snapshot); e != nil {
		return e
	}
	account, session, e := s.executionSession(ctx, l, false)
	if e != nil {
		return s.parkOperation(ctx, l, e)
	}
	values, e := s.readRecentReservations(ctx, session)
	if e != nil {
		return s.parkOperation(ctx, l, e)
	}
	for _, v := range values {
		if v.UpstreamReservationID != snapshot.UpstreamReservationID || v.Status != expectedActionStatus(snapshot.Action) {
			continue
		}
		return s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
			if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
				return e
			}
			if _, e := s.upsertReservation(ctx, tx, l.UserID, account, v); e != nil {
				return e
			}
			r, e := tx.Get(ctx, l.Kind, l.ID, l.UserID)
			if e != nil {
				return e
			}
			var op domain.ReservationOperation
			if e = r.Decode(&op); e != nil {
				return e
			}
			if r.Status == "running" {
				r.Status = "reconciling"
			}
			if e = domain.Transition(l.Kind, r.Status, "succeeded"); e != nil {
				return e
			}
			op.Status = "succeeded"
			op.LastError = nil
			op.Result = "学校预约状态已核验"
			r.Status = "succeeded"
			r.NextAt = nil
			r.Set(op)
			if e = tx.Update(ctx, &r, s.clock()); e != nil {
				return e
			}
			if e = tx.FinishLedger(ctx, l.ID, "succeeded", s.clock()); e != nil {
				return e
			}
			return s.emit(ctx, tx, l.UserID, l.AccountID, "", l.ID, "reservation.operation_succeeded", map[string]any{"operation_id": l.ID, "reservation_id": op.ReservationID, "action": op.Action})
		})
	}
	return s.parkOperation(ctx, l, domain.Uncertain())
}
func (s *Service) parkOperation(ctx context.Context, l sqlite.Lease, cause error) error {
	return s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.CheckLease(ctx, l, s.clock()); e != nil {
			return e
		}
		r, e := tx.Get(ctx, l.Kind, l.ID, l.UserID)
		if e != nil {
			return e
		}
		if r.Status == "running" {
			if e = domain.Transition(l.Kind, r.Status, "reconciling"); e != nil {
				return e
			}
			r.Status = "reconciling"
		}
		if r.Status != "reconciling" {
			return domain.Conflict("操作核验状态已变化")
		}
		var op domain.ReservationOperation
		var data executionData
		if e = r.Decode(&op); e != nil {
			return e
		}
		if e = json.Unmarshal(r.Private, &data); e != nil {
			return e
		}
		data.ReconcileCount++
		delay := min(time.Minute, s.Config.ReconcileInterval*time.Duration(1<<min(data.ReconcileCount-1, 4)))
		next := s.clock().Add(delay)
		op.Status = "reconciling"
		op.LastError = domain.SafeError(cause)
		op.LastError.Retryable = false
		r.Status = "reconciling"
		r.NextAt = &next
		r.Private = marshal(data)
		r.Set(op)
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return e
		}
		return tx.FinishLedger(ctx, l.ID, "reconciling", s.clock())
	})
}
