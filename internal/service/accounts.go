package service

import (
	"context"
	"strings"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
)

func (s *Service) Bind(ctx context.Context, c sqlite.Command, in BindInput) (any, error) {
	in.SchoolUsername = strings.TrimSpace(in.SchoolUsername)
	if e := validCredentials(in.ProviderID, in.SchoolUsername, in.Password); e != nil {
		return nil, e
	}
	p, e := s.reserveCommand(ctx, c)
	if e != nil {
		return nil, e
	}
	if p != nil {
		return s.replayNetwork(ctx, c.User, p)
	}
	var out domain.ProviderAccount
	e = func() error {
		a, e := s.DB.Identity(ctx, in.ProviderID, in.SchoolUsername)
		var existing *domain.ProviderAccount
		if e == nil {
			if a.UserID != c.User {
				return domain.Err(409, "ACCOUNT_ALREADY_BOUND", "学校账号已绑定其他用户")
			}
			existing = &a
		} else if !isNotFound(e) {
			return e
		}
		loginCtx, cancel := context.WithTimeout(ctx, s.Config.LeaseTTL-time.Second)
		defer cancel()
		token, info, holder, e := s.guardedAuthentication(loginCtx, in.ProviderID, in.SchoolUsername, in.Password, in.Verification, existing, nil)
		if e != nil {
			return e
		}
		defer s.finishAuthentication(in.ProviderID, in.SchoolUsername, holder, nil)
		return s.DB.Transaction(loginCtx, func(t *sqlite.Tx) error {
			_, a, e := s.verifiedAccount(loginCtx, t, c.User, in.ProviderID, in.SchoolUsername, in.Password, token, info, in.RememberCredential, false, holder, nil)
			if e != nil {
				return e
			}
			out = a
			return t.CompleteReplay(loginCtx, c, sqlite.Replay{Kind: "provider_accounts", ID: a.ID, Status: 201}, s.clock())
		})
	}()
	if e != nil {
		s.failCommand(c, e)
		return nil, e
	}
	return out, nil
}

func (s *Service) Credentials(ctx context.Context, c sqlite.Command, id string, revision int64, in CredentialsInput) (any, error) {
	a, e := s.account(ctx, c.User, id, false)
	if e != nil {
		return nil, e
	}
	// Replays are checked before optimistic revision so a successful command can
	// be repeated with the original If-Match without authenticating again.
	p, e := s.reserveCommand(ctx, c)
	if e != nil {
		return nil, e
	}
	if p != nil {
		return s.replayNetwork(ctx, c.User, p)
	}
	var out domain.ProviderAccount
	e = func() error {
		if e = domain.Revision(a.Revision, revision); e != nil {
			return e
		}
		if in.Password == "" {
			if in.RememberCredential == nil || *in.RememberCredential {
				return domain.Invalid("请提供密码或显式 remember_credential=false 删除授权")
			}
			return s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
				current, e := t.Account(ctx, id, c.User)
				if e != nil {
					return e
				}
				if e = domain.Revision(current.Revision, revision); e != nil {
					return e
				}
				var n int
				if e = t.Row(ctx, "SELECT count(*) FROM account_execution_leases WHERE account_id=?", id).Scan(&n); e != nil {
					return e
				}
				if n > 0 {
					return domain.Busy()
				}
				current.CredentialsStored = false
				current.Generation++
				if e = t.UpdateAccount(ctx, &current); e != nil {
					return e
				}
				if _, e = t.Exec(ctx, "DELETE FROM encrypted_credentials WHERE account_id=? AND kind='password'", id); e != nil {
					return e
				}
				if _, e = t.Exec(ctx, "UPDATE challenges SET status='expired' WHERE account_id=? AND status IN ('active','busy')", id); e != nil {
					return e
				}
				if e = s.cancelAccountTasks(ctx, t, c.User, id); e != nil {
					return e
				}
				if e = s.emit(ctx, t, c.User, id, "", id, "provider.credentials_removed", map[string]any{"provider_account_id": id}); e != nil {
					return e
				}
				out = current
				return t.CompleteReplay(ctx, c, sqlite.Replay{Kind: "provider_accounts", ID: id, Status: 200}, s.clock())
			})
		}
		if e = validCredentials(a.ProviderID, a.Username, in.Password); e != nil {
			return e
		}
		loginCtx, cancel := context.WithTimeout(ctx, s.Config.LeaseTTL-time.Second)
		defer cancel()
		token, info, holder, e := s.guardedAuthentication(loginCtx, a.ProviderID, a.Username, in.Password, in.Verification, &a, nil)
		if e != nil {
			return e
		}
		defer s.finishAuthentication(a.ProviderID, a.Username, holder, nil)
		remember := a.CredentialsStored
		if in.RememberCredential != nil {
			remember = *in.RememberCredential
		}
		clear := in.RememberCredential != nil && !*in.RememberCredential
		return s.DB.Transaction(loginCtx, func(t *sqlite.Tx) error {
			current, e := t.Account(loginCtx, id, c.User)
			if e != nil {
				return e
			}
			if e = domain.Revision(current.Revision, revision); e != nil {
				return e
			}
			_, updated, e := s.verifiedAccount(loginCtx, t, c.User, a.ProviderID, a.Username, in.Password, token, info, remember, clear, holder, nil)
			if e != nil {
				return e
			}
			out = updated
			return t.CompleteReplay(loginCtx, c, sqlite.Replay{Kind: "provider_accounts", ID: id, Status: 200}, s.clock())
		})
	}()
	if e != nil {
		s.failCommand(c, e)
		return nil, e
	}
	return out, nil
}

func (s *Service) CheckSchoolSession(ctx context.Context, user, id string) (domain.ProviderAccount, error) {
	a, e := s.account(ctx, user, id, false)
	if e != nil {
		return a, e
	}
	session, e := s.schoolSession(ctx, a)
	if e != nil {
		return a, e
	}
	info, e := s.Provider.User(ctx, session)
	status := "active"
	if e != nil {
		if domain.SafeError(e).Kind != "auth" {
			return a, e
		}
		status = "expired"
	} else if info.Username != a.Username || info.ID != a.SchoolUserID {
		return a, domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校会话身份不一致")
	}
	e = s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		current, e := t.Account(ctx, id, user)
		if e != nil {
			return e
		}
		if current.Generation != a.Generation {
			return domain.Conflict("学校会话已变化，请重新核查")
		}
		now := s.clock()
		changed := current.SessionStatus != status
		current.SessionStatus = status
		current.SessionCheckedAt = &now
		if e = t.UpdateAccount(ctx, &current); e != nil {
			return e
		}
		a = current
		if changed && status == "expired" {
			return s.emit(ctx, t, user, id, "", id, "provider.session_expired", map[string]any{"provider_account_id": id})
		}
		return nil
	})
	a.AutoLoginAvailable = a.CredentialsStored && s.Solver.Available()
	return a, e
}

func (s *Service) RefreshSchoolSession(ctx context.Context, c sqlite.Command, id string, in SessionRefreshInput) (any, error) {
	a, e := s.account(ctx, c.User, id, false)
	if e != nil {
		return nil, e
	}
	p, e := s.reserveCommand(ctx, c)
	if e != nil {
		return nil, e
	}
	if p != nil {
		return s.replayNetwork(ctx, c.User, p)
	}
	var out domain.ProviderAccount
	e = func() error {
		password := in.Password
		if password == "" {
			b, e := s.DB.Credential(ctx, id, "password")
			if e != nil {
				return e
			}
			password, e = s.Cipher.Open(b, auth.AAD(c.User, id, a.ProviderID, "password"))
			if e != nil {
				return e
			}
		}
		if in.Verification.Mode == "" {
			in.Verification.Mode = "auto"
		}
		loginCtx, cancel := context.WithTimeout(ctx, s.Config.LeaseTTL-time.Second)
		defer cancel()
		lease, e := s.claimReconciliationRefresh(loginCtx, a)
		if e != nil {
			return e
		}
		if lease != nil {
			defer func() {
				cleanup, done := context.WithTimeout(context.Background(), 3*time.Second)
				defer done()
				_ = s.DB.Yield(cleanup, *lease, false)
				s.Signal()
			}()
		}
		token, info, holder, e := s.guardedAuthentication(loginCtx, a.ProviderID, a.Username, password, in.Verification, &a, lease)
		if e != nil {
			return e
		}
		defer s.finishAuthentication(a.ProviderID, a.Username, holder, nil)
		return s.DB.Transaction(loginCtx, func(t *sqlite.Tx) error {
			_, a, e := s.verifiedAccount(loginCtx, t, c.User, a.ProviderID, a.Username, password, token, info, false, false, holder, lease)
			if e != nil {
				return e
			}
			out = a
			if lease != nil {
				now := s.clock()
				if _, e = t.Exec(loginCtx, "UPDATE "+lease.Kind+" SET next_at=? WHERE id=? AND fence=? AND lease_owner=?", now.UnixMilli(), lease.ID, lease.Fence, lease.Owner); e != nil {
					return e
				}
			}
			return t.CompleteReplay(loginCtx, c, sqlite.Replay{Kind: "provider_accounts", ID: id, Status: 200}, s.clock())
		})
	}()
	if e != nil {
		s.failCommand(c, e)
		return nil, e
	}
	return out, nil
}

// Explicit recovery may borrow the unresolved operation's lease, never create
// a second account holder or clear its ledger. An active worker still wins.
func (s *Service) claimReconciliationRefresh(ctx context.Context, account domain.ProviderAccount) (*sqlite.Lease, error) {
	var kind, id string
	e := s.DB.Row(ctx, `SELECT a.holder_kind,a.holder_id FROM account_execution_leases a
 WHERE a.account_id=? AND EXISTS(SELECT 1 FROM school_operations o WHERE o.account_id=a.account_id AND o.status IN ('submitting','reconciling'))`, account.ID).Scan(&kind, &id)
	if isSQLNoRows(e) {
		return nil, nil
	}
	if e != nil {
		return nil, e
	}
	if kind != "tasks" && kind != "booking_attempts" && kind != "reservation_operations" {
		return nil, domain.Busy()
	}
	lease, e := s.DB.Claim(ctx, kind, id, auth.ID("refresh_"), s.clock(), s.Config.LeaseTTL)
	if e != nil {
		return nil, domain.Busy()
	}
	return &lease, nil
}

func (s *Service) DeleteAccount(ctx context.Context, c sqlite.Command, id string) (any, error) {
	return s.plainMutation(ctx, c, 200, func(t *sqlite.Tx) (any, error) {
		a, e := t.Account(ctx, id, c.User)
		if e != nil {
			return nil, e
		}
		if a.Deleted {
			return a, nil
		}
		var n int
		if e = t.Row(ctx, "SELECT count(*) FROM school_operations WHERE account_id=? AND status IN ('submitting','reconciling')", id).Scan(&n); e != nil {
			return nil, e
		}
		if n > 0 {
			return nil, domain.Uncertain()
		}
		if e = t.Row(ctx, "SELECT count(*) FROM account_execution_leases WHERE account_id=?", id).Scan(&n); e != nil {
			return nil, e
		}
		if n > 0 {
			return nil, domain.Busy()
		}
		if e = s.cancelAccountTasks(ctx, t, c.User, id); e != nil {
			return nil, e
		}
		a.Deleted = true
		a.SessionStatus = "deleted"
		a.CredentialsStored = false
		a.Generation++
		if e = t.UpdateAccount(ctx, &a); e != nil {
			return nil, e
		}
		if _, e = t.Exec(ctx, "DELETE FROM encrypted_credentials WHERE account_id=?", id); e != nil {
			return nil, e
		}
		if _, e = t.Exec(ctx, "UPDATE challenges SET status='expired' WHERE account_id=? AND status IN ('active','busy')", id); e != nil {
			return nil, e
		}
		if e = s.emit(ctx, t, c.User, id, "", id, "provider.account_removed", map[string]any{"provider_account_id": id}); e != nil {
			return nil, e
		}
		return a, nil
	})
}
func (s *Service) cancelAccountTasks(ctx context.Context, t *sqlite.Tx, user, account string) error {
	rows, e := t.Rows(ctx, "SELECT id FROM tasks WHERE user_id=? AND account_id=? AND status NOT IN ('succeeded','failed','cancelled','expired')", user, account)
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
		r, e := t.Get(ctx, "tasks", id, user)
		if e != nil {
			return e
		}
		var task domain.Task
		if e = r.Decode(&task); e != nil {
			return e
		}
		if task.Status == "submitting" || task.Status == "reconciling" {
			return domain.Uncertain()
		}
		task.Status = "cancelled"
		task.CancelRequested = true
		r.Status = "cancelled"
		r.NextAt = nil
		r.Set(task)
		if e = t.Update(ctx, &r, s.clock()); e != nil {
			return e
		}
		if e = s.emit(ctx, t, user, account, id, id, "task.cancelled", map[string]any{"task_id": id}); e != nil {
			return e
		}
	}
	rows, e = t.Rows(ctx, "SELECT id FROM schedules WHERE user_id=? AND account_id=? AND status<>'deleted'", user, account)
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
		r, e := t.Get(ctx, "schedules", id, user)
		if e != nil {
			return e
		}
		var schedule domain.Schedule
		r.Decode(&schedule)
		schedule.Enabled = false
		schedule.NextRunAt = nil
		r.Status = "disabled"
		r.NextAt = nil
		r.Set(schedule)
		if e = t.Update(ctx, &r, s.clock()); e != nil {
			return e
		}
	}
	return nil
}

func (s *Service) PatchMe(ctx context.Context, c sqlite.Command, revision int64, in MePatch) (any, error) {
	return s.plainMutation(ctx, c, 200, func(t *sqlite.Tx) (any, error) {
		u, e := t.User(ctx, c.User)
		if e != nil {
			return nil, e
		}
		if e = domain.Revision(u.Revision, revision); e != nil {
			return nil, e
		}
		if in.DisplayName != nil {
			v := strings.TrimSpace(*in.DisplayName)
			if len(v) == 0 || len([]rune(v)) > 80 {
				return nil, domain.Invalid("display_name 须有 1–80 个字符")
			}
			u.DisplayName = v
		}
		if in.Timezone != nil {
			if _, e = time.LoadLocation(*in.Timezone); e != nil {
				return nil, domain.Invalid("timezone 无效")
			}
			u.Timezone = *in.Timezone
		}
		if in.DisplayName == nil && in.Timezone == nil {
			return nil, domain.Invalid("至少提供一个待修改字段")
		}
		if e = t.UpdateUser(ctx, &u); e != nil {
			return nil, e
		}
		if e = s.emit(ctx, t, c.User, "", "", u.ID, "user.updated", map[string]any{}); e != nil {
			return nil, e
		}
		return u, nil
	})
}
func (s *Service) PutPreferences(ctx context.Context, c sqlite.Command, revision int64, in PreferencesInput) (any, error) {
	if len(in.Providers) == 0 || len(in.Providers) > 1 {
		return nil, domain.Invalid("providers 目前须包含 lnu")
	}
	for id, t := range in.Providers {
		if id != "lnu" {
			return nil, domain.Invalid("provider_id 无效")
		}
		if e := domain.ValidateTemplate(t, false); e != nil {
			return nil, e
		}
	}
	return s.mutate(ctx, c, 200, func(t *sqlite.Tx) (sqlite.Record, error) {
		r, e := t.Get(ctx, "preferences", c.User, c.User)
		if e != nil {
			return r, e
		}
		if e = domain.Revision(r.Revision, revision); e != nil {
			return r, e
		}
		r.Set(domain.Preferences{Revision: r.Revision, Providers: in.Providers})
		if e = t.Update(ctx, &r, s.clock()); e != nil {
			return r, e
		}
		return r, s.emit(ctx, t, c.User, "", "", c.User, "preferences.updated", map[string]any{"revision": r.Revision})
	})
}
