mod solver;

use axum::{
    Router,
    body::Body,
    extract::State,
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use serde::Deserialize;
use serde_json::{Value, json};
use solver::{Engine, MODEL_VERSION, SolverError};
use std::{collections::HashSet, net::SocketAddr, path::PathBuf, sync::Arc};
use subtle::ConstantTimeEq;
use tokio::sync::Semaphore;

const MAX_BODY_BYTES: usize = 1_500_000;

#[derive(Clone)]
struct AppState {
    engine: Arc<Engine>,
    token: Arc<String>,
    inference: Arc<Semaphore>,
}

fn authorized(headers: &HeaderMap, token: &str) -> bool {
    let value = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let expected = format!("Bearer {token}");
    value.as_bytes().ct_eq(expected.as_bytes()).into()
}

fn json_response(status: StatusCode, body: Value) -> Response {
    Response::builder()
        .status(status)
        .header("content-type", "application/json")
        .header("cache-control", "no-store")
        .body(Body::from(body.to_string()))
        .unwrap()
}

// Reject duplicate JSON keys to match server.py contract.
struct Strict(Value);
impl<'de> Deserialize<'de> for Strict {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = Strict;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                write!(f, "JSON without duplicate keys")
            }
            fn visit_bool<E: serde::de::Error>(self, v: bool) -> Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_f64<E: serde::de::Error>(self, v: f64) -> Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_unit<E: serde::de::Error>(self) -> Result<Strict, E> {
                Ok(Strict(Value::Null))
            }
            fn visit_none<E: serde::de::Error>(self) -> Result<Strict, E> {
                Ok(Strict(Value::Null))
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut a: A,
            ) -> Result<Strict, A::Error> {
                let mut v = vec![];
                while let Some(Strict(item)) = a.next_element()? {
                    v.push(item);
                }
                Ok(Strict(Value::Array(v)))
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut a: A,
            ) -> Result<Strict, A::Error> {
                let mut map = serde_json::Map::new();
                let mut seen = HashSet::new();
                while let Some(key) = a.next_key::<String>()? {
                    if !seen.insert(key.clone()) {
                        return Err(serde::de::Error::custom("duplicate_json_key"));
                    }
                    let Strict(val) = a.next_value()?;
                    map.insert(key, val);
                }
                Ok(Strict(Value::Object(map)))
            }
        }
        d.deserialize_any(V)
    }
}

async fn healthz(State(state): State<AppState>, headers: HeaderMap) -> impl IntoResponse {
    if !authorized(&headers, &state.token) {
        return json_response(StatusCode::UNAUTHORIZED, json!({"error":"unauthorized"}));
    }
    json_response(
        StatusCode::OK,
        json!({"ready": true, "model_version": MODEL_VERSION}),
    )
}

async fn solve_handler(
    state: AppState,
    headers: HeaderMap,
    body: Body,
    booking: bool,
) -> Response {
    if !authorized(&headers, &state.token) {
        return json_response(StatusCode::UNAUTHORIZED, json!({"error":"unauthorized"}));
    }
    let content_type = headers
        .get("content-type")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .split(';')
        .next()
        .unwrap_or("")
        .trim();
    if content_type != "application/json" {
        return json_response(
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            json!({"error":"json_required"}),
        );
    }
    let bytes = match axum::body::to_bytes(body, MAX_BODY_BYTES).await {
        Ok(b) if !b.is_empty() => b,
        _ => {
            return json_response(
                StatusCode::PAYLOAD_TOO_LARGE,
                json!({"error":"body_too_large"}),
            );
        }
    };
    let Strict(payload) = match serde_json::from_slice(&bytes) {
        Ok(v) => v,
        Err(e) if e.to_string().contains("duplicate_json_key") => {
            return json_response(
                StatusCode::BAD_REQUEST,
                json!({"error":"duplicate_json_key"}),
            );
        }
        Err(_) => {
            return json_response(StatusCode::BAD_REQUEST, json!({"error":"invalid_request"}));
        }
    };
    let Some(obj) = payload.as_object() else {
        return json_response(StatusCode::BAD_REQUEST, json!({"error":"invalid_fields"}));
    };
    let expected_keys: &[&str] = if booking {
        &[
            "image_base64",
            "request_id",
            "deadline",
            "hint_image_base64",
            "required_count",
        ]
    } else {
        &["image_base64", "request_id", "deadline"]
    };
    if obj.len() != expected_keys.len() || !expected_keys.iter().all(|k| obj.contains_key(*k)) {
        return json_response(StatusCode::BAD_REQUEST, json!({"error":"invalid_fields"}));
    }
    let rid = obj["request_id"].as_str().unwrap_or("");
    if rid.is_empty() || rid.len() > 128 {
        return json_response(
            StatusCode::BAD_REQUEST,
            json!({"error":"invalid_request_id"}),
        );
    }
    let Ok(permit) = state.inference.clone().try_acquire_owned() else {
        return json_response(
            StatusCode::SERVICE_UNAVAILABLE,
            json!({"error":"worker_busy"}),
        );
    };

    let engine = state.engine.clone();
    let result = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        if booking {
            engine.solve_booking(&payload)
        } else {
            engine.solve_login(&payload)
        }
    })
    .await;

    match result {
        Ok(Ok(resp)) => json_response(StatusCode::OK, serde_json::to_value(resp).unwrap()),
        Ok(Err(SolverError::Input(code))) => {
            json_response(StatusCode::BAD_REQUEST, json!({"error": code}))
        }
        Ok(Err(SolverError::DeadlineExceeded)) => json_response(
            StatusCode::OK,
            json!({"status":"abstained","reason":"deadline_exceeded","model_version":MODEL_VERSION}),
        ),
        Ok(Err(SolverError::Internal(msg))) => {
            eprintln!("ocr inference error: {msg}");
            json_response(
                StatusCode::SERVICE_UNAVAILABLE,
                json!({"error":"inference_failed"}),
            )
        }
        Err(_) => json_response(
            StatusCode::SERVICE_UNAVAILABLE,
            json!({"error":"inference_failed"}),
        ),
    }
}

async fn solve_login(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Body,
) -> impl IntoResponse {
    solve_handler(state, headers, body, false).await
}

async fn solve_booking(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Body,
) -> impl IntoResponse {
    solve_handler(state, headers, body, true).await
}

#[tokio::main]
async fn main() {
    let token = std::env::var("OCR_INTERNAL_TOKEN").unwrap_or_default();
    if token.len() < 32 {
        eprintln!("OCR_INTERNAL_TOKEN must contain at least 32 characters");
        std::process::exit(1);
    }
    let host = std::env::var("OCR_LISTEN_HOST").unwrap_or_else(|_| "127.0.0.1".into());
    let port: u16 = std::env::var("OCR_LISTEN_PORT")
        .unwrap_or_else(|_| "7791".into())
        .parse()
        .unwrap_or(7791);
    let threads: usize = std::env::var("OCR_MODEL_THREADS")
        .unwrap_or_else(|_| "2".into())
        .parse()
        .unwrap_or(2);
    if !(1..=4).contains(&threads) {
        eprintln!("OCR_MODEL_THREADS must be 1–4");
        std::process::exit(1);
    }
    let model_dir =
        PathBuf::from(std::env::var("OCR_MODEL_DIR").unwrap_or_else(|_| "models".into()));

    let engine = match Engine::load(&model_dir, threads) {
        Ok(e) => Arc::new(e),
        Err(e) => {
            eprintln!("failed to load OCR models: {e}");
            std::process::exit(1);
        }
    };

    let state = AppState {
        engine,
        token: Arc::new(token),
        inference: Arc::new(Semaphore::new(1)),
    };

    let app = Router::new()
        .route("/internal/healthz", get(healthz))
        .route("/internal/v1/solve/login", post(solve_login))
        .route("/internal/v1/solve/booking", post(solve_booking))
        .with_state(state);

    let addr: SocketAddr = format!("{host}:{port}").parse().expect("valid listen addr");
    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .expect("bind OCR listener");
    println!(
        "{}",
        json!({"component":"ocr","ready":true,"model_version":MODEL_VERSION,"threads":threads})
    );

    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown())
        .await
        .expect("OCR server failed");
}

async fn shutdown() {
    #[cfg(unix)]
    {
        let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            .expect("SIGTERM registration");
        tokio::select! { _ = tokio::signal::ctrl_c() => {}, _ = term.recv() => {} }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

#[cfg(test)]
mod tests {
    use super::solver::*;
    use std::collections::HashMap;

    fn cand(x: i32, votes: &[(char, usize)]) -> Candidate {
        Candidate {
            box_: BBox {
                x1: x,
                y1: 0,
                x2: x + 10,
                y2: 10,
            },
            votes: votes.iter().copied().collect::<HashMap<_, _>>(),
        }
    }

    #[test]
    fn assignment_single_and_prompt_order() {
        let vals = [cand(0, &[('地', 9)]), cand(20, &[('上', 10)]), cand(40, &[('年', 8)])];
        assert_eq!(
            assign_targets(&['上'], &vals, 4, 3),
            Some(vec![Point { x: 25, y: 5 }])
        );
        assert_eq!(
            assign_targets(&['上', '地'], &vals, 4, 3),
            Some(vec![Point { x: 25, y: 5 }, Point { x: 5, y: 5 }])
        );
        assert_eq!(
            assign_targets(&['年', '上', '地'], &vals, 4, 3),
            Some(vec![
                Point { x: 45, y: 5 },
                Point { x: 25, y: 5 },
                Point { x: 5, y: 5 }
            ])
        );
    }

    #[test]
    fn assignment_avoids_greedy_reuse() {
        let vals = [cand(0, &[('上', 10), ('年', 9)]), cand(20, &[('上', 8)])];
        assert_eq!(
            assign_targets(&['上', '年'], &vals, 4, 3),
            Some(vec![Point { x: 25, y: 5 }, Point { x: 5, y: 5 }])
        );
    }

    #[test]
    fn assignment_abstains_on_ambiguous_or_low_votes() {
        assert_eq!(
            assign_targets(&['上'], &[cand(0, &[('上', 4)]), cand(20, &[('上', 4)])], 4, 3),
            None
        );
        assert_eq!(assign_targets(&['上'], &[cand(0, &[('上', 3)])], 4, 3), None);
        assert_eq!(
            assign_targets(
                &['上', '上'],
                &[cand(0, &[('上', 8)]), cand(20, &[('上', 9)])],
                4,
                3
            ),
            None
        );
        assert_eq!(
            assign_targets(&['上', '年'], &[cand(0, &[('上', 8), ('年', 9)])], 4, 3),
            None
        );
        assert_eq!(
            assign_targets(&['上', '年'], &[cand(0, &[('上', 8)]), cand(0, &[('年', 9)])], 4, 3),
            None
        );
    }

    #[test]
    fn decode_image_rejects_bad_inputs() {
        assert!(decode_image("bad$").is_err());
        assert!(decode_image(&"a".repeat(700_001)).is_err());
        assert!(decode_image("data:image/svg+xml;base64,AA==").is_err());
        assert!(decode_image("bm90IGFuIGltYWdl").is_err());
    }

    #[test]
    fn budget_bounds_checked() {
        assert!(Budget::parse("bad").is_err());
        assert!(Budget::parse("2026-11-06T08:00:00").is_err());
        let ok = (chrono::Utc::now() + chrono::Duration::seconds(5)).to_rfc3339();
        assert!(Budget::parse(&ok).is_ok());
        let far = (chrono::Utc::now() + chrono::Duration::seconds(60)).to_rfc3339();
        assert!(Budget::parse(&far).is_err());
    }
}
