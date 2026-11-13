CREATE TABLE schedules (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), account_id TEXT REFERENCES provider_accounts(id),
  parent_id TEXT, task_id TEXT, schedule_id TEXT, upstream_id TEXT,
  status TEXT NOT NULL, revision INTEGER NOT NULL, generation INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER, deadline_at INTEGER, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data))
);
CREATE TABLE booking_plans (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), account_id TEXT NOT NULL REFERENCES provider_accounts(id),
  parent_id TEXT, task_id TEXT, schedule_id TEXT, upstream_id TEXT,
  status TEXT NOT NULL CHECK(status IN ('active','deleted')), revision INTEGER NOT NULL, generation INTEGER NOT NULL,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER, deadline_at INTEGER, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data))
);
CREATE TABLE tasks (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), account_id TEXT NOT NULL REFERENCES provider_accounts(id),
  parent_id TEXT REFERENCES booking_attempts(id), task_id TEXT, schedule_id TEXT REFERENCES schedules(id), upstream_id TEXT,
  status TEXT NOT NULL CHECK(status IN ('scheduled','paused','waiting_open','authenticating','planning','verifying','submitting','reconciling','retry_wait','succeeded','failed','cancelled','expired')),
  revision INTEGER NOT NULL, generation INTEGER NOT NULL,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER NOT NULL, deadline_at INTEGER NOT NULL, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data)), CHECK(run_at < deadline_at)
);
CREATE TABLE booking_attempts (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), account_id TEXT NOT NULL REFERENCES provider_accounts(id),
  parent_id TEXT NOT NULL REFERENCES booking_plans(id), task_id TEXT REFERENCES tasks(id), schedule_id TEXT, upstream_id TEXT,
  status TEXT NOT NULL CHECK(status IN ('queued','planning','awaiting_challenge','verifying','submitting','reconciling','succeeded','failed','cancelled','expired')),
  revision INTEGER NOT NULL, generation INTEGER NOT NULL,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER, deadline_at INTEGER, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data))
);
CREATE UNIQUE INDEX one_active_attempt_per_plan ON booking_attempts(parent_id) WHERE status NOT IN ('succeeded','failed','cancelled','expired');
CREATE INDEX attempts_task ON booking_attempts(task_id, created_at, id);
CREATE TABLE reservations (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), account_id TEXT NOT NULL REFERENCES provider_accounts(id),
  parent_id TEXT, task_id TEXT, schedule_id TEXT, upstream_id TEXT NOT NULL,
  status TEXT NOT NULL, revision INTEGER NOT NULL, generation INTEGER NOT NULL,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER, deadline_at INTEGER, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data)), UNIQUE(account_id, upstream_id)
);
CREATE TABLE reservation_operations (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), account_id TEXT NOT NULL REFERENCES provider_accounts(id),
  parent_id TEXT NOT NULL REFERENCES reservations(id), task_id TEXT, schedule_id TEXT, upstream_id TEXT,
  status TEXT NOT NULL CHECK(status IN ('queued','running','reconciling','succeeded','failed')),
  revision INTEGER NOT NULL, generation INTEGER NOT NULL,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER, deadline_at INTEGER, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data))
);
CREATE TABLE account_execution_leases (
  account_id TEXT PRIMARY KEY REFERENCES provider_accounts(id), holder_kind TEXT NOT NULL, holder_id TEXT NOT NULL,
  owner TEXT NOT NULL, lease_until INTEGER NOT NULL, generation INTEGER NOT NULL,
  uncertain INTEGER NOT NULL DEFAULT 0 CHECK(uncertain IN (0,1))
);
CREATE TABLE school_operations (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), account_id TEXT NOT NULL REFERENCES provider_accounts(id),
  resource_kind TEXT NOT NULL CHECK(resource_kind IN ('booking_attempts','reservation_operations')),
  resource_id TEXT NOT NULL UNIQUE, holder_id TEXT NOT NULL, account_generation INTEGER NOT NULL, fence INTEGER NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('submitting','reconciling','succeeded','failed')),
  request_snapshot TEXT NOT NULL CHECK(json_valid(request_snapshot)), created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX one_unknown_write_per_account ON school_operations(account_id) WHERE status IN ('submitting','reconciling');
CREATE TABLE schedule_occurrences (
  occurrence_key TEXT PRIMARY KEY, schedule_id TEXT NOT NULL REFERENCES schedules(id),
  task_id TEXT NOT NULL UNIQUE REFERENCES tasks(id), run_at INTEGER NOT NULL
);
CREATE INDEX schedules_due ON schedules(status, next_at);
CREATE INDEX tasks_due ON tasks(status, next_at, run_at, lease_until);
CREATE INDEX tasks_user ON tasks(user_id, created_at DESC, id DESC);
CREATE INDEX tasks_schedule ON tasks(schedule_id, created_at DESC, id DESC);
CREATE INDEX plans_user ON booking_plans(user_id, created_at DESC, id DESC);
CREATE INDEX attempts_due ON booking_attempts(status, next_at, lease_until);
CREATE INDEX attempts_user ON booking_attempts(user_id, created_at DESC, id DESC);
CREATE INDEX operations_due ON reservation_operations(status, next_at, lease_until);
CREATE INDEX operations_user ON reservation_operations(user_id, created_at DESC, id DESC);
CREATE INDEX reservations_user ON reservations(user_id, created_at DESC, id DESC);
CREATE TABLE challenges (
  id TEXT PRIMARY KEY, type TEXT NOT NULL CHECK(type IN ('login','booking')), provider_id TEXT NOT NULL,
  identity TEXT NOT NULL, user_id TEXT REFERENCES users(id), account_id TEXT REFERENCES provider_accounts(id),
  attempt_id TEXT REFERENCES booking_attempts(id), generation INTEGER NOT NULL, plan_revision INTEGER NOT NULL,
  version INTEGER NOT NULL, status TEXT NOT NULL CHECK(status IN ('active','busy','consumed','expired')),
  proof_hash TEXT NOT NULL, expires_at INTEGER NOT NULL, data TEXT NOT NULL CHECK(json_valid(data)),
  secret TEXT NOT NULL CHECK(json_valid(secret)), created_at INTEGER NOT NULL
);
CREATE INDEX challenge_attempt ON challenges(attempt_id, status, created_at DESC);
