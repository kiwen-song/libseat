use crate::{
    crypto,
    database::{Readers, timestamp},
    error::{ApiError, Result},
};
use chrono::Utc;
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};
use std::{
    path::Path,
    sync::{Arc, mpsc},
    time::Duration,
};
use tokio::sync::oneshot;

type Job = Box<dyn FnOnce(&mut Connection) + Send>;
#[derive(Clone)]
pub struct Store {
    pub readers: Readers,
    writer: Arc<mpsc::SyncSender<Job>>,
}
impl Store {
    pub fn open(path: &Path, count: usize) -> std::result::Result<Self, String> {
        if path.as_os_str().is_empty() || path == Path::new(":memory:") {
            return Err("filesystem database required".into());
        }
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).map_err(|_| "cannot create database directory")?;
        }
        let mut c = Connection::open(path).map_err(|_| "cannot open database")?;

        c.busy_timeout(Duration::from_secs(5))
            .map_err(|_| "database setup failed")?;

        c.execute_batch("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS schema_migrations(version TEXT PRIMARY KEY,checksum TEXT NOT NULL,applied_at INTEGER NOT NULL);").map_err(|_|"database initialization failed")?;

        for (name, sql) in [
            (
                "001_identity.sql",
                include_str!("../migrations/001_identity.sql"),
            ),
            (
                "002_execution.sql",
                include_str!("../migrations/002_execution.sql"),
            ),
            (
                "003_events.sql",
                include_str!("../migrations/003_events.sql"),
            ),
            (
                "004_schedule_skips.sql",
                include_str!("../migrations/004_schedule_skips.sql"),
            ),
            (
                "005_queue_indexes.sql",
                include_str!("../migrations/005_queue_indexes.sql"),
            ),
        ] {
            let checksum = crypto::hash(sql);
            let tx = c
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(|_| "migration transaction failed")?;

            let old: Option<String> = tx
                .query_row(
                    "SELECT checksum FROM schema_migrations WHERE version=?",
                    [name],
                    |r| r.get(0),
                )
                .optional()
                .map_err(|_| "migration lookup failed")?;

            if let Some(old) = old {
                if old != checksum {
                    return Err(format!("migration checksum mismatch: {name}"));
                }
            } else {
                tx.execute_batch(sql)
                    .map_err(|_| format!("migration failed: {name}"))?;

                tx.execute(
                    "INSERT INTO schema_migrations VALUES(?,?,?)",
                    params![name, checksum, Utc::now().timestamp_millis()],
                )
                .map_err(|_| "migration tracking failed")?;
            }
            tx.commit().map_err(|_| "migration commit failed")?;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
                .map_err(|_| "database permissions failed")?;
        }
        c.set_prepared_statement_cache_capacity(128);
        let (sender, receiver) = mpsc::sync_channel::<Job>(256);
        std::thread::Builder::new()
            .name("sqlite-writer".into())
            .spawn(move || {
                for job in receiver {
                    job(&mut c);
                }
            })
            .map_err(|_| "writer thread failed")?;

        Ok(Self {
            readers: Readers::open(path, count)?,
            writer: Arc::new(sender),
        })
    }
    pub async fn write<T: Send + 'static>(
        &self,
        f: impl FnOnce(&Connection) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let (tx, rx) = oneshot::channel();
        self.writer
            .try_send(Box::new(move |c| {
                if tx.is_closed() {
                    return;
                }
                let result = (|| {
                    let t = c.transaction_with_behavior(TransactionBehavior::Immediate)?;

                    let value = f(&t)?;

                    t.commit()?;

                    Ok(value)
                })();
                let _ = tx.send(result);
            }))
            .map_err(|_| ApiError::new(503, "SERVICE_BUSY", "服务队列已满"))?;

        rx.await.map_err(|_| ApiError::internal())?
    }
}
pub fn now() -> i64 {
    Utc::now().timestamp_millis()
}
pub fn id(prefix: &str) -> String {
    format!("{prefix}{}", uuid::Uuid::new_v4())
}
pub fn terminal(s: &str) -> bool {
    matches!(s, "succeeded" | "failed" | "cancelled" | "expired")
}
pub fn revision(actual: i64, expected: i64) -> Result<()> {
    if expected < 1 {
        return Err(ApiError::new(428, "REVISION_REQUIRED", "请提供 If-Match"));
    }
    if actual != expected {
        return Err(ApiError::new(
            412,
            "REVISION_CONFLICT",
            "资源已更新，请重新读取",
        ));
    }
    Ok(())
}
pub fn busy() -> ApiError {
    ApiError::new(409, "ACCOUNT_BUSY", "该账号正在执行或等待恢复的操作")
}
pub fn conflict() -> ApiError {
    ApiError::new(409, "TASK_STATE_CONFLICT", "当前状态不允许此操作")
}
pub fn uncertain() -> ApiError {
    ApiError::new(
        409,
        "RESULT_UNCERTAIN",
        "学校操作结果仍在核对，请勿再次提交",
    )
}
pub fn table(s: &str) -> Result<&str> {
    if matches!(
        s,
        "tasks"
            | "schedules"
            | "booking_plans"
            | "booking_attempts"
            | "reservations"
            | "reservation_operations"
            | "preferences"
            | "notification_preferences"
            | "notifications"
            | "devices"
    ) {
        Ok(s)
    } else {
        Err(ApiError::internal())
    }
}
const COLUMNS: &str = "id,user_id,account_id,parent_id,task_id,schedule_id,upstream_id,status,revision,generation,created_at,updated_at,run_at,deadline_at,next_at,lease_owner,lease_until,fence,data,private_data";
#[derive(Clone, Debug)]
pub struct Record {
    pub kind: String,
    pub id: String,
    pub user: String,
    pub account: Option<String>,
    pub parent: Option<String>,
    pub task: Option<String>,
    pub schedule: Option<String>,
    pub upstream: Option<String>,
    pub status: String,
    pub revision: i64,
    pub generation: i64,
    pub created: i64,
    pub updated: i64,
    pub run: Option<i64>,
    pub deadline: Option<i64>,
    pub next: Option<i64>,
    pub owner: String,
    pub until: i64,
    pub fence: i64,
    pub data: Value,
    pub private: Value,
}
impl Record {
    pub fn new(kind: &str, user: &str, account: Option<String>, status: &str, data: Value) -> Self {
        let at = now();
        Self {
            kind: kind.into(),
            id: data["id"].as_str().unwrap_or(user).into(),
            user: user.into(),
            account,
            parent: None,
            task: None,
            schedule: None,
            upstream: None,
            status: status.into(),
            revision: 1,
            generation: 0,
            created: at,
            updated: at,
            run: None,
            deadline: None,
            next: None,
            owner: String::new(),
            until: 0,
            fence: 0,
            data,
            private: json!({}),
        }
    }
    fn prepare(&mut self) {
        if self.data.get("revision").is_some() {
            self.data["revision"] = json!(self.revision);
        }
        if self.data.get("status").is_some() {
            self.data["status"] = json!(self.status);
        }
        if self.data.get("updated_at").is_some() {
            self.data["updated_at"] = json!(timestamp(self.updated));
        }
        if self.data.get("next_attempt_at").is_some() {
            self.data["next_attempt_at"] = json!(self.next.map(timestamp));
        }
    }
    pub fn get(c: &Connection, kind: &str, id: &str, user: &str) -> Result<Self> {
        let kind = table(kind)?;

        let sql = format!("SELECT {COLUMNS} FROM {kind} WHERE id=? AND (?='' OR user_id=?)");
        Ok(c.prepare_cached(&sql)?
            .query_row(params![id, user, user], |r| {
                let data: String = r.get(18)?;

                let private: String = r.get(19)?;

                Ok(Self {
                    kind: kind.into(),
                    id: r.get(0)?,
                    user: r.get(1)?,
                    account: r.get(2)?,
                    parent: r.get(3)?,
                    task: r.get(4)?,
                    schedule: r.get(5)?,
                    upstream: r.get(6)?,
                    status: r.get(7)?,
                    revision: r.get(8)?,
                    generation: r.get(9)?,
                    created: r.get(10)?,
                    updated: r.get(11)?,
                    run: r.get(12)?,
                    deadline: r.get(13)?,
                    next: r.get(14)?,
                    owner: r.get(15)?,
                    until: r.get(16)?,
                    fence: r.get(17)?,
                    data: serde_json::from_str(&data).map_err(|e| {
                        rusqlite::Error::FromSqlConversionFailure(
                            18,
                            rusqlite::types::Type::Text,
                            Box::new(e),
                        )
                    })?,
                    private: serde_json::from_str(&private).map_err(|e| {
                        rusqlite::Error::FromSqlConversionFailure(
                            19,
                            rusqlite::types::Type::Text,
                            Box::new(e),
                        )
                    })?,
                })
            })?)
    }
    pub fn insert(&mut self, c: &Connection) -> Result<()> {
        table(&self.kind)?;

        self.prepare();
        c.execute(
            &format!(
                "INSERT INTO {}({COLUMNS}) VALUES({})",
                self.kind,
                vec!["?"; 20].join(",")
            ),
            params![
                self.id,
                self.user,
                self.account,
                self.parent,
                self.task,
                self.schedule,
                self.upstream,
                self.status,
                self.revision,
                self.generation,
                self.created,
                self.updated,
                self.run,
                self.deadline,
                self.next,
                self.owner,
                self.until,
                self.fence,
                self.data.to_string(),
                self.private.to_string()
            ],
        )?;

        Ok(())
    }
    pub fn update(&mut self, c: &Connection) -> Result<()> {
        table(&self.kind)?;

        let old = self.revision;
        self.revision += 1;
        self.updated = now();
        self.prepare();
        if c.execute(&format!("UPDATE {} SET status=?,revision=?,generation=?,updated_at=?,run_at=?,deadline_at=?,next_at=?,parent_id=?,task_id=?,schedule_id=?,data=?,private_data=? WHERE id=? AND user_id=? AND revision=?",self.kind),params![self.status,self.revision,self.generation,self.updated,self.run,self.deadline,self.next,self.parent,self.task,self.schedule,self.data.to_string(),self.private.to_string(),self.id,self.user,old])?!=1{return Err(ApiError::new(412,"REVISION_CONFLICT","资源已更新"));}
        Ok(())
    }
}
pub fn emit(
    c: &Connection,
    user: &str,
    account: Option<&str>,
    task: Option<&str>,
    resource: &str,
    kind: &str,
    data: Value,
) -> Result<()> {
    let eid = id("evt_");
    let at = now();
    c.execute("INSERT INTO events(id,user_id,account_id,task_id,resource_id,type,data,occurred_at) VALUES(?,?,?,?,?,?,?,?)",params![eid,user,account,task,resource,kind,data.to_string(),at])?;

    let seq = c.last_insert_rowid();
    c.execute(
        "INSERT INTO event_positions VALUES(?,?,?,?)",
        params![eid, user, seq, at],
    )?;

    c.execute(
        "INSERT INTO outbox(event_id,state,next_at) VALUES(?,'queued',?)",
        params![eid, at],
    )?;

    Ok(())
}
pub fn reserve(c: &Connection, account: &str, kind: &str, holder: &str) -> Result<()> {
    let old: Option<String> = c
        .query_row(
            "SELECT holder_id FROM account_execution_leases WHERE account_id=?",
            [account],
            |r| r.get(0),
        )
        .optional()?;

    if let Some(old) = old {
        if old != holder {
            return Err(busy());
        }
    } else {
        c.execute("INSERT INTO account_execution_leases(account_id,holder_kind,holder_id,owner,lease_until,generation,uncertain) VALUES(?,?,?,'',0,0,0)",params![account,kind,holder])?;
    }
    Ok(())
}
pub fn release(c: &Connection, account: &str, holder: &str) -> Result<()> {
    c.execute("DELETE FROM account_execution_leases WHERE account_id=? AND holder_id=? AND uncertain=0 AND NOT EXISTS(SELECT 1 FROM school_operations WHERE account_id=? AND status IN ('submitting','reconciling'))",params![account,holder,account])?;

    Ok(())
}
#[derive(Clone, Debug)]
pub struct Lease {
    pub kind: String,
    pub id: String,
    pub user: String,
    pub account: String,
    pub owner: String,
    pub fence: i64,
    pub account_fence: i64,
}
impl Lease {
    pub fn claim(c: &Connection, kind: &str, rid: &str, owner: &str, ttl: i64) -> Result<Self> {
        let r = Record::get(c, kind, rid, "")?;

        if terminal(&r.status) || r.status == "paused" || r.until > now() {
            return Err(conflict());
        }
        let account = r.account.ok_or_else(ApiError::internal)?;

        reserve(c, &account, kind, rid)?;

        let(holder,active,until,generation):(String,String,i64,i64)=c.query_row("SELECT holder_id,owner,lease_until,generation FROM account_execution_leases WHERE account_id=?",[&account],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?)))?;

        if holder != rid || until > now() && active != owner {
            return Err(busy());
        }
        let l = Self {
            kind: kind.into(),
            id: rid.into(),
            user: r.user,
            account,
            owner: owner.into(),
            fence: r.fence + 1,
            account_fence: generation + 1,
        };
        c.execute(
            &format!(
                "UPDATE {kind} SET lease_owner=?,lease_until=?,fence=? WHERE id=? AND fence=?"
            ),
            params![owner, now() + ttl, l.fence, rid, r.fence],
        )?;

        c.execute("UPDATE account_execution_leases SET owner=?,lease_until=?,generation=? WHERE account_id=? AND holder_id=?",params![owner,now()+ttl,l.account_fence,l.account,rid])?;

        Ok(l)
    }
    pub fn check(&self, c: &Connection) -> Result<()> {
        let n:i64=c.query_row(&format!("SELECT count(*) FROM {} r JOIN account_execution_leases a ON a.account_id=r.account_id WHERE r.id=? AND r.lease_owner=? AND r.fence=? AND r.lease_until>? AND a.holder_id=? AND a.owner=? AND a.generation=? AND a.lease_until>? AND r.status NOT IN ('paused','succeeded','failed','cancelled','expired')",table(&self.kind)?),params![self.id,self.owner,self.fence,now(),self.id,self.owner,self.account_fence,now()],|r|r.get(0))?;

        if n != 1 {
            return Err(ApiError::new(409, "LEASE_LOST", "执行租约已变化"));
        }
        Ok(())
    }
    pub fn renew(&self, c: &Connection, ttl: i64) -> Result<()> {
        self.check(c)?;

        c.execute(
            &format!(
                "UPDATE {} SET lease_until=? WHERE id=? AND fence=?",
                table(&self.kind)?
            ),
            params![now() + ttl, self.id, self.fence],
        )?;

        c.execute("UPDATE account_execution_leases SET lease_until=? WHERE account_id=? AND holder_id=? AND generation=?",params![now()+ttl,self.account,self.id,self.account_fence])?;

        Ok(())
    }
    pub fn yield_lease(&self, c: &Connection) -> Result<()> {
        if c.execute(&format!("UPDATE {} SET lease_owner='',lease_until=0 WHERE id=? AND fence=? AND lease_owner=?",table(&self.kind)?),params![self.id,self.fence,self.owner])?!=1{return Err(ApiError::new(409,"LEASE_LOST","执行租约已变化"));}
        let r = Record::get(c, &self.kind, &self.id, &self.user)?;

        if terminal(&r.status) || matches!(r.status.as_str(), "paused" | "retry_wait") {
            release(c, &self.account, &self.id)?;
        } else {
            c.execute("UPDATE account_execution_leases SET owner='',lease_until=0 WHERE account_id=? AND holder_id=? AND generation=? AND owner=?",params![self.account,self.id,self.account_fence,self.owner])?;
        }
        Ok(())
    }
}
