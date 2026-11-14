package sqlite

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
)

func scanUser(r scanner) (domain.User, error) {
	var u domain.User
	var at int64
	e := r.Scan(&u.ID, &u.DisplayName, &u.Timezone, &u.Revision, &at)
	if errors.Is(e, sql.ErrNoRows) {
		return u, domain.NotFound()
	}
	u.CreatedAt = time.UnixMilli(at).UTC()
	return u, e
}
func (s *Store) User(ctx context.Context, id string) (domain.User, error) {
	return scanUser(s.Row(ctx, "SELECT id,display_name,timezone,revision,created_at FROM users WHERE id=?", id))
}
func (t *Tx) User(ctx context.Context, id string) (domain.User, error) {
	return scanUser(t.Row(ctx, "SELECT id,display_name,timezone,revision,created_at FROM users WHERE id=?", id))
}
func (t *Tx) InsertUser(ctx context.Context, u domain.User) error {
	_, e := t.Exec(ctx, "INSERT INTO users(id,display_name,timezone,revision,created_at) VALUES(?,?,?,?,?)", u.ID, u.DisplayName, u.Timezone, u.Revision, u.CreatedAt.UnixMilli())
	return e
}
func (t *Tx) UpdateUser(ctx context.Context, u *domain.User) error {
	old := u.Revision
	u.Revision++
	r, e := t.Exec(ctx, "UPDATE users SET display_name=?,timezone=?,revision=? WHERE id=? AND revision=?", u.DisplayName, u.Timezone, u.Revision, u.ID, old)
	if e != nil {
		return e
	}
	n, _ := r.RowsAffected()
	if n != 1 {
		return domain.Err(412, "REVISION_CONFLICT", "用户信息已更新")
	}
	return nil
}

const accountColumns = "id,user_id,provider_id,school_username,school_user_id,generation,revision,session_status,credentials_stored,session_checked_at,created_at,deleted"

func scanAccount(r scanner) (domain.ProviderAccount, error) {
	var a domain.ProviderAccount
	var stored, deleted int
	var checked sql.NullInt64
	var created int64
	e := r.Scan(&a.ID, &a.UserID, &a.ProviderID, &a.Username, &a.SchoolUserID, &a.Generation, &a.Revision, &a.SessionStatus, &stored, &checked, &created, &deleted)
	if errors.Is(e, sql.ErrNoRows) {
		return a, domain.NotFound()
	}
	if e != nil {
		return a, e
	}
	a.CredentialsStored = stored != 0
	a.Deleted = deleted != 0
	a.SessionCheckedAt = fromNull(checked)
	a.CreatedAt = time.UnixMilli(created).UTC()
	a.MaskedUsername = mask(a.Username)
	return a, nil
}
func mask(s string) string {
	r := []rune(s)
	if len(r) <= 4 {
		return strings.Repeat("*", len(r))
	}
	return string(r[:2]) + strings.Repeat("*", max(2, len(r)-4)) + string(r[len(r)-2:])
}
func (s *Store) Account(ctx context.Context, id, user string) (domain.ProviderAccount, error) {
	q := "SELECT " + accountColumns + " FROM provider_accounts WHERE id=?"
	args := []any{id}
	if user != "" {
		q += " AND user_id=?"
		args = append(args, user)
	}
	return scanAccount(s.Row(ctx, q, args...))
}
func (t *Tx) Account(ctx context.Context, id, user string) (domain.ProviderAccount, error) {
	q := "SELECT " + accountColumns + " FROM provider_accounts WHERE id=?"
	args := []any{id}
	if user != "" {
		q += " AND user_id=?"
		args = append(args, user)
	}
	return scanAccount(t.Row(ctx, q, args...))
}
func (s *Store) Identity(ctx context.Context, provider, username string) (domain.ProviderAccount, error) {
	return scanAccount(s.Row(ctx, "SELECT "+accountColumns+" FROM provider_accounts WHERE provider_id=? AND school_username=?", provider, username))
}
func (t *Tx) Identity(ctx context.Context, provider, username string) (domain.ProviderAccount, error) {
	return scanAccount(t.Row(ctx, "SELECT "+accountColumns+" FROM provider_accounts WHERE provider_id=? AND school_username=?", provider, username))
}
func (s *Store) Accounts(ctx context.Context, user string) ([]domain.ProviderAccount, error) {
	rows, e := s.Rows(ctx, "SELECT "+accountColumns+" FROM provider_accounts WHERE user_id=? AND deleted=0 ORDER BY created_at,id", user)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []domain.ProviderAccount{}
	for rows.Next() {
		a, e := scanAccount(rows)
		if e != nil {
			return nil, e
		}
		out = append(out, a)
	}
	return out, rows.Err()
}
func (t *Tx) InsertAccount(ctx context.Context, a domain.ProviderAccount) error {
	_, e := t.Exec(ctx, "INSERT INTO provider_accounts("+accountColumns+") VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", a.ID, a.UserID, a.ProviderID, a.Username, a.SchoolUserID, a.Generation, a.Revision, a.SessionStatus, a.CredentialsStored, millis(a.SessionCheckedAt), a.CreatedAt.UnixMilli(), a.Deleted)
	return e
}
func (t *Tx) UpdateAccount(ctx context.Context, a *domain.ProviderAccount) error {
	old := a.Revision
	a.Revision++
	r, e := t.Exec(ctx, "UPDATE provider_accounts SET school_user_id=?,generation=?,revision=?,session_status=?,credentials_stored=?,session_checked_at=?,deleted=? WHERE id=? AND user_id=? AND revision=?", a.SchoolUserID, a.Generation, a.Revision, a.SessionStatus, a.CredentialsStored, millis(a.SessionCheckedAt), a.Deleted, a.ID, a.UserID, old)
	if e != nil {
		return e
	}
	n, _ := r.RowsAffected()
	if n != 1 {
		return domain.Err(412, "REVISION_CONFLICT", "学校账号已更新")
	}
	return nil
}
func (t *Tx) Credential(ctx context.Context, account, kind string) (auth.Blob, error) {
	var b auth.Blob
	e := t.Row(ctx, "SELECT key_id,nonce,ciphertext FROM encrypted_credentials WHERE account_id=? AND kind=?", account, kind).Scan(&b.KeyID, &b.Nonce, &b.Ciphertext)
	if errors.Is(e, sql.ErrNoRows) {
		return b, domain.Err(422, "CREDENTIAL_REQUIRED", "未保存恢复学校登录所需凭证")
	}
	return b, e
}
func (s *Store) Credential(ctx context.Context, account, kind string) (auth.Blob, error) {
	var b auth.Blob
	e := s.Row(ctx, "SELECT key_id,nonce,ciphertext FROM encrypted_credentials WHERE account_id=? AND kind=?", account, kind).Scan(&b.KeyID, &b.Nonce, &b.Ciphertext)
	if errors.Is(e, sql.ErrNoRows) {
		return b, domain.Err(422, "CREDENTIAL_REQUIRED", "未保存恢复学校登录所需凭证")
	}
	return b, e
}
func (t *Tx) PutCredential(ctx context.Context, account, kind string, b auth.Blob, now time.Time) error {
	_, e := t.Exec(ctx, "INSERT INTO encrypted_credentials(account_id,kind,key_id,nonce,ciphertext,updated_at) VALUES(?,?,?,?,?,?) ON CONFLICT(account_id,kind) DO UPDATE SET key_id=excluded.key_id,nonce=excluded.nonce,ciphertext=excluded.ciphertext,updated_at=excluded.updated_at", account, kind, b.KeyID, b.Nonce, b.Ciphertext, now.UnixMilli())
	return e
}

func (s *Store) BeginLogin(ctx context.Context, identity, owner string, now time.Time, ttl time.Duration) error {
	return s.Transaction(ctx, func(t *Tx) error {
		if _, e := t.Exec(ctx, "INSERT OR IGNORE INTO login_guards(identity) VALUES(?)", identity); e != nil {
			return e
		}
		var active, next int64
		if e := t.Row(ctx, "SELECT active_until,next_attempt_at FROM login_guards WHERE identity=?", identity).Scan(&active, &next); e != nil {
			return e
		}
		if next > now.UnixMilli() {
			e := domain.Err(429, "RATE_LIMITED", "学校账号登录失败后需要等待")
			e.Details = map[string]any{"retry_after_seconds": max(1, (next-now.UnixMilli()+999)/1000)}
			return e
		}
		if active > now.UnixMilli() {
			return domain.Busy()
		}
		_, e := t.Exec(ctx, "UPDATE login_guards SET owner=?,active_until=? WHERE identity=?", owner, now.Add(ttl).UnixMilli(), identity)
		return e
	})
}
func (s *Store) EndLogin(ctx context.Context, identity, owner string, now time.Time, failed bool) error {
	return s.Transaction(ctx, func(t *Tx) error {
		if !failed {
			_, e := t.Exec(ctx, "UPDATE login_guards SET owner='',active_until=0,failures=0,next_attempt_at=0 WHERE identity=? AND owner=?", identity, owner)
			return e
		}
		var failures int
		if e := t.Row(ctx, "SELECT failures FROM login_guards WHERE identity=? AND owner=?", identity, owner).Scan(&failures); e != nil {
			return e
		}
		failures++
		delay := time.Duration(min(120, 15+15*failures)) * time.Second
		_, e := t.Exec(ctx, "UPDATE login_guards SET owner='',active_until=0,failures=?,next_attempt_at=? WHERE identity=? AND owner=?", failures, now.Add(delay).UnixMilli(), identity, owner)
		return e
	})
}

func (s *Store) AuthAccess(ctx context.Context, token string, now time.Time) (domain.Principal, error) {
	var p domain.Principal
	e := s.Row(ctx, "SELECT user_id,id FROM app_sessions WHERE access_hash=? AND access_expires_at>? AND revoked_at IS NULL", auth.Hash(token), now.UnixMilli()).Scan(&p.UserID, &p.SessionID)
	if errors.Is(e, sql.ErrNoRows) {
		return p, domain.Err(401, "APP_SESSION_EXPIRED", "App 会话无效或已过期")
	}
	return p, e
}
func (t *Tx) InsertSession(ctx context.Context, user, session, device, family, access, refresh string, now time.Time, accessTTL, refreshTTL time.Duration) error {
	_, e := t.Exec(ctx, "INSERT INTO app_sessions(id,user_id,device_id,family_id,access_hash,access_expires_at,created_at,last_seen_at,expires_at) VALUES(?,?,?,?,?,?,?,?,?)", session, user, device, family, auth.Hash(access), now.Add(accessTTL).UnixMilli(), now.UnixMilli(), now.UnixMilli(), now.Add(refreshTTL).UnixMilli())
	if e != nil {
		return e
	}
	_, e = t.Exec(ctx, "INSERT INTO refresh_tokens(token_hash,session_id,family_id,expires_at) VALUES(?,?,?,?)", auth.Hash(refresh), session, family, now.Add(refreshTTL).UnixMilli())
	return e
}
func (s *Store) RotateRefresh(ctx context.Context, old, access, refresh string, now time.Time, accessTTL, refreshTTL time.Duration) (domain.Principal, error) {
	var p domain.Principal
	var failure error
	e := s.Transaction(ctx, func(t *Tx) error {
		var family string
		var expiry int64
		var consumed, revoked sql.NullInt64
		e := t.Row(ctx, "SELECT s.user_id,s.id,r.family_id,r.expires_at,r.consumed_at,s.revoked_at FROM refresh_tokens r JOIN app_sessions s ON s.id=r.session_id WHERE r.token_hash=?", auth.Hash(old)).Scan(&p.UserID, &p.SessionID, &family, &expiry, &consumed, &revoked)
		if errors.Is(e, sql.ErrNoRows) {
			failure = domain.Err(401, "APP_SESSION_EXPIRED", "刷新凭证无效")
			return nil
		}
		if e != nil {
			return e
		}
		if consumed.Valid {
			_, e = t.Exec(ctx, "UPDATE app_sessions SET revoked_at=? WHERE family_id=?", now.UnixMilli(), family)
			failure = domain.Err(401, "REFRESH_TOKEN_REUSED", "刷新凭证重复使用，已撤销该设备会话")
			return e
		}
		if revoked.Valid || expiry <= now.UnixMilli() {
			failure = domain.Err(401, "APP_SESSION_EXPIRED", "刷新凭证已过期或撤销")
			return nil
		}
		if _, e = t.Exec(ctx, "UPDATE refresh_tokens SET consumed_at=? WHERE token_hash=? AND consumed_at IS NULL", now.UnixMilli(), auth.Hash(old)); e != nil {
			return e
		}
		if _, e = t.Exec(ctx, "UPDATE app_sessions SET access_hash=?,access_expires_at=?,last_seen_at=?,expires_at=? WHERE id=? AND revoked_at IS NULL", auth.Hash(access), now.Add(accessTTL).UnixMilli(), now.UnixMilli(), now.Add(refreshTTL).UnixMilli(), p.SessionID); e != nil {
			return e
		}
		_, e = t.Exec(ctx, "INSERT INTO refresh_tokens(token_hash,session_id,family_id,expires_at) VALUES(?,?,?,?)", auth.Hash(refresh), p.SessionID, family, now.Add(refreshTTL).UnixMilli())
		return e
	})
	if e != nil {
		return p, e
	}
	return p, failure
}
func (s *Store) Sessions(ctx context.Context, p domain.Principal) ([]domain.Session, error) {
	rows, e := s.Rows(ctx, "SELECT id,device_id,created_at,last_seen_at,expires_at,revoked_at FROM app_sessions WHERE user_id=? ORDER BY created_at,id", p.UserID)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []domain.Session{}
	for rows.Next() {
		var v domain.Session
		var created, seen, expires int64
		var revoked sql.NullInt64
		if e = rows.Scan(&v.ID, &v.DeviceID, &created, &seen, &expires, &revoked); e != nil {
			return nil, e
		}
		v.CreatedAt = time.UnixMilli(created).UTC()
		v.LastSeenAt = time.UnixMilli(seen).UTC()
		v.ExpiresAt = time.UnixMilli(expires).UTC()
		v.Revoked = revoked.Valid
		v.IsCurrent = v.ID == p.SessionID
		out = append(out, v)
	}
	return out, rows.Err()
}
func (s *Store) Revoke(ctx context.Context, p domain.Principal, id string, all bool, now time.Time) error {
	return s.Transaction(ctx, func(t *Tx) error {
		if !all {
			var n int
			if e := t.Row(ctx, "SELECT count(*) FROM app_sessions WHERE id=? AND user_id=?", id, p.UserID).Scan(&n); e != nil {
				return e
			}
			if n == 0 {
				return domain.NotFound()
			}
		}
		q := "UPDATE app_sessions SET revoked_at=COALESCE(revoked_at,?) WHERE user_id=?"
		args := []any{now.UnixMilli(), p.UserID}
		if !all {
			q += " AND id=?"
			args = append(args, id)
		}
		_, e := t.Exec(ctx, q, args...)
		return e
	})
}
