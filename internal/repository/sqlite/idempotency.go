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

type Command struct{ User, Method, Path, Key, Fingerprint string }
type Replay struct {
	Kind, ID string
	Status   int
	Response json.RawMessage
	Pending  bool
}

func (t *Tx) Replay(ctx context.Context, c Command) (*Replay, error) {
	if c.Key == "" {
		return nil, nil
	}
	var p Replay
	var fingerprint, state string
	var response []byte
	e := t.Row(ctx, "SELECT fingerprint,resource_kind,resource_id,state,response_status,response FROM idempotency_records WHERE user_id=? AND method=? AND path=? AND key=?", c.User, c.Method, c.Path, c.Key).Scan(&fingerprint, &p.Kind, &p.ID, &state, &p.Status, &response)
	if errors.Is(e, sql.ErrNoRows) {
		return nil, nil
	}
	if e != nil {
		return nil, e
	}
	p.Response = response
	if !auth.Equal(fingerprint, c.Fingerprint) {
		return nil, domain.Err(409, "IDEMPOTENCY_CONFLICT", "同一幂等键对应了不同参数")
	}
	p.Pending = state == "pending"
	if p.Pending {
		return nil, domain.Err(409, "COMMAND_IN_PROGRESS", "该幂等命令正在处理，请稍后用同一键查询重放")
	}
	return &p, nil
}
func (t *Tx) SaveReplay(ctx context.Context, c Command, p Replay, now time.Time) error {
	if c.Key == "" {
		return nil
	}
	state := "complete"
	var completed any = now.UnixMilli()
	if p.Pending {
		state = "pending"
		completed = nil
	}
	var response any
	if p.Response != nil {
		response = string(p.Response)
	}
	_, e := t.Exec(ctx, "INSERT INTO idempotency_records(user_id,method,path,key,fingerprint,resource_kind,resource_id,state,response_status,response,created_at,completed_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
		c.User, c.Method, c.Path, c.Key, c.Fingerprint, p.Kind, p.ID, state, p.Status, response, now.UnixMilli(), completed)
	return e
}
func (t *Tx) CompleteReplay(ctx context.Context, c Command, p Replay, now time.Time) error {
	if c.Key == "" {
		return nil
	}
	var response any
	if p.Response != nil {
		response = string(p.Response)
	}
	_, e := t.Exec(ctx, "UPDATE idempotency_records SET state='complete',resource_kind=?,resource_id=?,response_status=?,response=?,completed_at=? WHERE user_id=? AND method=? AND path=? AND key=? AND fingerprint=?",
		p.Kind, p.ID, p.Status, response, now.UnixMilli(), c.User, c.Method, c.Path, c.Key, c.Fingerprint)
	return e
}
