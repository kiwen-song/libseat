package sqlite

import (
	"context"
	"database/sql"
	"errors"
	"time"

	"libseat/backend/internal/domain"
)

type Lease struct {
	Kind, ID, UserID, AccountID, Owner string
	Fence, AccountFence                int64
}

// ReserveAccount persists a holder even while waiting for manual CAPTCHA input.
// A different resource cannot steal an expired holder and bypass recovery.
func (t *Tx) ReserveAccount(ctx context.Context, account, kind, id string) error {
	var holder string
	e := t.Row(ctx, "SELECT holder_id FROM account_execution_leases WHERE account_id=?", account).Scan(&holder)
	if e == nil {
		if holder == id {
			return nil
		}
		return domain.Busy()
	}
	if !errors.Is(e, sql.ErrNoRows) {
		return e
	}
	_, e = t.Exec(ctx, "INSERT INTO account_execution_leases(account_id,holder_kind,holder_id,owner,lease_until,generation,uncertain) VALUES(?,?,?,'',0,0,0)", account, kind, id)
	return e
}
func (s *Store) AccountBusy(ctx context.Context, account string) (bool, error) {
	var n int
	e := s.Row(ctx, "SELECT count(*) FROM account_execution_leases WHERE account_id=?", account).Scan(&n)
	return n > 0, e
}

func (s *Store) Claim(ctx context.Context, kind, id, owner string, now time.Time, ttl time.Duration) (Lease, error) {
	var l Lease
	e := s.Transaction(ctx, func(t *Tx) error {
		r, e := t.Get(ctx, kind, id, "")
		if e != nil {
			return e
		}
		if domain.Terminal(r.Status) || r.Status == "paused" || r.LeaseUntil > now.UnixMilli() {
			return domain.Conflict("资源尚未允许领取")
		}
		if e = t.ReserveAccount(ctx, r.AccountID, kind, id); e != nil {
			return e
		}
		var holder, activeOwner string
		var until, generation int64
		if e = t.Row(ctx, "SELECT holder_id,owner,lease_until,generation FROM account_execution_leases WHERE account_id=?", r.AccountID).Scan(&holder, &activeOwner, &until, &generation); e != nil {
			return e
		}
		if holder != id || (until > now.UnixMilli() && activeOwner != owner) {
			return domain.Busy()
		}
		l = Lease{kind, id, r.UserID, r.AccountID, owner, r.Fence + 1, generation + 1}
		if _, e = t.Exec(ctx, "UPDATE "+table(kind)+" SET lease_owner=?,lease_until=?,fence=? WHERE id=? AND fence=?", owner, now.Add(ttl).UnixMilli(), l.Fence, id, r.Fence); e != nil {
			return e
		}
		_, e = t.Exec(ctx, "UPDATE account_execution_leases SET owner=?,lease_until=?,generation=? WHERE account_id=? AND holder_id=?", owner, now.Add(ttl).UnixMilli(), l.AccountFence, r.AccountID, id)
		return e
	})
	return l, e
}
func (t *Tx) CheckLease(ctx context.Context, l Lease, now time.Time) error {
	var n int
	e := t.Row(ctx, "SELECT count(*) FROM "+table(l.Kind)+" r JOIN account_execution_leases a ON a.account_id=r.account_id WHERE r.id=? AND r.lease_owner=? AND r.fence=? AND r.lease_until>? AND a.holder_id=? AND a.owner=? AND a.generation=? AND a.lease_until>? AND r.status NOT IN ('paused','succeeded','failed','cancelled','expired')",
		l.ID, l.Owner, l.Fence, now.UnixMilli(), l.ID, l.Owner, l.AccountFence, now.UnixMilli()).Scan(&n)
	if e != nil {
		return e
	}
	if n != 1 {
		return domain.Err(409, "LEASE_LOST", "执行租约已变化，旧执行器停止")
	}
	return nil
}
func (s *Store) Renew(ctx context.Context, l Lease, now time.Time, ttl time.Duration) error {
	return s.Transaction(ctx, func(t *Tx) error {
		if e := t.CheckLease(ctx, l, now); e != nil {
			return e
		}
		if _, e := t.Exec(ctx, "UPDATE "+table(l.Kind)+" SET lease_until=? WHERE id=? AND fence=?", now.Add(ttl).UnixMilli(), l.ID, l.Fence); e != nil {
			return e
		}
		_, e := t.Exec(ctx, "UPDATE account_execution_leases SET lease_until=? WHERE account_id=? AND holder_id=? AND generation=?", now.Add(ttl).UnixMilli(), l.AccountID, l.ID, l.AccountFence)
		return e
	})
}
func (s *Store) Yield(ctx context.Context, l Lease, release bool) error {
	return s.Transaction(ctx, func(t *Tx) error {
		result, e := t.Exec(ctx, "UPDATE "+table(l.Kind)+" SET lease_owner='',lease_until=0 WHERE id=? AND fence=? AND lease_owner=?", l.ID, l.Fence, l.Owner)
		if e != nil {
			return e
		}
		changed, e := result.RowsAffected()
		if e != nil {
			return e
		}
		if changed != 1 {
			return domain.Err(409, "LEASE_LOST", "执行租约已变化，旧执行器不能释放账号锁")
		}
		if release {
			_, e = t.Exec(ctx, "DELETE FROM account_execution_leases WHERE account_id=? AND holder_id=? AND generation=? AND owner=? AND uncertain=0 AND NOT EXISTS(SELECT 1 FROM school_operations WHERE account_id=? AND status IN ('submitting','reconciling'))", l.AccountID, l.ID, l.AccountFence, l.Owner, l.AccountID)
			return e
		}
		_, e = t.Exec(ctx, "UPDATE account_execution_leases SET owner='',lease_until=0 WHERE account_id=? AND holder_id=? AND generation=? AND owner=?", l.AccountID, l.ID, l.AccountFence, l.Owner)
		return e
	})
}
func (t *Tx) ReleaseAccount(ctx context.Context, account, holder string) error {
	// An unresolved ledger protects the account even if an API command races.
	_, e := t.Exec(ctx, "DELETE FROM account_execution_leases WHERE account_id=? AND holder_id=? AND uncertain=0 AND NOT EXISTS(SELECT 1 FROM school_operations WHERE account_id=? AND status IN ('submitting','reconciling'))", account, holder, account)
	return e
}
func (s *Store) TakeAccount(ctx context.Context, account, holder, owner string, now time.Time, ttl time.Duration) error {
	return s.Transaction(ctx, func(t *Tx) error {
		if e := t.ReserveAccount(ctx, account, "session", holder); e != nil {
			return e
		}
		_, e := t.Exec(ctx, "UPDATE account_execution_leases SET owner=?,lease_until=?,generation=generation+1 WHERE account_id=? AND holder_id=?", owner, now.Add(ttl).UnixMilli(), account, holder)
		return e
	})
}
func (s *Store) ReleaseAccount(ctx context.Context, account, holder string) error {
	return s.Transaction(ctx, func(t *Tx) error { return t.ReleaseAccount(ctx, account, holder) })
}

type Ledger struct {
	ID, UserID, AccountID, ResourceKind, ResourceID, HolderID, Status string
	AccountGeneration, Fence                                          int64
	Snapshot                                                          []byte
	CreatedAt                                                         time.Time
}

func (t *Tx) StartLedger(ctx context.Context, l Lease, v Ledger, now time.Time) error {
	if e := t.CheckLease(ctx, l, now); e != nil {
		return e
	}
	_, e := t.Exec(ctx, "INSERT INTO school_operations(id,user_id,account_id,resource_kind,resource_id,holder_id,account_generation,fence,status,request_snapshot,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
		v.ID, v.UserID, v.AccountID, v.ResourceKind, v.ResourceID, l.ID, v.AccountGeneration, l.Fence, "submitting", string(v.Snapshot), now.UnixMilli(), now.UnixMilli())
	if e != nil {
		return e
	}
	_, e = t.Exec(ctx, "UPDATE account_execution_leases SET uncertain=1 WHERE account_id=? AND holder_id=? AND generation=?", l.AccountID, l.ID, l.AccountFence)
	return e
}
func (s *Store) Ledger(ctx context.Context, resource string) (Ledger, error) {
	var l Ledger
	var created int64
	e := s.Row(ctx, "SELECT id,user_id,account_id,resource_kind,resource_id,holder_id,status,account_generation,fence,request_snapshot,created_at FROM school_operations WHERE resource_id=?", resource).Scan(&l.ID, &l.UserID, &l.AccountID, &l.ResourceKind, &l.ResourceID, &l.HolderID, &l.Status, &l.AccountGeneration, &l.Fence, &l.Snapshot, &created)
	if errors.Is(e, sql.ErrNoRows) {
		return l, domain.NotFound()
	}
	l.CreatedAt = time.UnixMilli(created).UTC()
	return l, e
}
func (t *Tx) FinishLedger(ctx context.Context, resource, status string, now time.Time) error {
	if status != "succeeded" && status != "failed" && status != "reconciling" {
		return domain.Conflict("非法操作记录状态")
	}
	var account, holder string
	if e := t.Row(ctx, "SELECT account_id,holder_id FROM school_operations WHERE resource_id=?", resource).Scan(&account, &holder); e != nil {
		return e
	}
	if _, e := t.Exec(ctx, "UPDATE school_operations SET status=?,updated_at=? WHERE resource_id=?", status, now.UnixMilli(), resource); e != nil {
		return e
	}
	if status == "reconciling" {
		return nil
	}
	_, e := t.Exec(ctx, "UPDATE account_execution_leases SET uncertain=0 WHERE account_id=? AND holder_id=? AND NOT EXISTS(SELECT 1 FROM school_operations WHERE account_id=? AND status IN ('submitting','reconciling'))", account, holder, account)
	return e
}
