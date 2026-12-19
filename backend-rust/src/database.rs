use crate::{
    crypto::{self, Cursor},
    error::{ApiError, Result},
};
use chrono::{DateTime, SecondsFormat, Utc};
use rusqlite::{Connection, OpenFlags, OptionalExtension, params, types::Value as Sql};
use serde_json::{Value, json};
use std::{
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
    time::Duration,
};
use tokio::sync::oneshot;

type Job = Box<dyn FnOnce(&mut Connection) + Send>;
struct Inner {
    senders: Vec<mpsc::SyncSender<Job>>,
    next: AtomicUsize,
}
#[derive(Clone)]
pub struct Readers(Arc<Inner>);

impl Readers {
    pub fn open(path: &Path, count: usize) -> std::result::Result<Self, String> {
        let mut senders = Vec::new();
        for index in 0..count {
            let mut connection = Connection::open_with_flags(
                path,
                OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )
            .map_err(|_| "cannot open existing database read-only")?;

            connection
                .busy_timeout(Duration::from_secs(5))
                .map_err(|_| "cannot set busy timeout")?;

            connection.execute_batch("PRAGMA query_only=ON; PRAGMA foreign_keys=ON; PRAGMA cache_size=-2048; PRAGMA mmap_size=0;").map_err(|_|"cannot configure database reader")?;

            connection.set_prepared_statement_cache_capacity(64);
            connection
                .query_row("SELECT count(*) FROM schema_migrations", [], |r| {
                    r.get::<_, i64>(0)
                })
                .map_err(|_| "existing Go database has not been migrated")?;

            let (sender, receiver) = mpsc::sync_channel::<Job>(256);
            std::thread::Builder::new()
                .name(format!("sqlite-reader-{index}"))
                .spawn(move || {
                    for job in receiver {
                        job(&mut connection);
                    }
                })
                .map_err(|_| "cannot start database reader")?;

            senders.push(sender);
        }
        Ok(Self(Arc::new(Inner {
            senders,
            next: AtomicUsize::new(0),
        })))
    }
    pub async fn run<T: Send + 'static>(
        &self,
        f: impl FnOnce(&mut Connection) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let (tx, rx) = oneshot::channel();
        let job: Job = Box::new(move |c| {
            if !tx.is_closed() {
                let _ = tx.send(f(c));
            }
        });
        let index = self.0.next.fetch_add(1, Ordering::Relaxed) % self.0.senders.len();
        self.0.senders[index]
            .try_send(job)
            .map_err(|_| ApiError::new(503, "SERVICE_BUSY", "服务队列已满，请稍后重试"))?;

        rx.await.map_err(|_| ApiError::internal())?
    }
}

#[derive(Clone, Debug)]
pub struct Principal {
    pub user: String,
    pub session: String,
}
pub fn authenticate(c: &Connection, token: &str) -> Result<Principal> {
    c.prepare_cached("SELECT user_id,id FROM app_sessions WHERE access_hash=? AND access_expires_at>? AND revoked_at IS NULL")?.query_row(params![crypto::hash(token),Utc::now().timestamp_millis()],|r|Ok(Principal{user:r.get(0)?,session:r.get(1)?})).optional()?.ok_or_else(ApiError::expired)
}
pub fn timestamp(ms: i64) -> String {
    DateTime::from_timestamp_millis(ms)
        .unwrap_or(DateTime::<Utc>::UNIX_EPOCH)
        .to_rfc3339_opts(SecondsFormat::AutoSi, true)
}
pub fn user(c: &Connection, id: &str) -> Result<Value> {
    Ok(c.prepare_cached("SELECT id,display_name,timezone,revision,created_at FROM users WHERE id=?")?.query_row([id],|r|Ok(json!({"id":r.get::<_,String>(0)?,"display_name":r.get::<_,String>(1)?,"timezone":r.get::<_,String>(2)?,"revision":r.get::<_,i64>(3)?,"created_at":timestamp(r.get(4)?)})))?)
}
const ACCOUNT_COLUMNS: &str = "id,provider_id,school_username,session_status,credentials_stored,session_checked_at,revision,created_at,deleted";
fn account_row(r: &rusqlite::Row<'_>, ocr: bool) -> rusqlite::Result<Value> {
    let name = r.get::<_, String>(2)?.chars().collect::<Vec<_>>();
    let masked = if name.len() <= 4 {
        "*".repeat(name.len())
    } else {
        format!(
            "{}{}{}",
            name[..2].iter().collect::<String>(),
            "*".repeat((name.len() - 4).max(2)),
            name[name.len() - 2..].iter().collect::<String>()
        )
    };
    let stored = r.get::<_, bool>(4)?;

    Ok(
        json!({"id":r.get::<_,String>(0)?,"provider_id":r.get::<_,String>(1)?,"school_username_masked":masked,"session_status":r.get::<_,String>(3)?,"credentials_stored":stored,"auto_login_available":stored&&ocr,"session_checked_at":r.get::<_,Option<i64>>(5)?.map(timestamp),"revision":r.get::<_,i64>(6)?,"created_at":timestamp(r.get(7)?),"deleted":r.get::<_,bool>(8)?}),
    )
}
pub fn account(c: &Connection, user: &str, id: &str, ocr: bool) -> Result<Value> {
    Ok(c.prepare_cached(&format!(
        "SELECT {ACCOUNT_COLUMNS} FROM provider_accounts WHERE id=? AND user_id=?"
    ))?
    .query_row(params![id, user], |r| account_row(r, ocr))?)
}
pub fn accounts(c: &Connection, user: &str, ocr: bool) -> Result<Vec<Value>> {
    Ok(c.prepare_cached(&format!("SELECT {ACCOUNT_COLUMNS} FROM provider_accounts WHERE user_id=? AND deleted=0 ORDER BY created_at,id"))?.query_map([user],|r|account_row(r,ocr))?.collect::<std::result::Result<Vec<_>,_>>()?)
}
pub fn sessions(c: &Connection, p: &Principal) -> Result<Vec<Value>> {
    Ok(c.prepare_cached("SELECT id,device_id,created_at,last_seen_at,expires_at,revoked_at FROM app_sessions WHERE user_id=? ORDER BY created_at,id")?.query_map([&p.user],|r|{
        let id:String=r.get(0)?;


        Ok(json!({"id":id,"device_id":r.get::<_,String>(1)?,"created_at":timestamp(r.get(2)?),"last_seen_at":timestamp(r.get(3)?),"expires_at":timestamp(r.get(4)?),"revoked":r.get::<_,Option<i64>>(5)?.is_some(),"is_current":id==p.session}))
    })?.collect::<std::result::Result<Vec<_>,_>>()?)
}
pub fn resource(c: &Connection, table: &str, user: &str, id: &str) -> Result<Value> {
    if !matches!(
        table,
        "preferences"
            | "notification_preferences"
            | "tasks"
            | "schedules"
            | "booking_plans"
            | "booking_attempts"
            | "reservations"
            | "reservation_operations"
            | "devices"
            | "notifications"
    ) {
        return Err(ApiError::internal());
    }
    let (data, account, generation): (String, Option<String>, i64) = c
        .prepare_cached(&format!(
            "SELECT data,account_id,generation FROM {table} WHERE id=? AND user_id=?"
        ))?
        .query_row(params![id, user], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;

    let mut data: Value = serde_json::from_str(&data)?;

    if table == "booking_plans" {
        let (current, deleted): (i64, bool) = c
            .prepare_cached(
                "SELECT generation,deleted FROM provider_accounts WHERE id=? AND user_id=?",
            )?
            .query_row(params![account, user], |r| Ok((r.get(0)?, r.get(1)?)))?;

        if deleted {
            return Err(ApiError::not_found());
        }
        let expires = DateTime::parse_from_rfc3339(
            data["expires_at"].as_str().ok_or_else(ApiError::internal)?,
        )
        .map_err(|_| ApiError::internal())?;

        data["expired"] = json!(generation != current || Utc::now() >= expires);
    }
    Ok(data)
}

#[derive(Clone, Default)]
pub struct ListQuery {
    pub account: Option<String>,
    pub status: Option<String>,
    pub parent: Option<String>,
    pub schedule: Option<String>,
    pub run_from: Option<String>,
    pub run_until: Option<String>,
    pub limit: usize,
    pub cursor: Option<String>,
    pub scope: String,
}
pub fn list(c: &Connection, table: &str, user: &str, q: ListQuery, key: &[u8]) -> Result<Value> {
    let (items, next) = list_rows(c, table, user, q, key)?;
    let items = items
        .into_iter()
        .map(|v| serde_json::from_str::<Value>(&v))
        .collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(json!({"items":items,"next_cursor":next}))
}
pub fn raw_list(
    c: &Connection,
    table: &str,
    user: &str,
    q: ListQuery,
    key: &[u8],
) -> Result<String> {
    let (items, next) = list_rows(c, table, user, q, key)?;
    Ok(format!(
        "{{\"items\":[{}],\"next_cursor\":{}}}",
        items.join(","),
        serde_json::to_string(&next)?
    ))
}
fn list_rows(
    c: &Connection,
    table: &str,
    user: &str,
    q: ListQuery,
    key: &[u8],
) -> Result<(Vec<String>, Option<String>)> {
    if !matches!(
        table,
        "tasks"
            | "schedules"
            | "booking_attempts"
            | "reservation_operations"
            | "devices"
            | "notifications"
    ) {
        return Err(ApiError::internal());
    }
    if let Some(account_id) = &q.account {
        account(c, user, account_id, false)?;
    }
    let mut sql = format!("SELECT id,created_at,data FROM {table} WHERE user_id=?");
    let mut args = vec![Sql::Text(user.into())];
    for (column, value) in [
        ("account_id", q.account),
        ("status", q.status),
        ("parent_id", q.parent),
        ("schedule_id", q.schedule),
    ] {
        if let Some(value) = value {
            sql.push_str(&format!(" AND {column}=?"));
            args.push(Sql::Text(value));
        }
    }
    if matches!(table, "schedules" | "devices") {
        sql.push_str(" AND status<>'deleted'");
    }
    for (op, value) in [(">=", q.run_from), ("<=", q.run_until)] {
        if let Some(v) = value {
            let date = DateTime::parse_from_rfc3339(&v).map_err(|_| ApiError::invalid())?;

            sql.push_str(&format!(" AND run_at{op}?"));
            args.push(Sql::Integer(date.timestamp_millis()));
        }
    }
    if let Some(cursor) = q.cursor {
        let v = crypto::decode_cursor(key, &cursor, user, &q.scope)?;

        sql.push_str(" AND (created_at<? OR (created_at=? AND id<?))");
        args.extend([Sql::Integer(v.at), Sql::Integer(v.at), Sql::Text(v.id)]);
    }
    sql.push_str(" ORDER BY created_at DESC,id DESC LIMIT ?");
    args.push(Sql::Integer((q.limit + 1) as i64));
    let mut statement = c.prepare_cached(&sql)?;

    let mut rows = statement.query(rusqlite::params_from_iter(args))?;

    let mut items = Vec::with_capacity(q.limit);
    let mut last: Option<(String, i64)> = None;
    let mut next = None;
    while let Some(r) = rows.next()? {
        if items.len() == q.limit {
            if let Some((id, at)) = last.take() {
                next = Some(crypto::encode_cursor(
                    key,
                    &Cursor {
                        scope: q.scope.clone(),
                        user: user.into(),
                        id,
                        at,
                    },
                ));
            }
            break;
        }
        let id = r.get::<_, String>(0)?;
        let at = r.get::<_, i64>(1)?;
        items.push(r.get::<_, String>(2)?);
        last = Some((id, at));
    }
    Ok((items, next))
}
pub fn memory_page(mut items: Vec<Value>, user: &str, q: ListQuery, key: &[u8]) -> Result<Value> {
    let at = |v: &Value| {
        v["created_at"]
            .as_str()
            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
            .map(|d| d.timestamp_millis())
            .unwrap_or(-62135596800000)
    };
    items.sort_by(|a, b| {
        at(b)
            .cmp(&at(a))
            .then_with(|| b["id"].as_str().cmp(&a["id"].as_str()))
    });
    if let Some(cursor) = q.cursor {
        let c = crypto::decode_cursor(key, &cursor, user, &q.scope)?;

        items.retain(|v| {
            at(v) < c.at || (at(v) == c.at && v["id"].as_str().unwrap_or("") < c.id.as_str())
        });
    }
    let next = if items.len() > q.limit {
        let v = &items[q.limit - 1];
        Some(crypto::encode_cursor(
            key,
            &Cursor {
                scope: q.scope,
                user: user.into(),
                at: at(v),
                id: v["id"].as_str().unwrap_or("").into(),
            },
        ))
    } else {
        None
    };
    items.truncate(q.limit);
    Ok(json!({"items":items,"next_cursor":next}))
}
