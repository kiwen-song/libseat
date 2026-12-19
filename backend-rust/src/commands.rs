use crate::{
    database::{self, timestamp},
    domain::{self, array, b, n, s},
    error::{ApiError, Result},
    service::{Account, Command, Service, attempt_value, task_value},
    store::{self, Record, id, now},
};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
pub fn get_record(c: &Connection, kind: &str, id: &str, user: &str, rev: i64) -> Result<Record> {
    let r = Record::get(c, kind, id, user)?;

    if rev >= 0 {
        store::revision(r.revision, rev)?;
    }
    Ok(r)
}
fn update(c: &Connection, r: &mut Record, kind: &str) -> Result<()> {
    r.update(c)?;
    let mut data = json!({"resource_id":r.id,"revision":r.revision,"status":r.status});
    if kind.starts_with("task.") {
        data["task_id"] = json!(r.id);
    }
    if kind.starts_with("booking.") {
        data["booking_attempt_id"] = json!(r.id);
    }
    if kind.starts_with("schedule.") {
        data["schedule_id"] = json!(r.id);
    }

    store::emit(
        c,
        &r.user,
        r.account.as_deref(),
        r.task.as_deref(),
        &r.id,
        kind,
        data,
    )
}
fn unattended(c: &Connection, svc: &Service, user: &str, id: &str) -> Result<Account> {
    let a = Account::get(c, id, user)?;

    if a.deleted || !a.stored {
        return Err(ApiError::new(
            422,
            "CREDENTIAL_REQUIRED",
            "自动任务需要明确授权保存学校密码",
        ));
    }
    if !svc.provider.ocr_available() {
        return Err(ApiError::new(
            503,
            "OCR_UNAVAILABLE",
            "自动任务需要 OCR 服务",
        ));
    }
    Ok(a)
}
pub fn cancel_account(c: &Connection, user: &str, aid: &str) -> Result<()> {
    let unknown:i64=c.query_row("SELECT count(*) FROM school_operations WHERE account_id=? AND status IN ('submitting','reconciling')",[aid],|r|r.get(0))?;

    if unknown > 0 {
        return Err(store::uncertain());
    }
    let ids=c.prepare("SELECT id FROM tasks WHERE user_id=? AND account_id=? AND status NOT IN ('succeeded','failed','cancelled','expired')")?.query_map(params![user,aid],|r|r.get::<_,String>(0))?.collect::<std::result::Result<Vec<_>,_>>()?;

    for tid in ids {
        let mut r = Record::get(c, "tasks", &tid, user)?;

        if matches!(r.status.as_str(), "submitting" | "reconciling") {
            return Err(store::uncertain());
        }
        r.status = "cancelled".into();
        r.next = None;
        r.data["cancel_requested"] = json!(true);
        abandon(c, &r)?;

        update(c, &mut r, "task.cancelled")?;

        store::release(c, aid, &tid)?;
    }
    let ids = c
        .prepare("SELECT id FROM schedules WHERE user_id=? AND account_id=? AND status<>'deleted'")?
        .query_map(params![user, aid], |r| r.get::<_, String>(0))?
        .collect::<std::result::Result<Vec<_>, _>>()?;

    for sid in ids {
        let mut r = Record::get(c, "schedules", &sid, user)?;

        r.status = "disabled".into();
        r.next = None;
        r.data["enabled"] = json!(false);
        r.data["next_run_at"] = Value::Null;
        update(c, &mut r, "schedule.updated")?;
    }
    Ok(())
}
pub fn abandon(c: &Connection, task: &Record) -> Result<()> {
    let aid = s(&task.data, "booking_attempt_id");
    if aid.is_empty() {
        return Ok(());
    }
    let mut a = Record::get(c, "booking_attempts", aid, &task.user)?;

    if store::terminal(&a.status) {
        return Ok(());
    }
    if matches!(a.status.as_str(), "submitting" | "reconciling") {
        return Err(store::uncertain());
    }
    a.status = "cancelled".into();
    a.next = None;
    a.update(c)?;

    c.execute(
        "UPDATE challenges SET status='expired' WHERE attempt_id=? AND status IN ('active','busy')",
        [&a.id],
    )?;

    Ok(())
}
pub async fn apply(
    svc: &Service,
    cmd: Command,
    op: String,
    params: std::collections::HashMap<String, String>,
    revision: i64,
    input: Value,
    status: u16,
) -> Result<Value> {
    let should_wake = matches!(
        op.as_str(),
        "task_create"
            | "task_patch"
            | "task_resume"
            | "task_retry"
            | "schedule_create"
            | "schedule_patch"
            | "attempt_create"
            | "attempt_answer"
    ) || op.starts_with("reservation_action_");
    let svc2 = svc.clone();
    let cmd2 = cmd.clone();
    let result = svc
        .db
        .write(move |c| {
            if let Some((_, value)) = cmd2.replay(c)? {
                return Ok(value);
            }
            let p = |key: &str| params.get(key).map(String::as_str).unwrap_or("");
            let user = cmd2.user.as_str();
            let value = local(c, &svc2, &op, &p, user, revision, input)?;

            match value {
                Mutation::Record(r) => {
                    cmd2.save(c, &r.kind, &r.id, status, None, false)?;

                    Ok(r.data)
                }
                Mutation::Plain(data) => {
                    cmd2.save(c, "", "", status, Some(&data), false)?;

                    Ok(data)
                }
            }
        })
        .await?;

    if should_wake {
        svc.wake.notify_one();
    }
    Ok(result)
}
pub enum Mutation {
    Record(Box<Record>),
    Plain(Value),
}
fn local<'a>(
    c: &Connection,
    svc: &Service,
    op: &str,
    p: &dyn Fn(&str) -> &'a str,
    user: &str,
    rev: i64,
    mut input: Value,
) -> Result<Mutation> {
    let plain = |v| Ok(Mutation::Plain(v));
    let record = |v| Ok(Mutation::Record(Box::new(v)));
    match op {
        "logout" | "logout_all" | "session_delete" => {
            let sid = if op == "logout" {
                p("current_session")
            } else {
                p("session_id")
            };
            if op != "logout_all" {
                let count: i64 = c.query_row(
                    "SELECT count(*) FROM app_sessions WHERE id=? AND user_id=?",
                    params![sid, user],
                    |r| r.get(0),
                )?;

                if count == 0 {
                    return Err(ApiError::not_found());
                }
            }
            c.execute("UPDATE app_sessions SET revoked_at=COALESCE(revoked_at,?) WHERE user_id=? AND (?='' OR id=?)",params![now(),user,if op=="logout_all"{""}else{sid},if op=="logout_all"{""}else{sid}])?;

            plain(json!({"revoked":true}))
        }
        "me_patch" => {
            let u = database::user(c, user)?;

            store::revision(n(&u, "revision"), rev)?;

            if input.get("display_name").is_none_or(Value::is_null)
                && input.get("timezone").is_none_or(Value::is_null)
            {
                return Err(ApiError::invalid());
            }
            let name = input["display_name"]
                .as_str()
                .unwrap_or(s(&u, "display_name"))
                .trim();
            let tz = input["timezone"].as_str().unwrap_or(s(&u, "timezone"));
            if name.is_empty() || name.chars().count() > 80 || tz.parse::<chrono_tz::Tz>().is_err()
            {
                return Err(ApiError::invalid());
            }
            if c.execute("UPDATE users SET display_name=?,timezone=?,revision=revision+1 WHERE id=? AND revision=?",params![name,tz,user,rev])?!=1{return Err(ApiError::new(412,"REVISION_CONFLICT","用户已更新"));}
            store::emit(c, user, None, None, user, "user.updated", json!({}))?;

            plain(database::user(c, user)?)
        }
        "preferences_put" => {
            let providers = input["providers"]
                .as_object()
                .ok_or_else(ApiError::invalid)?;

            if providers.len() != 1 || !providers.contains_key("lnu") {
                return Err(ApiError::invalid());
            }
            domain::template(&providers["lnu"], false)?;

            let mut r = get_record(c, "preferences", user, user, rev)?;

            r.data = json!({"revision":r.revision,"providers":input["providers"]});
            update(c, &mut r, "preferences.updated")?;

            record(r)
        }
        "notification_preferences_put" => {
            if !input["event_types"].is_array() {
                return Err(ApiError::invalid());
            }
            let types = array(&input["event_types"]);
            if types.len() > 50
                || types.iter().any(|v| {
                    !crate::service::event_types()
                        .iter()
                        .any(|s| v.as_str() == Some(s))
                })
            {
                return Err(ApiError::invalid());
            }
            let start = input["quiet_start"].as_str();
            let end = input["quiet_end"].as_str();
            if start.is_some() != end.is_some() {
                return Err(ApiError::invalid());
            }
            if let Some(start) = start {
                domain::hm(start, false)?;

                domain::hm(end.unwrap(), false)?;
            }
            if s(&input, "timezone").is_empty() {
                input["timezone"] = json!(svc.config.timezone);
            }
            if s(&input, "timezone").parse::<chrono_tz::Tz>().is_err() {
                return Err(ApiError::invalid());
            }
            let mut r = get_record(c, "notification_preferences", user, user, rev)?;

            input["revision"] = json!(r.revision);
            r.data = input;
            r.update(c)?;

            record(r)
        }
        "task_create" => {
            let mut value = task_value(&input, None);
            domain::task(&mut value, svc.config.max_window.as_millis() as i64)?;

            let a = unattended(c, svc, user, s(&value, "provider_account_id"))?;

            let mut r = Record::new("tasks", user, Some(a.id), "scheduled", value);
            r.generation = a.generation;
            r.run = Some(domain::time(&r.data, "run_at")?);
            r.deadline = Some(domain::time(&r.data, "deadline_at")?);
            r.next = r.run;
            r.insert(c)?;

            store::emit(
                c,
                user,
                r.account.as_deref(),
                Some(&r.id),
                &r.id,
                "task.created",
                json!({"task_id":r.id,"run_at":r.data["run_at"]}),
            )?;

            record(r)
        }
        "task_patch" => {
            let mut r = get_record(c, "tasks", p("task_id"), user, rev)?;

            if !matches!(r.status.as_str(), "scheduled" | "paused") || r.until > now() {
                return Err(store::conflict());
            }
            for key in ["run_at", "deadline_at", "timezone", "retry_policy"] {
                if !input[key].is_null() {
                    r.data[key] = input[key].clone();
                }
            }
            if !input["arrangement"].is_null() {
                r.data["arrangement_snapshot"] = input["arrangement"].clone();
            }
            domain::task(&mut r.data, svc.config.max_window.as_millis() as i64)?;

            r.run = Some(domain::time(&r.data, "run_at")?);
            r.deadline = Some(domain::time(&r.data, "deadline_at")?);
            if r.status == "scheduled" {
                r.next = r.run;
            }
            update(c, &mut r, "task.updated")?;

            record(r)
        }
        "task_pause" | "task_resume" | "task_cancel" => {
            let mut r = get_record(
                c,
                "tasks",
                p("task_id"),
                user,
                if op == "task_cancel" { -1 } else { rev },
            )?;

            let event;
            match op {
                "task_pause" => {
                    if matches!(r.status.as_str(), "submitting" | "reconciling")
                        || store::terminal(&r.status)
                    {
                        return Err(store::conflict());
                    }
                    if r.status == "paused" {
                        return record(r);
                    }
                    r.data["pause_requested"] = json!(true);
                    if r.until <= now() {
                        domain::transition("tasks", &r.status, "paused")?;

                        r.status = "paused".into();
                        r.next = None;
                        event = "task.paused";
                    } else {
                        event = "task.pause_requested";
                    }
                }
                "task_resume" => {
                    if r.status != "paused" {
                        return Err(store::conflict());
                    }
                    if r.deadline.is_none_or(|d| d <= now()) {
                        return Err(ApiError::new(410, "TASK_EXPIRED", "任务窗口已结束"));
                    }
                    r.data["pause_requested"] = json!(false);
                    r.status = "scheduled".into();
                    r.next = Some(now().max(r.run.unwrap_or(0)));
                    event = "task.resumed";
                }
                _ => {
                    if r.status == "cancelled" {
                        return record(r);
                    }
                    if store::terminal(&r.status) {
                        return Err(store::conflict());
                    }
                    r.data["cancel_requested"] = json!(true);
                    if !matches!(r.status.as_str(), "submitting" | "reconciling")
                        && r.until <= now()
                    {
                        domain::transition("tasks", &r.status, "cancelled")?;

                        r.status = "cancelled".into();
                        r.next = None;
                        event = "task.cancelled";
                    } else {
                        event = "task.cancel_requested";
                    }
                }
            }
            if matches!(r.status.as_str(), "paused" | "cancelled") {
                abandon(c, &r)?;

                store::release(c, r.account.as_deref().unwrap_or(""), &r.id)?;
            }
            update(c, &mut r, event)?;

            record(r)
        }
        "task_retry" => {
            let old = get_record(c, "tasks", p("task_id"), user, -1)?;

            if !matches!(old.status.as_str(), "failed" | "expired") {
                return Err(store::conflict());
            }
            let ledger: Option<String> = c
                .query_row(
                    "SELECT status FROM school_operations WHERE resource_id=?",
                    [s(&old.data, "booking_attempt_id")],
                    |r| r.get(0),
                )
                .optional()?;

            if ledger.is_some_and(|s| s != "failed") {
                return Err(store::uncertain());
            }
            let a = unattended(c, svc, user, old.account.as_deref().unwrap_or(""))?;

            let mut value = old.data;
            value["id"] = json!(id("tsk_"));
            value["revision"] = json!(1);
            value["run_at"] = input["run_at"].clone();
            value["deadline_at"] = input["deadline_at"].clone();
            for k in [
                "booking_attempt_id",
                "reservation_id",
                "last_error",
                "next_attempt_at",
                "schedule_id",
            ] {
                value[k] = Value::Null;
            }
            for k in ["attempt_count", "login_attempts"] {
                value[k] = json!(0);
            }
            for k in ["cancel_requested", "pause_requested"] {
                value[k] = json!(false);
            }
            value["result_message"] = json!("");
            value["created_at"] = json!(timestamp(now()));
            value["updated_at"] = json!(timestamp(now()));
            domain::task(&mut value, svc.config.max_window.as_millis() as i64)?;

            let mut r = Record::new("tasks", user, Some(a.id), "scheduled", value);
            r.generation = a.generation;
            r.run = Some(domain::time(&r.data, "run_at")?);
            r.deadline = Some(domain::time(&r.data, "deadline_at")?);
            r.next = r.run;
            r.insert(c)?;

            store::emit(
                c,
                user,
                r.account.as_deref(),
                Some(&r.id),
                &r.id,
                "task.created",
                json!({"task_id":r.id,"retry_of":p("task_id")}),
            )?;

            record(r)
        }
        "schedule_create" => {
            let a = unattended(c, svc, user, s(&input, "provider_account_id"))?;

            input["id"] = json!(id("sch_"));
            input["revision"] = json!(1);
            input["enabled"] = json!(input["enabled"].as_bool().unwrap_or(true));
            input["created_at"] = json!(timestamp(now()));
            input["deleted"] = json!(false);
            input["existing_task_count"] = json!(0);
            domain::schedule(&mut input, svc.config.max_window.as_secs() as i64)?;

            let next = if b(&input, "enabled") {
                Some(domain::next_occurrence(&input, now() - 1)?.0.at)
            } else {
                None
            };
            input["next_run_at"] = json!(next.map(timestamp));
            let status = if b(&input, "enabled") {
                "enabled"
            } else {
                "disabled"
            };
            let mut r = Record::new("schedules", user, Some(a.id), status, input);
            r.generation = a.generation;
            r.next = next;
            r.insert(c)?;

            store::emit(
                c,
                user,
                r.account.as_deref(),
                None,
                &r.id,
                "schedule.created",
                json!({"schedule_id":r.id}),
            )?;

            record(r)
        }
        "schedule_patch" => {
            let mut r = get_record(c, "schedules", p("schedule_id"), user, rev)?;

            if b(&r.data, "deleted") {
                return Err(ApiError::not_found());
            }
            for (k, v) in input.as_object().ok_or_else(ApiError::invalid)? {
                if !v.is_null() {
                    r.data[k] = v.clone();
                }
            }
            domain::schedule(&mut r.data, svc.config.max_window.as_secs() as i64)?;

            if b(&r.data, "enabled") {
                unattended(c, svc, user, r.account.as_deref().unwrap_or(""))?;

                r.next = Some(domain::next_occurrence(&r.data, now() - 1)?.0.at);
                r.status = "enabled".into();
            } else {
                r.next = None;
                r.status = "disabled".into();
            }
            r.data["next_run_at"] = json!(r.next.map(timestamp));
            update(c, &mut r, "schedule.updated")?;

            record(r)
        }
        "schedule_delete" => {
            let mut r = get_record(c, "schedules", p("schedule_id"), user, -1)?;

            if r.status == "deleted" {
                return record(r);
            }
            r.status = "deleted".into();
            r.next = None;
            r.data["deleted"] = json!(true);
            r.data["enabled"] = json!(false);
            r.data["next_run_at"] = Value::Null;
            let count: i64 = c.query_row(
                "SELECT count(*) FROM tasks WHERE schedule_id=?",
                [&r.id],
                |r| r.get(0),
            )?;

            r.data["existing_task_count"] = json!(count);
            update(c, &mut r, "schedule.deleted")?;

            record(r)
        }
        "plan_delete" => {
            let mut r = get_record(c, "booking_plans", p("plan_id"), user, -1)?;

            let count:i64=c.query_row("SELECT count(*) FROM booking_attempts WHERE parent_id=? AND status NOT IN ('succeeded','failed','cancelled','expired')",[&r.id],|r|r.get(0))?;

            if count > 0 {
                return Err(store::conflict());
            }
            if r.status != "deleted" {
                r.status = "deleted".into();
                r.data["deleted"] = json!(true);
                r.update(c)?;
            }
            record(r)
        }
        "attempt_create" => {
            let plan = get_record(
                c,
                "booking_plans",
                s(&input, "plan_id"),
                user,
                n(&input, "plan_revision"),
            )?;

            if plan.status == "deleted" || domain::time(&plan.data, "expires_at")? <= now() {
                return Err(ApiError::new(410, "PLAN_EXPIRED", "计划已过期"));
            }
            let a = Account::get(c, plan.account.as_deref().unwrap_or(""), user)?;

            if a.deleted || a.generation != plan.generation {
                return Err(ApiError::new(410, "PLAN_EXPIRED", "学校会话已变化"));
            }
            let mode = s(&input, "verification_mode");
            if !matches!(mode, "auto" | "manual" | "none")
                || s(&input, "client_reference").len() > 128
            {
                return Err(ApiError::invalid());
            }
            let mut r = Record::new(
                "booking_attempts",
                user,
                plan.account.clone(),
                "queued",
                attempt_value(&plan, mode, None, s(&input, "client_reference")),
            );
            r.parent = Some(plan.id);
            r.generation = a.generation;
            r.next = Some(now());
            r.deadline = Some(domain::time(&plan.data, "expires_at")?);
            r.private = plan.private;
            store::reserve(c, &a.id, "booking_attempts", &r.id)?;

            r.insert(c)?;

            store::emit(
                c,
                user,
                Some(&a.id),
                None,
                &r.id,
                "booking.created",
                json!({"booking_attempt_id":r.id}),
            )?;

            record(r)
        }
        "attempt_cancel" => {
            let mut r = get_record(c, "booking_attempts", p("attempt_id"), user, -1)?;

            if r.task.is_some() {
                return Err(store::conflict());
            }
            if matches!(
                r.status.as_str(),
                "submitting" | "reconciling" | "succeeded"
            ) {
                return Err(store::uncertain());
            }
            if !store::terminal(&r.status) {
                r.status = "cancelled".into();
                r.next = None;
                update(c, &mut r, "booking.cancelled")?;

                c.execute(
                    "UPDATE challenges SET status='expired' WHERE attempt_id=?",
                    [&r.id],
                )?;

                store::release(c, r.account.as_deref().unwrap_or(""), &r.id)?;
            }
            record(r)
        }
        "attempt_answer" => {
            let mut r = get_record(c, "booking_attempts", p("attempt_id"), user, -1)?;

            if r.status != "awaiting_challenge" || r.until > now() {
                return Err(store::conflict());
            }
            let cid = s(&input, "challenge_id");
            if cid != s(&r.data, "challenge_id") {
                return Err(store::conflict());
            }
            let(data,version,status,owner,aid,generation):(String,i64,String,String,String,i64)=c.query_row("SELECT data,version,status,user_id,attempt_id,generation FROM challenges WHERE id=?",[cid],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?)))?;

            if owner != user
                || aid != r.id
                || generation != r.generation
                || status != "active"
                || version != n(&input, "challenge_version")
            {
                return Err(ApiError::new(
                    409,
                    "CHALLENGE_STATE_CONFLICT",
                    "验证码状态已变化",
                ));
            }
            crate::provider::validate_clicks(&serde_json::from_str(&data)?, &input["clicks"])?;

            c.execute(
                "UPDATE challenges SET status='busy' WHERE id=? AND version=?",
                params![cid, version],
            )?;

            r.private["clicks"] = input["clicks"].clone();
            r.private["checking_started"] = json!(false);
            r.status = "verifying".into();
            r.next = Some(now());
            update(c, &mut r, "booking.answer_received")?;

            record(r)
        }
        "event_ticket" => {
            let token = crate::crypto::token();
            c.execute(
                "INSERT INTO event_tickets VALUES(?,?,?,?,NULL)",
                params![
                    crate::crypto::hash(&token),
                    user,
                    p("current_session"),
                    now() + 60000
                ],
            )?;

            plain(json!({"ticket":token,"expires_in":60}))
        }
        "account_delete" => {
            let a = Account::get(c, p("account_id"), user)?;

            if a.deleted {
                return plain(database::account(
                    c,
                    user,
                    &a.id,
                    svc.provider.ocr_available(),
                )?);
            }
            if c.query_row(
                "SELECT EXISTS(SELECT 1 FROM account_execution_leases WHERE account_id=?)",
                [&a.id],
                |r| r.get::<_, bool>(0),
            )? {
                return Err(store::busy());
            }
            cancel_account(c, user, &a.id)?;

            c.execute("UPDATE provider_accounts SET deleted=1,session_status='deleted',credentials_stored=0,generation=generation+1,revision=revision+1 WHERE id=? AND user_id=?",params![a.id,user])?;

            c.execute(
                "DELETE FROM encrypted_credentials WHERE account_id=?",
                [&a.id],
            )?;

            c.execute("UPDATE challenges SET status='expired' WHERE account_id=? AND status IN ('active','busy')",[&a.id])?;

            store::emit(
                c,
                user,
                Some(&a.id),
                None,
                &a.id,
                "provider.account_removed",
                json!({"provider_account_id":a.id}),
            )?;

            plain(database::account(c, user, &a.id, false)?)
        }
        "credentials" => {
            let a = Account::get(c, p("account_id"), user)?;

            store::revision(a.revision, rev)?;

            if a.deleted {
                return Err(ApiError::not_found());
            }
            if !s(&input, "password").is_empty() {
                return Err(ApiError::internal());
            }
            if input["remember_credential"] == false {
                if c.query_row(
                    "SELECT EXISTS(SELECT 1 FROM account_execution_leases WHERE account_id=?)",
                    [&a.id],
                    |r| r.get::<_, bool>(0),
                )? {
                    return Err(store::busy());
                }
                cancel_account(c, user, &a.id)?;

                c.execute(
                    "DELETE FROM encrypted_credentials WHERE account_id=? AND kind='password'",
                    [&a.id],
                )?;

                c.execute("UPDATE provider_accounts SET credentials_stored=0,generation=generation+1,revision=revision+1 WHERE id=?",[&a.id])?;
                store::emit(
                    c,
                    user,
                    Some(&a.id),
                    None,
                    &a.id,
                    "provider.credentials_removed",
                    json!({"provider_account_id":a.id}),
                )?;
            } else if input["remember_credential"] == true && !a.stored {
                return Err(ApiError::new(422, "CREDENTIAL_REQUIRED", "请提供学校密码"));
            }
            plain(database::account(
                c,
                user,
                &a.id,
                svc.provider.ocr_available(),
            )?)
        }
        "device_create" => {
            let installation = s(&input, "installation_id");
            if installation.is_empty()
                || installation.len() > 128
                || !crate::service::valid_platform(s(&input, "platform"))
                || !matches!(s(&input, "push_provider"), "none" | "apns" | "fcm")
            {
                return Err(ApiError::invalid());
            }
            if s(&input, "push_provider") == "none" && !s(&input, "push_token").is_empty() {
                return Err(ApiError::invalid());
            }
            let old: Option<String> = c
                .query_row(
                    "SELECT id FROM devices WHERE user_id=? AND upstream_id=?",
                    params![user, installation],
                    |r| r.get(0),
                )
                .optional()?;

            let mut r = if let Some(id) = old {
                Record::get(c, "devices", &id, user)?
            } else {
                Record::new(
                    "devices",
                    user,
                    None,
                    "active",
                    json!({"id":id("dev_"),"installation_id":installation,"platform":input["platform"],"push_provider":input["push_provider"],"push_configured":false,"enabled":input["enabled"].as_bool().unwrap_or(true),"created_at":timestamp(now()),"deleted":false}),
                )
            };
            r.upstream = Some(installation.into());
            r.status = "active".into();
            r.data["deleted"] = json!(false);
            r.data["platform"] = input["platform"].clone();
            r.data["push_provider"] = input["push_provider"].clone();
            r.data["enabled"] = json!(input["enabled"].as_bool().unwrap_or(true));
            let exists: i64 =
                c.query_row("SELECT count(*) FROM devices WHERE id=?", [&r.id], |r| {
                    r.get(0)
                })?;

            if exists == 0 {
                r.data["push_configured"] = json!(!s(&input, "push_token").is_empty());
                r.insert(c)?;
                if !s(&input, "push_token").is_empty() {
                    device_secret(c, svc, user, &r.id, s(&input, "push_token"))?;
                }
            } else {
                if let Some(token) = input["push_token"].as_str() {
                    device_secret(c, svc, user, &r.id, token)?;
                } else if s(&r.data, "push_provider") == "none" {
                    device_secret(c, svc, user, &r.id, "")?;
                }
                let configured: bool = c.query_row(
                    "SELECT EXISTS(SELECT 1 FROM device_credentials WHERE device_id=?)",
                    [&r.id],
                    |row| row.get(0),
                )?;
                r.data["push_configured"] = json!(configured);
                r.update(c)?;
            }
            store::emit(
                c,
                user,
                None,
                None,
                &r.id,
                "device.updated",
                json!({"device_id":r.id}),
            )?;

            record(r)
        }
        "device_patch" | "device_delete" => {
            let mut r = get_record(c, "devices", p("device_id"), user, -1)?;

            if op == "device_delete" {
                r.status = "deleted".into();
                r.data["deleted"] = json!(true);
                r.data["enabled"] = json!(false);
                r.data["push_configured"] = json!(false);
                c.execute("DELETE FROM device_credentials WHERE device_id=?", [&r.id])?;
            } else {
                if b(&r.data, "deleted") {
                    return Err(ApiError::not_found());
                }
                if let Some(v) = input["push_provider"].as_str() {
                    if !matches!(v, "none" | "apns" | "fcm") {
                        return Err(ApiError::invalid());
                    }
                    r.data["push_provider"] = json!(v);
                }
                if let Some(v) = input["enabled"].as_bool() {
                    r.data["enabled"] = json!(v);
                }
                if let Some(token) = input["push_token"].as_str() {
                    if s(&r.data, "push_provider") == "none" && !token.is_empty() {
                        return Err(ApiError::invalid());
                    }
                    device_secret(c, svc, user, &r.id, token)?;
                }
                if s(&r.data, "push_provider") == "none" {
                    device_secret(c, svc, user, &r.id, "")?;
                }
                let configured: bool = c.query_row(
                    "SELECT EXISTS(SELECT 1 FROM device_credentials WHERE device_id=?)",
                    [&r.id],
                    |row| row.get(0),
                )?;
                r.data["push_configured"] = json!(configured);
            }
            r.update(c)?;
            store::emit(
                c,
                user,
                None,
                None,
                &r.id,
                "device.updated",
                json!({"device_id":r.id}),
            )?;
            record(r)
        }
        "notification_read" => {
            let mut r = get_record(c, "notifications", p("notification_id"), user, -1)?;

            if r.status != "read" {
                r.status = "read".into();
                r.data["read"] = json!(true);
                r.update(c)?;
            }
            record(r)
        }
        "notifications_read_all" => {
            let eid = s(&input, "through_event_id");
            let (seq, owner): (i64, String) = c.query_row(
                "SELECT seq,user_id FROM event_positions WHERE id=?",
                [eid],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )?;

            if owner != user {
                return Err(ApiError::not_found());
            }
            let ids=c.prepare("SELECT n.id FROM notifications n JOIN event_positions e ON e.id=n.upstream_id WHERE n.user_id=? AND n.status='unread' AND e.seq<=?")?.query_map(params![user,seq],|r|r.get::<_,String>(0))?.collect::<std::result::Result<Vec<_>,_>>()?;

            let count = ids.len();
            for id in ids {
                let mut r = Record::get(c, "notifications", &id, user)?;

                r.status = "read".into();
                r.data["read"] = json!(true);
                r.update(c)?;
            }
            plain(json!({"marked_read":count,"through_event_id":eid}))
        }
        _ if op.starts_with("reservation_action_") => {
            let action = op.trim_start_matches("reservation_action_");
            let reservation = get_record(c, "reservations", p("reservation_id"), user, -1)?;

            if s(&reservation.data, "sync_state") != "synced"
                || !array(&reservation.data["allowed_actions"])
                    .iter()
                    .any(|v| v.as_str() == Some(action))
            {
                return Err(store::conflict());
            }
            let a = Account::get(c, reservation.account.as_deref().unwrap_or(""), user)?;

            if a.deleted {
                return Err(ApiError::not_found());
            }
            let mut r = Record::new(
                "reservation_operations",
                user,
                Some(a.id.clone()),
                "queued",
                json!({"id":id("rop_"),"reservation_id":reservation.id,"action":action,"status":"queued","result":"","last_error":null,"created_at":timestamp(now()),"updated_at":timestamp(now()),"next_attempt_at":null}),
            );
            r.parent = Some(reservation.id);
            r.generation = a.generation;
            r.next = Some(now());
            store::reserve(c, &a.id, "reservation_operations", &r.id)?;

            r.insert(c)?;

            store::emit(
                c,
                user,
                Some(&a.id),
                None,
                &r.id,
                "reservation.operation_created",
                json!({"operation_id":r.id,"reservation_id":p("reservation_id"),"action":action}),
            )?;

            record(r)
        }
        _ => Err(ApiError::not_found()),
    }
}
fn device_secret(
    c: &Connection,
    svc: &Service,
    user: &str,
    device: &str,
    token: &str,
) -> Result<()> {
    if token.len() > 4096 {
        return Err(ApiError::invalid());
    }
    if token.is_empty() {
        c.execute("DELETE FROM device_credentials WHERE device_id=?", [device])?;

        return Ok(());
    }
    let (nonce, encrypted) = svc.cipher.seal(
        &svc.config.key_id,
        token.as_bytes(),
        &crate::crypto::aad(user, device, "notification", "push_token"),
    )?;

    c.execute("INSERT INTO device_credentials VALUES(?,?,?,?) ON CONFLICT(device_id) DO UPDATE SET key_id=excluded.key_id,nonce=excluded.nonce,ciphertext=excluded.ciphertext",params![device,svc.config.key_id,nonce,encrypted])?;

    Ok(())
}
