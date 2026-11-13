package service

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"sync/atomic"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/captcha"
	"libseat/backend/internal/config"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/observability"
	"libseat/backend/internal/planner"
	"libseat/backend/internal/repository/sqlite"
)

type Provider interface {
	planner.Provider
	LoginCaptcha(context.Context) (domain.SchoolCaptcha, error)
	Login(context.Context, string, string, string, string) (string, error)
	User(context.Context, domain.SchoolSession) (domain.SchoolUser, error)
	Floors(context.Context, domain.SchoolSession, string) ([]map[string]any, error)
	Layout(context.Context, domain.SchoolSession, string, string) (map[string]any, error)
	BookingCaptcha(context.Context, domain.SchoolSession) (domain.SchoolCaptcha, error)
	CheckBookingCaptcha(context.Context, domain.SchoolSession, string, []domain.Click) error
	Book(context.Context, domain.SchoolSession, domain.Actual, string) error
	Reservations(context.Context, domain.SchoolSession) ([]domain.Reservation, error)
	History(context.Context, domain.SchoolSession, int, int) ([]domain.Reservation, error)
	Action(context.Context, domain.SchoolSession, string, string) error
}
type Service struct {
	DB          *sqlite.Store
	Provider    Provider
	Solver      captcha.Solver
	Cipher      *auth.Cipher
	Config      config.Config
	Now         func() time.Time
	Log         *slog.Logger
	Wake        chan struct{}
	WorkerReady atomic.Bool
	Metrics     *observability.Metrics
}

func New(db *sqlite.Store, p Provider, solver captcha.Solver, cipher *auth.Cipher, cfg config.Config, log *slog.Logger) *Service {
	return &Service{DB: db, Provider: p, Solver: solver, Cipher: cipher, Config: cfg, Now: time.Now, Log: log, Wake: make(chan struct{}, 1), Metrics: observability.New()}
}
func (s *Service) clock() time.Time {
	if s.Now != nil {
		return s.Now().UTC()
	}
	return time.Now().UTC()
}
func (s *Service) Signal() {
	select {
	case s.Wake <- struct{}{}:
	default:
	}
}
func isNotFound(e error) bool {
	var v *domain.Error
	return errors.As(e, &v) && v.Code == "RESOURCE_NOT_FOUND"
}
func ptr[T any](v T) *T { return &v }
func marshal(v any) json.RawMessage {
	b, e := json.Marshal(v)
	if e != nil {
		panic(e)
	}
	return b
}
func (s *Service) account(ctx context.Context, user, id string, allowDeleted bool) (domain.ProviderAccount, error) {
	a, e := s.DB.Account(ctx, id, user)
	if e != nil {
		return a, e
	}
	if a.Deleted && !allowDeleted {
		return a, domain.NotFound()
	}
	a.AutoLoginAvailable = a.CredentialsStored && s.Solver.Available()
	return a, nil
}
func (s *Service) Account(ctx context.Context, user, id string) (domain.ProviderAccount, error) {
	return s.account(ctx, user, id, true)
}
func (s *Service) Accounts(ctx context.Context, user string) ([]domain.ProviderAccount, error) {
	a, e := s.DB.Accounts(ctx, user)
	for i := range a {
		a[i].AutoLoginAvailable = a[i].CredentialsStored && s.Solver.Available()
	}
	return a, e
}
func (s *Service) schoolSession(ctx context.Context, a domain.ProviderAccount) (domain.SchoolSession, error) {
	b, e := s.DB.Credential(ctx, a.ID, "token")
	if e != nil {
		return domain.SchoolSession{}, e
	}
	token, e := s.Cipher.Open(b, auth.AAD(a.UserID, a.ID, a.ProviderID, "token"))
	if e != nil {
		return domain.SchoolSession{}, e
	}
	if token == "" {
		return domain.SchoolSession{}, domain.Err(422, "SCHOOL_AUTH_FAILED", "学校会话尚未建立")
	}
	return domain.SchoolSession{Token: token, Username: a.Username, UserID: a.SchoolUserID, AccountID: a.ID, Generation: a.Generation}, nil
}

// Local mutations, their idempotency association, event and outbox commit together.
func (s *Service) mutate(ctx context.Context, c sqlite.Command, status int, fn func(*sqlite.Tx) (sqlite.Record, error)) (any, error) {
	var out any
	e := s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		p, e := t.Replay(ctx, c)
		if e != nil {
			return e
		}
		if p != nil {
			if p.Kind != "" {
				r, e := t.Get(ctx, p.Kind, p.ID, c.User)
				if e != nil {
					return e
				}
				return json.Unmarshal(r.Data, &out)
			}
			return json.Unmarshal(p.Response, &out)
		}
		r, e := fn(t)
		if e != nil {
			return e
		}
		if e = json.Unmarshal(r.Data, &out); e != nil {
			return e
		}
		return t.SaveReplay(ctx, c, sqlite.Replay{Kind: r.Kind, ID: r.ID, Status: status}, s.clock())
	})
	if e == nil {
		s.Signal()
	}
	return out, e
}
func (s *Service) plainMutation(ctx context.Context, c sqlite.Command, status int, fn func(*sqlite.Tx) (any, error)) (any, error) {
	var out any
	e := s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		p, e := t.Replay(ctx, c)
		if e != nil {
			return e
		}
		if p != nil {
			return json.Unmarshal(p.Response, &out)
		}
		out, e = fn(t)
		if e != nil {
			return e
		}
		return t.SaveReplay(ctx, c, sqlite.Replay{Status: status, Response: marshal(out)}, s.clock())
	})
	if e == nil {
		s.Signal()
	}
	return out, e
}
func (s *Service) reserveCommand(ctx context.Context, c sqlite.Command) (*sqlite.Replay, error) {
	var out *sqlite.Replay
	e := s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		p, e := t.Replay(ctx, c)
		if e != nil {
			return e
		}
		if p != nil {
			out = p
			return nil
		}
		return t.SaveReplay(ctx, c, sqlite.Replay{Pending: true, Status: 202}, s.clock())
	})
	return out, e
}
func (s *Service) failCommand(c sqlite.Command, err error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = s.DB.Transaction(ctx, func(t *sqlite.Tx) error {
		return t.CompleteReplay(ctx, c, sqlite.Replay{Status: domain.SafeError(err).HTTPStatus, Response: marshal(map[string]any{"error": domain.SafeError(err)})}, s.clock())
	})
}
func (s *Service) replayNetwork(ctx context.Context, user string, p *sqlite.Replay) (any, error) {
	if p.Kind == "provider_accounts" {
		return s.Account(ctx, user, p.ID)
	}
	var v struct {
		Error *domain.Error `json:"error"`
	}
	if json.Unmarshal(p.Response, &v) == nil && v.Error != nil {
		v.Error.HTTPStatus = p.Status
		return nil, v.Error
	}
	return nil, domain.Conflict("该命令需要重新读取当前状态")
}
func (s *Service) emit(ctx context.Context, t *sqlite.Tx, user, account, task, resource, kind string, data map[string]any) error {
	return t.Emit(ctx, domain.Event{EventID: auth.ID("evt_"), Type: kind, OccurredAt: s.clock(), AccountID: optional(account), TaskID: optional(task), ResourceID: resource, Data: data}, user)
}
func optional(v string) *string {
	if v == "" {
		return nil
	}
	return &v
}

func (s *Service) Get(ctx context.Context, user, kind, id string) (any, error) {
	r, e := s.DB.Get(ctx, kind, id, user)
	if e != nil {
		return nil, e
	}
	var out any
	if e = json.Unmarshal(r.Data, &out); e != nil {
		return nil, e
	}
	if kind == "booking_plans" {
		m := out.(map[string]any)
		var p domain.Plan
		r.Decode(&p)
		a, e := s.account(ctx, user, r.AccountID, false)
		if e != nil {
			return nil, e
		}
		m["expired"] = !s.clock().Before(p.ExpiresAt) || a.Generation != r.Generation
	}
	return out, nil
}
func (s *Service) List(ctx context.Context, user, kind string, q sqlite.ListQuery, cursor string, limit int, scope string) (domain.Page, error) {
	page := domain.Page{Items: []any{}}
	if limit < 1 || limit > 100 {
		return page, domain.Invalid("limit 须为 1–100")
	}
	if kind == "schedules" || kind == "devices" {
		q.ExcludeDeleted = true
	}
	if q.Account != "" {
		if _, e := s.account(ctx, user, q.Account, true); e != nil {
			return page, e
		}
	}
	if cursor != "" {
		c, e := auth.DecodeCursor(s.Config.FingerprintKey, cursor, user, scope)
		if e != nil {
			return page, e
		}
		q.AfterAt = c.At
		q.AfterID = c.ID
	}
	q.Limit = limit + 1
	rows, e := s.DB.List(ctx, kind, user, q)
	if e != nil {
		return page, e
	}
	if len(rows) > limit {
		r := rows[limit-1]
		page.NextCursor = ptr(auth.EncodeCursor(s.Config.FingerprintKey, auth.Cursor{Scope: scope, User: user, At: r.CreatedAt.UnixMilli(), ID: r.ID}))
		rows = rows[:limit]
	}
	for _, r := range rows {
		var v any
		if e = json.Unmarshal(r.Data, &v); e != nil {
			return page, e
		}
		page.Items = append(page.Items, v)
	}
	return page, nil
}
