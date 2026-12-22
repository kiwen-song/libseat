use crate::{
    error::{ApiError, Result},
    store::{conflict, now},
};
use chrono::{DateTime, Datelike, Duration, NaiveDate, TimeZone, Utc};
use chrono_tz::Tz;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
pub const SCHOOL_OPENING_START_MINUTE: i64 = 6 * 60 + 35;
pub const SCHOOL_OPENING_END_MINUTE: i64 = 6 * 60 + 45;
pub const SCHOOL_OPENING_WINDOW_SECONDS: i64 = 600;
pub fn s<'a>(v: &'a Value, k: &str) -> &'a str {
    v[k].as_str().unwrap_or("")
}
pub fn n(v: &Value, k: &str) -> i64 {
    v[k].as_i64().unwrap_or(0)
}
pub fn b(v: &Value, k: &str) -> bool {
    v[k].as_bool().unwrap_or(false)
}
pub fn array(v: &Value) -> &[Value] {
    v.as_array().map(Vec::as_slice).unwrap_or(&[])
}
pub fn valid_id(v: &str) -> bool {
    !v.is_empty()
        && v.len() <= 128
        && v.bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}
pub fn hm(text: &str, allow24: bool) -> Result<i64> {
    if text == "24:00" && allow24 {
        return Ok(1440);
    }
    let a = text.as_bytes();
    if a.len() != 5
        || a[2] != b':'
        || !a[0].is_ascii_digit()
        || !a[1].is_ascii_digit()
        || !a[3].is_ascii_digit()
        || !a[4].is_ascii_digit()
    {
        return Err(ApiError::invalid());
    }
    let h = (a[0] - b'0') as i64 * 10 + (a[1] - b'0') as i64;
    let m = (a[3] - b'0') as i64 * 10 + (a[4] - b'0') as i64;
    if h > 23 || m > 59 {
        return Err(ApiError::invalid());
    }
    Ok(h * 60 + m)
}
pub fn clock(m: i64) -> String {
    format!("{:02}:{:02}", m / 60, m % 60)
}
pub fn time(v: &Value, k: &str) -> Result<i64> {
    DateTime::parse_from_rfc3339(s(v, k))
        .map(|d| d.timestamp_millis())
        .map_err(|_| ApiError::invalid())
}
pub fn template(v: &Value, unattended: bool) -> Result<()> {
    let mode = s(v, "start_mode");
    if !matches!(mode, "fixed" | "now") || unattended && mode != "fixed" {
        return Err(ApiError::invalid());
    }
    if mode == "fixed" {
        hm(s(v, "start_time"), false)?;
    }
    let d = n(v, "duration_minutes");
    if !(60..=360).contains(&d) || !(1..=20).contains(&array(&v["targets"]).len()) {
        return Err(ApiError::invalid());
    }
    for t in array(&v["targets"]) {
        if !valid_id(s(t, "building_id"))
            || !valid_id(s(t, "room_id"))
            || !t["seat_names"].is_array()
            || array(&t["seat_names"]).len() > 100
        {
            return Err(ApiError::invalid());
        }
        for name in array(&t["seat_names"]) {
            let name = name.as_str().ok_or_else(ApiError::invalid)?;

            if name.trim().is_empty() || name.len() > 32 {
                return Err(ApiError::invalid());
            }
        }
    }
    let min = n(&v["fallback"], "min_duration_minutes");
    if min != 0 && (min < 60 || min > d) {
        return Err(ApiError::invalid());
    }
    Ok(())
}
pub fn expand_targets(targets: &[Value]) -> Vec<Value> {
    let key = |t: &Value| (s(t, "building_id").to_owned(), s(t, "room_id").to_owned());
    let fallback_rooms: HashSet<(String, String)> = targets
        .iter()
        .filter(|t| array(&t["seat_names"]).is_empty())
        .map(key)
        .collect();
    let mut added: HashSet<(String, String)> = HashSet::new();
    let mut out = targets.to_vec();
    for t in targets {
        if array(&t["seat_names"]).is_empty() {
            continue;
        }
        let room = key(t);
        if fallback_rooms.contains(&room) || !added.insert(room.clone()) {
            continue;
        }
        out.push(json!({
            "building_id": room.0,
            "room_id": room.1,
            "seat_names": []
        }));
    }
    out
}
pub fn arrangement(v: &mut Value, unattended: bool) -> Result<()> {
    if s(v, "timezone").is_empty() {
        v["timezone"] = json!("Asia/Shanghai");
    }
    let tz = s(v, "timezone")
        .parse::<Tz>()
        .map_err(|_| ApiError::invalid())?;

    let d = NaiveDate::parse_from_str(s(v, "booking_date"), "%Y-%m-%d")
        .map_err(|_| ApiError::invalid())?;

    if d.format("%Y-%m-%d").to_string() != s(v, "booking_date")
        || d < Utc::now().with_timezone(&tz).date_naive()
        || !valid_id(s(v, "provider_account_id"))
    {
        return Err(ApiError::invalid());
    }
    template(v, unattended)?;

    if s(v, "start_mode") == "now" && d != Utc::now().with_timezone(&tz).date_naive() {
        return Err(ApiError::invalid());
    }
    if n(&v["fallback"], "min_duration_minutes") == 0 {
        v["fallback"]["min_duration_minutes"] = json!(60);
    }
    Ok(())
}
pub fn retry(v: &Value) -> Result<Value> {
    let mut p = json!({"max_booking_attempts":3,"max_captcha_refreshes_per_attempt":3,"max_login_attempts":1,"min_interval_ms":1000});
    for k in [
        "max_booking_attempts",
        "max_captcha_refreshes_per_attempt",
        "max_login_attempts",
        "min_interval_ms",
    ] {
        if !v[k].is_null() {
            p[k] = v[k].clone();
        }
    }
    if !(1..=5).contains(&n(&p, "max_booking_attempts"))
        || !(1..=5).contains(&n(&p, "max_captcha_refreshes_per_attempt"))
        || !(0..=2).contains(&n(&p, "max_login_attempts"))
        || !(1000..=60000).contains(&n(&p, "min_interval_ms"))
    {
        return Err(ApiError::invalid());
    }
    Ok(p)
}
pub fn transition(kind: &str, from: &str, to: &str) -> Result<()> {
    if from == to {
        return Ok(());
    }
    let allowed = match (kind, from) {
        ("tasks", "scheduled") => "waiting_open paused cancelled expired failed",
        ("tasks", "paused") => "scheduled cancelled expired",
        ("tasks", "waiting_open") => {
            "authenticating planning retry_wait paused cancelled expired failed"
        }
        ("tasks", "authenticating") => "planning retry_wait paused cancelled expired failed",
        ("tasks", "planning") => "verifying retry_wait paused cancelled expired failed reconciling",
        ("tasks", "verifying") => "submitting retry_wait paused cancelled expired failed",
        ("tasks", "submitting") => "reconciling retry_wait failed cancelled paused expired",
        ("tasks", "reconciling") => "succeeded failed",
        ("tasks", "retry_wait") => "waiting_open paused cancelled expired failed",
        ("booking_attempts", "queued") => "planning verifying cancelled expired failed",
        ("booking_attempts", "planning") => "verifying cancelled expired failed",
        ("booking_attempts", "verifying") => {
            "awaiting_challenge submitting cancelled expired failed"
        }
        ("booking_attempts", "awaiting_challenge") => "verifying cancelled expired failed",
        ("booking_attempts", "submitting") => "reconciling failed",
        ("booking_attempts", "reconciling") => "succeeded failed",
        ("reservation_operations", "queued") => "running failed",
        ("reservation_operations", "running") => "reconciling failed",
        ("reservation_operations", "reconciling") => "succeeded failed",
        _ => "",
    };
    if allowed.split_whitespace().any(|v| v == to) {
        Ok(())
    } else {
        Err(conflict())
    }
}
pub fn reservation_status(text: &str) -> (&'static str, Vec<&'static str>) {
    match text.to_uppercase().as_str() {
        "RESERVE" | "RESERVED" => ("reserved", vec!["check-in", "cancel"]),
        "IN_USE" | "CHECK_IN" | "CHECKIN" | "INUSE" => ("in_use", vec!["leave", "stop"]),
        "AWAY" => ("away", vec!["return", "stop"]),
        "END" | "STOP" | "COMPLETE" | "COMPLETED" | "DONE" => ("completed", vec![]),
        "CANCEL" | "CANCELLED" | "CANCELED" | "已取消" | "取消" => ("cancelled", vec![]),
        "MISS" | "MISSED" => ("missed", vec![]),
        _ => ("unknown", vec![]),
    }
}
pub fn schedule(v: &mut Value, max_window: i64) -> Result<()> {
    if s(v, "timing_mode").is_empty() {
        v["timing_mode"] = json!("clock");
    }
    if s(v, "timezone").is_empty() {
        v["timezone"] = json!("Asia/Shanghai");
    }
    match s(v, "timing_mode") {
        "clock" => {
            if !(1..=8).contains(&array(&v["times"]).len()) {
                return Err(ApiError::invalid());
            }
        }
        "school_opening" => {
            v["timezone"] = json!("Asia/Shanghai");
            v["times"] = json!([]);
            v["booking_date_offset_days"] = json!(0);
            let start = hm(s(&v["arrangement"], "start_time"), false)?;

            if start < 390 || start + n(&v["arrangement"], "duration_minutes") > 1440 {
                return Err(ApiError::invalid());
            }
        }
        _ => return Err(ApiError::invalid()),
    }
    s(v, "timezone")
        .parse::<Tz>()
        .map_err(|_| ApiError::invalid())?;

    let mut days = array(&v["weekdays"])
        .iter()
        .map(|d| d.as_i64().unwrap_or(0))
        .collect::<Vec<_>>();
    if days.is_empty() || days.len() > 7 || days.iter().any(|d| !(1..=7).contains(d)) {
        return Err(ApiError::invalid());
    }
    days.sort();
    days.dedup();
    v["weekdays"] = json!(days);
    let mut times = array(&v["times"])
        .iter()
        .map(|v| v.as_str().unwrap_or("").to_owned())
        .collect::<Vec<_>>();
    for t in &times {
        hm(t, false)?;
    }
    times.sort();
    times.dedup();
    v["times"] = json!(times);
    if !(0..=1).contains(&n(v, "booking_date_offset_days")) {
        return Err(ApiError::invalid());
    }
    if n(v, "window_seconds") == 0 {
        v["window_seconds"] = json!(300);
    }
    if s(v, "timing_mode") == "school_opening"
        && n(v, "window_seconds") < SCHOOL_OPENING_WINDOW_SECONDS
    {
        v["window_seconds"] = json!(SCHOOL_OPENING_WINDOW_SECONDS.min(max_window));
    }
    if n(v, "window_seconds") < 1 || n(v, "window_seconds") > max_window {
        return Err(ApiError::invalid());
    }
    template(&v["arrangement"], true)?;

    v["retry_policy"] = retry(&v["retry_policy"])?;

    Ok(())
}
#[derive(Clone, Debug)]
pub struct Occurrence {
    pub at: i64,
    pub date: String,
    pub clock: String,
    pub key: String,
}
pub fn next_occurrence(v: &Value, after: i64) -> Result<(Occurrence, Vec<Value>)> {
    let tz = s(v, "timezone")
        .parse::<Tz>()
        .map_err(|_| ApiError::invalid())?;

    let day = DateTime::from_timestamp_millis(after)
        .ok_or_else(ApiError::invalid)?
        .with_timezone(&tz)
        .date_naive();
    let mut skips = vec![];
    for i in 0..370 {
        let date = day + Duration::days(i);
        if !array(&v["weekdays"])
            .iter()
            .any(|d| d.as_u64() == Some(date.weekday().number_from_monday() as u64))
        {
            continue;
        }
        let label = date.format("%Y-%m-%d").to_string();
        let opening = s(v, "timing_mode") == "school_opening";
        let times = if opening {
            vec![json!(clock(SCHOOL_OPENING_START_MINUTE))]
        } else {
            array(&v["times"]).to_vec()
        };
        for t in times {
            let text = t.as_str().unwrap_or("");
            let minutes = hm(text, false)?;

            let local = date
                .and_hms_opt((minutes / 60) as u32, (minutes % 60) as u32, 0)
                .ok_or_else(ApiError::invalid)?;

            let Some(at) = tz.from_local_datetime(&local).earliest() else {
                skips.push(
                    json!({"local_date":label,"local_time":text,"reason":"nonexistent_local_time"}),
                );
                continue;
            };
            let key = format!(
                "{}|{label}|{}",
                s(v, "id"),
                if opening { "school_opening" } else { text }
            );
            let mut at = at.timestamp_millis();
            if opening {
                let seconds = (hm(s(&v["arrangement"], "start_time"), false)?
                    - SCHOOL_OPENING_START_MINUTE)
                    .clamp(0, SCHOOL_OPENING_END_MINUTE - SCHOOL_OPENING_START_MINUTE)
                    * 60;
                let digest = Sha256::digest(key.as_bytes());
                let jitter =
                    u64::from_be_bytes(digest[..8].try_into().unwrap()) % seconds.max(1) as u64;
                at += jitter as i64 * 1000;
            }
            if at > after {
                return Ok((
                    Occurrence {
                        at,
                        date: label,
                        clock: DateTime::from_timestamp_millis(at)
                            .unwrap()
                            .with_timezone(&tz)
                            .format(if opening { "%H:%M:%S" } else { "%H:%M" })
                            .to_string(),
                        key,
                    },
                    skips,
                ));
            }
        }
    }
    Err(ApiError::invalid())
}
pub fn task(v: &mut Value, max_window: i64) -> Result<()> {
    if s(v, "kind") != "reservation" {
        return Err(ApiError::invalid());
    }
    if s(v, "timezone").is_empty() {
        v["timezone"] = json!("Asia/Shanghai");
    }
    v["arrangement_snapshot"]["timezone"] = v["timezone"].clone();
    v["arrangement_snapshot"]["provider_account_id"] = v["provider_account_id"].clone();
    arrangement(&mut v["arrangement_snapshot"], true)?;

    v["retry_policy"] = retry(&v["retry_policy"])?;

    let run = time(v, "run_at")?;

    let deadline = time(v, "deadline_at")?;

    if run >= deadline
        || deadline - run > max_window
        || run > now() + 90 * 86400000
        || s(v, "client_reference").len() > 128
    {
        return Err(ApiError::invalid());
    }
    if deadline <= now() {
        return Err(ApiError::new(410, "TASK_EXPIRED", "任务窗口已过期"));
    }
    Ok(())
}
