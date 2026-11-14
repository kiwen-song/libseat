package sqlite

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/migrations"
	_ "modernc.org/sqlite"
)

type Store struct {
	reader, writer *sql.DB
	path           string
}
type Tx struct{ tx *sql.Tx }

func Open(path string) (*Store, error) {
	if path == "" || path == ":memory:" {
		return nil, fmt.Errorf("use a filesystem database, including in tests")
	}
	abs, e := filepath.Abs(path)
	if e != nil {
		return nil, e
	}
	if e = os.MkdirAll(filepath.Dir(abs), 0700); e != nil {
		return nil, e
	}
	u := url.URL{Scheme: "file", Path: abs}
	q := url.Values{}
	q.Add("_pragma", "foreign_keys(1)")
	q.Add("_pragma", "busy_timeout(5000)")
	q.Add("_pragma", "journal_mode(WAL)")
	q.Add("_pragma", "synchronous(FULL)")
	q.Set("_txlock", "immediate")
	u.RawQuery = q.Encode()
	w, e := sql.Open("sqlite", u.String())
	if e != nil {
		return nil, e
	}
	w.SetMaxOpenConns(1)
	if e = w.Ping(); e != nil {
		w.Close()
		return nil, e
	}
	r, e := sql.Open("sqlite", u.String())
	if e != nil {
		w.Close()
		return nil, e
	}
	r.SetMaxOpenConns(4)
	if e = os.Chmod(abs, 0600); e != nil {
		r.Close()
		w.Close()
		return nil, e
	}
	return &Store{r, w, abs}, nil
}
func (s *Store) Close() error                   { a := s.reader.Close(); b := s.writer.Close(); return errors.Join(a, b) }
func (s *Store) Ping(ctx context.Context) error { return s.reader.PingContext(ctx) }
func (s *Store) Transaction(ctx context.Context, fn func(*Tx) error) error {
	t, e := s.writer.BeginTx(ctx, nil)
	if e != nil {
		return e
	}
	defer t.Rollback()
	if e = fn(&Tx{t}); e != nil {
		return e
	}
	return t.Commit()
}
func (t *Tx) Exec(ctx context.Context, q string, args ...any) (sql.Result, error) {
	return t.tx.ExecContext(ctx, q, args...)
}
func (t *Tx) Row(ctx context.Context, q string, args ...any) *sql.Row {
	return t.tx.QueryRowContext(ctx, q, args...)
}
func (t *Tx) Rows(ctx context.Context, q string, args ...any) (*sql.Rows, error) {
	return t.tx.QueryContext(ctx, q, args...)
}
func (s *Store) Row(ctx context.Context, q string, args ...any) *sql.Row {
	return s.reader.QueryRowContext(ctx, q, args...)
}
func (s *Store) Rows(ctx context.Context, q string, args ...any) (*sql.Rows, error) {
	return s.reader.QueryContext(ctx, q, args...)
}

func (s *Store) Migrate(ctx context.Context) error {
	if _, e := s.writer.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations (version TEXT PRIMARY KEY, checksum TEXT NOT NULL, applied_at INTEGER NOT NULL)`); e != nil {
		return e
	}
	files, e := migrations.Files.ReadDir(".")
	if e != nil {
		return e
	}
	for _, f := range files {
		if !strings.HasSuffix(f.Name(), ".sql") {
			continue
		}
		b, e := migrations.Files.ReadFile(f.Name())
		if e != nil {
			return e
		}
		h := sha256.Sum256(b)
		checksum := hex.EncodeToString(h[:])
		e = s.Transaction(ctx, func(t *Tx) error {
			var old string
			err := t.Row(ctx, "SELECT checksum FROM schema_migrations WHERE version=?", f.Name()).Scan(&old)
			if err == nil {
				if old != checksum {
					return fmt.Errorf("migration checksum mismatch: %s", f.Name())
				}
				return nil
			}
			if !errors.Is(err, sql.ErrNoRows) {
				return err
			}
			if _, err = t.Exec(ctx, string(b)); err != nil {
				return fmt.Errorf("migration %s: %w", f.Name(), err)
			}
			_, err = t.Exec(ctx, "INSERT INTO schema_migrations VALUES(?,?,?)", f.Name(), checksum, time.Now().UnixMilli())
			return err
		})
		if e != nil {
			return e
		}
	}
	return nil
}

// VACUUM INTO obtains a consistent online snapshot including committed WAL data.
// The target must not exist; master keys are intentionally not part of this file.
func (s *Store) Backup(ctx context.Context, target string) error {
	abs, e := filepath.Abs(target)
	if e != nil {
		return e
	}
	if abs == s.path {
		return fmt.Errorf("backup target equals source")
	}
	if _, e = os.Stat(abs); !errors.Is(e, os.ErrNotExist) {
		return fmt.Errorf("backup target must not exist")
	}
	if e = os.MkdirAll(filepath.Dir(abs), 0700); e != nil {
		return e
	}
	_, e = s.writer.ExecContext(ctx, "VACUUM INTO ?", abs)
	if e != nil {
		return e
	}
	return os.Chmod(abs, 0600)
}

var tables = map[string]bool{
	"booking_plans": true, "booking_attempts": true, "tasks": true, "schedules": true, "reservations": true, "reservation_operations": true,
	"preferences": true, "notification_preferences": true, "devices": true, "notifications": true,
}

func table(name string) string {
	if !tables[name] {
		panic("invalid internal repository table")
	}
	return name
}

type Record struct {
	Kind, ID, UserID, AccountID, ParentID, TaskID, ScheduleID, UpstreamID, Status string
	Revision, Generation                                                          int64
	CreatedAt, UpdatedAt                                                          time.Time
	RunAt, DeadlineAt, NextAt                                                     *time.Time
	LeaseOwner                                                                    string
	LeaseUntil, Fence                                                             int64
	Data, Private                                                                 json.RawMessage
}

const columns = "id,user_id,account_id,parent_id,task_id,schedule_id,upstream_id,status,revision,generation,created_at,updated_at,run_at,deadline_at,next_at,lease_owner,lease_until,fence,data,private_data"

type scanner interface{ Scan(...any) error }

func scanRecord(row scanner, kind string) (Record, error) {
	r := Record{Kind: kind}
	var account, parent, task, schedule, upstream sql.NullString
	var created, updated int64
	var run, deadline, next sql.NullInt64
	var data, private []byte
	e := row.Scan(&r.ID, &r.UserID, &account, &parent, &task, &schedule, &upstream, &r.Status, &r.Revision, &r.Generation, &created, &updated, &run, &deadline, &next, &r.LeaseOwner, &r.LeaseUntil, &r.Fence, &data, &private)
	if errors.Is(e, sql.ErrNoRows) {
		return r, domain.NotFound()
	}
	if e != nil {
		return r, e
	}
	r.Data, r.Private = data, private
	r.AccountID = account.String
	r.ParentID = parent.String
	r.TaskID = task.String
	r.ScheduleID = schedule.String
	r.UpstreamID = upstream.String
	r.CreatedAt = time.UnixMilli(created).UTC()
	r.UpdatedAt = time.UnixMilli(updated).UTC()
	r.RunAt = fromNull(run)
	r.DeadlineAt = fromNull(deadline)
	r.NextAt = fromNull(next)
	return r, nil
}
func fromNull(t sql.NullInt64) *time.Time {
	if !t.Valid {
		return nil
	}
	v := time.UnixMilli(t.Int64).UTC()
	return &v
}
func nullable(s string) any {
	if s == "" {
		return nil
	}
	return s
}
func millis(t *time.Time) any {
	if t == nil {
		return nil
	}
	return t.UnixMilli()
}
func (r *Record) Set(v any) error {
	b, e := json.Marshal(v)
	if e != nil {
		return e
	}
	r.Data = b
	return nil
}
func (r Record) Decode(v any) error { return json.Unmarshal(r.Data, v) }
func (r *Record) prepare() error {
	if len(r.Private) == 0 {
		r.Private = json.RawMessage(`{}`)
	}
	var v map[string]any
	if e := json.Unmarshal(r.Data, &v); e != nil {
		return e
	}
	if _, ok := v["revision"]; ok {
		v["revision"] = r.Revision
	}
	if _, ok := v["status"]; ok {
		v["status"] = r.Status
	}
	if _, ok := v["updated_at"]; ok {
		v["updated_at"] = r.UpdatedAt.UTC()
	}
	if _, ok := v["next_attempt_at"]; ok {
		v["next_attempt_at"] = r.NextAt
	}
	b, e := json.Marshal(v)
	r.Data = b
	return e
}
func NewRecord(kind, id, user, account, status string, v any, now time.Time) Record {
	r := Record{Kind: kind, ID: id, UserID: user, AccountID: account, Status: status, Revision: 1, CreatedAt: now.UTC(), UpdatedAt: now.UTC()}
	if e := r.Set(v); e != nil {
		panic(e)
	}
	return r
}
func (t *Tx) Insert(ctx context.Context, r *Record) error {
	if e := r.prepare(); e != nil {
		return e
	}
	_, e := t.Exec(ctx, "INSERT INTO "+table(r.Kind)+" ("+columns+") VALUES ("+strings.TrimSuffix(strings.Repeat("?,", 20), ",")+")",
		r.ID, r.UserID, nullable(r.AccountID), nullable(r.ParentID), nullable(r.TaskID), nullable(r.ScheduleID), nullable(r.UpstreamID), r.Status, r.Revision, r.Generation, r.CreatedAt.UnixMilli(), r.UpdatedAt.UnixMilli(), millis(r.RunAt), millis(r.DeadlineAt), millis(r.NextAt), r.LeaseOwner, r.LeaseUntil, r.Fence, string(r.Data), string(r.Private))
	return e
}
func (t *Tx) Get(ctx context.Context, kind, id, user string) (Record, error) {
	q := "SELECT " + columns + " FROM " + table(kind) + " WHERE id=?"
	args := []any{id}
	if user != "" {
		q += " AND user_id=?"
		args = append(args, user)
	}
	return scanRecord(t.Row(ctx, q, args...), kind)
}
func (s *Store) Get(ctx context.Context, kind, id, user string) (Record, error) {
	q := "SELECT " + columns + " FROM " + table(kind) + " WHERE id=?"
	args := []any{id}
	if user != "" {
		q += " AND user_id=?"
		args = append(args, user)
	}
	return scanRecord(s.Row(ctx, q, args...), kind)
}

func (t *Tx) Update(ctx context.Context, r *Record, now time.Time) error {
	old := r.Revision
	r.Revision++
	r.UpdatedAt = now.UTC()
	if e := r.prepare(); e != nil {
		return e
	}
	res, e := t.Exec(ctx, "UPDATE "+table(r.Kind)+" SET status=?,revision=?,generation=?,updated_at=?,run_at=?,deadline_at=?,next_at=?,parent_id=?,task_id=?,schedule_id=?,data=?,private_data=? WHERE id=? AND user_id=? AND revision=?",
		r.Status, r.Revision, r.Generation, r.UpdatedAt.UnixMilli(), millis(r.RunAt), millis(r.DeadlineAt), millis(r.NextAt), nullable(r.ParentID), nullable(r.TaskID), nullable(r.ScheduleID), string(r.Data), string(r.Private), r.ID, r.UserID, old)
	if e != nil {
		return e
	}
	n, e := res.RowsAffected()
	if e != nil {
		return e
	}
	if n != 1 {
		return domain.Err(412, "REVISION_CONFLICT", "资源已更新，请重新读取")
	}
	return nil
}

type ListQuery struct {
	Account, Status, Parent, Task, Schedule, Date, RunFrom, RunUntil string
	ExcludeDeleted                                                   bool
	AfterAt                                                          int64
	AfterID                                                          string
	Limit                                                            int
}

func (s *Store) List(ctx context.Context, kind, user string, f ListQuery) ([]Record, error) {
	q := "SELECT " + columns + " FROM " + table(kind) + " WHERE user_id=?"
	args := []any{user}
	if f.ExcludeDeleted {
		q += " AND status<>'deleted'"
	}
	for _, p := range []struct{ col, val string }{{"account_id", f.Account}, {"status", f.Status}, {"parent_id", f.Parent}, {"task_id", f.Task}, {"schedule_id", f.Schedule}} {
		if p.val != "" {
			q += " AND " + p.col + "=?"
			args = append(args, p.val)
		}
	}
	if f.Date != "" {
		q += " AND json_extract(data,'$.booking_date')=?"
		args = append(args, f.Date)
	}
	for _, p := range []struct{ op, val string }{{">=", f.RunFrom}, {"<=", f.RunUntil}} {
		if p.val != "" {
			v, e := time.Parse(time.RFC3339, p.val)
			if e != nil {
				return nil, domain.Invalid("run_from/run_until 须为 RFC3339")
			}
			q += " AND run_at" + p.op + "?"
			args = append(args, v.UnixMilli())
		}
	}
	if f.AfterID != "" {
		q += " AND (created_at < ? OR (created_at=? AND id<?))"
		args = append(args, f.AfterAt, f.AfterAt, f.AfterID)
	}
	limit := f.Limit
	if limit <= 0 {
		limit = 20
	}
	q += " ORDER BY created_at DESC,id DESC LIMIT ?"
	args = append(args, limit)
	rows, e := s.Rows(ctx, q, args...)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []Record{}
	for rows.Next() {
		r, e := scanRecord(rows, kind)
		if e != nil {
			return nil, e
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
func (s *Store) Counts(ctx context.Context) (map[string]int64, error) {
	out := map[string]int64{}
	for _, name := range []string{"tasks", "booking_attempts", "reservation_operations"} {
		rows, e := s.Rows(ctx, "SELECT status,count(*) FROM "+name+" GROUP BY status")
		if e != nil {
			return nil, e
		}
		for rows.Next() {
			var status string
			var n int64
			if e = rows.Scan(&status, &n); e != nil {
				rows.Close()
				return nil, e
			}
			out[name+"_"+status] = n
		}
		e = rows.Err()
		rows.Close()
		if e != nil {
			return nil, e
		}
	}
	return out, nil
}
func (s *Store) Due(ctx context.Context, kind string, now time.Time, limit int) ([]string, error) {
	q := "SELECT id FROM " + table(kind) + " WHERE lease_until<=? AND status NOT IN ('paused','succeeded','failed','cancelled','expired','deleted') AND (next_at IS NULL OR next_at<=?) AND (run_at IS NULL OR run_at<=?)"
	if kind == "booking_attempts" {
		q += " AND task_id IS NULL AND status<>'awaiting_challenge'"
	}
	q += " ORDER BY COALESCE(next_at,run_at,created_at),id LIMIT ?"
	rows, e := s.Rows(ctx, q, now.UnixMilli(), now.UnixMilli(), now.UnixMilli(), limit)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	ids := []string{}
	for rows.Next() {
		var id string
		if e = rows.Scan(&id); e != nil {
			return nil, e
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}
func (s *Store) NextWake(ctx context.Context, now time.Time) time.Time {
	best := now.Add(time.Second)
	for _, kind := range []string{"tasks", "booking_attempts", "reservation_operations", "schedules"} {
		var n sql.NullInt64
		q := "SELECT min(COALESCE(next_at,run_at,created_at)) FROM " + kind + " WHERE status NOT IN ('paused','succeeded','failed','cancelled','expired','deleted','disabled') AND COALESCE(next_at,run_at,created_at)>?"
		if s.Row(ctx, q, now.UnixMilli()).Scan(&n) == nil && n.Valid {
			v := time.UnixMilli(n.Int64)
			if v.Before(best) {
				best = v
			}
		}
	}
	return best
}

// IsConstraint deliberately excludes SQL error text from client responses.
func IsConstraint(e error) bool {
	if e == nil {
		return false
	}
	type coder interface{ Code() int }
	var c coder
	if errors.As(e, &c) {
		return c.Code()&255 == 19
	}
	return false
}

func SortedKeys(m map[string]int64) []string {
	v := make([]string, 0, len(m))
	for k := range m {
		v = append(v, k)
	}
	sort.Strings(v)
	return v
}
