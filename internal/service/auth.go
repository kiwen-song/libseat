package service

import (
	"context"
	"encoding/json"
	"regexp"
	"strings"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/captcha"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
)

var loginAnswer = regexp.MustCompile(`^[A-Za-z0-9]{4}$`)

func (s *Service) identity(provider, username string) string {
	return auth.Fingerprint(s.Config.FingerprintKey, marshal([]string{provider, username}))
}
func validCredentials(provider, username, password string) error {
	if provider != "lnu" {
		return domain.Err(404, "RESOURCE_NOT_FOUND", "学校 provider 不存在")
	}
	if len(username) < 1 || len(username) > 128 || len(password) < 1 || len(password) > 256 {
		return domain.Invalid("请提供有效学校账号及密码")
	}
	for _, r := range username {
		if r < 33 || r == 127 {
			return domain.Invalid("学校账号包含非法字符")
		}
	}
	return nil
}

type challengeSecret struct {
	Username string `json:"username"`
	Token    string `json:"token"`
}

func (s *Service) sealChallenge(r sqlite.ChallengeRecord, v challengeSecret) (json.RawMessage, error) {
	account := r.AccountID
	if account == "" {
		account = r.Identity
	}
	b, e := s.Cipher.Seal(string(marshal(v)), auth.AAD(r.UserID, account, r.Provider, "challenge:"+r.Challenge.ID))
	if e != nil {
		return nil, e
	}
	return marshal(b), nil
}
func (s *Service) openChallenge(r sqlite.ChallengeRecord) (challengeSecret, error) {
	var b auth.Blob
	var v challengeSecret
	if e := json.Unmarshal(r.Secret, &b); e != nil {
		return v, domain.Err(503, "KEY_UNAVAILABLE", "挑战秘密不可读取")
	}
	account := r.AccountID
	if account == "" {
		account = r.Identity
	}
	plain, e := s.Cipher.Open(b, auth.AAD(r.UserID, account, r.Provider, "challenge:"+r.Challenge.ID))
	if e != nil {
		return v, e
	}
	if e = json.Unmarshal([]byte(plain), &v); e != nil {
		return v, domain.Err(503, "KEY_UNAVAILABLE", "挑战秘密不可读取")
	}
	return v, nil
}
func (s *Service) loginChallenge(cap domain.SchoolCaptcha, provider, username string) (sqlite.ChallengeRecord, string, error) {
	_, w, h, e := captcha.ImageBytes(cap.Image)
	if e != nil {
		return sqlite.ChallengeRecord{}, "", domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校登录验证码图片无效")
	}
	proof := auth.Token()
	now := s.clock()
	r := sqlite.ChallengeRecord{Provider: provider, Identity: s.identity(provider, username), Status: "active", ProofHash: auth.Hash(proof), Challenge: domain.Challenge{ID: auth.ID("chl_"), Version: 1, Type: "login", Image: cap.Image, HintImage: "", ImageWidth: w, ImageHeight: h, RequiredCount: 0, ExpiresAt: now.Add(45 * time.Second), ServerTime: now}}
	r.Secret, e = s.sealChallenge(r, challengeSecret{username, cap.Token})
	return r, proof, e
}
func (s *Service) CreateLoginChallenge(ctx context.Context, in ChallengeCreate) (domain.Challenge, error) {
	in.SchoolUsername = strings.TrimSpace(in.SchoolUsername)
	if e := validCredentials(in.ProviderID, in.SchoolUsername, "validation-only"); e != nil {
		return domain.Challenge{}, e
	}
	cap, e := s.Provider.LoginCaptcha(ctx)
	if e != nil {
		return domain.Challenge{}, e
	}
	r, proof, e := s.loginChallenge(cap, in.ProviderID, in.SchoolUsername)
	if e != nil {
		return domain.Challenge{}, e
	}
	e = s.DB.Transaction(ctx, func(t *sqlite.Tx) error { return t.InsertChallenge(ctx, r, s.clock()) })
	r.Challenge.ChallengeTicket = proof
	return r.Challenge, e
}
func (s *Service) GetLoginChallenge(ctx context.Context, id, proof string) (domain.Challenge, error) {
	r, e := s.DB.Challenge(ctx, id)
	if e != nil {
		return domain.Challenge{}, e
	}
	if r.Challenge.Type != "login" || !auth.Equal(auth.Hash(proof), r.ProofHash) {
		return domain.Challenge{}, domain.Err(401, "UNAUTHENTICATED", "验证码证明无效")
	}
	if !s.clock().Before(r.Challenge.ExpiresAt) {
		return domain.Challenge{}, domain.Err(410, "CHALLENGE_EXPIRED", "验证码本地预算已过期")
	}
	if r.Status != "active" {
		return domain.Challenge{}, domain.Err(409, "CHALLENGE_STATE_CONFLICT", "验证码正在处理或已经使用")
	}
	r.Challenge.ServerTime = s.clock()
	return r.Challenge, nil
}
func (s *Service) RefreshLoginChallenge(ctx context.Context, id, proof string) (domain.Challenge, error) {
	if _, e := s.GetLoginChallenge(ctx, id, proof); e != nil {
		return domain.Challenge{}, e
	}
	var old sqlite.ChallengeRecord
	e := s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		r, e := t.Challenge(ctx, id)
		if e != nil {
			return e
		}
		if !auth.Equal(auth.Hash(proof), r.ProofHash) {
			return domain.Err(401, "UNAUTHENTICATED", "验证码证明无效")
		}
		old = r
		return t.ConsumeChallenge(ctx, id, r.Challenge.Version, "busy", s.clock())
	})
	if e != nil {
		return domain.Challenge{}, e
	}
	secret, e := s.openChallenge(old)
	if e != nil {
		return domain.Challenge{}, e
	}
	cap, e := s.Provider.LoginCaptcha(ctx)
	if e != nil {
		s.restoreChallenge(id, old.Challenge.Version)
		return domain.Challenge{}, e
	}
	next, newProof, e := s.loginChallenge(cap, old.Provider, secret.Username)
	if e != nil {
		s.restoreChallenge(id, old.Challenge.Version)
		return domain.Challenge{}, e
	}
	next.Challenge.ID = id
	next.Challenge.Version = old.Challenge.Version + 1
	next.Secret, e = s.sealChallenge(next, challengeSecret{secret.Username, cap.Token})
	if e != nil {
		return domain.Challenge{}, e
	}
	e = s.DB.Transaction(ctx, func(t *sqlite.Tx) error { return t.ReplaceChallenge(ctx, old, next, s.clock()) })
	next.Challenge.ChallengeTicket = newProof
	return next.Challenge, e
}
func (s *Service) restoreChallenge(id string, version int64) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		_, e := t.Exec(ctx, "UPDATE challenges SET status='active' WHERE id=? AND version=? AND status='busy' AND expires_at>?", id, version, s.clock().UnixMilli())
		return e
	})
}
func (s *Service) authenticate(ctx context.Context, provider, username, password string, v domain.Verification) (string, domain.SchoolUser, error) {
	var cap domain.SchoolCaptcha
	answer := ""
	switch v.Mode {
	case "auto":
		if !s.Solver.Available() {
			return "", domain.SchoolUser{}, domain.Err(503, "OCR_UNAVAILABLE", "未配置自动识别服务")
		}
		var last error
		for i := 0; i < 3; i++ {
			var e error
			cap, e = s.Provider.LoginCaptcha(ctx)
			if e != nil {
				return "", domain.SchoolUser{}, e
			}
			deadline := s.clock().Add(20 * time.Second)
			answer, e = s.Solver.Login(ctx, cap.Image, deadline, auth.ID("ocr_"))
			if e == nil {
				last = nil
				break
			}
			last = e
			if domain.SafeError(e).Code != "CAPTCHA_ABSTAINED" {
				return "", domain.SchoolUser{}, e
			}
		}
		if last != nil {
			return "", domain.SchoolUser{}, last
		}
	case "manual":
		if v.ChallengeID == "" || v.ChallengeVersion < 1 || v.ChallengeTicket == "" || !loginAnswer.MatchString(v.Answer) {
			return "", domain.SchoolUser{}, domain.Invalid("manual 须提供挑战 ID、版本、证明和 4 位答案")
		}
		var record sqlite.ChallengeRecord
		e := s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
			r, e := t.Challenge(ctx, v.ChallengeID)
			if e != nil {
				return e
			}
			if r.Challenge.Type != "login" || r.Provider != provider || r.Identity != s.identity(provider, username) || !auth.Equal(r.ProofHash, auth.Hash(v.ChallengeTicket)) {
				return domain.Err(401, "UNAUTHENTICATED", "挑战不属于此学校账号")
			}
			if r.Challenge.Version != v.ChallengeVersion {
				return domain.Err(409, "CHALLENGE_STATE_CONFLICT", "验证码版本已变化")
			}
			if !s.clock().Before(r.Challenge.ExpiresAt) {
				return domain.Err(410, "CHALLENGE_EXPIRED", "验证码已过期")
			}
			record = r
			return t.ConsumeChallenge(ctx, r.Challenge.ID, v.ChallengeVersion, "consumed", s.clock())
		})
		if e != nil {
			return "", domain.SchoolUser{}, e
		}
		secret, e := s.openChallenge(record)
		if e != nil {
			return "", domain.SchoolUser{}, e
		}
		cap.Token = secret.Token
		answer = v.Answer
	case "none":
		return "", domain.SchoolUser{}, domain.Err(422, "PROVIDER_CAPABILITY_UNSUPPORTED", "该学校登录需要验证码")
	default:
		return "", domain.SchoolUser{}, domain.Invalid("verification.mode 须为 auto 或 manual")
	}
	token, e := s.Provider.Login(ctx, username, password, cap.Token, answer)
	if e != nil {
		return "", domain.SchoolUser{}, e
	}
	info, e := s.Provider.User(ctx, domain.SchoolSession{Token: token, Username: username})
	if e != nil {
		return "", info, e
	}
	if info.Username != username || info.ID == "" {
		return "", info, domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校返回的身份与登录账号不一致")
	}
	return token, info, nil
}

func (s *Service) guardedAuthentication(ctx context.Context, provider, username, password string, v domain.Verification, existing *domain.ProviderAccount, lease *sqlite.Lease) (token string, info domain.SchoolUser, holder string, err error) {
	holder = auth.ID("login_")
	identity := s.identity(provider, username)
	if err = s.DB.BeginLogin(ctx, identity, holder, s.clock(), s.Config.LeaseTTL); err != nil {
		return
	}
	defer func() {
		if err != nil {
			s.finishAuthentication(provider, username, holder, err)
		}
	}()
	// Re-read under the identity guard: a first login may have created the
	// identity after the caller's initial lookup.
	if existing == nil {
		resolved, e := s.DB.Identity(ctx, provider, username)
		if e == nil {
			existing = &resolved
		} else if !isNotFound(e) {
			err = e
			return
		}
	}
	if existing != nil && lease == nil {
		if err = s.DB.TakeAccount(ctx, existing.ID, holder, holder, s.clock(), s.Config.LeaseTTL); err != nil {
			return
		}
	}
	token, info, err = s.authenticate(ctx, provider, username, password, v)
	return
}
func (s *Service) finishAuthentication(provider, username, holder string, cause error) {
	if holder == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	safe := domain.SafeError(cause)
	failed := cause != nil && (safe.Kind == "auth" || safe.Code == "CAPTCHA_REJECTED")
	if account, e := s.DB.Identity(ctx, provider, username); e == nil {
		_ = s.DB.ReleaseAccount(ctx, account.ID, holder)
	}
	_ = s.DB.EndLogin(ctx, s.identity(provider, username), holder, s.clock(), failed)
}

func (s *Service) verifiedAccount(ctx context.Context, t *sqlite.Tx, user, provider, username, password, token string, info domain.SchoolUser, remember bool, clear bool, holder string, lease *sqlite.Lease) (domain.User, domain.ProviderAccount, error) {
	now := s.clock()
	if holder != "" {
		var guarded int
		if e := t.Row(ctx, "SELECT count(*) FROM login_guards WHERE identity=? AND owner=? AND active_until>?", s.identity(provider, username), holder, now.UnixMilli()).Scan(&guarded); e != nil {
			return domain.User{}, domain.ProviderAccount{}, e
		}
		if guarded != 1 {
			return domain.User{}, domain.ProviderAccount{}, domain.Busy()
		}
	}
	a, e := t.Identity(ctx, provider, username)
	fresh := isNotFound(e)
	if e != nil && !fresh {
		return domain.User{}, a, e
	}
	if fresh {
		if user == "" {
			u := domain.User{ID: auth.ID("usr_"), DisplayName: info.Name, Timezone: s.Config.Timezone, CreatedAt: now, Revision: 1}
			if u.DisplayName == "" {
				u.DisplayName = "读者"
			}
			if e = t.InsertUser(ctx, u); e != nil {
				return u, a, e
			}
			user = u.ID
			if e = s.defaultPreferences(ctx, t, u); e != nil {
				return u, a, e
			}
		}
		a = domain.ProviderAccount{ID: auth.ID("acc_"), UserID: user, ProviderID: provider, Username: username, SchoolUserID: info.ID, Generation: 1, Revision: 1, SessionStatus: "active", CredentialsStored: remember, SessionCheckedAt: &now, CreatedAt: now}
		if e = t.InsertAccount(ctx, a); e != nil {
			return domain.User{}, a, e
		}
	} else {
		if user != "" && a.UserID != user {
			return domain.User{}, a, domain.Err(409, "ACCOUNT_ALREADY_BOUND", "学校账号已绑定其他用户")
		}
		user = a.UserID
		if lease != nil {
			if e = t.CheckLease(ctx, *lease, now); e != nil {
				return domain.User{}, a, e
			}
		} else {
			var n int
			if e = t.Row(ctx, "SELECT count(*) FROM account_execution_leases WHERE account_id=? AND holder_id=? AND lease_until>?", a.ID, holder, now.UnixMilli()).Scan(&n); e != nil {
				return domain.User{}, a, e
			}
			if n != 1 {
				return domain.User{}, a, domain.Busy()
			}
		}
		a.Generation++
		a.SessionStatus = "active"
		a.SchoolUserID = info.ID
		a.SessionCheckedAt = &now
		a.Deleted = false
		if remember {
			a.CredentialsStored = true
		}
		if clear {
			a.CredentialsStored = false
		}
		if e = t.UpdateAccount(ctx, &a); e != nil {
			return domain.User{}, a, e
		}
	}
	tokenBlob, e := s.Cipher.Seal(token, auth.AAD(user, a.ID, provider, "token"))
	if e != nil {
		return domain.User{}, a, e
	}
	if e = t.PutCredential(ctx, a.ID, "token", tokenBlob, now); e != nil {
		return domain.User{}, a, e
	}
	if remember {
		b, e := s.Cipher.Seal(password, auth.AAD(user, a.ID, provider, "password"))
		if e != nil {
			return domain.User{}, a, e
		}
		if e = t.PutCredential(ctx, a.ID, "password", b, now); e != nil {
			return domain.User{}, a, e
		}
	}
	if clear {
		if _, e = t.Exec(ctx, "DELETE FROM encrypted_credentials WHERE account_id=? AND kind='password'", a.ID); e != nil {
			return domain.User{}, a, e
		}
	}
	if _, e = t.Exec(ctx, "UPDATE challenges SET status='expired' WHERE account_id=? AND generation<>? AND status IN ('active','busy')", a.ID, a.Generation); e != nil {
		return domain.User{}, a, e
	}
	if e = s.emit(ctx, t, user, a.ID, "", a.ID, "provider.session_refreshed", map[string]any{"provider_account_id": a.ID}); e != nil {
		return domain.User{}, a, e
	}
	u, e := t.User(ctx, user)
	if e != nil {
		return u, a, e
	}
	a, e = t.Account(ctx, a.ID, user)
	a.AutoLoginAvailable = a.CredentialsStored && s.Solver.Available()
	return u, a, e
}

func (s *Service) Login(ctx context.Context, in LoginInput) (domain.AuthTokens, error) {
	in.SchoolUsername = strings.TrimSpace(in.SchoolUsername)
	if e := validCredentials(in.ProviderID, in.SchoolUsername, in.Password); e != nil {
		return domain.AuthTokens{}, e
	}
	if in.Device.InstallationID == "" || len(in.Device.InstallationID) > 128 || len(in.Device.Name) > 80 || !validPlatform(in.Device.Platform) {
		return domain.AuthTokens{}, domain.Invalid("device 安装标识或平台无效")
	}
	a, e := s.DB.Identity(ctx, in.ProviderID, in.SchoolUsername)
	var existing *domain.ProviderAccount
	if e == nil {
		existing = &a
	} else if !isNotFound(e) {
		return domain.AuthTokens{}, e
	}
	loginCtx, cancel := context.WithTimeout(ctx, s.Config.LeaseTTL-time.Second)
	defer cancel()
	token, info, holder, e := s.guardedAuthentication(loginCtx, in.ProviderID, in.SchoolUsername, in.Password, in.Verification, existing, nil)
	if e != nil {
		return domain.AuthTokens{}, e
	}
	defer s.finishAuthentication(in.ProviderID, in.SchoolUsername, holder, nil)
	access, refresh := auth.Token(), auth.Token()
	out := domain.AuthTokens{AccessToken: access, TokenType: "Bearer", ExpiresIn: int64(s.Config.AccessTTL / time.Second), RefreshToken: refresh, RefreshExpiresIn: int64(s.Config.RefreshTTL / time.Second)}
	e = s.DB.Transaction(loginCtx, func(t *sqlite.Tx) error {
		u, a, e := s.verifiedAccount(loginCtx, t, "", in.ProviderID, in.SchoolUsername, in.Password, token, info, in.RememberCredential, false, holder, nil)
		if e != nil {
			return e
		}
		out.User = u
		out.ProviderAccount = a
		return t.InsertSession(loginCtx, u.ID, auth.ID("ses_"), in.Device.InstallationID, auth.ID("fam_"), access, refresh, s.clock(), s.Config.AccessTTL, s.Config.RefreshTTL)
	})
	return out, e
}
func validPlatform(s string) bool { return s == "ios" || s == "android" || s == "web" || s == "other" }
func (s *Service) Refresh(ctx context.Context, in RefreshInput) (domain.AuthTokens, error) {
	if len(in.RefreshToken) < 32 || len(in.RefreshToken) > 256 {
		return domain.AuthTokens{}, domain.Invalid("refresh_token 无效")
	}
	access, refresh := auth.Token(), auth.Token()
	p, e := s.DB.RotateRefresh(ctx, in.RefreshToken, access, refresh, s.clock(), s.Config.AccessTTL, s.Config.RefreshTTL)
	if e != nil {
		return domain.AuthTokens{}, e
	}
	u, e := s.DB.User(ctx, p.UserID)
	if e != nil {
		return domain.AuthTokens{}, e
	}
	accounts, e := s.Accounts(ctx, p.UserID)
	if e != nil {
		return domain.AuthTokens{}, e
	}
	var a domain.ProviderAccount
	if len(accounts) > 0 {
		a = accounts[0]
	}
	return domain.AuthTokens{AccessToken: access, TokenType: "Bearer", ExpiresIn: int64(s.Config.AccessTTL / time.Second), RefreshToken: refresh, RefreshExpiresIn: int64(s.Config.RefreshTTL / time.Second), User: u, ProviderAccount: a}, nil
}
func (s *Service) defaultPreferences(ctx context.Context, t *sqlite.Tx, u domain.User) error {
	p := domain.Preferences{Revision: 1, Providers: map[string]domain.ArrangementTemplate{"lnu": {StartMode: "fixed", StartTime: "08:00", DurationMinutes: 180, Targets: []domain.Target{{BuildingID: "2", RoomID: "29", SeatNames: []string{}}, {BuildingID: "2", RoomID: "30", SeatNames: []string{}}}, Fallback: domain.Fallback{MinDurationMinutes: 60}}}}
	r := sqlite.NewRecord("preferences", u.ID, u.ID, "", "active", p, s.clock())
	if e := t.Insert(ctx, &r); e != nil {
		return e
	}
	n := domain.NotificationPreferences{Revision: 1, EventTypes: []string{}, Timezone: u.Timezone}
	r = sqlite.NewRecord("notification_preferences", u.ID, u.ID, "", "active", n, s.clock())
	return t.Insert(ctx, &r)
}
