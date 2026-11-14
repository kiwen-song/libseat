package sqlite_test

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
)

func database(t *testing.T) *sqlite.Store {
	t.Helper()
	db, e := sqlite.Open(filepath.Join(t.TempDir(), "test.db"))
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { db.Close() })
	if e = db.Migrate(context.Background()); e != nil {
		t.Fatal(e)
	}
	return db
}
func seed(t *testing.T, db *sqlite.Store) string {
	t.Helper()
	ctx := context.Background()
	now := time.Now().UTC()
	id := "task-1"
	e := db.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.InsertUser(ctx, domain.User{ID: "user", DisplayName: "test", Timezone: "Asia/Shanghai", Revision: 1, CreatedAt: now}); e != nil {
			return e
		}
		if e := tx.InsertAccount(ctx, domain.ProviderAccount{ID: "account", UserID: "user", ProviderID: "lnu", Username: "synthetic", SchoolUserID: "up-user", Generation: 1, Revision: 1, SessionStatus: "active", CreatedAt: now}); e != nil {
			return e
		}
		deadline := now.Add(time.Hour)
		v := domain.Task{ID: id, Revision: 1, Status: "scheduled", RunAt: now, DeadlineAt: deadline}
		r := sqlite.NewRecord("tasks", id, "user", "account", "scheduled", v, now)
		r.RunAt = &now
		r.DeadlineAt = &deadline
		return tx.Insert(ctx, &r)
	})
	if e != nil {
		t.Fatal(e)
	}
	return id
}
func TestMigrationChecksumWALForeignKeysAndBackup(t *testing.T) {
	db := database(t)
	ctx := context.Background()
	if e := db.Migrate(ctx); e != nil {
		t.Fatal(e)
	}
	var mode string
	var fk int
	if e := db.Row(ctx, "PRAGMA journal_mode").Scan(&mode); e != nil || mode != "wal" {
		t.Fatal(mode, e)
	}
	if e := db.Row(ctx, "PRAGMA foreign_keys").Scan(&fk); e != nil || fk != 1 {
		t.Fatal(fk, e)
	}
	seed(t, db)
	backup := filepath.Join(t.TempDir(), "snapshot.db")
	if e := db.Backup(ctx, backup); e != nil {
		t.Fatal(e)
	}
	restored, e := sqlite.Open(backup)
	if e != nil {
		t.Fatal(e)
	}
	defer restored.Close()
	if _, e = restored.Get(ctx, "tasks", "task-1", "user"); e != nil {
		t.Fatal(e)
	}
	if e = db.Backup(ctx, backup); e == nil {
		t.Fatal("overwrote backup")
	}
	db.Transaction(ctx, func(tx *sqlite.Tx) error {
		_, e := tx.Exec(ctx, "UPDATE schema_migrations SET checksum='tampered' WHERE version='001_identity.sql'")
		return e
	})
	if e = db.Migrate(ctx); e == nil {
		t.Fatal("checksum change accepted")
	}
}
func TestAtomicClaimAccountExclusionAndFencing(t *testing.T) {
	db := database(t)
	id := seed(t, db)
	ctx := context.Background()
	now := time.Now().UTC()
	lease, e := db.Claim(ctx, "tasks", id, "owner-a", now, time.Second)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = db.Claim(ctx, "tasks", id, "owner-b", now, time.Second); e == nil {
		t.Fatal("simultaneous claim accepted")
	}
	newLease, e := db.Claim(ctx, "tasks", id, "owner-b", now.Add(2*time.Second), time.Second)
	if e != nil {
		t.Fatal(e)
	}
	if newLease.Fence <= lease.Fence || newLease.AccountFence <= lease.AccountFence {
		t.Fatal("fence did not increase")
	}
	if e = db.Transaction(ctx, func(tx *sqlite.Tx) error { return tx.CheckLease(ctx, lease, now.Add(2*time.Second)) }); e == nil {
		t.Fatal("stale fence accepted")
	}
	if e = db.Transaction(ctx, func(tx *sqlite.Tx) error { return tx.CheckLease(ctx, newLease, now.Add(2*time.Second)) }); e != nil {
		t.Fatal(e)
	}
}
func TestUnknownLedgerRetainsAccountAcrossLeaseExpiry(t *testing.T) {
	db := database(t)
	id := seed(t, db)
	ctx := context.Background()
	now := time.Now().UTC()
	lease, e := db.Claim(ctx, "tasks", id, "owner", now, time.Second)
	if e != nil {
		t.Fatal(e)
	}
	e = db.Transaction(ctx, func(tx *sqlite.Tx) error {
		return tx.StartLedger(ctx, lease, sqlite.Ledger{ID: "ledger", UserID: "user", AccountID: "account", ResourceKind: "booking_attempts", ResourceID: "attempt", AccountGeneration: 1, Snapshot: []byte(`{"actual":{}}`)}, now)
	})
	if e != nil {
		t.Fatal(e)
	}
	if e = db.Yield(ctx, lease, true); e != nil {
		t.Fatal(e)
	}
	busy, e := db.AccountBusy(ctx, "account")
	if e != nil || !busy {
		t.Fatal("unknown write lock was released", e)
	}
	if e = db.TakeAccount(ctx, "account", "unrelated", "other", now.Add(time.Hour), time.Second); e == nil {
		t.Fatal("expired lease bypassed unknown ledger")
	}
}
func TestEventsOutboxRollbackTogether(t *testing.T) {
	db := database(t)
	seed(t, db)
	ctx := context.Background()
	e := db.Transaction(ctx, func(tx *sqlite.Tx) error {
		if e := tx.Emit(ctx, domain.Event{EventID: "event", Type: "task.created", OccurredAt: time.Now(), ResourceID: "task-1", Data: map[string]any{}}, "user"); e != nil {
			return e
		}
		return domain.Invalid("force rollback")
	})
	if e == nil {
		t.Fatal("expected rollback")
	}
	for _, table := range []string{"events", "outbox", "event_positions"} {
		var n int
		db.Row(ctx, "SELECT count(*) FROM "+table).Scan(&n)
		if n != 0 {
			t.Fatal(table, n)
		}
	}
}
