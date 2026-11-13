package sqlite

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"time"

	"libseat/backend/internal/domain"
)

type ChallengeRecord struct {
	Challenge                                                           domain.Challenge
	Provider, Identity, UserID, AccountID, AttemptID, Status, ProofHash string
	Generation, PlanRevision                                            int64
	Secret                                                              json.RawMessage
}

const challengeColumns = "id,type,provider_id,identity,user_id,account_id,attempt_id,generation,plan_revision,version,status,proof_hash,expires_at,data,secret"

func scanChallenge(row scanner) (ChallengeRecord, error) {
	var r ChallengeRecord
	var id, kind string
	var version, expires int64
	var user, account, attempt sql.NullString
	var data, secret []byte
	e := row.Scan(&id, &kind, &r.Provider, &r.Identity, &user, &account, &attempt, &r.Generation, &r.PlanRevision, &version, &r.Status, &r.ProofHash, &expires, &data, &secret)
	if errors.Is(e, sql.ErrNoRows) {
		return r, domain.NotFound()
	}
	if e != nil {
		return r, e
	}
	r.Secret = secret
	if e = json.Unmarshal(data, &r.Challenge); e != nil {
		return r, e
	}
	r.UserID = user.String
	r.AccountID = account.String
	r.AttemptID = attempt.String
	r.Challenge.ID = id
	r.Challenge.Type = kind
	r.Challenge.Version = version
	r.Challenge.ExpiresAt = time.UnixMilli(expires).UTC()
	return r, nil
}
func (s *Store) Challenge(ctx context.Context, id string) (ChallengeRecord, error) {
	return scanChallenge(s.Row(ctx, "SELECT "+challengeColumns+" FROM challenges WHERE id=?", id))
}
func (t *Tx) Challenge(ctx context.Context, id string) (ChallengeRecord, error) {
	return scanChallenge(t.Row(ctx, "SELECT "+challengeColumns+" FROM challenges WHERE id=?", id))
}
func (t *Tx) InsertChallenge(ctx context.Context, r ChallengeRecord, now time.Time) error {
	r.Challenge.ChallengeTicket = ""
	b, e := json.Marshal(r.Challenge)
	if e != nil {
		return e
	}
	_, e = t.Exec(ctx, "INSERT INTO challenges("+challengeColumns+",created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", r.Challenge.ID, r.Challenge.Type, r.Provider, r.Identity, nullable(r.UserID), nullable(r.AccountID), nullable(r.AttemptID), r.Generation, r.PlanRevision, r.Challenge.Version, r.Status, r.ProofHash, r.Challenge.ExpiresAt.UnixMilli(), string(b), string(r.Secret), now.UnixMilli())
	return e
}
func (t *Tx) ConsumeChallenge(ctx context.Context, id string, version int64, status string, now time.Time) error {
	r, e := t.Exec(ctx, "UPDATE challenges SET status=? WHERE id=? AND version=? AND status='active' AND expires_at>?", status, id, version, now.UnixMilli())
	if e != nil {
		return e
	}
	n, _ := r.RowsAffected()
	if n != 1 {
		return domain.Err(409, "CHALLENGE_STATE_CONFLICT", "验证码已刷新、使用或过期")
	}
	return nil
}
func (t *Tx) ReplaceChallenge(ctx context.Context, old ChallengeRecord, next ChallengeRecord, now time.Time) error {
	next.Challenge.ChallengeTicket = ""
	b, e := json.Marshal(next.Challenge)
	if e != nil {
		return e
	}
	r, e := t.Exec(ctx, "UPDATE challenges SET version=?,status='active',proof_hash=?,expires_at=?,data=?,secret=? WHERE id=? AND version=? AND status='busy'", next.Challenge.Version, next.ProofHash, next.Challenge.ExpiresAt.UnixMilli(), string(b), string(next.Secret), old.Challenge.ID, old.Challenge.Version)
	if e != nil {
		return e
	}
	n, _ := r.RowsAffected()
	if n != 1 {
		return domain.Err(409, "CHALLENGE_STATE_CONFLICT", "验证码状态已变化")
	}
	return nil
}
