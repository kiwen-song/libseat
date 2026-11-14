package service

import (
	"context"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
)

func (s *Service) Maintain(ctx context.Context) error {
	now := s.clock()
	if e := s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		rows, e := tx.Rows(ctx, "SELECT a.id FROM booking_attempts a LEFT JOIN challenges c ON c.id=json_extract(a.data,'$.challenge_id') WHERE a.status='awaiting_challenge' AND a.lease_until<=? AND (a.deadline_at<=? OR c.expires_at<=?) LIMIT 100", now.UnixMilli(), now.UnixMilli(), now.UnixMilli())
		if e != nil {
			return e
		}
		ids := []string{}
		for rows.Next() {
			var id string
			if e = rows.Scan(&id); e != nil {
				rows.Close()
				return e
			}
			ids = append(ids, id)
		}
		e = rows.Err()
		rows.Close()
		if e != nil {
			return e
		}
		for _, id := range ids {
			r, e := tx.Get(ctx, "booking_attempts", id, "")
			if e != nil {
				return e
			}
			a, _, e := decodeAttempt(r)
			if e != nil {
				return e
			}
			if a.TaskID != nil {
				continue
			}
			if e = domain.Transition(r.Kind, r.Status, "expired"); e != nil {
				return e
			}
			a.Status = "expired"
			a.LastError = domain.Err(410, "CHALLENGE_EXPIRED", "人工验证窗口已过期")
			r.Status = "expired"
			r.NextAt = nil
			r.Set(a)
			if e = tx.Update(ctx, &r, now); e != nil {
				return e
			}
			if e = tx.ReleaseAccount(ctx, r.AccountID, id); e != nil {
				return e
			}
			if e = s.emit(ctx, tx, r.UserID, r.AccountID, "", id, "booking.expired", map[string]any{"booking_attempt_id": id}); e != nil {
				return e
			}
		}
		if _, e = tx.Exec(ctx, "UPDATE challenges SET status='expired' WHERE expires_at<=? AND status IN ('active','busy')", now.UnixMilli()); e != nil {
			return e
		}
		rows, e = tx.Rows(ctx, `SELECT id FROM tasks WHERE status='paused' AND deadline_at<=? AND lease_until<=?
 AND NOT EXISTS(SELECT 1 FROM school_operations o WHERE o.account_id=tasks.account_id AND o.status IN ('submitting','reconciling')) LIMIT 100`, now.UnixMilli(), now.UnixMilli())
		if e != nil {
			return e
		}
		ids = nil
		for rows.Next() {
			var id string
			if e = rows.Scan(&id); e != nil {
				rows.Close()
				return e
			}
			ids = append(ids, id)
		}
		e = rows.Err()
		rows.Close()
		if e != nil {
			return e
		}
		for _, id := range ids {
			r, e := tx.Get(ctx, "tasks", id, "")
			if e != nil {
				return e
			}
			var task domain.Task
			if e = r.Decode(&task); e != nil {
				return e
			}
			if e = domain.Transition("tasks", r.Status, "expired"); e != nil {
				return e
			}
			task.Status = "expired"
			task.LastError = domain.Err(410, "TASK_EXPIRED", "暂停期间任务窗口已结束")
			r.Status, r.NextAt = "expired", nil
			if e = r.Set(task); e != nil {
				return e
			}
			if e = s.abandonTaskAttempt(ctx, tx, task, r); e != nil {
				return e
			}
			if e = tx.Update(ctx, &r, now); e != nil {
				return e
			}
			if e = tx.ReleaseAccount(ctx, r.AccountID, id); e != nil {
				return e
			}
			if e = s.emit(ctx, tx, r.UserID, r.AccountID, id, id, "task.expired", map[string]any{"task_id": id}); e != nil {
				return e
			}
		}
		if _, e = tx.Exec(ctx, "DELETE FROM account_execution_leases WHERE holder_kind='session' AND lease_until<=? AND uncertain=0 AND NOT EXISTS(SELECT 1 FROM school_operations o WHERE o.account_id=account_execution_leases.account_id AND o.status IN ('submitting','reconciling'))", now.UnixMilli()); e != nil {
			return e
		}
		interrupted := marshal(map[string]any{"error": domain.Err(409, "COMMAND_INTERRUPTED", "服务在账号命令完成前重启；请读取账号状态，必要时用新幂等键重新认证")})
		if _, e = tx.Exec(ctx, "UPDATE idempotency_records SET state='complete',response_status=409,response=?,completed_at=? WHERE state='pending' AND created_at<?", string(interrupted), now.UnixMilli(), now.Add(-s.Config.LeaseTTL).UnixMilli()); e != nil {
			return e
		}
		if _, e = tx.Exec(ctx, "DELETE FROM event_tickets WHERE expires_at<?", now.UnixMilli()); e != nil {
			return e
		}
		if _, e = tx.Exec(ctx, "UPDATE challenges SET data=json_set(data,'$.image','', '$.hint_image','') WHERE expires_at<? AND status IN ('consumed','expired')", now.Add(-time.Hour).UnixMilli()); e != nil {
			return e
		}
		_, e = tx.Exec(ctx, `DELETE FROM idempotency_records WHERE state='complete' AND completed_at<?
 AND NOT EXISTS(SELECT 1 FROM school_operations o WHERE o.resource_id=idempotency_records.resource_id AND o.status IN ('submitting','reconciling'))
 AND NOT EXISTS(SELECT 1 FROM tasks r WHERE r.id=idempotency_records.resource_id AND r.status NOT IN ('succeeded','failed','cancelled','expired'))
 AND NOT EXISTS(SELECT 1 FROM booking_attempts r WHERE r.id=idempotency_records.resource_id AND r.status NOT IN ('succeeded','failed','cancelled','expired'))
 AND NOT EXISTS(SELECT 1 FROM reservation_operations r WHERE r.id=idempotency_records.resource_id AND r.status NOT IN ('succeeded','failed'))`, now.Add(-s.Config.IdempotencyRetention).UnixMilli())
		return e
	}); e != nil {
		return e
	}
	return s.DB.PruneEvents(ctx, now.Add(-s.Config.EventRetention))
}
