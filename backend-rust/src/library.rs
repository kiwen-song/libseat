use crate::{
    crypto::{self, Cursor},
    database::timestamp,
    domain::{self, array, n, s},
    error::{ApiError, Result},
    service::Service,
    store::now,
};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
#[derive(Default, Clone)]
pub struct Query {
    pub date: String,
    pub building: String,
    pub room: String,
    pub floor: String,
    pub seat: String,
    pub start: String,
    pub end: String,
    pub duration: i64,
    pub limit: usize,
    pub cursor: String,
}
fn page(
    svc: &Service,
    user: &str,
    account: &str,
    operation: &str,
    q: &Query,
    mut values: Vec<(String, Value)>,
) -> Result<Value> {
    let scope = format!(
        "{operation}|{account}|{}|{}|{}|{}|{}|{}|{}",
        q.date, q.building, q.room, q.floor, q.start, q.end, q.duration
    );
    let after = if !q.cursor.is_empty() {
        crypto::decode_cursor(&svc.config.fingerprint_key, &q.cursor, user, &scope)?.id
    } else {
        String::new()
    };
    values.sort_by(|a, b| a.0.cmp(&b.0));
    let mut seen = HashSet::new();
    let mut items = vec![];
    let mut last = String::new();
    let mut next = None;
    for (id, value) in values {
        if id <= after || !seen.insert(id.clone()) {
            continue;
        }
        if items.len() == q.limit {
            next = Some(crypto::encode_cursor(
                &svc.config.fingerprint_key,
                &Cursor {
                    user: user.into(),
                    scope: scope.clone(),
                    id: last,
                    at: 0,
                },
            ));
            break;
        }
        last = id;
        items.push(value);
    }
    Ok(
        json!({"items":items,"next_cursor":next,"checked_at":timestamp(now()),"stale":false,"timezone":"Asia/Shanghai"}),
    )
}
pub async fn library(
    svc: &Service,
    user: &str,
    account: &str,
    operation: &str,
    mut q: Query,
) -> Result<Value> {
    let a = svc.account(user, account, false).await?;

    if operation == "settings" {
        return svc.provider.settings().await;
    }
    let requested_date = q.date.clone();
    if q.date.is_empty() {
        q.date = chrono::Utc::now()
            .with_timezone(&chrono_tz::Asia::Shanghai)
            .format("%Y-%m-%d")
            .to_string();
    }
    let session = svc.session(&a).await?;

    let filters = svc.provider.filters(&session).await?;

    if !q.building.is_empty()
        && !array(&filters["buildings"])
            .iter()
            .any(|v| s(v, "id") == q.building)
    {
        return Err(ApiError::not_found());
    }
    if !q.room.is_empty() {
        let room = array(&filters["rooms"])
            .iter()
            .find(|v| s(v, "id") == q.room)
            .ok_or_else(ApiError::not_found)?;

        if !q.building.is_empty() && q.building != s(room, "building_id") {
            return Err(ApiError::invalid());
        }
        q.building = s(room, "building_id").into();
    }
    let mut page_query = q.clone();
    if !matches!(operation, "seats" | "availability") {
        page_query.date = requested_date;
    }
    let values = |rows: Vec<Value>| rows.into_iter().map(|v| (s(&v, "id").into(), v)).collect();
    match operation {
        "filters" => {
            return Ok(
                json!({"dates":filters["dates"],"buildings":filters["buildings"],"rooms":filters["rooms"],"checked_at":timestamp(now()),"stale":false}),
            );
        }
        "buildings" => {
            return page(
                svc,
                user,
                account,
                operation,
                &page_query,
                values(array(&filters["buildings"]).to_vec()),
            );
        }
        "floors" => {
            return page(
                svc,
                user,
                account,
                operation,
                &page_query,
                values(svc.provider.floors(&session, &q.building).await?),
            );
        }
        _ => {}
    }
    if !array(&filters["dates"])
        .iter()
        .any(|v| v.as_str() == Some(&q.date))
    {
        return Err(ApiError::new(
            422,
            "BOOKING_NOT_OPEN",
            "请求日期尚未开放预约",
        ));
    }
    match operation {
        "rooms" | "room" => {
            let mut rooms = vec![];
            for building in array(&filters["buildings"]) {
                if !q.building.is_empty() && s(building, "id") != q.building {
                    continue;
                }
                for room in svc
                    .provider
                    .rooms(&session, s(building, "id"), &q.date)
                    .await?
                {
                    if !q.room.is_empty() && s(&room, "id") != q.room
                        || !q.floor.is_empty() && n(&room, "floor").to_string() != q.floor
                    {
                        continue;
                    }
                    rooms.push(room);
                }
            }
            if operation == "room" {
                return Ok(
                    json!({"room":rooms.first().ok_or_else(ApiError::not_found)?,"date":q.date,"checked_at":timestamp(now()),"stale":false}),
                );
            }
            page(svc, user, account, operation, &page_query, values(rooms))
        }
        "layout" => Ok(
            json!({"room_id":q.room,"date":q.date,"layout":svc.provider.layout(&session,&q.room,&q.date).await?,"checked_at":timestamp(now()),"stale":false}),
        ),
        "time-slots" => {
            let starts = svc.provider.times(&session, &q.seat, &q.date, None).await?;

            let start_options = starts
                .iter()
                .filter_map(|v| {
                    let id = s(v, "id");
                    if id == "now" {
                        Some(json!({"value":"now","label":s(v,"value")}))
                    } else {
                        id.parse::<i64>()
                            .ok()
                            .filter(|v| (0..1440).contains(v))
                            .map(|m| json!({"value":domain::clock(m),"label":s(v,"value")}))
                    }
                })
                .collect::<Vec<_>>();
            let mut ends = vec![];
            if !q.start.is_empty() {
                let start = if q.start == "now" {
                    let today = chrono::Utc::now()
                        .with_timezone(&chrono_tz::Asia::Shanghai)
                        .format("%Y-%m-%d")
                        .to_string();
                    if today != q.date {
                        return Err(ApiError::invalid());
                    }
                    "now".into()
                } else {
                    domain::hm(&q.start, false)?.to_string()
                };
                if !starts.iter().any(|v| s(v, "id") == start) {
                    return Err(ApiError::new(422, "SEAT_UNAVAILABLE", "座位时间点已变化"));
                }
                ends = svc
                    .provider
                    .times(&session, &q.seat, &q.date, Some(&start))
                    .await?
                    .iter()
                    .filter_map(|v| {
                        s(v, "id")
                            .parse::<i64>()
                            .ok()
                            .filter(|v| (0..=1440).contains(v))
                            .map(|m| json!({"value":domain::clock(m),"label":s(v,"value")}))
                    })
                    .collect();
            }
            Ok(
                json!({"date":q.date,"seat_id":q.seat,"start_options":start_options,"end_options":ends,"checked_at":timestamp(now()),"stale":false}),
            )
        }
        "seats" | "availability" => {
            let begin = domain::hm(&q.start, false)?;

            let end = if operation == "seats" {
                domain::hm(&q.end, true)?
            } else {
                begin + q.duration
            };
            if end > 1440 || !(60..=360).contains(&(end - begin)) {
                return Err(ApiError::invalid());
            }
            let seats = svc
                .provider
                .seats(&session, &q.date, begin, end, &q.building, &q.room)
                .await?;

            let items = if operation == "seats" {
                values(seats)
            } else {
                let mut counts = HashMap::new();
                for v in seats {
                    *counts.entry(s(&v, "room_id").to_owned()).or_insert(0) += 1;
                }
                array(&filters["rooms"]).iter().filter(|v|(q.room.is_empty()||s(v,"id")==q.room)&&(q.building.is_empty()||s(v,"building_id")==q.building)).map(|v|(s(v,"id").into(),json!({"room_id":s(v,"id"),"room_name":s(v,"name"),"building_id":s(v,"building_id"),"available_seats":counts.get(s(v,"id")).copied().unwrap_or(0)}))).collect()
            };
            let mut out = page(svc, user, account, operation, &page_query, items)?;

            out["date"] = json!(q.date);
            out["start_time"] = json!(q.start);
            out["end_time"] = json!(domain::clock(end));
            Ok(out)
        }
        _ => Err(ApiError::not_found()),
    }
}
