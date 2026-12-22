use crate::{
    database::timestamp,
    domain::{self, array, b, n, s},
    error::{ApiError, Result},
    provider::{Gate, Session},
    service::{Account, Service, attempt_value, task_value},
    store::{self, Lease, Record, id, now},
};
use chrono::{DateTime, Timelike, Utc};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use std::{collections::HashSet, sync::atomic::Ordering, time::Duration};
impl Service {
    pub async fn read_record(&self, kind: &str, rid: &str, user: &str) -> Result<Record> {
        let (kind, rid, user) = (kind.to_owned(), rid.to_owned(), user.to_owned());
        self.db
            .readers
            .run(move |c| Record::get(c, &kind, &rid, &user))
            .await
    }
    pub async fn worker(&self, mut shutdown: tokio::sync::watch::Receiver<bool>) {
        let mut running = HashSet::new();
        let mut jobs = tokio::task::JoinSet::new();
        let mut maintenance = tokio::time::interval(Duration::from_secs(10));
        self.ready.store(true, Ordering::Release);
        loop {
            let _ = self.materialize().await;
            for kind in ["tasks", "booking_attempts", "reservation_operations"] {
                let predicate = match kind {
                    "tasks" => {
                        "status IN ('scheduled','waiting_open','authenticating','planning','verifying','submitting','reconciling','retry_wait')"
                    }
                    "booking_attempts" => {
                        "status IN ('queued','planning','verifying','submitting','reconciling') AND task_id IS NULL"
                    }
                    _ => "status IN ('queued','running','reconciling')",
                };
                let sql = format!(
                    "SELECT id FROM {kind} WHERE {predicate} AND lease_until<=? AND (next_at IS NULL OR next_at<=?) AND (run_at IS NULL OR run_at<=?) ORDER BY COALESCE(next_at,run_at,created_at),id LIMIT 100"
                );
                let ids = self
                    .db
                    .readers
                    .run(move |c| {
                        Ok(c.prepare_cached(&sql)?
                            .query_map(params![now(), now(), now()], |r| r.get::<_, String>(0))?
                            .collect::<std::result::Result<Vec<_>, _>>()?)
                    })
                    .await
                    .unwrap_or_default();
                for rid in ids {
                    if jobs.len() >= self.config.concurrency {
                        break;
                    }
                    let key = (kind.to_owned(), rid);
                    if !running.insert(key.clone()) {
                        continue;
                    }
                    let svc = self.clone();
                    jobs.spawn(async move {
                        let result = svc.execute(&key.0, &key.1).await;
                        if let Err(e) = result
                            && !matches!(
                                e.code.as_str(),
                                "ACCOUNT_BUSY" | "TASK_STATE_CONFLICT" | "LEASE_LOST"
                            )
                        {
                            tracing::warn!(code=%e.code,kind=%key.0,"worker operation deferred");
                        }
                        key
                    });
                }
            }
            tokio::select! {_=shutdown.changed()=>{if *shutdown.borrow(){break;}},Some(result)=jobs.join_next(),if !jobs.is_empty()=>{if let Ok(key)=result{running.remove(&key);}},_=maintenance.tick()=>{if let Err(e)=self.maintain().await{tracing::warn!(code=%e.code,"maintenance deferred");}},_=self.wake.notified()=>{},_=tokio::time::sleep(self.config.scan_interval)=>{}}
        }
        self.ready.store(false, Ordering::Release);
        let drain = async { while jobs.join_next().await.is_some() {} };
        if tokio::time::timeout(Duration::from_secs(30), drain)
            .await
            .is_err()
        {
            jobs.abort_all();
            while jobs.join_next().await.is_some() {}
        }
    }
    pub async fn execute(&self, kind: &str, rid: &str) -> Result<()> {
        let (kind, rid, owner, ttl) = (
            kind.to_owned(),
            rid.to_owned(),
            id("wrk_"),
            self.config.lease_ttl.as_millis() as i64,
        );
        let lease = self
            .db
            .write(move |c| Lease::claim(c, &kind, &rid, &owner, ttl))
            .await?;

        let svc = self.clone();
        let l = lease.clone();
        let heartbeat = async move {
            loop {
                tokio::time::sleep(Duration::from_millis((ttl / 3) as u64)).await;
                let l = l.clone();
                svc.db.clone().write(move |c| l.renew(c, ttl)).await?;
            }
        };
        let result = tokio::select! {r=self.execute_inner(&lease)=>r,r=heartbeat=>r};
        let l = lease;
        let _ = self.db.write(move |c| l.yield_lease(c)).await;
        result
    }
    async fn execute_inner(&self, l: &Lease) -> Result<()> {
        match l.kind.as_str() {
            "tasks" => self.execute_task(l).await,
            "booking_attempts" => self.execute_attempt(l, &l.id, 3).await,
            "reservation_operations" => self.execute_operation(l).await,
            _ => Err(ApiError::invalid()),
        }
    }
    async fn guarded(
        &self,
        l: &Lease,
        kind: &str,
        rid: &str,
        f: impl FnOnce(&rusqlite::Connection, &mut Record) -> Result<()> + Send + 'static,
    ) -> Result<()> {
        let (l, kind, rid) = (l.clone(), kind.to_owned(), rid.to_owned());
        self.db
            .write(move |c| {
                l.check(c)?;

                let mut r = Record::get(c, &kind, &rid, &l.user)?;

                f(c, &mut r)?;

                r.update(c)
            })
            .await
    }
    async fn ledger(&self, rid: &str) -> Result<Option<(String, Value)>> {
        let rid = rid.to_owned();
        self.db
            .readers
            .run(move |c| {
                let row: Option<(String, String)> = c
                    .query_row(
                        "SELECT status,request_snapshot FROM school_operations WHERE resource_id=?",
                        [rid],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()?;

                row.map(|(s, v)| Ok((s, serde_json::from_str(&v)?)))
                    .transpose()
            })
            .await
    }
    async fn execution_session(&self, l: &Lease, restore: bool) -> Result<(Account, Session)> {
        let mut a = self.account(&l.user, &l.account, false).await?;

        let session = self.session(&a).await;
        let failure = match session {
            Ok(session) => match self.provider.user(&session).await {
                Ok(v) => {
                    if s(&v, "id") != a.school_id || s(&v, "username") != a.username {
                        return Err(ApiError::new(
                            502,
                            "UPSTREAM_PROTOCOL_ERROR",
                            "学校会话身份不一致",
                        ));
                    }
                    return Ok((a, session));
                }
                Err(e) => e,
            },
            Err(e) => e,
        };
        if !restore
            || l.kind != "tasks"
            || failure.kind != "auth" && failure.code != "CREDENTIAL_REQUIRED"
        {
            return Err(failure);
        }
        let task = self.read_record("tasks", &l.id, &l.user).await?;

        if n(&task.data, "login_attempts") >= n(&task.data["retry_policy"], "max_login_attempts") {
            return Err(ApiError::new(
                422,
                "CREDENTIAL_REQUIRED",
                "自动登录预算已耗尽",
            ));
        }
        let password = self.secret(&a, "password").await?;

        self.guarded(l, "tasks", &l.id, |_, r| {
            r.data["login_attempts"] = json!(n(&r.data, "login_attempts") + 1);
            Ok(())
        })
        .await?;

        self.login(json!({"provider_id":a.provider,"school_username":a.username,"password":password,"remember_credential":false,"verification":{"mode":"auto"}}),None,Some(a.id.clone()),Some(l.clone()),None).await?;

        a = self.account(&l.user, &l.account, false).await?;

        let generation = a.generation;
        self.guarded(l, "tasks", &l.id, move |_, r| {
            r.generation = generation;
            Ok(())
        })
        .await?;

        Ok((a.clone(), self.session(&a).await?))
    }
    async fn checkpoint(&self, l: &Lease) -> Result<bool> {
        if l.kind != "tasks" {
            return Ok(false);
        }
        let l = l.clone();
        self.db
            .write(move |c| {
                l.check(c)?;

                let mut r = Record::get(c, "tasks", &l.id, &l.user)?;

                if r.status == "reconciling" {
                    return Ok(false);
                }
                if r.status == "submitting" {
                    let status: Option<String> = c
                        .query_row(
                            "SELECT status FROM school_operations WHERE resource_id=?",
                            [s(&r.data, "booking_attempt_id")],
                            |r| r.get(0),
                        )
                        .optional()?;

                    if status.as_deref() != Some("failed") {
                        return Ok(false);
                    }
                }
                let status = if b(&r.data, "cancel_requested") {
                    "cancelled"
                } else if b(&r.data, "pause_requested") {
                    "paused"
                } else if r.deadline.is_some_and(|t| t <= now()) {
                    "expired"
                } else {
                    return Ok(false);
                };
                domain::transition("tasks", &r.status, status)?;

                r.status = status.into();
                r.next = None;
                if status == "expired" {
                    r.data["last_error"] =
                        json!(ApiError::new(410, "TASK_EXPIRED", "任务窗口已结束"));
                }
                crate::commands::abandon(c, &r)?;

                r.update(c)?;

                store::emit(
                    c,
                    &l.user,
                    Some(&l.account),
                    Some(&l.id),
                    &l.id,
                    &format!("task.{status}"),
                    json!({"task_id":l.id,"status":status}),
                )?;

                Ok(true)
            })
            .await
    }
    async fn retry_task(&self, l: &Lease, error: ApiError) -> Result<()> {
        if self.checkpoint(l).await? {
            return Ok(());
        }
        let svc = self.clone();
        let opening_confirmed = error.kind == "no_seats" || error.code == "NO_SEATS_AVAILABLE";
        self.guarded(l, "tasks", &l.id, move |c, r| {
            if r.status == "reconciling" {
                return Err(store::uncertain());
            }
            if r.status == "submitting" {
                let status: String = c.query_row(
                    "SELECT status FROM school_operations WHERE resource_id=?",
                    [s(&r.data, "booking_attempt_id")],
                    |r| r.get(0),
                )?;

                if status != "failed" {
                    return Err(store::uncertain());
                }
            }
            let retryable = matches!(
                error.kind.as_str(),
                "no_seats" | "not_open" | "occupied" | "captcha" | "network" | "ocr"
            ) || error.code == "REQUEST_NOT_SENT";
            let attempts = n(&r.data, "attempt_count");
            let min = n(&r.data["retry_policy"], "min_interval_ms");
            let next = now()
                + if attempts > 0 {
                    (min * (1 << attempts.min(4))).min(30000) + now() % 250
                } else {
                    min
                };
            let status = if retryable
                && attempts < n(&r.data["retry_policy"], "max_booking_attempts")
                && next < r.deadline.unwrap_or(0)
            {
                r.next = Some(next);
                "retry_wait"
            } else {
                r.next = None;
                if r.deadline.is_some_and(|d| d <= now())
                    || retryable && next >= r.deadline.unwrap_or(0)
                {
                    "expired"
                } else {
                    "failed"
                }
            };
            domain::transition("tasks", &r.status, status)?;

            r.status = status.into();
            r.data["last_error"] = json!(error);
            store::emit(
                c,
                &r.user,
                r.account.as_deref(),
                Some(&r.id),
                &r.id,
                if status == "retry_wait" {
                    "task.retry_scheduled"
                } else if status == "expired" {
                    "task.expired"
                } else {
                    "task.failed"
                },
                json!({"task_id":r.id,"status":status}),
            )?;
            if opening_confirmed {
                svc.release_school_opening_schedules(c, r.schedule.as_deref())?;
            }
            Ok(())
        })
        .await
    }
    async fn execute_task(&self, l: &Lease) -> Result<()> {
        let task = self.read_record("tasks", &l.id, &l.user).await?;

        let aid = s(&task.data, "booking_attempt_id");
        if !aid.is_empty() {
            if self
                .ledger(aid)
                .await?
                .is_some_and(|(status, _)| matches!(status.as_str(), "submitting" | "reconciling"))
            {
                return self.reconcile(l, aid, false).await;
            }
            if self.checkpoint(l).await? {
                return Ok(());
            }
            let attempt = self.read_record("booking_attempts", aid, &l.user).await?;

            if !store::terminal(&attempt.status) {
                return self
                    .execute_attempt(
                        l,
                        aid,
                        n(
                            &task.data["retry_policy"],
                            "max_captcha_refreshes_per_attempt",
                        ),
                    )
                    .await;
            }
            if matches!(task.status.as_str(), "verifying" | "submitting") {
                let error = ApiError::restored(&attempt.data["last_error"], &attempt.private);
                return self.retry_task(l, error).await;
            }
        }
        if self.checkpoint(l).await? {
            return Ok(());
        }
        if matches!(task.status.as_str(), "scheduled" | "retry_wait") {
            self.guarded(l, "tasks", &l.id, |c, r| {
                domain::transition("tasks", &r.status, "waiting_open")?;

                r.status = "waiting_open".into();
                store::emit(
                    c,
                    &r.user,
                    r.account.as_deref(),
                    Some(&r.id),
                    &r.id,
                    "task.started",
                    json!({"task_id":r.id}),
                )
            })
            .await?;
        }
        if task.status != "planning" {
            self.guarded(l, "tasks", &l.id, |_, r| {
                domain::transition("tasks", &r.status, "authenticating")?;

                r.status = "authenticating".into();
                Ok(())
            })
            .await?;
        }
        let (a, session) = match self.execution_session(l, true).await {
            Ok(v) => v,
            Err(e) => return self.retry_task(l, e).await,
        };
        if self.checkpoint(l).await? {
            return Ok(());
        }
        self.guarded(l, "tasks", &l.id, |_, r| {
            domain::transition("tasks", &r.status, "planning")?;

            r.status = "planning".into();
            Ok(())
        })
        .await?;

        let deadline = task.deadline.unwrap_or(now());
        let planned = match tokio::time::timeout(
            Duration::from_millis((deadline - now()).max(1) as u64),
            crate::planner::plan(
                &self.provider,
                &session,
                task.data["arrangement_snapshot"].clone(),
            ),
        )
        .await
        {
            Ok(Ok(v)) => v,
            Ok(Err(e)) => return self.retry_task(l, e).await,
            Err(_) => {
                return self
                    .retry_task(l, ApiError::new(410, "TASK_EXPIRED", "任务窗口已结束"))
                    .await;
            }
        };
        if self.checkpoint(l).await? {
            return Ok(());
        }
        let l2 = l.clone();
        let aid = self
            .db
            .write(move |c| {
                l2.check(c)?;

                let mut task = Record::get(c, "tasks", &l2.id, &l2.user)?;

                if b(&task.data, "cancel_requested")
                    || b(&task.data, "pause_requested")
                    || task.deadline.is_none_or(|d| d <= now())
                {
                    return Err(store::conflict());
                }
                if n(&task.data, "attempt_count")
                    >= n(&task.data["retry_policy"], "max_booking_attempts")
                {
                    return Err(ApiError::new(
                        422,
                        "RETRY_BUDGET_EXHAUSTED",
                        "预约预算已耗尽",
                    ));
                }
                let mut data = planned.data;
                data["id"] = json!(id("pln_"));
                let mut plan = Record::new(
                    "booking_plans",
                    &l2.user,
                    Some(l2.account.clone()),
                    "active",
                    data,
                );
                plan.generation = a.generation;
                plan.private = planned.private;
                plan.insert(c)?;

                let mut attempt = Record::new(
                    "booking_attempts",
                    &l2.user,
                    Some(l2.account.clone()),
                    "queued",
                    attempt_value(&plan, "auto", Some(&l2.id), ""),
                );
                attempt.parent = Some(plan.id);
                attempt.task = Some(l2.id.clone());
                attempt.generation = a.generation;
                attempt.private = plan.private;
                attempt.deadline = task.deadline;
                attempt.insert(c)?;

                domain::transition("tasks", &task.status, "verifying")?;

                task.status = "verifying".into();
                task.parent = Some(attempt.id.clone());
                task.data["attempt_count"] = json!(n(&task.data, "attempt_count") + 1);
                task.data["booking_attempt_id"] = json!(attempt.id);
                task.generation = a.generation;
                task.update(c)?;

                Ok(attempt.id)
            })
            .await?;

        self.execute_attempt(
            l,
            &aid,
            n(
                &task.data["retry_policy"],
                "max_captcha_refreshes_per_attempt",
            ),
        )
        .await
    }
    async fn reject(
        &self,
        l: &Lease,
        rid: &str,
        error: ApiError,
        ledger: bool,
        operation: bool,
    ) -> Result<()> {
        let (kind, rid, l2, error2) = (
            if operation {
                "reservation_operations"
            } else {
                "booking_attempts"
            }
            .to_owned(),
            rid.to_owned(),
            l.clone(),
            error.clone(),
        );
        self.db
            .write(move |c| {
                l2.check(c)?;

                let mut r = Record::get(c, &kind, &rid, &l2.user)?;

                if store::terminal(&r.status) {
                    return Ok(());
                }
                if matches!(r.status.as_str(), "submitting" | "reconciling" | "running") && !ledger
                {
                    return Err(store::uncertain());
                }
                domain::transition(&kind, &r.status, "failed")?;

                r.status = "failed".into();
                r.next = None;
                r.data["last_error"] = json!(error2);
                r.private["last_error_kind"] = json!(error2.kind);
                r.private["last_error_status"] = json!(error2.status);
                r.update(c)?;

                if ledger {
                    finish_ledger(c, &rid, "failed")?;
                }
                store::emit(
                    c,
                    &r.user,
                    r.account.as_deref(),
                    r.task.as_deref(),
                    &rid,
                    if operation {
                        "reservation.operation_failed"
                    } else {
                        "booking.failed"
                    },
                    json!({"resource_id":rid,"error_code":error2.code}),
                )
            })
            .await?;

        if l.kind == "tasks" {
            self.retry_task(l, error).await?;
        }
        Ok(())
    }
    async fn validate_slot(&self, session: &Session, r: &Record) -> Result<()> {
        let a = &r.data["plan_snapshot"]["actual"];
        let mut start = s(&r.private, "start_value").to_owned();
        let local = Utc::now().with_timezone(&chrono_tz::Asia::Shanghai);
        let minute = local.hour() as i64 * 60 + local.minute() as i64;
        let today = local.format("%Y-%m-%d").to_string();
        let gone = || {
            let mut e = ApiError::new(422, "SEAT_UNAVAILABLE", "计划座位或时间点已失效");
            e.kind = "occupied".into();
            e.retryable = true;
            e
        };
        if s(a, "booking_date") == today && start != "-1" && n(a, "start_minutes") < minute {
            return Err(gone());
        }
        if start == "-1" {
            if s(a, "booking_date") != today
                || n(a, "end_minutes") - minute
                    < 60.max(n(
                        &r.data["plan_snapshot"]["arrangement_snapshot"]["fallback"],
                        "min_duration_minutes",
                    ))
            {
                return Err(gone());
            }
            start = "now".into();
        }
        if !self
            .provider
            .times(session, s(a, "seat_id"), s(a, "booking_date"), None)
            .await?
            .iter()
            .any(|v| s(v, "id") == start)
        {
            return Err(gone());
        }
        if !self
            .provider
            .times(session, s(a, "seat_id"), s(a, "booking_date"), Some(&start))
            .await?
            .iter()
            .any(|v| s(v, "id") == s(&r.private, "end_value"))
        {
            return Err(gone());
        }
        Ok(())
    }
    pub async fn manual_refresh(&self, user: &str, rid: &str, version: i64) -> Result<Value> {
        let r = self.read_record("booking_attempts", rid, user).await?;

        if r.status != "awaiting_challenge"
            || r.task.is_some()
            || n(&r.data, "captcha_refreshes") >= 5
        {
            return Err(store::conflict());
        }
        let current = self
            .challenge(s(&r.data, "challenge_id"), None, Some(user))
            .await?;

        if n(&current, "version") != version {
            return Err(ApiError::new(
                409,
                "CHALLENGE_STATE_CONFLICT",
                "验证码版本已变化",
            ));
        }
        let (owner, kind, rid2, ttl) = (
            id("http_"),
            "booking_attempts".to_owned(),
            rid.to_owned(),
            self.config.lease_ttl.as_millis() as i64,
        );
        let l = self
            .db
            .write(move |c| {
                let current = Record::get(c, "booking_attempts", &rid2, "")?;
                let stored_version: i64 = c.query_row(
                    "SELECT version FROM challenges WHERE id=?",
                    [s(&current.data, "challenge_id")],
                    |r| r.get(0),
                )?;
                if current.status != "awaiting_challenge" || stored_version != version {
                    return Err(ApiError::new(
                        409,
                        "CHALLENGE_STATE_CONFLICT",
                        "验证码版本已变化",
                    ));
                }
                Lease::claim(c, &kind, &rid2, &owner, ttl)
            })
            .await?;

        let result = async {
            let a = self.account(user, &l.account, false).await?;

            let session = self.session(&a).await?;

            let ch = self.make_booking_challenge(&a, &session, &r).await?;

            let svc = self.clone();
            let l2 = l.clone();
            let data = ch["data"].clone();
            self.db
                .write(move |c| {
                    l2.check(c)?;

                    let mut r = Record::get(c, "booking_attempts", &l2.id, &l2.user)?;

                    if r.status != "awaiting_challenge" || r.generation != a.generation {
                        return Err(store::conflict());
                    }
                    svc.insert_booking_challenge(c, &a, &mut r, &ch)?;

                    r.update(c)?;

                    Ok(())
                })
                .await?;

            Ok(data)
        }
        .await;
        let _ = self.db.write(move |c| l.yield_lease(c)).await;
        result
    }
    async fn new_challenge(
        &self,
        l: &Lease,
        rid: &str,
        a: &Account,
        session: &Session,
        manual: bool,
    ) -> Result<Value> {
        let r = self.read_record("booking_attempts", rid, &l.user).await?;

        let ch = self.make_booking_challenge(a, session, &r).await?;

        let data = ch["data"].clone();
        let (svc, a, l, rid) = (self.clone(), a.clone(), l.clone(), rid.to_owned());
        self.db.write(move|c|{l.check(c)?;


let mut r=Record::get(c,"booking_attempts",&rid,&l.user)?;


if r.generation!=a.generation{return Err(store::conflict());}svc.insert_booking_challenge(c,&a,&mut r,&ch)?;


let status=if manual{"awaiting_challenge"}else{"verifying"};domain::transition("booking_attempts",&r.status,status)?;

r.status=status.into();r.next=None;r.update(c)?;


if manual{store::emit(c,&l.user,Some(&l.account),None,&rid,"booking.challenge_required",json!({"booking_attempt_id":rid,"challenge_id":ch["data"]["id"],"version":ch["data"]["version"]}))?;

}Ok(())}).await?;

        Ok(data)
    }
    async fn execute_attempt(&self, l: &Lease, rid: &str, max: i64) -> Result<()> {
        let result = self.execute_attempt_inner(l, rid, max).await;
        let Err(error) = result else {
            return Ok(());
        };
        if matches!(
            error.code.as_str(),
            "ACCOUNT_BUSY"
                | "TASK_STATE_CONFLICT"
                | "REVISION_CONFLICT"
                | "LEASE_LOST"
                | "RESULT_UNCERTAIN"
        ) {
            return Err(error);
        }
        let attempt = self.read_record("booking_attempts", rid, &l.user).await?;
        if store::terminal(&attempt.status)
            || matches!(attempt.status.as_str(), "submitting" | "reconciling")
        {
            return Err(error);
        }
        self.reject(l, rid, error, false, false).await
    }
    async fn execute_attempt_inner(&self, l: &Lease, rid: &str, max: i64) -> Result<()> {
        if self
            .ledger(rid)
            .await?
            .is_some_and(|(status, _)| matches!(status.as_str(), "submitting" | "reconciling"))
        {
            return self.reconcile(l, rid, false).await;
        }
        if self.checkpoint(l).await? {
            return Ok(());
        }
        let mut r = self.read_record("booking_attempts", rid, &l.user).await?;

        if store::terminal(&r.status) {
            return Ok(());
        }
        let a = match self.account(&l.user, &l.account, false).await {
            Ok(a) if a.generation == r.generation => a,
            Ok(_) => {
                return self
                    .reject(
                        l,
                        rid,
                        ApiError::new(410, "PLAN_EXPIRED", "学校会话已变化"),
                        false,
                        false,
                    )
                    .await;
            }
            Err(e) => return self.reject(l, rid, e, false, false).await,
        };
        let session = match self.session(&a).await {
            Ok(s) => s,
            Err(e) => return self.reject(l, rid, e, false, false).await,
        };
        if let Err(e) = self.validate_slot(&session, &r).await {
            return self.reject(l, rid, e, false, false).await;
        }
        let settings = match self.provider.settings().await {
            Ok(v) => v,
            Err(e) => return self.reject(l, rid, e, false, false).await,
        };
        self.guarded(l, "booking_attempts", rid, |_, r| {
            domain::transition("booking_attempts", &r.status, "verifying")?;

            r.status = "verifying".into();
            Ok(())
        })
        .await?;

        let mut authid = String::new();
        if b(&settings, "booking_captcha_required") {
            if s(&r.data, "verification_mode") == "none" {
                return self
                    .reject(
                        l,
                        rid,
                        ApiError::new(422, "PROVIDER_CAPABILITY_UNSUPPORTED", "学校预约需要验证码"),
                        false,
                        false,
                    )
                    .await;
            }
            let manual = s(&r.data, "verification_mode") == "manual";
            loop {
                if self.checkpoint(l).await? {
                    return Ok(());
                }
                r = self.read_record("booking_attempts", rid, &l.user).await?;

                if manual
                    && (array(&r.private["clicks"]).is_empty() || b(&r.private, "checking_started"))
                {
                    if n(&r.data, "captcha_refreshes") >= 5 {
                        return self
                            .reject(
                                l,
                                rid,
                                ApiError::new(422, "CAPTCHA_BUDGET_EXHAUSTED", "验证码预算已耗尽"),
                                false,
                                false,
                            )
                            .await;
                    }
                    self.new_challenge(l, rid, &a, &session, true).await?;

                    return Ok(());
                }
                let mut ch = None;
                if !s(&r.data, "challenge_id").is_empty() && !b(&r.private, "checking_started") {
                    let cid = s(&r.data, "challenge_id").to_owned();
                    let user = l.user.clone();
                    let maybe=self.db.readers.run(move|c|{let v:Option<(String,String,i64)>=c.query_row("SELECT data,status,generation FROM challenges WHERE id=? AND user_id=?",params![cid,user],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;

Ok(v)}).await?;

                    if let Some((data, status, generation)) = maybe {
                        let data: Value = serde_json::from_str(&data)?;

                        if matches!(status.as_str(), "active" | "busy")
                            && generation == r.generation
                            && domain::time(&data, "expires_at")? > now() + 3000
                        {
                            ch = Some(data);
                        }
                    }
                }
                let ch = if let Some(ch) = ch {
                    ch
                } else {
                    if n(&r.data, "captcha_refreshes") >= max {
                        return self
                            .reject(
                                l,
                                rid,
                                ApiError::new(422, "CAPTCHA_BUDGET_EXHAUSTED", "验证码预算已耗尽"),
                                false,
                                false,
                            )
                            .await;
                    }
                    self.new_challenge(l, rid, &a, &session, false).await?
                };
                let clicks = if manual {
                    r.private["clicks"].clone()
                } else {
                    match self.provider.solve(&ch, true).await {
                        Ok(v) => v,
                        Err(e)
                            if matches!(
                                e.code.as_str(),
                                "CAPTCHA_ABSTAINED" | "CHALLENGE_EXPIRED"
                            ) =>
                        {
                            self.discard(l, rid, s(&ch, "id")).await?;

                            continue;
                        }
                        Err(e) => return self.reject(l, rid, e, false, false).await,
                    }
                };
                if crate::provider::validate_clicks(&ch, &clicks).is_err() {
                    self.discard(l, rid, s(&ch, "id")).await?;

                    continue;
                }
                let token = self.challenge_token(&a, s(&ch, "id")).await?;

                let cid = s(&ch, "id").to_owned();
                let version = n(&ch, "version");
                let clicks_for_check = clicks.clone();
                self.guarded(l,"booking_attempts",rid,move|c,r|{if s(&r.data,"challenge_id")!=cid||b(&r.private,"checking_started"){return Err(store::conflict());}
if c.execute("UPDATE challenges SET status='consumed' WHERE id=? AND version=? AND status IN ('active','busy') AND expires_at>?",params![cid,version,now()+2000])?!=1{return Err(ApiError::new(410,"CHALLENGE_EXPIRED","验证码已过期"));}r.private["checking_started"]=json!(true);r.private["clicks"]=clicks;Ok(())}).await?;

                match self
                    .provider
                    .check_captcha(&session, &token, &clicks_for_check)
                    .await
                {
                    Ok(()) => {
                        authid = token;
                        break;
                    }
                    Err(e) if e.kind == "captcha" => {
                        self.discard(l, rid, s(&ch, "id")).await?;

                        if manual {
                            self.new_challenge(l, rid, &a, &session, true).await?;

                            return Ok(());
                        }
                        continue;
                    }
                    Err(e) => return self.reject(l, rid, e, false, false).await,
                }
            }
        }
        r = self.read_record("booking_attempts", rid, &l.user).await?;

        if let Err(e) = self.validate_slot(&session, &r).await {
            return self.reject(l, rid, e, false, false).await;
        }
        let baseline = match self.provider.reservations(&session, None).await {
            Ok(v) => v,
            Err(e) => return self.reject(l, rid, e, false, false).await,
        };
        let mut private = r.private.clone();
        private["baseline_ids"] = json!(
            baseline
                .iter()
                .map(|v| s(v, "upstream_reservation_id"))
                .collect::<Vec<_>>()
        );
        private["submitted_at"] = json!(timestamp(now()));
        private["reconcile_count"] = json!(0);
        let (svc, l2, rid2, private2, generation) = (
            self.clone(),
            l.clone(),
            rid.to_owned(),
            private.clone(),
            a.generation,
        );
        let gate: Gate = Box::new(move || {
            Box::pin(async move {
                svc.db
                    .clone()
                    .write(move |c| {
                        l2.check(c)?;

                        let mut r = Record::get(c, "booking_attempts", &rid2, &l2.user)?;

                        let a = Account::get(c, &l2.account, &l2.user)?;

                        if a.deleted
                            || a.generation != r.generation
                            || a.generation != generation
                            || r.status != "verifying"
                            || r.deadline.is_some_and(|d| d <= now() + 1000)
                        {
                            return Err(ApiError::new(
                                410,
                                "PLAN_EXPIRED",
                                "提交窗口或学校会话已变化",
                            ));
                        }
                        if l2.kind == "tasks" {
                            let mut task = Record::get(c, "tasks", &l2.id, &l2.user)?;

                            if b(&task.data, "cancel_requested")
                                || b(&task.data, "pause_requested")
                                || task.deadline.is_none_or(|d| d <= now())
                            {
                                return Err(store::conflict());
                            }
                            task.status = "submitting".into();
                            task.update(c)?;
                        }
                        r.status = "submitting".into();
                        r.private = private2.clone();
                        r.update(c)?;

                        start_ledger(
                            c,
                            &l2,
                            &r,
                            json!({"actual":r.data["plan_snapshot"]["actual"],"data":private2}),
                        )
                    })
                    .await
            })
        });
        let result = self
            .provider
            .book(
                &session,
                &r.data["plan_snapshot"]["actual"],
                s(&private, "start_value"),
                s(&private, "end_value"),
                &authid,
                gate,
            )
            .await;
        let was_uncertain = result.is_err();
        if let Err(e) = result
            && e.rejected
        {
            let ledger = self.ledger(rid).await?.is_some();
            return self.reject(l, rid, e, ledger, false).await;
        }
        self.park(l, rid, None, false).await?;
        let (l2, rid2) = (l.clone(), rid.to_owned());
        self.db
            .write(move |c| {
                l2.check(c)?;
                store::emit(
                    c,
                    &l2.user,
                    Some(&l2.account),
                    if l2.kind == "tasks" {
                        Some(l2.id.as_str())
                    } else {
                        None
                    },
                    &rid2,
                    if was_uncertain {
                        "booking.result_uncertain"
                    } else {
                        "booking.confirming"
                    },
                    json!({"booking_attempt_id":rid2}),
                )
            })
            .await?;

        self.reconcile(l, rid, false).await
    }
    async fn discard(&self, l: &Lease, rid: &str, cid: &str) -> Result<()> {
        let cid = cid.to_owned();
        self.guarded(l, "booking_attempts", rid, move |c, r| {
            r.data["challenge_id"] = Value::Null;
            r.private["clicks"] = json!([]);
            r.private["checking_started"] = json!(false);
            r.private["challenge_id"] = json!("");
            c.execute("UPDATE challenges SET status='consumed' WHERE id=?", [cid])?;

            Ok(())
        })
        .await
    }
    async fn execute_operation(&self, l: &Lease) -> Result<()> {
        if self
            .ledger(&l.id)
            .await?
            .is_some_and(|(status, _)| matches!(status.as_str(), "submitting" | "reconciling"))
        {
            return self.reconcile(l, &l.id, true).await;
        }
        let r = self
            .read_record("reservation_operations", &l.id, &l.user)
            .await?;

        let (a, session) = match self.execution_session(l, false).await {
            Ok(v) => v,
            Err(e) => return self.reject(l, &l.id, e, false, true).await,
        };
        let reservation = self
            .read_record("reservations", s(&r.data, "reservation_id"), &l.user)
            .await?;

        let values = match self.recent(&session).await {
            Ok(v) => v,
            Err(e) => return self.reject(l, &l.id, e, false, true).await,
        };
        let action = s(&r.data, "action").to_owned();
        let upstream = s(&reservation.data, "upstream_reservation_id").to_owned();
        let fresh = values.into_iter().find(|v| {
            s(v, "upstream_reservation_id") == upstream
                && array(&v["allowed_actions"])
                    .iter()
                    .any(|v| v.as_str() == Some(&action))
        });
        let Some(fresh) = fresh else {
            return self.reject(l, &l.id, store::conflict(), false, true).await;
        };
        let (svc, l2, upstream2, action2) =
            (self.clone(), l.clone(), upstream.clone(), action.clone());
        let gate: Gate = Box::new(move || {
            Box::pin(async move {
                svc.db.clone().write(move|c|{l2.check(c)?;


let current=Account::get(c,&l2.account,&l2.user)?;


if current.deleted||current.generation!=a.generation{return Err(store::conflict());}
let mut r=Record::get(c,"reservation_operations",&l2.id,&l2.user)?;


if r.status!="queued"{return Err(store::uncertain());}svc.upsert_reservation(c,&a,fresh)?;

r.status="running".into();r.update(c)?;

start_ledger(c,&l2,&r,json!({"upstream_reservation_id":upstream2,"action":action2,"data":{"submitted_at":timestamp(now())}}))}).await
            })
        });
        if let Err(e) = self
            .provider
            .action(&session, &upstream, &action, gate)
            .await
            && e.rejected
        {
            let ledger = self.ledger(&l.id).await?.is_some();
            return self.reject(l, &l.id, e, ledger, true).await;
        }
        self.park(l, &l.id, None, true).await?;

        self.reconcile(l, &l.id, true).await
    }
    async fn park(
        &self,
        l: &Lease,
        rid: &str,
        error: Option<ApiError>,
        operation: bool,
    ) -> Result<()> {
        let (l, kind, rid, interval) = (
            l.clone(),
            if operation {
                "reservation_operations"
            } else {
                "booking_attempts"
            }
            .to_owned(),
            rid.to_owned(),
            self.config.reconcile_interval.as_millis() as i64,
        );
        self.db
            .write(move |c| {
                l.check(c)?;

                let mut r = Record::get(c, &kind, &rid, &l.user)?;

                if !matches!(r.status.as_str(), "submitting" | "running" | "reconciling") {
                    return Err(store::conflict());
                }
                r.status = "reconciling".into();
                let count = n(&r.private, "reconcile_count") + 1;
                r.private["reconcile_count"] = json!(count);
                r.next = Some(now() + (interval * (1 << (count - 1).clamp(0, 4))).min(60000));
                r.data["last_error"] = json!(error);
                r.update(c)?;

                finish_ledger(c, &rid, "reconciling")?;

                if l.kind == "tasks" {
                    let mut task = Record::get(c, "tasks", &l.id, &l.user)?;

                    task.status = "reconciling".into();
                    task.next = r.next;
                    task.update(c)?;
                }
                Ok(())
            })
            .await
    }
    async fn reconcile(&self, l: &Lease, rid: &str, operation: bool) -> Result<()> {
        let Some((_, snapshot)) = self.ledger(rid).await? else {
            return Err(store::uncertain());
        };
        let (a, session) = match self
            .execution_session(l, !operation && l.kind == "tasks")
            .await
        {
            Ok(v) => v,
            Err(e) => return self.park(l, rid, Some(e), operation).await,
        };
        let values = match self.recent(&session).await {
            Ok(v) => v,
            Err(e) => return self.park(l, rid, Some(e), operation).await,
        };
        let expected = match s(&snapshot, "action") {
            "check-in" | "return" => "in_use",
            "leave" => "away",
            "stop" => "completed",
            "cancel" => "cancelled",
            _ => "unknown",
        };
        let matched = values.into_iter().find(|v| {
            if operation {
                s(v, "upstream_reservation_id") == s(&snapshot, "upstream_reservation_id")
                    && s(v, "status") == expected
            } else {
                match_reservation(&snapshot["actual"], v, &snapshot["data"])
            }
        });
        let Some(mut reservation) = matched else {
            return self.park(l, rid, Some(store::uncertain()), operation).await;
        };
        if !operation {
            for k in [
                "seat_id",
                "room_id",
                "building_id",
                "room_name",
                "building_name",
            ] {
                if s(&reservation, k).is_empty() {
                    reservation[k] = snapshot["actual"][k].clone();
                }
            }
        }
        let (svc, l, kind, rid) = (
            self.clone(),
            l.clone(),
            if operation {
                "reservation_operations"
            } else {
                "booking_attempts"
            }
            .to_owned(),
            rid.to_owned(),
        );
        self.db
            .write(move |c| {
                l.check(c)?;

                let saved = svc.upsert_reservation(c, &a, reservation)?;

                let mut r = Record::get(c, &kind, &rid, &l.user)?;

                if matches!(r.status.as_str(), "submitting" | "running") {
                    r.status = "reconciling".into();
                }
                domain::transition(&kind, &r.status, "succeeded")?;

                r.status = "succeeded".into();
                r.next = None;
                r.data["last_error"] = Value::Null;
                if operation {
                    r.data["result"] = json!("学校预约状态已核对");
                } else {
                    r.data["reservation_id"] = saved["id"].clone();
                }
                r.update(c)?;

                finish_ledger(c, &rid, "succeeded")?;

                if l.kind == "tasks" {
                    let mut task = Record::get(c, "tasks", &l.id, &l.user)?;

                    task.status = "succeeded".into();
                    task.next = None;
                    task.data["reservation_id"] = saved["id"].clone();
                    task.data["last_error"] = Value::Null;
                    if b(&task.data, "cancel_requested") {
                        task.data["result_message"] =
                            json!("取消请求到达时学校已接收预约，现已核对成功");
                    }
                    task.update(c)?;

                    store::emit(
                        c,
                        &l.user,
                        Some(&l.account),
                        Some(&l.id),
                        &l.id,
                        "task.succeeded",
                        json!({"task_id":l.id,"reservation_id":saved["id"]}),
                    )?;

                    if !operation {
                        svc.release_school_opening_schedules(c, task.schedule.as_deref())?;
                    }
                }
                store::emit(
                    c,
                    &l.user,
                    Some(&l.account),
                    r.task.as_deref(),
                    &rid,
                    if operation {
                        "reservation.operation_succeeded"
                    } else {
                        "booking.succeeded"
                    },
                    json!({"resource_id":rid,"reservation_id":saved["id"]}),
                )
            })
            .await
    }
    pub fn release_school_opening_schedules(
        &self,
        c: &Connection,
        schedule_id: Option<&str>,
    ) -> Result<()> {
        let Some(schedule_id) = schedule_id else {
            return Ok(());
        };
        let mode: Option<String> = c
            .query_row(
                "SELECT json_extract(data,'$.timing_mode') FROM schedules WHERE id=?",
                [schedule_id],
                |r| r.get::<_, Option<String>>(0),
            )
            .optional()?
            .flatten();
        if mode.as_deref() != Some("school_opening") {
            return Ok(());
        }
        let at = now();
        let tz = chrono_tz::Asia::Shanghai;
        let Some(today) =
            DateTime::from_timestamp_millis(at).map(|v| v.with_timezone(&tz).date_naive())
        else {
            return Ok(());
        };
        let rows = c
            .prepare(
                "SELECT id,next_at FROM schedules WHERE status='enabled' AND next_at>? AND id<>? \
                 AND json_extract(data,'$.timing_mode')='school_opening' \
                 AND json_extract(data,'$.enabled')=1 \
                 AND COALESCE(json_extract(data,'$.deleted'),0)=0",
            )?
            .query_map(params![at, schedule_id], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        let mut released = 0;
        for (sid, next_at) in rows {
            if DateTime::from_timestamp_millis(next_at).map(|v| v.with_timezone(&tz).date_naive())
                != Some(today)
            {
                continue;
            }
            let mut r = Record::get(c, "schedules", &sid, "")?;
            r.next = Some(at);
            r.data["next_run_at"] = json!(timestamp(at));
            r.update(c)?;
            released += 1;
        }
        if released > 0 {
            tracing::info!(
                released,
                schedule_id,
                "school opening confirmed; released waiting schedules"
            );
        }
        Ok(())
    }
    pub async fn reschedule_school_opening(&self) -> Result<()> {
        let at = now();
        let window =
            domain::SCHOOL_OPENING_WINDOW_SECONDS.min(self.config.max_window.as_secs() as i64);
        self.db
            .write(move |c| {
                let ids = c
                    .prepare(
                        "SELECT id FROM schedules WHERE status='enabled' \
                         AND json_extract(data,'$.timing_mode')='school_opening' \
                         AND json_extract(data,'$.enabled')=1 \
                         AND COALESCE(json_extract(data,'$.deleted'),0)=0",
                    )?
                    .query_map([], |r| r.get::<_, String>(0))?
                    .collect::<std::result::Result<Vec<_>, _>>()?;
                for sid in ids {
                    let mut r = Record::get(c, "schedules", &sid, "")?;
                    let mut changed = false;
                    if n(&r.data, "window_seconds") < window {
                        r.data["window_seconds"] = json!(window);
                        changed = true;
                    }
                    if r.next.is_some_and(|t| t > at) {
                        let (next, _) = domain::next_occurrence(&r.data, at - 1)?;
                        if r.next != Some(next.at) {
                            r.next = Some(next.at);
                            r.data["next_run_at"] = json!(timestamp(next.at));
                            changed = true;
                        }
                    }
                    if changed {
                        r.update(c)?;
                    }
                }
                Ok(())
            })
            .await
    }
    pub async fn materialize(&self) -> Result<()> {
        let svc = self.clone();
        self.db.write(move|c|{let ids=c.prepare("SELECT id FROM schedules WHERE status='enabled' AND next_at<=? LIMIT 100")?.query_map([now()],|r|r.get::<_,String>(0))?.collect::<std::result::Result<Vec<_>,_>>()?;

for sid in ids{let mut r=Record::get(c,"schedules",&sid,"")?;


if !b(&r.data,"enabled")||b(&r.data,"deleted"){continue;}
let mut iterations=0;while r.next.is_some_and(|t|t<=now())&&iterations<100{iterations+=1;
let at=r.next.unwrap();
let tz=s(&r.data,"timezone").parse::<chrono_tz::Tz>().map_err(|_|ApiError::invalid())?;


let local=chrono::DateTime::from_timestamp_millis(at).unwrap().with_timezone(&tz);
let date=(local.date_naive()+chrono::Duration::days(n(&r.data,"booking_date_offset_days"))).format("%Y-%m-%d").to_string();
let key=format!("{}|{}|{}",sid,local.format("%Y-%m-%d"),if s(&r.data,"timing_mode")=="school_opening"{"school_opening".into()}else{local.format("%H:%M").to_string()});
let exists:i64=c.query_row("SELECT count(*) FROM schedule_occurrences WHERE occurrence_key=?",[&key],|r|r.get(0))?;


if exists==0{let a=Account::get(c,r.account.as_deref().unwrap_or(""),&r.user)?;


let mut arrangement=r.data["arrangement"].clone();arrangement["booking_date"]=json!(date);
let deadline=at+n(&r.data,"window_seconds")*1000;
let input=json!({"kind":"reservation","provider_account_id":a.id,"run_at":timestamp(at),"deadline_at":timestamp(deadline),"timezone":r.data["timezone"],"arrangement":arrangement,"retry_policy":r.data["retry_policy"]});
let mut value=task_value(&input,Some(&sid));value["arrangement_snapshot"]["provider_account_id"]=json!(a.id);value["arrangement_snapshot"]["timezone"]=r.data["timezone"].clone();
let status=if deadline<=now(){value["last_error"]=json!(ApiError::new(410,"TASK_EXPIRED","恢复时任务窗口已结束"));"expired"}else{"scheduled"};
let mut task=Record::new("tasks",&r.user,Some(a.id),status,value);task.generation=a.generation;task.schedule=Some(sid.clone());task.run=Some(at);task.deadline=Some(deadline);task.next=if status=="expired"{None}else{Some(at)};task.insert(c)?;

c.execute("INSERT INTO schedule_occurrences VALUES(?,?,?,?)",params![key,sid,task.id,at])?;

store::emit(c,&r.user,r.account.as_deref(),Some(&task.id),&task.id,"task.created",json!({"task_id":task.id,"schedule_id":sid}))?;

}
let(next,skips)=domain::next_occurrence(&r.data,at)?;

for skip in skips{let key=format!("{}|{}|{}",sid,s(&skip,"local_date"),s(&skip,"local_time"));
if c.execute("INSERT OR IGNORE INTO skipped_schedule_occurrences VALUES(?,?,?)",params![key,sid,s(&skip,"reason")])?>0{store::emit(c,&r.user,r.account.as_deref(),None,&sid,"schedule.skipped",skip)?;

}}r.next=Some(next.at);r.data["next_run_at"]=json!(timestamp(next.at));}r.update(c)?;

}
let _=svc;Ok(())}).await
    }
    pub async fn maintain(&self) -> Result<()> {
        let svc = self.clone();
        self.db.write(move|c|{let expired=c.prepare("SELECT a.id FROM booking_attempts a LEFT JOIN challenges h ON h.id=json_extract(a.data,'$.challenge_id') WHERE a.status='awaiting_challenge' AND a.lease_until<=? AND (a.deadline_at<=? OR h.expires_at<=?) LIMIT 100")?.query_map(params![now(),now(),now()],|r|r.get::<_,String>(0))?.collect::<std::result::Result<Vec<_>,_>>()?;

for rid in expired{let mut r=Record::get(c,"booking_attempts",&rid,"")?;


if r.task.is_some(){continue;}r.status="expired".into();r.next=None;r.data["last_error"]=json!(ApiError::new(410,"CHALLENGE_EXPIRED","人工验证码已过期"));r.update(c)?;

store::release(c,r.account.as_deref().unwrap_or(""),&rid)?;

store::emit(c,&r.user,r.account.as_deref(),None,&rid,"booking.expired",json!({"booking_attempt_id":rid}))?;

}c.execute("UPDATE challenges SET status='expired' WHERE expires_at<=? AND status IN ('active','busy')",[now()])?;


let paused=c.prepare("SELECT id FROM tasks WHERE status='paused' AND deadline_at<=? AND lease_until<=? AND NOT EXISTS(SELECT 1 FROM school_operations o WHERE o.account_id=tasks.account_id AND o.status IN ('submitting','reconciling')) LIMIT 100")?.query_map(params![now(),now()],|r|r.get::<_,String>(0))?.collect::<std::result::Result<Vec<_>,_>>()?;

for rid in paused{let mut r=Record::get(c,"tasks",&rid,"")?;

r.status="expired".into();r.next=None;r.data["last_error"]=json!(ApiError::new(410,"TASK_EXPIRED","任务窗口已结束"));crate::commands::abandon(c,&r)?;

r.update(c)?;

store::release(c,r.account.as_deref().unwrap_or(""),&rid)?;

store::emit(c,&r.user,r.account.as_deref(),Some(&rid),&rid,"task.expired",json!({"task_id":rid}))?;

}c.execute("DELETE FROM account_execution_leases WHERE holder_kind='session' AND lease_until<=? AND uncertain=0 AND NOT EXISTS(SELECT 1 FROM school_operations o WHERE o.account_id=account_execution_leases.account_id AND o.status IN ('submitting','reconciling'))",[now()])?;

c.execute("UPDATE idempotency_records SET state='complete',response_status=409,response=?,completed_at=? WHERE state='pending' AND created_at<?",params![json!({"error":ApiError::new(409,"COMMAND_INTERRUPTED","命令已中断，请读取当前状态")}).to_string(),now(),now()-svc.config.lease_ttl.as_millis()as i64])?;

c.execute("DELETE FROM event_tickets WHERE expires_at<?",[now()])?;

c.execute("UPDATE challenges SET data=json_set(data,'$.image','', '$.hint_image','') WHERE expires_at<? AND status IN ('consumed','expired')",[now()-3600000])?;


        let rows=c.prepare("SELECT o.id,e.id,e.user_id,e.account_id,e.task_id,e.type,e.data,e.occurred_at FROM outbox o JOIN events e ON e.id=o.event_id WHERE o.state='queued' AND o.next_at<=? LIMIT 100")?.query_map([now()],|r|Ok((r.get::<_,i64>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,Option<String>>(3)?,r.get::<_,Option<String>>(4)?,r.get::<_,String>(5)?,r.get::<_,String>(6)?,r.get::<_,i64>(7)?)))?.collect::<std::result::Result<Vec<_>,_>>()?;

for(oid,eid,user,account,task,kind,data,at)in rows{let preferences=Record::get(c,"notification_preferences",&user,&user)?;


let subscribed=array(&preferences.data["event_types"]).is_empty()||array(&preferences.data["event_types"]).iter().any(|v|v.as_str()==Some(&kind));
if subscribed{let exists:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM notifications WHERE user_id=? AND upstream_id=?)",params![user,eid],|r|r.get(0))?;


if !exists{let title=match kind.as_str(){"task.succeeded"|"booking.succeeded"=>"预约已确认","task.failed"|"booking.failed"=>"预约未完成","booking.challenge_required"=>"预约需要人工验证","booking.result_uncertain"=>"预约结果仍在核对","provider.session_expired"=>"学校会话已过期","task.expired"=>"预约任务窗口已结束","reservation.updated"=>"预约状态已更新",_=>"预约服务已更新"};
let mut r=Record::new("notifications",&user,account,"unread",json!({"id":id("ntf_"),"event_id":eid,"type":kind,"title":title,"data":serde_json::from_str::<Value>(&data)?,"read":false,"created_at":timestamp(at)}));r.created=at;r.task=task;r.upstream=Some(eid);r.insert(c)?;

}}c.execute("UPDATE outbox SET state='delivered',attempts=attempts+1,delivered_at=? WHERE id=?",params![now(),oid])?;

}
let before=now()-svc.config.event_retention.as_millis()as i64;c.execute("DELETE FROM outbox WHERE state='delivered' AND event_id IN (SELECT id FROM events WHERE occurred_at<? LIMIT 1000)",[before])?;

c.execute("DELETE FROM events WHERE occurred_at<? AND NOT EXISTS(SELECT 1 FROM outbox WHERE outbox.event_id=events.id) AND id IN(SELECT id FROM events WHERE occurred_at<? LIMIT 1000)",params![before,before])?;

c.execute("DELETE FROM idempotency_records WHERE state='complete' AND completed_at<? AND NOT EXISTS(SELECT 1 FROM school_operations o WHERE o.resource_id=idempotency_records.resource_id AND o.status IN ('submitting','reconciling')) AND NOT EXISTS(SELECT 1 FROM tasks r WHERE r.id=idempotency_records.resource_id AND r.status NOT IN ('succeeded','failed','cancelled','expired')) AND NOT EXISTS(SELECT 1 FROM booking_attempts r WHERE r.id=idempotency_records.resource_id AND r.status NOT IN ('succeeded','failed','cancelled','expired')) AND NOT EXISTS(SELECT 1 FROM reservation_operations r WHERE r.id=idempotency_records.resource_id AND r.status NOT IN ('succeeded','failed'))",[now()-svc.config.idem_retention.as_millis()as i64])?;

Ok(())}).await
    }
}
fn start_ledger(c: &rusqlite::Connection, l: &Lease, r: &Record, snapshot: Value) -> Result<()> {
    l.check(c)?;

    c.execute("INSERT INTO school_operations(id,user_id,account_id,resource_kind,resource_id,holder_id,account_generation,fence,status,request_snapshot,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,'submitting',?,?,?)",params![id("led_"),r.user,r.account,r.kind,r.id,l.id,r.generation,l.fence,snapshot.to_string(),now(),now()])?;

    c.execute("UPDATE account_execution_leases SET uncertain=1 WHERE account_id=? AND holder_id=? AND generation=?",params![l.account,l.id,l.account_fence])?;

    Ok(())
}
fn finish_ledger(c: &rusqlite::Connection, rid: &str, status: &str) -> Result<()> {
    c.execute(
        "UPDATE school_operations SET status=?,updated_at=? WHERE resource_id=?",
        params![status, now(), rid],
    )?;

    if status != "reconciling" {
        c.execute("UPDATE account_execution_leases SET uncertain=0 WHERE account_id=(SELECT account_id FROM school_operations WHERE resource_id=?) AND NOT EXISTS(SELECT 1 FROM school_operations o WHERE o.account_id=account_execution_leases.account_id AND o.status IN ('submitting','reconciling'))",[rid])?;
    }
    Ok(())
}
fn match_reservation(a: &Value, v: &Value, data: &Value) -> bool {
    if s(v, "booking_date") != s(a, "booking_date")
        || s(v, "upstream_reservation_id").is_empty()
        || array(&data["baseline_ids"])
            .iter()
            .any(|id| id.as_str() == Some(s(v, "upstream_reservation_id")))
    {
        return false;
    }
    if !s(v, "seat_id").is_empty() && !s(a, "seat_id").is_empty() {
        if s(v, "seat_id") != s(a, "seat_id") {
            return false;
        }
    } else if s(v, "seat_name").trim() != s(a, "seat_name").trim()
        || s(v, "room_name") != s(a, "room_name")
        || s(v, "building_name") != s(a, "building_name")
    {
        return false;
    }
    for k in ["building_id", "room_id"] {
        if !s(v, k).is_empty() && s(v, k) != s(a, k) {
            return false;
        }
    }
    let Ok(begin) = domain::hm(s(v, "start_time"), false) else {
        return false;
    };
    let Ok(end) = domain::hm(s(v, "end_time"), true) else {
        return false;
    };
    if end != n(a, "end_minutes") {
        return false;
    }
    if s(data, "start_value") == "-1" {
        let Ok(at) = domain::time(data, "submitted_at") else {
            return false;
        };
        let at = chrono::DateTime::from_timestamp_millis(at)
            .unwrap()
            .with_timezone(&chrono_tz::Asia::Shanghai);
        let minute = at.hour() as i64 * 60 + at.minute() as i64;
        begin >= minute && begin <= minute + 1
    } else {
        begin == n(a, "start_minutes")
    }
}
