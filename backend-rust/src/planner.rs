use crate::{
    database::timestamp,
    domain::{self, array, b, n, s},
    error::{ApiError, Result},
    provider::{Provider, Session},
    store::now,
};
use chrono::{TimeZone, Timelike, Utc};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
pub struct Planned {
    pub data: Value,
    pub private: Value,
}
pub fn rank(mut seats: Vec<Value>, target: &Value) -> Vec<Value> {
    let order = array(&target["seat_names"])
        .iter()
        .filter_map(Value::as_str)
        .enumerate()
        .map(|(i, v)| (v.trim().to_owned(), i))
        .collect::<HashMap<_, _>>();
    seats.retain(|v| {
        s(v, "room_id") == s(target, "room_id")
            && b(v, "enabled")
            && (s(v, "building_id").is_empty() || s(v, "building_id") == s(target, "building_id"))
            && (order.is_empty() || order.contains_key(s(v, "name").trim()))
    });
    let seat_number = |v: &Value| {
        s(v, "name")
            .chars()
            .filter(char::is_ascii_digit)
            .collect::<String>()
            .parse::<i64>()
            .unwrap_or(1 << 30)
    };
    seats.sort_by(|a, b| {
        if order.is_empty() {
            seat_number(a)
                .cmp(&seat_number(b))
                .then_with(|| s(a, "id").cmp(s(b, "id")))
        } else {
            order[s(a, "name").trim()]
                .cmp(&order[s(b, "name").trim()])
                .then_with(|| s(a, "id").cmp(s(b, "id")))
        }
    });
    seats
}
pub async fn plan(provider: &Provider, session: &Session, mut a: Value) -> Result<Planned> {
    domain::arrangement(&mut a, false)?;

    let snapshot = a.clone();
    let fromtz = s(&a, "timezone")
        .parse::<chrono_tz::Tz>()
        .map_err(|_| ApiError::invalid())?;

    if fromtz != chrono_tz::Asia::Shanghai && s(&a, "start_mode") == "fixed" {
        let date = chrono::NaiveDate::parse_from_str(s(&a, "booking_date"), "%Y-%m-%d")
            .map_err(|_| ApiError::invalid())?;

        let min = domain::hm(s(&a, "start_time"), false)?;

        let local = date
            .and_hms_opt((min / 60) as u32, (min % 60) as u32, 0)
            .ok_or_else(ApiError::invalid)?;

        let at = fromtz
            .from_local_datetime(&local)
            .earliest()
            .ok_or_else(ApiError::invalid)?
            .with_timezone(&chrono_tz::Asia::Shanghai);
        a["booking_date"] = json!(at.format("%Y-%m-%d").to_string());
        a["start_time"] = json!(at.format("%H:%M").to_string());
    }
    a["timezone"] = json!("Asia/Shanghai");
    let local = Utc::now().with_timezone(&chrono_tz::Asia::Shanghai);
    let today = local.format("%Y-%m-%d").to_string();
    let minute = local.hour() as i64 * 60 + local.minute() as i64;
    let filters = provider.filters(session).await?;

    if !array(&filters["dates"])
        .iter()
        .any(|d| d.as_str() == Some(s(&a, "booking_date")))
    {
        let mut e = ApiError::new(422, "BOOKING_NOT_OPEN", "请求日期尚未开放预约");
        e.kind = "not_open".into();
        e.retryable = true;
        return Err(e);
    }
    let settings = provider.settings().await?;

    let min = n(&settings, "min_duration_minutes")
        .max(60)
        .max(n(&a["fallback"], "min_duration_minutes"));
    let max = n(&settings, "max_duration_minutes").min(360);
    let duration = n(&a, "duration_minutes");
    let shorter = b(&a["fallback"], "allow_shorter");
    let later = b(&a["fallback"], "allow_later_start");
    if min > max || duration < min || duration > max && !shorter {
        return Err(ApiError::invalid());
    }
    let wanted = if s(&a, "start_mode") == "fixed" {
        domain::hm(s(&a, "start_time"), false)?
    } else {
        minute
    };
    let mut begin = wanted;
    if s(&a, "booking_date") == today && begin < minute {
        if !later {
            return Err(ApiError::new(
                422,
                "START_TIME_PASSED",
                "开始时间已过去且未授权顺延",
            ));
        }
        begin = minute;
    }
    let mut stats: HashMap<String, Vec<Value>> = HashMap::new();
    let mut cache: HashMap<String, Vec<Value>> = HashMap::new();
    let targets = domain::expand_targets(array(&a["targets"]));
    for target in &targets {
        let room = array(&filters["rooms"])
            .iter()
            .find(|r| {
                s(r, "id") == s(target, "room_id")
                    && s(r, "building_id") == s(target, "building_id")
            })
            .ok_or_else(ApiError::invalid)?;

        let building = s(target, "building_id");
        if !stats.contains_key(building) {
            stats.insert(
                building.into(),
                provider
                    .rooms(session, building, s(&a, "booking_date"))
                    .await?,
            );
        }
        let roommax = stats[building]
            .iter()
            .find(|r| s(r, "id") == s(room, "id"))
            .map(|r| n(r, "max_duration_minutes"))
            .filter(|n| *n > 0)
            .unwrap_or(max)
            .min(max);
        let (mut open, mut close) = (0, 1440);
        for w in array(&settings["building_open_close"]) {
            if s(w, "building_id") == building {
                open = domain::hm(s(w, "open"), false)?;

                close = domain::hm(s(w, "close"), true)?;
            }
        }
        let mut first = begin;
        if first < open {
            if !later {
                continue;
            }
            first = open;
        }
        let mut durations = vec![duration];
        if shorter {
            let mut d = duration - 60;
            while d > min {
                durations.push(d);
                d -= 60;
            }
            if duration != min {
                durations.push(min);
            }
        }
        for duration in durations {
            let duration = if shorter {
                duration.min(roommax)
            } else {
                duration
            };
            if duration > roommax || duration < min {
                continue;
            }
            let mut windows = vec![first];
            let mut tried = HashSet::new();
            while !windows.is_empty() {
                let start = windows.remove(0);
                if !tried.insert(start) {
                    continue;
                }
                let end = if shorter {
                    (start + duration).min(close)
                } else {
                    start + duration
                };
                if end > close || end - start < min || start < 0 || end > 1440 {
                    continue;
                }
                let key = format!("{building}|{}|{start}|{end}", s(room, "id"));
                if !cache.contains_key(&key) {
                    cache.insert(
                        key.clone(),
                        provider
                            .seats(
                                session,
                                s(&a, "booking_date"),
                                start,
                                end,
                                building,
                                s(room, "id"),
                            )
                            .await?,
                    );
                }
                for seat in rank(cache[&key].clone(), target) {
                    let starts = match provider
                        .times(session, s(&seat, "id"), s(&a, "booking_date"), None)
                        .await
                    {
                        Ok(v) => v,
                        Err(e) if e.kind == "occupied" => continue,
                        Err(e) => return Err(e),
                    };
                    let mut options = starts
                        .iter()
                        .filter_map(|v| {
                            let id = s(v, "id");
                            let m = if id == "now" {
                                if s(&a, "start_mode") != "now" || s(&a, "booking_date") != today {
                                    return None;
                                }
                                minute
                            } else {
                                id.parse().ok()?
                            };
                            if m != start || m > 1439 || m + min > end {
                                return None;
                            }
                            Some((
                                m,
                                if id == "now" {
                                    "-1".to_owned()
                                } else {
                                    id.into()
                                },
                            ))
                        })
                        .collect::<Vec<(i64, String)>>();
                    options.sort_by(|a, b| {
                        a.0.cmp(&b.0)
                            .then_with(|| (b.1 == "-1").cmp(&(a.1 == "-1")))
                    });
                    for (m, start_value) in options {
                        let query = if start_value == "-1" {
                            "now"
                        } else {
                            &start_value
                        };
                        let mut ends = match provider
                            .times(session, s(&seat, "id"), s(&a, "booking_date"), Some(query))
                            .await
                        {
                            Ok(v) => v,
                            Err(e) if e.kind == "occupied" => continue,
                            Err(e) => return Err(e),
                        };
                        ends.sort_by_key(|v| {
                            std::cmp::Reverse(s(v, "id").parse::<i64>().unwrap_or(0))
                        });
                        for e in ends {
                            let Ok(finish) = s(&e, "id").parse::<i64>() else {
                                continue;
                            };
                            if finish > end
                                || finish != end && !shorter
                                || finish - m < min
                                || finish - m > 360
                                || m != start
                            {
                                continue;
                            }
                            let building_name = array(&filters["buildings"])
                                .iter()
                                .find(|v| s(v, "id") == building)
                                .map(|v| s(v, "name"))
                                .unwrap_or("");
                            let actual = json!({"timezone":"Asia/Shanghai","booking_date":s(&a,"booking_date"),"building_id":building,"building_name":building_name,"room_id":s(room,"id"),"room_name":s(room,"name"),"floor":n(room,"floor"),"seat_id":s(&seat,"id"),"seat_name":s(&seat,"name").trim(),"start_time":domain::clock(m),"end_time":domain::clock(finish),"start_minutes":m,"end_minutes":finish});
                            let mut adjustments = vec![];
                            if s(&snapshot, "timezone") != "Asia/Shanghai" {
                                adjustments.push(json!({"reason":"请求时间已转换为学校时区","from":format!("{} {} {}",s(&snapshot,"booking_date"),s(&snapshot,"start_time"),s(&snapshot,"timezone")),"to":format!("{} {} Asia/Shanghai",s(&a,"booking_date"),domain::clock(m))}));
                            }
                            if m != wanted {
                                adjustments.push(json!({"reason":"学校合法时间点或开馆时间要求顺延","from":domain::clock(wanted),"to":domain::clock(m)}));
                            }
                            if finish - m != n(&a, "duration_minutes") {
                                adjustments.push(json!({"reason":"学校时长限制，已按授权缩短","from":n(&a,"duration_minutes").to_string(),"to":(finish-m).to_string()}));
                            }
                            return Ok(Planned {
                                data: json!({"id":"","revision":1,"expires_at":timestamp(now()+120000),"arrangement_snapshot":snapshot,"actual":actual,"adjustments":adjustments,"availability_checked_at":timestamp(now()),"expired":false,"deleted":false}),
                                private: json!({"start_value":start_value,"end_value":s(&e,"id")}),
                            });
                        }
                    }
                    if later {
                        for v in starts {
                            if let Ok(m) = s(&v, "id").parse::<i64>()
                                && m > start
                                && m + min <= close
                                && !tried.contains(&m)
                            {
                                windows.push(m);
                            }
                        }
                        windows.sort();
                    }
                }
            }
        }
    }
    let mut e = ApiError::new(422, "NO_SEATS_AVAILABLE", "授权范围内没有合法预约窗口");
    e.kind = "no_seats".into();
    e.retryable = true;
    Err(e)
}
