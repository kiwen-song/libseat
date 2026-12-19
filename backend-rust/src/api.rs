use crate::{
    contract::{self, Route},
    crypto,
    database::{self, ListQuery, Principal, timestamp},
    domain::{self, n, s},
    error::{ApiError, Result},
    service::{Account, Command, Service},
    store::{self, Record, now},
};
use axum::{
    Router,
    body::Body,
    extract::{ConnectInfo, Path, State as ExtractState},
    http::{HeaderMap, HeaderValue, Method, Request, Response, Uri},
    routing::{MethodFilter, MethodRouter},
};
use rusqlite::{OptionalExtension, params};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};
#[derive(Clone)]
pub struct State {
    pub svc: Service,
    limiter: Arc<Mutex<HashMap<String, (Instant, u32)>>>,
    requests: Arc<AtomicU64>,
}
impl State {
    pub fn new(svc: Service) -> Self {
        Self {
            svc,
            limiter: Arc::new(Mutex::new(HashMap::new())),
            requests: Arc::new(AtomicU64::new(0)),
        }
    }
    fn allow(&self, key: String, limit: u32) -> bool {
        let now = Instant::now();
        let mut map = self.limiter.lock().unwrap();
        if !map.contains_key(&key) && map.len() >= 4096 {
            map.retain(|_, v| now.duration_since(v.0) < Duration::from_secs(60));
            if map.len() >= 4096 {
                return false;
            }
        }
        let v = map.entry(key).or_insert((now, 0));
        if now.duration_since(v.0) >= Duration::from_secs(60) {
            *v = (now, 0);
        }
        v.1 = v.1.saturating_add(1);
        v.1 <= limit
    }
}
pub fn router(state: State) -> Router {
    let mut router = Router::new();
    for route in &contract::catalogue().routes {
        let route = route.clone();
        let path = route.path.clone();
        let method = route.method.parse::<Method>().unwrap();
        let filter = MethodFilter::try_from(method).unwrap();
        router = router.route(
            &path,
            MethodRouter::new().on(
                filter,
                move |ExtractState(state): ExtractState<State>,
                      ConnectInfo(peer): ConnectInfo<SocketAddr>,
                      Path(params): Path<HashMap<String, String>>,
                      request: Request<Body>| {
                    let route = route.clone();
                    async move { handle(state, route, params, peer, request).await }
                },
            ),
        );
    }
    router
        .fallback(fallback)
        .method_not_allowed_fallback(method_not_allowed)
        .with_state(state)
}
fn header<'a>(h: &'a HeaderMap, key: &str) -> &'a str {
    h.get(key).and_then(|v| v.to_str().ok()).unwrap_or("")
}
fn request_id(h: &HeaderMap) -> (String, bool) {
    let id = header(h, "x-request-id");
    if id.is_empty() {
        return (
            store::id("req_"),
            h.get_all("x-request-id").iter().count() == 0,
        );
    }
    if h.get_all("x-request-id").iter().count() != 1
        || id.len() > 64
        || !id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
    {
        return (store::id("req_"), false);
    }
    (id.into(), true)
}
fn ip(peer: IpAddr, h: &HeaderMap, trusted: &[ipnet::IpNet]) -> IpAddr {
    let peer = if let IpAddr::V6(v) = peer {
        v.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(peer)
    } else {
        peer
    };
    if trusted.iter().any(|v| v.contains(&peer))
        && h.get_all("x-real-ip").iter().count() == 1
        && let Ok(ip) = header(h, "x-real-ip").trim().parse::<IpAddr>()
        && !ip.is_multicast()
        && !ip.is_unspecified()
    {
        return if let IpAddr::V6(v) = ip {
            v.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(ip)
        } else {
            ip
        };
    }
    peer
}
pub fn response(
    id: &str,
    result: Result<Value>,
    status: u16,
    h: &HeaderMap,
    method: &Method,
) -> Response<Body> {
    let (status, data) = match result {
        Ok(data) => (
            status,
            json!({"ok":true,"data":data,"request_id":id,"server_time":timestamp(now())}),
        ),
        Err(e) => (
            e.status,
            json!({"ok":false,"error":e,"request_id":id,"server_time":timestamp(now())}),
        ),
    };
    let mut builder = Response::builder()
        .status(status)
        .header("content-type", "application/json; charset=utf-8")
        .header("cache-control", "no-store")
        .header("x-content-type-options", "nosniff")
        .header("x-request-id", id);
    if status == 429 {
        let seconds = data["error"]["details"]["retry_after_seconds"]
            .as_i64()
            .unwrap_or(60);
        builder = builder.header("retry-after", seconds.to_string());
    }
    if data["ok"] == true
        && let Some(rev) = data["data"]["revision"].as_i64().filter(|n| *n > 0)
    {
        let etag = format!("\"{rev}\"");
        builder = builder.header("etag", &etag);
        if method == Method::GET && header(h, "if-none-match") == etag {
            return builder.status(304).body(Body::empty()).unwrap();
        }
    }
    builder
        .body(Body::from(serde_json::to_vec(&data).unwrap()))
        .unwrap()
}
fn cors(state: &State, h: &HeaderMap) -> Result<Option<String>> {
    let origin = header(h, "origin");
    if origin.is_empty() {
        return Ok(None);
    }
    if !state.svc.config.origins.iter().any(|o| o == origin) {
        return Err(ApiError::new(403, "ACCESS_DENIED", "浏览器来源未获允许"));
    }
    Ok(Some(origin.into()))
}
fn add_cors(mut out: Response<Body>, origin: Option<String>) -> Response<Body> {
    if let Some(origin) = origin {
        out.headers_mut().insert(
            "access-control-allow-origin",
            HeaderValue::from_str(&origin).unwrap(),
        );
        out.headers_mut()
            .append("vary", HeaderValue::from_static("Origin"));
        out.headers_mut().insert(
            "access-control-expose-headers",
            HeaderValue::from_static("ETag,X-Request-ID,Retry-After"),
        );
    }
    out
}
fn options(origin: Option<String>) -> Response<Body> {
    add_cors(Response::builder().status(204).header("access-control-allow-methods","GET,POST,PUT,PATCH,DELETE,OPTIONS").header("access-control-allow-headers","Authorization,Content-Type,Idempotency-Key,If-Match,X-Challenge-Token,Last-Event-ID,X-Request-ID").body(Body::empty()).unwrap(),origin)
}
async fn fallback(
    ExtractState(state): ExtractState<State>,
    request: Request<Body>,
) -> Response<Body> {
    fallback_inner(state, request, 404).await
}
async fn method_not_allowed(
    ExtractState(state): ExtractState<State>,
    request: Request<Body>,
) -> Response<Body> {
    fallback_inner(state, request, 405).await
}
async fn fallback_inner(state: State, request: Request<Body>, status: u16) -> Response<Body> {
    let (id, valid) = request_id(request.headers());
    let origin = match cors(&state, request.headers()) {
        Ok(v) => v,
        Err(e) => return response(&id, Err(e), 403, request.headers(), request.method()),
    };
    if !valid {
        return response(
            &id,
            Err(ApiError::invalid()),
            400,
            request.headers(),
            request.method(),
        );
    }
    if request.method() == Method::OPTIONS && origin.is_some() {
        return options(origin);
    }
    add_cors(
        response(
            &id,
            Err(if status == 405 {
                ApiError::new(405, "METHOD_NOT_ALLOWED", "此接口不支持该 HTTP 方法")
            } else {
                ApiError::not_found()
            }),
            status,
            request.headers(),
            request.method(),
        ),
        origin,
    )
}
async fn principal(
    svc: &Service,
    route: &Route,
    h: &HeaderMap,
    q: &HashMap<String, String>,
) -> Result<Principal> {
    if matches!(route.auth.as_str(), "public" | "challenge") {
        return Ok(Principal {
            user: String::new(),
            session: String::new(),
        });
    }
    let value = header(h, "authorization");
    if h.get_all("authorization").iter().count() > 1 || value.len() > 512 {
        return Err(ApiError::new(401, "UNAUTHENTICATED", "认证头无效"));
    }
    if route.auth == "ops" {
        if !crypto::equal(
            value.as_bytes(),
            format!("Bearer {}", svc.config.ops_token).as_bytes(),
        ) {
            return Err(ApiError::new(401, "UNAUTHENTICATED", "运维认证失败"));
        }
        return Ok(Principal {
            user: String::new(),
            session: String::new(),
        });
    }
    if route.id == "events"
        && let Some(ticket) = q.get("ticket").filter(|v| !v.is_empty())
    {
        if !value.is_empty() {
            return Err(ApiError::invalid());
        }
        let ticket = ticket.clone();
        return svc.db.write(move|c|{let hash=crypto::hash(&ticket);
let row:Option<(String,String,i64,Option<i64>)>=c.query_row("SELECT t.user_id,t.session_id,t.expires_at,t.consumed_at FROM event_tickets t JOIN app_sessions s ON s.id=t.session_id WHERE t.token_hash=? AND s.revoked_at IS NULL AND s.expires_at>?",params![hash,now()],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?))).optional()?;


let Some((user,session,expiry,consumed))=row else{return Err(ApiError::expired())};
if expiry<=now()||consumed.is_some(){return Err(ApiError::new(401,"UNAUTHENTICATED","事件票据已失效"));}c.execute("UPDATE event_tickets SET consumed_at=? WHERE token_hash=? AND consumed_at IS NULL",params![now(),hash])?;

Ok(Principal{user,session})}).await;
    }
    if !value.starts_with("Bearer ") || value.len() < 40 {
        return Err(ApiError::new(
            401,
            "UNAUTHENTICATED",
            "需要 App Bearer access token",
        ));
    }
    let token = value[7..].to_owned();
    svc.db
        .readers
        .run(move |c| database::authenticate(c, &token))
        .await
}
async fn handle(
    state: State,
    route: Route,
    mut params: HashMap<String, String>,
    peer: SocketAddr,
    request: Request<Body>,
) -> Response<Body> {
    state.requests.fetch_add(1, Ordering::Relaxed);
    let (id, valid) = request_id(request.headers());
    let (headers, method, uri) = (
        request.headers().clone(),
        request.method().clone(),
        request.uri().clone(),
    );
    let origin = match cors(&state, &headers) {
        Ok(v) => v,
        Err(e) => return response(&id, Err(e), 403, &headers, &method),
    };
    let work = async {
        if !valid || params.values().any(|p| !domain::valid_id(p)) {
            return Err(ApiError::invalid());
        }
        let query = contract::validate_query(&route, &uri)?;

        let p = principal(&state.svc, &route, &headers, &query).await?;

        let mut limit = 120;
        let key = if p.user.is_empty() {
            limit = if route.id == "login" || route.id.starts_with("challenge_") {
                30
            } else {
                240
            };
            format!(
                "public:{}",
                ip(peer.ip(), &headers, &state.svc.config.trusted_proxies)
            )
        } else {
            p.user.clone()
        };
        if route.auth != "ops" && route.id != "live" && !state.allow(key, limit) {
            return Err(ApiError::new(429, "RATE_LIMITED", "App 请求过于频繁"));
        }
        if route.id == "events" {
            return stream(
                &state.svc,
                p,
                header(&headers, "last-event-id").to_owned(),
                header(&headers, "authorization").to_owned(),
                &id,
            )
            .await;
        }
        if route.id == "metrics" {
            let text = metrics(&state).await?;

            return Ok(Response::builder()
                .header("content-type", "text/plain; version=0.0.4; charset=utf-8")
                .header("cache-control", "no-store")
                .header("x-request-id", &id)
                .body(Body::from(text))
                .unwrap());
        }
        let revision = header(&headers, "if-match");
        let rev = if revision.is_empty() {
            if route.revision {
                return Err(ApiError::new(428, "REVISION_REQUIRED", "请提供 If-Match"));
            }
            0
        } else {
            if revision.len() < 3 || !revision.starts_with('"') || !revision.ends_with('"') {
                return Err(ApiError::invalid());
            }
            let n = revision[1..revision.len() - 1]
                .parse::<i64>()
                .map_err(|_| ApiError::invalid())?;

            if n < 1 {
                return Err(ApiError::invalid());
            }
            n
        };
        let bytes = tokio::time::timeout(
            Duration::from_secs(15),
            axum::body::to_bytes(request.into_body(), 1 << 20),
        )
        .await
        .map_err(|_| ApiError::invalid())?
        .map_err(|_| ApiError::new(413, "REQUEST_TOO_LARGE", "请求体超过服务限制"))?;

        if !bytes.is_empty()
            && header(&headers, "content-type")
                .split(';')
                .next()
                .unwrap_or("")
                .trim()
                != "application/json"
        {
            return Err(ApiError::new(
                415,
                "JSON_REQUIRED",
                "请使用 application/json",
            ));
        }
        let input = if bytes.is_empty() {
            json!({})
        } else {
            contract::parse(&bytes)?
        };
        if !input.is_object() {
            return Err(ApiError::invalid());
        }
        contract::validate(&input, &route.body, 0)?;

        let input = if let Some(kind) = contract::body_kind(&route.body) {
            contract::normalize(&input, kind)
        } else {
            input
        };
        let key = header(&headers, "idempotency-key");
        if route.idempotency && key.is_empty()
            || key.len() > 128
            || !key
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b':' | b'-'))
        {
            return Err(ApiError::invalid());
        }
        let cmd = Command {
            user: p.user.clone(),
            method: method.to_string(),
            path: uri.path().into(),
            key: if method != Method::GET {
                key.into()
            } else {
                String::new()
            },
            fingerprint: crypto::fingerprint(
                &state.svc.config.fingerprint_key,
                &crypto::go_json(&json!([input, revision])),
            ),
        };
        if !cmd.key.is_empty() && !cmd.user.is_empty() {
            let cmd = cmd.clone();
            if let Some((status, data)) = state.svc.db.readers.run(move |c| cmd.replay(c)).await? {
                let mut out = response(&id, Ok(data), status, &headers, &method);
                out.headers_mut()
                    .insert("idempotency-replayed", HeaderValue::from_static("true"));
                return Ok(out);
            }
        }
        params.insert("current_session".into(), p.session.clone());
        if route.id == "tasks" {
            let q = list_query(&uri, &query);
            let user = p.user.clone();
            let key = state.svc.config.fingerprint_key.clone();
            let raw = state
                .svc
                .db
                .readers
                .run(move |c| database::raw_list(c, "tasks", &user, q, &key))
                .await?;
            let metadata = serde_json::to_string(
                &json!({"ok":true,"request_id":id,"server_time":timestamp(now())}),
            )?;
            let body = format!("{},\"data\":{raw}}}", &metadata[..metadata.len() - 1]);
            return Ok(Response::builder()
                .status(200)
                .header("content-type", "application/json; charset=utf-8")
                .header("cache-control", "no-store")
                .header("x-content-type-options", "nosniff")
                .header("x-request-id", &id)
                .body(Body::from(body))
                .unwrap());
        }
        let data = dispatch(
            &state.svc, &route, p, cmd, params, query, input, rev, &headers, &uri,
        )
        .await?;

        Ok(response(&id, Ok(data), route.status, &headers, &method))
    };
    let result = work.await;
    add_cors(
        match result {
            Ok(out) => out,
            Err(e) => response(&id, Err(e), 500, &headers, &method),
        },
        origin,
    )
}
fn list_query(uri: &Uri, q: &HashMap<String, String>) -> ListQuery {
    let mut pairs = q
        .iter()
        .filter(|(k, _)| !matches!(k.as_str(), "limit" | "cursor"))
        .collect::<Vec<_>>();
    pairs.sort_by_key(|(k, _)| *k);
    let scope = format!(
        "{}?{}",
        uri.path(),
        url::form_urlencoded::Serializer::new(String::new())
            .extend_pairs(pairs)
            .finish()
    );
    ListQuery {
        account: q.get("account_id").filter(|s| !s.is_empty()).cloned(),
        status: q.get("status").filter(|s| !s.is_empty()).cloned(),
        run_from: q.get("run_from").filter(|s| !s.is_empty()).cloned(),
        run_until: q.get("run_until").filter(|s| !s.is_empty()).cloned(),
        limit: q.get("limit").and_then(|v| v.parse().ok()).unwrap_or(20),
        cursor: q.get("cursor").filter(|s| !s.is_empty()).cloned(),
        scope,
        ..Default::default()
    }
}
#[allow(clippy::too_many_arguments)] // API command context follows the existing public contract.
async fn dispatch(
    svc: &Service,
    route: &Route,
    p: Principal,
    cmd: Command,
    params: HashMap<String, String>,
    q: HashMap<String, String>,
    mut input: Value,
    rev: i64,
    headers: &HeaderMap,
    uri: &Uri,
) -> Result<Value> {
    let param = |key: &str| params.get(key).map(String::as_str).unwrap_or("");
    let query = |key: &str| q.get(key).map(String::as_str).unwrap_or("");
    let operation = route.id.as_str();
    if operation.starts_with("library_") {
        return crate::library::library(
            svc,
            &p.user,
            param("account_id"),
            if operation == "library_slots" {
                "time-slots"
            } else {
                operation.trim_start_matches("library_")
            },
            crate::library::Query {
                date: query("date").into(),
                building: if param("building_id").is_empty() {
                    query("building_id")
                } else {
                    param("building_id")
                }
                .into(),
                room: if param("room_id").is_empty() {
                    query("room_id")
                } else {
                    param("room_id")
                }
                .into(),
                floor: query("floor").into(),
                seat: param("seat_id").into(),
                start: query("start_time").into(),
                end: query("end_time").into(),
                duration: query("duration_minutes").parse().unwrap_or(0),
                limit: query("limit").parse().unwrap_or(20),
                cursor: query("cursor").into(),
            },
        )
        .await;
    }
    match operation {
        "capabilities" => Ok(svc.capabilities()),
        "provider" => svc.provider_info(param("provider_id")),
        "providers" => database::memory_page(
            vec![svc.provider_info("lnu")?],
            "",
            list_query(uri, &q),
            &svc.config.fingerprint_key,
        ),
        "live" => Ok(json!({"status":"alive"})),
        "ready" => {
            let db = svc
                .db
                .readers
                .run(|c| {
                    c.query_row("SELECT 1", [], |_| Ok(()))?;

                    Ok(())
                })
                .await
                .is_ok();
            let ocr = svc.provider.ocr_health().await;
            let worker = svc.ready.load(Ordering::Acquire);
            let components = json!({"database":db,"worker":worker,"ocr":ocr,"ocr_required":svc.config.ocr_required});
            if db && worker && (!svc.config.ocr_required || ocr) {
                Ok(json!({"ready":true,"components":components}))
            } else {
                let mut e = ApiError::new(503, "NOT_READY", "部分服务组件尚未就绪");
                e.details = Some(Box::new(components));
                Err(e)
            }
        }
        "challenge_create" => svc.create_login_challenge(&input, None).await,
        "challenge_get" => {
            svc.challenge(
                param("challenge_id"),
                Some(header(headers, "x-challenge-token")),
                None,
            )
            .await
        }
        "challenge_refresh" => {
            svc.create_login_challenge(
                &input,
                Some((param("challenge_id"), header(headers, "x-challenge-token"))),
            )
            .await
        }
        "login" => svc.login(input, None, None, None, None).await,
        "refresh" => svc.refresh(&input).await,
        "account_create" => svc.login(input, Some(cmd), None, None, None).await,
        "session_refresh" | "credentials"
            if operation == "session_refresh" || !s(&input, "password").is_empty() =>
        {
            let a = svc.account(&p.user, param("account_id"), false).await?;

            if operation == "credentials" {
                store::revision(a.revision, rev)?;

                input["clear_credential"] = json!(input["remember_credential"] == false);
            }
            if s(&input, "password").is_empty() {
                input["password"] = json!(svc.secret(&a, "password").await?);
            }
            input["provider_id"] = json!(a.provider);
            input["school_username"] = json!(a.username);
            if s(&input["verification"], "mode").is_empty() {
                input["verification"] = json!({"mode":"auto"});
            }
            if operation == "session_refresh" {
                svc.refresh_account(input, cmd, a).await
            } else {
                svc.login(input, Some(cmd), Some(a.id), None, Some(rev))
                    .await
            }
        }
        "session_check" => svc.check_session(&p.user, param("account_id")).await,
        "plan_create" => svc.plan(&p.user, input, None).await,
        "plan_refresh" => {
            let r = svc
                .read_record("booking_plans", param("plan_id"), &p.user)
                .await?;

            svc.plan(
                &p.user,
                r.data["arrangement_snapshot"].clone(),
                Some((r.id, rev)),
            )
            .await
        }
        "attempt_challenge" => {
            let r = svc
                .read_record("booking_attempts", param("attempt_id"), &p.user)
                .await?;

            if r.status != "awaiting_challenge" {
                return Err(store::conflict());
            }
            svc.challenge(s(&r.data, "challenge_id"), None, Some(&p.user))
                .await
        }
        "attempt_challenge_refresh" => {
            svc.manual_refresh(&p.user, param("attempt_id"), n(&input, "challenge_version"))
                .await
        }
        "reservation_sync" => {
            let mut r = svc
                .read_record("reservations", param("reservation_id"), &p.user)
                .await?;

            let a = svc
                .account(&p.user, r.account.as_deref().unwrap_or(""), false)
                .await?;

            let session = svc.session(&a).await?;

            let found =
                svc.recent(&session).await?.into_iter().find(|v| {
                    s(v, "upstream_reservation_id") == s(&r.data, "upstream_reservation_id")
                });
            let svc = svc.clone();
            svc.db
                .clone()
                .write(move |c| {
                    if let Some(v) = found {
                        svc.upsert_reservation(c, &a, v)
                    } else {
                        r.data["sync_state"] = json!("not_found");
                        r.data["allowed_actions"] = json!([]);
                        r.update(c)?;

                        Ok(r.data)
                    }
                })
                .await
        }
        "reservations" | "reservation_history" => {
            let user = p.user.clone();
            let mut accounts = svc
                .db
                .readers
                .run(move |c| database::accounts(c, &user, false))
                .await?;

            if !query("account_id").is_empty() {
                let a = svc.account(&p.user, query("account_id"), false).await?;

                accounts = vec![json!({"id":a.id})];
            }
            let mut values = vec![];
            for a in accounts {
                values.extend(
                    svc.sync_reservations(&p.user, s(&a, "id"), operation == "reservation_history")
                        .await?,
                );
            }
            values.retain(|v| {
                (query("date").is_empty() || s(v, "booking_date") == query("date"))
                    && (query("status").is_empty() || s(v, "status") == query("status"))
            });
            database::memory_page(
                values,
                &p.user,
                list_query(uri, &q),
                &svc.config.fingerprint_key,
            )
        }
        "overview" => {
            let a = svc.account(&p.user, param("account_id"), false).await?;

            let session = svc.session(&a).await?;

            let reservations = svc.sync_reservations(&p.user, &a.id, false).await?;

            let filters = svc.provider.filters(&session).await?;

            let today = chrono::Utc::now()
                .with_timezone(&chrono_tz::Asia::Shanghai)
                .format("%Y-%m-%d")
                .to_string();
            let (current, future): (Vec<_>, Vec<_>) = reservations
                .into_iter()
                .partition(|v| s(v, "booking_date") <= today.as_str());
            let date = if query("date").is_empty() {
                today
            } else {
                query("date").to_owned()
            };
            let (user, aid, key) = (
                p.user.clone(),
                a.id.clone(),
                svc.config.fingerprint_key.clone(),
            );
            svc.db.readers.run(move|c|Ok(json!({"date":date,"current_reservations":current,"future_reservations":future,"default_preferences":database::resource(c,"preferences",&user,&user)?,"available_dates":filters["dates"],"tasks":database::list(c,"tasks",&user,ListQuery{account:Some(aid.clone()),limit:20,scope:"overview-tasks".into(),..Default::default()},&key)?["items"],"recent_events":event_rows(c,&user,0,20,false,Some(&aid),None,None)?.into_iter().map(|(_,v)|v).collect::<Vec<_>>(),"checked_at":timestamp(now()),"stale":false}))).await
        }
        "event_log" | "task_events" => {
            let task = if operation == "task_events" {
                param("task_id")
            } else {
                query("task_id")
            }
            .to_owned();
            let user = p.user.clone();
            let account = query("account_id").to_owned();
            let event_type = query("type").to_owned();
            if !event_type.is_empty() && !crate::service::event_types().contains(&event_type) {
                return Err(ApiError::invalid());
            }
            let lq = list_query(uri, &q);
            let key = svc.config.fingerprint_key.clone();
            svc.db.readers.run(move|c|{if !task.is_empty(){Record::get(c,"tasks",&task,&user)?;

}
if !account.is_empty(){Account::get(c,&account,&user)?;

}
let before=if let Some(cursor)=lq.cursor{crypto::decode_cursor(&key,&cursor,&user,&lq.scope)?.at}else{0};
let mut rows=event_rows(c,&user,before,lq.limit+1,false,Some(&account),Some(&task),Some(&event_type))?;


let next=if rows.len()>lq.limit{let(last,value)=&rows[lq.limit-1];Some(crypto::encode_cursor(&key,&crypto::Cursor{user:user.clone(),scope:lq.scope,at:*last,id:s(value,"event_id").into()}))}else{None};rows.truncate(lq.limit);
let mut data=json!({"items":rows.into_iter().map(|(_,v)|v).collect::<Vec<_>>(),"next_cursor":next});
if !task.is_empty(){let values=c.prepare("SELECT data FROM booking_attempts WHERE task_id=? AND user_id=? ORDER BY created_at DESC,id DESC LIMIT 100")?.query_map(params![task,user],|r|r.get::<_,String>(0))?.collect::<std::result::Result<Vec<_>,_>>()?;

data["attempts"]=json!(values.into_iter().map(|v|serde_json::from_str::<Value>(&v)).collect::<std::result::Result<Vec<_>,_>>()?);}Ok(data)}).await
        }
        "me"
        | "preferences"
        | "notification_preferences"
        | "accounts"
        | "account"
        | "sessions"
        | "plan"
        | "attempt"
        | "reservation"
        | "operation"
        | "task"
        | "schedule"
        | "notification"
        | "attempts"
        | "operations"
        | "tasks"
        | "schedules"
        | "schedule_tasks"
        | "devices"
        | "notifications" => {
            let (user, key, ocr, op) = (
                p.user.clone(),
                svc.config.fingerprint_key.clone(),
                svc.provider.ocr_available(),
                operation.to_owned(),
            );
            let mut lq = list_query(uri, &q);
            svc.db
                .readers
                .run(move |c| {
                    let param = |k: &str| params.get(k).map(String::as_str).unwrap_or("");
                    match op.as_str() {
                        "me" => database::user(c, &user),
                        "preferences" => database::resource(c, "preferences", &user, &user),
                        "notification_preferences" => {
                            database::resource(c, "notification_preferences", &user, &user)
                        }
                        "accounts" => database::memory_page(
                            database::accounts(c, &user, ocr)?,
                            &user,
                            lq,
                            &key,
                        ),
                        "account" => database::account(c, &user, param("account_id"), ocr),
                        "sessions" => {
                            database::memory_page(database::sessions(c, &p)?, &user, lq, &key)
                        }
                        "plan" => database::resource(c, "booking_plans", &user, param("plan_id")),
                        "attempt" => {
                            database::resource(c, "booking_attempts", &user, param("attempt_id"))
                        }
                        "reservation" => {
                            database::resource(c, "reservations", &user, param("reservation_id"))
                        }
                        "operation" => database::resource(
                            c,
                            "reservation_operations",
                            &user,
                            param("operation_id"),
                        ),
                        "task" => database::resource(c, "tasks", &user, param("task_id")),
                        "schedule" => {
                            database::resource(c, "schedules", &user, param("schedule_id"))
                        }
                        "notification" => {
                            database::resource(c, "notifications", &user, param("notification_id"))
                        }
                        _ => {
                            let table = match op.as_str() {
                                "attempts" => "booking_attempts",
                                "operations" => "reservation_operations",
                                "tasks" | "schedule_tasks" => "tasks",
                                "schedules" => "schedules",
                                "devices" => "devices",
                                _ => "notifications",
                            };
                            if op == "operations"
                                && let Some(id) = q.get("reservation_id")
                            {
                                Record::get(c, "reservations", id, &user)?;

                                lq.parent = Some(id.clone());
                            }
                            if op == "schedule_tasks" {
                                Record::get(c, "schedules", param("schedule_id"), &user)?;

                                lq.schedule = Some(param("schedule_id").into());
                            }
                            if op == "schedules"
                                && let Some(enabled) = q.get("enabled")
                            {
                                lq.status = Some(
                                    if enabled == "true" {
                                        "enabled"
                                    } else {
                                        "disabled"
                                    }
                                    .into(),
                                );
                            }
                            if op == "devices" {
                                lq.status = Some("active".into());
                            }
                            if op == "notifications"
                                && let Some(read) = q.get("read")
                            {
                                lq.status =
                                    Some(if read == "true" { "read" } else { "unread" }.into());
                            }
                            database::list(c, table, &user, lq, &key)
                        }
                    }
                })
                .await
        }
        _ => {
            crate::commands::apply(svc, cmd, operation.into(), params, rev, input, route.status)
                .await
        }
    }
}
#[allow(clippy::too_many_arguments)] // SQL event filters are independent optional predicates.
pub fn event_rows(
    c: &rusqlite::Connection,
    user: &str,
    sequence: i64,
    limit: usize,
    forward: bool,
    account: Option<&str>,
    task: Option<&str>,
    kind: Option<&str>,
) -> Result<Vec<(i64, Value)>> {
    let sql = format!(
        "SELECT seq,id,type,occurred_at,account_id,task_id,resource_id,data FROM events WHERE user_id=? AND (?=0 OR seq{}?) AND (?='' OR account_id=?) AND (?='' OR task_id=?) AND (?='' OR type=?) ORDER BY seq {} LIMIT ?",
        if forward { ">" } else { "<" },
        if forward { "ASC" } else { "DESC" }
    );
    let (account, task, kind) = (
        account.unwrap_or(""),
        task.unwrap_or(""),
        kind.unwrap_or(""),
    );
    let rows = c
        .prepare_cached(&sql)?
        .query_map(
            params![
                user,
                sequence,
                sequence,
                account,
                account,
                task,
                task,
                kind,
                kind,
                limit as i64
            ],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(3)?,
                    r.get::<_, Option<String>>(4)?,
                    r.get::<_, Option<String>>(5)?,
                    r.get::<_, String>(6)?,
                    r.get::<_, String>(7)?,
                ))
            },
        )?
        .collect::<std::result::Result<Vec<_>, _>>()?;

    rows.into_iter().map(|(seq,id,kind,at,account,task,resource,data)|Ok((seq,json!({"event_id":id,"type":kind,"occurred_at":timestamp(at),"provider_account_id":account,"task_id":task,"resource_id":resource,"data":serde_json::from_str::<Value>(&data)?})))).collect()
}
async fn stream(
    svc: &Service,
    p: Principal,
    last: String,
    bearer: String,
    id: &str,
) -> Result<Response<Body>> {
    if !last.is_empty() && !domain::valid_id(&last) {
        return Err(ApiError::invalid());
    }
    let user = p.user.clone();
    let (position, retained) = svc
        .db
        .readers
        .run(move |c| {
            if last.is_empty() {
                Ok((
                    c.query_row(
                        "SELECT COALESCE(max(seq),0) FROM events WHERE user_id=?",
                        [user],
                        |r| r.get::<_, i64>(0),
                    )?,
                    true,
                ))
            } else {
                let (seq, owner): (i64, String) = c.query_row(
                    "SELECT seq,user_id FROM event_positions WHERE id=?",
                    [&last],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )?;

                if owner != user {
                    return Err(ApiError::not_found());
                }
                let retained = c.query_row(
                    "SELECT EXISTS(SELECT 1 FROM events WHERE id=?)",
                    [last],
                    |r| r.get::<_, bool>(0),
                )?;

                Ok((seq, retained))
            }
        })
        .await?;

    let svc = svc.clone();
    let stream = async_stream::stream! {yield Ok::<_,std::io::Error>(": connected\n\n".to_owned());
    if !retained{yield Ok("event: events.reset_required\ndata: {\"reason\":\"retention_expired\"}\n\n".into());return;}
    let mut sequence=position;
    let mut ticks=0;loop{if !svc.ready.load(Ordering::Acquire){break;}let(user,session,token)=(p.user.clone(),p.session.clone(),bearer.strip_prefix("Bearer ").map(String::from));
    let result=svc.db.readers.run(move|c|{
    if let Some(token)=token{
        database::authenticate(c,&token)?;
    }else{
        let active=c.prepare_cached("SELECT EXISTS(SELECT 1 FROM app_sessions WHERE id=? AND user_id=? AND revoked_at IS NULL AND expires_at>?)")?.query_row(params![session,user,now()],|r|r.get::<_,bool>(0))?;
        if !active{return Err(ApiError::expired());}
    }
    event_rows(c,&user,sequence,100,true,None,None,None)}).await;
    let Ok(rows)=result else{break};for(seq,v)in rows{sequence=seq;yield Ok(format!("id: {}\nevent: {}\ndata: {}\n\n",s(&v,"event_id"),s(&v,"type"),v));}ticks+=1;
    if ticks%15==0{yield Ok(": heartbeat\n\n".into());}tokio::time::sleep(Duration::from_secs(1)).await;}};
    Ok(Response::builder()
        .header("content-type", "text/event-stream; charset=utf-8")
        .header("cache-control", "no-cache, no-transform")
        .header("x-accel-buffering", "no")
        .header("x-request-id", id)
        .body(Body::from_stream(stream))
        .unwrap())
}
async fn metrics(state: &State) -> Result<String> {
    let svc = state.svc.clone();
    let ready = svc.ready.load(Ordering::Acquire);
    let mut text = format!(
        "libseat_http_requests_total {}\nlibseat_worker_ready {}\n",
        state.requests.load(Ordering::Relaxed),
        if ready { 1 } else { 0 }
    );
    text.push_str(&svc.provider.metrics());
    let counts = svc
        .db
        .readers
        .run(move |c| {
            let mut out = vec![];
            for table in ["tasks", "booking_attempts", "reservation_operations"] {
                let rows = c
                    .prepare(&format!(
                        "SELECT status,count(*) FROM {table} GROUP BY status"
                    ))?
                    .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?
                    .collect::<std::result::Result<Vec<_>, _>>()?;

                for (status, n) in rows {
                    out.push(format!("libseat_queue_{table}_{status} {n}\n"));
                }
            }
            Ok(out)
        })
        .await?;

    for count in counts {
        text.push_str(&count);
    }
    Ok(text)
}
