CREATE TABLE users (
  id TEXT PRIMARY KEY, display_name TEXT NOT NULL, timezone TEXT NOT NULL,
  revision INTEGER NOT NULL CHECK (revision > 0), created_at INTEGER NOT NULL
);
CREATE TABLE provider_accounts (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), provider_id TEXT NOT NULL,
  school_username TEXT NOT NULL, school_user_id TEXT NOT NULL,
  generation INTEGER NOT NULL DEFAULT 1 CHECK (generation > 0), revision INTEGER NOT NULL DEFAULT 1,
  session_status TEXT NOT NULL CHECK (session_status IN ('active','expired','unknown','deleted')),
  credentials_stored INTEGER NOT NULL CHECK (credentials_stored IN (0,1)),
  session_checked_at INTEGER, created_at INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0,
  UNIQUE (provider_id, school_username)
);
CREATE INDEX accounts_user ON provider_accounts(user_id, created_at, id);
CREATE TABLE encrypted_credentials (
  account_id TEXT NOT NULL REFERENCES provider_accounts(id), kind TEXT NOT NULL CHECK (kind IN ('password','token')),
  key_id TEXT NOT NULL, nonce BLOB NOT NULL, ciphertext BLOB NOT NULL, updated_at INTEGER NOT NULL,
  PRIMARY KEY (account_id, kind)
);
CREATE TABLE app_sessions (
  id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id), device_id TEXT NOT NULL,
  family_id TEXT NOT NULL UNIQUE, access_hash TEXT NOT NULL UNIQUE, access_expires_at INTEGER NOT NULL,
  created_at INTEGER NOT NULL, last_seen_at INTEGER NOT NULL, expires_at INTEGER NOT NULL, revoked_at INTEGER
);
CREATE INDEX sessions_user ON app_sessions(user_id, created_at, id);
CREATE TABLE refresh_tokens (
  token_hash TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES app_sessions(id),
  family_id TEXT NOT NULL, expires_at INTEGER NOT NULL, consumed_at INTEGER
);
CREATE INDEX refresh_family ON refresh_tokens(family_id);
CREATE TABLE login_guards (
  identity TEXT PRIMARY KEY, owner TEXT NOT NULL DEFAULT '', active_until INTEGER NOT NULL DEFAULT 0,
  failures INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE event_tickets (
  token_hash TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id),
  session_id TEXT NOT NULL REFERENCES app_sessions(id), expires_at INTEGER NOT NULL, consumed_at INTEGER
);
CREATE TABLE idempotency_records (
  user_id TEXT NOT NULL REFERENCES users(id), method TEXT NOT NULL, path TEXT NOT NULL, key TEXT NOT NULL,
  fingerprint TEXT NOT NULL, resource_kind TEXT NOT NULL, resource_id TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('pending','complete')), response_status INTEGER NOT NULL,
  response TEXT CHECK (response IS NULL OR json_valid(response)), created_at INTEGER NOT NULL, completed_at INTEGER,
  PRIMARY KEY (user_id, method, path, key)
);
