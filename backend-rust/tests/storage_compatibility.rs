use libseat_server::{
    crypto::{self, Cipher, Cursor},
    database::{self, ListQuery, Readers},
};
use rusqlite::{Connection, params};
use serde_json::json;
use std::collections::HashMap;

fn fixture() -> (tempfile::TempDir, std::path::PathBuf, Connection) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("test.db");
    let c = Connection::open(&path).unwrap();
    c.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE schema_migrations(version TEXT PRIMARY KEY,checksum TEXT,applied_at INTEGER);").unwrap();
    for sql in [
        include_str!("../migrations/001_identity.sql"),
        include_str!("../migrations/002_execution.sql"),
        include_str!("../migrations/003_events.sql"),
        include_str!("../migrations/004_schedule_skips.sql"),
    ] {
        c.execute_batch(sql).unwrap();
    }
    for user in ["u1", "u2"] {
        c.execute(
            "INSERT INTO users VALUES(?,'Test','Asia/Shanghai',1,1700000000000)",
            [user],
        )
        .unwrap();
    }
    c.execute("INSERT INTO provider_accounts(id,user_id,provider_id,school_username,school_user_id,session_status,credentials_stored,created_at) VALUES('a1','u1','lnu','12345','school1','active',1,1700000000000)",[]).unwrap();
    (dir, path, c)
}
#[tokio::test]
async fn readers_observe_revocation_and_cannot_write() {
    let (_dir, path, c) = fixture();
    let token = "test-token-abcdefghijklmnopqrstuvwxyz123456789";
    c.execute("INSERT INTO app_sessions(id,user_id,device_id,family_id,access_hash,access_expires_at,created_at,last_seen_at,expires_at) VALUES('s1','u1','d1','f1',?,4102444800000,1700000000000,1700000000000,4102444800000)",[crypto::hash(token)]).unwrap();
    let readers = Readers::open(&path, 2).unwrap();
    assert_eq!(
        readers
            .run(move |c| database::authenticate(c, token))
            .await
            .unwrap()
            .user,
        "u1"
    );
    c.execute(
        "UPDATE app_sessions SET revoked_at=1700000001000 WHERE id='s1'",
        [],
    )
    .unwrap();
    assert_eq!(
        readers
            .run(move |c| database::authenticate(c, token))
            .await
            .unwrap_err()
            .code,
        "APP_SESSION_EXPIRED"
    );
    readers
        .run(|c| {
            assert!(c.execute("DELETE FROM users", []).is_err());
            Ok(())
        })
        .await
        .unwrap();
}
#[test]
fn ownership_and_mask_match_go() {
    let (_dir, _path, c) = fixture();
    assert_eq!(
        database::account(&c, "u1", "a1", true).unwrap()["school_username_masked"],
        "12**45"
    );
    assert_eq!(
        database::account(&c, "u2", "a1", true).unwrap_err().code,
        "RESOURCE_NOT_FOUND"
    );
}
#[test]
fn cursor_is_bound_to_user_query_and_signature() {
    let key = [7; 32];
    let c = Cursor {
        scope: "/api/v1/tasks?status=paused".into(),
        user: "u1".into(),
        at: 1700000000000,
        id: "tsk_1".into(),
    };
    let text = crypto::encode_cursor(&key, &c);
    assert_eq!(
        crypto::decode_cursor(&key, &text, "u1", &c.scope)
            .unwrap()
            .id,
        "tsk_1"
    );
    assert!(crypto::decode_cursor(&key, &text, "u2", &c.scope).is_err());
    assert!(crypto::decode_cursor(&key, &text, "u1", "/api/v1/tasks?").is_err());
    assert!(crypto::decode_cursor(&[8; 32], &text, "u1", &c.scope).is_err());
    assert_eq!(
        crypto::aad("u", "a", "lnu", "token"),
        br#"["libseat:v1","u","a","lnu","token"]"#
    );
}
#[test]
fn pagination_orders_equal_timestamps_and_filters_before_limit() {
    let (_dir, _path, c) = fixture();
    let key = [8; 32];
    for (id, status) in [
        ("sch_a", "enabled"),
        ("sch_b", "disabled"),
        ("sch_c", "enabled"),
    ] {
        c.execute("INSERT INTO schedules(id,user_id,account_id,status,revision,created_at,updated_at,data) VALUES(?,'u1','a1',?,1,1700000000000,1700000000000,?)",params![id,status,json!({"id":id,"revision":1}).to_string()]).unwrap();
    }
    let query = || ListQuery {
        status: Some("enabled".into()),
        limit: 1,
        scope: "/api/v1/schedules?enabled=true".into(),
        ..Default::default()
    };
    let first = database::list(&c, "schedules", "u1", query(), &key).unwrap();
    assert_eq!(first["items"][0]["id"], "sch_c");
    let mut next = query();
    next.cursor = Some(first["next_cursor"].as_str().unwrap().into());
    let last = database::list(&c, "schedules", "u1", next, &key).unwrap();
    assert_eq!(last["items"][0]["id"], "sch_a");
    assert!(last["next_cursor"].is_null());
    let decoded: serde_json::Value =
        serde_json::from_str(&database::raw_list(&c, "schedules", "u1", query(), &key).unwrap())
            .unwrap();
    assert_eq!(decoded, first);
}
#[test]
fn aes256_gcm_nist_vector_and_authentication() {
    // NIST SP 800-38D all-zero key/nonce/plaintext, 128-bit GCM tag.
    let decode = |s: &str| {
        s.as_bytes()
            .as_chunks::<2>()
            .0
            .iter()
            .map(|p| u8::from_str_radix(std::str::from_utf8(p).unwrap(), 16).unwrap())
            .collect::<Vec<_>>()
    };
    let cipher = Cipher::new(HashMap::from([("v1".into(), vec![0; 32])])).unwrap();
    let encrypted = decode("cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919");
    assert_eq!(
        cipher.open("v1", &[0; 12], &encrypted, &[]).unwrap(),
        vec![0; 16]
    );
    assert!(
        cipher
            .open("v1", &[0; 12], &encrypted, b"wrong context")
            .is_err()
    );
    assert!(cipher.open("absent", &[0; 12], &encrypted, &[]).is_err());
    assert!(cipher.open("v1", &[0; 11], &encrypted, &[]).is_err());
}
