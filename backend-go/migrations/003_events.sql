CREATE TABLE preferences (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL UNIQUE REFERENCES users(id), account_id TEXT,
  parent_id TEXT, task_id TEXT, schedule_id TEXT, upstream_id TEXT,
  status TEXT NOT NULL, revision INTEGER NOT NULL, generation INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER, deadline_at INTEGER, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data))
);
CREATE TABLE notification_preferences (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL UNIQUE REFERENCES users(id), account_id TEXT,
  parent_id TEXT, task_id TEXT, schedule_id TEXT, upstream_id TEXT,
  status TEXT NOT NULL, revision INTEGER NOT NULL, generation INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER, deadline_at INTEGER, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data))
);
CREATE TABLE events (
  seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, user_id TEXT NOT NULL REFERENCES users(id),
  account_id TEXT REFERENCES provider_accounts(id), task_id TEXT REFERENCES tasks(id), resource_id TEXT NOT NULL,
  type TEXT NOT NULL, data TEXT NOT NULL CHECK(json_valid(data)), occurred_at INTEGER NOT NULL
);
CREATE INDEX events_user ON events(user_id, seq);
CREATE INDEX events_task ON events(task_id, seq);
CREATE TABLE event_positions (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), seq INTEGER NOT NULL UNIQUE, occurred_at INTEGER NOT NULL
);
CREATE TABLE outbox (
  id INTEGER PRIMARY KEY AUTOINCREMENT, event_id TEXT NOT NULL UNIQUE REFERENCES events(id),
  state TEXT NOT NULL CHECK(state IN ('queued','delivered')), attempts INTEGER NOT NULL DEFAULT 0,
  next_at INTEGER NOT NULL, delivered_at INTEGER
);
CREATE INDEX outbox_due ON outbox(state, next_at);
CREATE TABLE devices (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), account_id TEXT,
  parent_id TEXT, task_id TEXT, schedule_id TEXT, upstream_id TEXT NOT NULL,
  status TEXT NOT NULL, revision INTEGER NOT NULL, generation INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER, deadline_at INTEGER, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data)), UNIQUE(user_id, upstream_id)
);
CREATE TABLE device_credentials (
  device_id TEXT PRIMARY KEY REFERENCES devices(id), key_id TEXT NOT NULL, nonce BLOB NOT NULL, ciphertext BLOB NOT NULL
);
CREATE TABLE notifications (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), account_id TEXT REFERENCES provider_accounts(id),
  parent_id TEXT, task_id TEXT REFERENCES tasks(id), schedule_id TEXT, upstream_id TEXT NOT NULL,
  status TEXT NOT NULL, revision INTEGER NOT NULL, generation INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, run_at INTEGER, deadline_at INTEGER, next_at INTEGER,
  lease_owner TEXT NOT NULL DEFAULT '', lease_until INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
  data TEXT NOT NULL CHECK(json_valid(data)), private_data TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(private_data)), UNIQUE(user_id, upstream_id)
);
CREATE INDEX notifications_user ON notifications(user_id, status, created_at DESC, id DESC);
CREATE INDEX devices_user ON devices(user_id, created_at DESC, id DESC);
