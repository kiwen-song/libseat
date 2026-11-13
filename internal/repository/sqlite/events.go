package sqlite

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
)

func (t *Tx) Emit(ctx context.Context, e domain.Event, user string) error {
	if e.Data == nil {
		e.Data = map[string]any{}
	}
	b, err := json.Marshal(e.Data)
	if err != nil {
		return err
	}
	r, err := t.Exec(ctx, "INSERT INTO events(id,user_id,account_id,task_id,resource_id,type,data,occurred_at) VALUES(?,?,?,?,?,?,?,?)", e.EventID, user, e.AccountID, e.TaskID, e.ResourceID, e.Type, string(b), e.OccurredAt.UnixMilli())
	if err != nil {
		return err
	}
	seq, err := r.LastInsertId()
	if err != nil {
		return err
	}
	if _, err = t.Exec(ctx, "INSERT INTO event_positions(id,user_id,seq,occurred_at) VALUES(?,?,?,?)", e.EventID, user, seq, e.OccurredAt.UnixMilli()); err != nil {
		return err
	}
	_, err = t.Exec(ctx, "INSERT INTO outbox(event_id,state,next_at) VALUES(?,'queued',?)", e.EventID, e.OccurredAt.UnixMilli())
	return err
}

type EventQuery struct {
	Account, Task, Type string
	After, Before       int64
	Forward             bool
	Limit               int
}

func (s *Store) Events(ctx context.Context, user string, f EventQuery) ([]domain.Event, error) {
	q := "SELECT seq,id,type,occurred_at,account_id,task_id,resource_id,data FROM events WHERE user_id=?"
	args := []any{user}
	for _, p := range []struct{ col, val string }{{"account_id", f.Account}, {"task_id", f.Task}, {"type", f.Type}} {
		if p.val != "" {
			q += " AND " + p.col + "=?"
			args = append(args, p.val)
		}
	}
	if f.After > 0 {
		q += " AND seq>?"
		args = append(args, f.After)
	}
	if f.Before > 0 {
		q += " AND seq<?"
		args = append(args, f.Before)
	}
	if f.Forward {
		q += " ORDER BY seq ASC"
	} else {
		q += " ORDER BY seq DESC"
	}
	limit := f.Limit
	if limit <= 0 {
		limit = 20
	}
	q += " LIMIT ?"
	args = append(args, limit)
	rows, e := s.Rows(ctx, q, args...)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []domain.Event{}
	for rows.Next() {
		var v domain.Event
		var at int64
		var account, task sql.NullString
		var data []byte
		if e = rows.Scan(&v.Sequence, &v.EventID, &v.Type, &at, &account, &task, &v.ResourceID, &data); e != nil {
			return nil, e
		}
		v.OccurredAt = time.UnixMilli(at).UTC()
		if account.Valid {
			v.AccountID = &account.String
		}
		if task.Valid {
			v.TaskID = &task.String
		}
		if e = json.Unmarshal(data, &v.Data); e != nil {
			return nil, e
		}
		out = append(out, v)
	}
	return out, rows.Err()
}
func (s *Store) EventPosition(ctx context.Context, user, id string) (sequence int64, retained bool, err error) {
	var owner string
	err = s.Row(ctx, "SELECT user_id,seq FROM event_positions WHERE id=?", id).Scan(&owner, &sequence)
	if errors.Is(err, sql.ErrNoRows) || err == nil && owner != user {
		return 0, false, domain.NotFound()
	}
	if err != nil {
		return
	}
	var n int
	err = s.Row(ctx, "SELECT count(*) FROM events WHERE id=? AND user_id=?", id, user).Scan(&n)
	retained = n > 0
	return
}
func (s *Store) LatestEvent(ctx context.Context, user string) (int64, error) {
	var seq sql.NullInt64
	e := s.Row(ctx, "SELECT max(seq) FROM event_positions WHERE user_id=?", user).Scan(&seq)
	return seq.Int64, e
}

func (s *Store) EventTicket(ctx context.Context, p domain.Principal, token string, now time.Time) error {
	return s.Transaction(ctx, func(t *Tx) error {
		_, e := t.Exec(ctx, "INSERT INTO event_tickets(token_hash,user_id,session_id,expires_at) VALUES(?,?,?,?)", auth.Hash(token), p.UserID, p.SessionID, now.Add(time.Minute).UnixMilli())
		return e
	})
}
func (s *Store) ConsumeEventTicket(ctx context.Context, token string, now time.Time) (domain.Principal, error) {
	var p domain.Principal
	e := s.Transaction(ctx, func(t *Tx) error {
		err := t.Row(ctx, "SELECT e.user_id,e.session_id FROM event_tickets e JOIN app_sessions s ON s.id=e.session_id WHERE e.token_hash=? AND e.expires_at>? AND e.consumed_at IS NULL AND s.revoked_at IS NULL AND s.access_expires_at>?", auth.Hash(token), now.UnixMilli(), now.UnixMilli()).Scan(&p.UserID, &p.SessionID)
		if errors.Is(err, sql.ErrNoRows) {
			return domain.Err(401, "UNAUTHENTICATED", "事件票据无效或已使用")
		}
		if err != nil {
			return err
		}
		_, err = t.Exec(ctx, "UPDATE event_tickets SET consumed_at=? WHERE token_hash=? AND consumed_at IS NULL", now.UnixMilli(), auth.Hash(token))
		return err
	})
	return p, e
}
func (s *Store) SessionActive(ctx context.Context, p domain.Principal, now time.Time) bool {
	var n int
	return s.Row(ctx, "SELECT count(*) FROM app_sessions WHERE id=? AND user_id=? AND revoked_at IS NULL AND access_expires_at>?", p.SessionID, p.UserID, now.UnixMilli()).Scan(&n) == nil && n == 1
}

func (s *Store) DeliverOutbox(ctx context.Context, now time.Time, limit int) (int, error) {
	count := 0
	e := s.Transaction(ctx, func(t *Tx) error {
		rows, e := t.Rows(ctx, "SELECT o.id,e.id,e.user_id,e.account_id,e.task_id,e.type,e.data,e.occurred_at FROM outbox o JOIN events e ON e.id=o.event_id WHERE o.state='queued' AND o.next_at<=? ORDER BY o.id LIMIT ?", now.UnixMilli(), limit)
		if e != nil {
			return e
		}
		type item struct {
			id                               int64
			event, user, account, task, kind string
			data                             []byte
			at                               int64
		}
		items := []item{}
		for rows.Next() {
			var v item
			var account, task sql.NullString
			if e = rows.Scan(&v.id, &v.event, &v.user, &account, &task, &v.kind, &v.data, &v.at); e != nil {
				rows.Close()
				return e
			}
			v.account = account.String
			v.task = task.String
			items = append(items, v)
		}
		e = rows.Err()
		rows.Close()
		if e != nil {
			return e
		}
		for _, v := range items {
			pref, e := t.Get(ctx, "notification_preferences", v.user, v.user)
			if e != nil {
				return e
			}
			var p domain.NotificationPreferences
			if e = pref.Decode(&p); e != nil {
				return e
			}
			subscribed := len(p.EventTypes) == 0
			for _, kind := range p.EventTypes {
				if kind == v.kind {
					subscribed = true
				}
			}
			if subscribed {
				var payload map[string]any
				if e = json.Unmarshal(v.data, &payload); e != nil {
					return e
				}
				n := domain.Notification{ID: auth.ID("ntf_"), EventID: v.event, Type: v.kind, Title: notificationTitle(v.kind), Data: payload, CreatedAt: time.UnixMilli(v.at).UTC()}
				r := NewRecord("notifications", n.ID, v.user, v.account, "unread", n, now)
				r.CreatedAt = n.CreatedAt
				r.TaskID = v.task
				r.UpstreamID = v.event
				if e = t.Insert(ctx, &r); e != nil && !IsConstraint(e) {
					return e
				}
			}
			if _, e = t.Exec(ctx, "UPDATE outbox SET state='delivered',attempts=attempts+1,delivered_at=? WHERE id=?", now.UnixMilli(), v.id); e != nil {
				return e
			}
			count++
		}
		return nil
	})
	return count, e
}
func notificationTitle(kind string) string {
	switch kind {
	case "task.succeeded", "booking.succeeded":
		return "预约已确认"
	case "task.failed", "booking.failed":
		return "预约未完成"
	case "booking.challenge_required":
		return "预约需要人工验证"
	case "booking.result_uncertain":
		return "预约结果待核验"
	case "provider.session_expired":
		return "学校会话已过期"
	case "task.expired":
		return "预约任务窗口已结束"
	case "reservation.updated":
		return "预约状态已更新"
	default:
		return "预约进度已更新"
	}
}
func (s *Store) PruneEvents(ctx context.Context, before time.Time) error {
	return s.Transaction(ctx, func(t *Tx) error {
		if _, e := t.Exec(ctx, "DELETE FROM outbox WHERE state='delivered' AND event_id IN (SELECT id FROM events WHERE occurred_at<? LIMIT 1000)", before.UnixMilli()); e != nil {
			return e
		}
		_, e := t.Exec(ctx, "DELETE FROM events WHERE occurred_at<? AND NOT EXISTS(SELECT 1 FROM outbox WHERE outbox.event_id=events.id) AND id IN (SELECT id FROM events WHERE occurred_at<? LIMIT 1000)", before.UnixMilli(), before.UnixMilli())
		return e
	})
}
