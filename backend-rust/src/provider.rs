use crate::{
    crypto,
    domain::{self, array, b, n, s},
    error::{ApiError, Result},
    runtime_config::Config,
    store::{id, now},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use chrono::{DateTime, Utc};
use reqwest::{Client, Method};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::sync::Semaphore;
#[derive(Clone, Default, Debug)]
pub struct Session {
    pub token: String,
    pub username: String,
    pub user_id: String,
    pub account: String,
    pub generation: i64,
}
struct Limiter {
    next: Instant,
    accounts: HashMap<String, Instant>,
}
#[derive(Clone)]
pub struct Provider(Arc<Inner>);
struct Inner {
    metrics: Arc<crate::metrics::Metrics>,
    config: Config,
    read: Client,
    write: Client,
    ocr_client: Client,
    limiter: Mutex<Limiter>,
    admission: Semaphore,
    ocr: Semaphore,
    circuit: Mutex<(usize, Option<Instant>)>,
}
pub type Gate = Box<dyn FnOnce() -> Pin<Box<dyn Future<Output = Result<()>> + Send>> + Send>;
pub fn text(v: &Value) -> String {
    match v {
        Value::String(v) => v.clone(),
        Value::Number(v) => v.to_string(),
        _ => String::new(),
    }
}
fn protocol() -> ApiError {
    let mut e = ApiError::new(
        502,
        "UPSTREAM_PROTOCOL_ERROR",
        "学校返回的数据与已知协议不符",
    );
    e.kind = "protocol".into();
    e
}
fn network(timeout: bool, write: bool) -> ApiError {
    let mut e = ApiError::new(
        if timeout { 504 } else { 503 },
        if timeout {
            "UPSTREAM_TIMEOUT"
        } else {
            "PROVIDER_UNAVAILABLE"
        },
        "无法完成学校网络请求",
    );
    e.kind = "network".into();
    e.retryable = !write;
    e
}
pub fn rejection(v: &Value) -> ApiError {
    let code = text(&v["code"]);
    let msg = format!("{}{}", text(&v["message"]), text(&v["msg"]));
    let (mut status, mut name, mut kind) = (502, "UPSTREAM_REJECTED", "rejected");
    if code == "12" {
        status = 422;
        name = "SCHOOL_AUTH_FAILED";
        kind = "auth";
    } else if code == "20" {
        name = "UPSTREAM_SIGNATURE_ERROR";
        kind = "signature";
    } else if msg.contains("验证码") || msg.to_lowercase().contains("captcha") {
        name = "CAPTCHA_REJECTED";
        kind = "captcha";
    } else if code == "1"
        || msg.contains("已预约")
        || msg.contains("已被占")
        || msg.contains("占用")
        || msg.contains("已被预约")
        || msg.to_lowercase().contains("occupied")
    {
        status = 422;
        name = "SEAT_UNAVAILABLE";
        kind = "occupied";
    } else if msg.contains("未开放") || msg.contains("未放开") || msg.contains("未开始") {
        status = 422;
        name = "BOOKING_NOT_OPEN";
        kind = "not_open";
    }
    let mut e = ApiError::new(status, name, "学校明确拒绝了请求");
    e.rejected = true;
    e.kind = kind.into();
    e.retryable = matches!(kind, "occupied" | "not_open");
    if !code.is_empty() && code.len() < 24 {
        e.details = Some(Box::new(json!({"upstream_code":code})));
    }
    e
}
fn ok(v: &Value) -> bool {
    v["status"] == true || matches!(s(v, "status"), "success" | "OK")
}
pub fn image_bytes(value: &str) -> Result<(Vec<u8>, u32, u32)> {
    let value = if value.starts_with("data:") {
        if ![
            "data:image/png;base64,",
            "data:image/jpeg;base64,",
            "data:image/jpg;base64,",
        ]
        .iter()
        .any(|p| value.starts_with(p))
        {
            return Err(ApiError::invalid());
        }
        value.split_once(',').unwrap().1
    } else {
        value
    };
    if value.len() > 700000 {
        return Err(ApiError::invalid());
    }
    let bytes = STANDARD.decode(value).map_err(|_| ApiError::invalid())?;

    if bytes.len() > 512 * 1024 {
        return Err(ApiError::invalid());
    }
    let reader = image::ImageReader::new(std::io::Cursor::new(&bytes))
        .with_guessed_format()
        .map_err(|_| ApiError::invalid())?;

    if !matches!(
        reader.format(),
        Some(image::ImageFormat::Png | image::ImageFormat::Jpeg)
    ) {
        return Err(ApiError::invalid());
    }
    let (w, h) = reader.into_dimensions().map_err(|_| ApiError::invalid())?;

    if w == 0 || h == 0 || w > 2048 || h > 2048 || w as u64 * h as u64 > 1 << 20 {
        return Err(ApiError::invalid());
    }
    Ok((bytes, w, h))
}
pub fn validate_clicks(ch: &Value, clicks: &Value) -> Result<()> {
    if domain::time(ch, "expires_at")? <= now() {
        return Err(ApiError::new(410, "CHALLENGE_EXPIRED", "验证码已过期"));
    }
    let count = n(ch, "required_count");
    if !(1..=3).contains(&count) || array(clicks).len() != count as usize {
        return Err(ApiError::invalid());
    }
    let mut seen = HashSet::new();
    for p in array(clicks) {
        let (x, y) = (n(p, "x"), n(p, "y"));
        if x < 0
            || y < 0
            || x >= n(ch, "image_width")
            || y >= n(ch, "image_height")
            || !seen.insert((x, y))
        {
            return Err(ApiError::invalid());
        }
    }
    Ok(())
}
impl Provider {
    pub fn new(config: Config) -> Result<Self> {
        let build = || {
            Client::builder()
                .no_proxy()
                .redirect(reqwest::redirect::Policy::none())
                .http1_only()
                .connect_timeout(Duration::from_secs(5))
                .timeout(config.provider_timeout)
                .tcp_nodelay(true)
        };
        let read = build()
            .pool_max_idle_per_host(4)
            .build()
            .map_err(|_| ApiError::internal())?;

        let write = build()
            .pool_max_idle_per_host(0)
            .build()
            .map_err(|_| ApiError::internal())?;

        let ocr_client = build()
            .pool_max_idle_per_host(2)
            .timeout(config.ocr_timeout)
            .build()
            .map_err(|_| ApiError::internal())?;

        Ok(Self(Arc::new(Inner {
            metrics: Arc::new(crate::metrics::Metrics::default()),
            config,
            read,
            write,
            ocr_client,
            limiter: Mutex::new(Limiter {
                next: Instant::now(),
                accounts: HashMap::new(),
            }),
            admission: Semaphore::new(4),
            ocr: Semaphore::new(1),
            circuit: Mutex::new((0, None)),
        })))
    }
    pub fn ocr_available(&self) -> bool {
        !self.0.config.ocr_url.is_empty() && !self.0.config.ocr_token.is_empty()
    }
    pub fn metrics(&self) -> String {
        self.0.metrics.prometheus()
    }
    async fn wait(&self, account: &str) -> Result<()> {
        let at = {
            let mut l = self.0.limiter.lock().unwrap();
            let now = Instant::now();
            if !account.is_empty() && !l.accounts.contains_key(account) && l.accounts.len() >= 4096
            {
                l.accounts.retain(|_, t| *t > now);
                if l.accounts.len() >= 4096 {
                    return Err(ApiError::new(429, "RATE_LIMITED", "学校请求队列已满"));
                }
            }
            let at = now
                .max(l.next)
                .max(l.accounts.get(account).copied().unwrap_or(now));
            l.next = at + self.0.config.provider_interval;
            if !account.is_empty() {
                l.accounts
                    .insert(account.into(), at + self.0.config.account_interval);
            }
            at
        };
        tokio::time::sleep_until(at.into()).await;
        Ok(())
    }
    #[allow(clippy::too_many_arguments)] // School protocol distinguishes query, form, signing and effect.
    pub async fn request(
        &self,
        path: &str,
        method: Method,
        session: &Session,
        q: Vec<(&str, String)>,
        form: Option<Vec<(&str, String)>>,
        signed: bool,
        effect: &str,
        gate: Option<Gate>,
    ) -> Result<Value> {
        let mut measurement = self.0.metrics.measure(match effect {
            "authenticate" => 1,
            "captcha" => 2,
            "write" => 3,
            _ => 0,
        });
        let deadline = Instant::now() + self.0.config.provider_timeout;
        let mut q = q;
        q.retain(|(_, value)| !value.is_empty());
        if !session.token.is_empty() && !q.iter().any(|(k, v)| *k == "token" && !v.is_empty()) {
            q.push(("token", session.token.clone()));
        }
        let write = effect == "write";
        let guarded = async {
            let permit = self
                .0
                .admission
                .acquire()
                .await
                .map_err(|_| network(false, write))?;

            self.wait(if !session.account.is_empty() {
                &session.account
            } else {
                &session.username
            })
            .await?;

            Ok::<_, ApiError>(permit)
        };
        let _permit = match tokio::time::timeout(self.0.config.provider_timeout, guarded).await {
            Ok(v) => v?,
            Err(_) => {
                let mut e = network(true, write);
                if write {
                    e.code = "REQUEST_NOT_SENT".into();
                    e.rejected = true;
                }
                return Err(e);
            }
        };
        let client = if effect == "read" {
            &self.0.read
        } else {
            &self.0.write
        };
        let origin = self.0.config.provider_url.trim_end_matches('/');
        let mut req = client
            .request(method.clone(), format!("{origin}{path}"))
            .timeout(
                deadline
                    .saturating_duration_since(Instant::now())
                    .max(Duration::from_millis(1)),
            )
            .query(&q)
            .header("Accept", "application/json, text/plain, */*")
            .header("loginType", "PC")
            .header("Accept-Language", "zh-CN,zh;q=0.9")
            .header("Referer", format!("{origin}/libseat/"))
            .header("Origin", origin)
            .header(
                "User-Agent",
                "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36",
            );
        if !session.token.is_empty() {
            req = req.header("Authorization", &session.token);
        }
        if effect != "read" {
            req = req.header("Connection", "close");
        }
        if effect == "authenticate" {
            for (k, v) in &q {
                if matches!(*k, "username" | "password") {
                    req = req.header(*k, v);
                }
            }
        }
        if let Some(form) = form {
            req = req
                .header(
                    "Content-Type",
                    "application/x-www-form-urlencoded;charset=UTF-8;application/json",
                )
                .form(&form);
        }
        if signed {
            let rid = id("");
            let date = now();
            let signature = crypto::fingerprint(
                self.0.config.provider_secret.as_bytes(),
                format!("seat::{rid}::{date}::{}", method.as_str().to_uppercase()).as_bytes(),
            );
            req = req
                .header("X-request-id", rid)
                .header("X-request-date", date.to_string())
                .header("X-hmac-request-key", signature);
        }
        if let Some(gate) = gate
            && let Err(mut e) = gate().await
        {
            if write {
                e.code = "REQUEST_NOT_SENT".into();
                e.rejected = true;
            }
            return Err(e);
        }
        let mut response = req
            .send()
            .await
            .map_err(|e| {
                let timeout = e.is_timeout();
                tracing::warn!(effect, timeout=e.is_timeout(), connect=e.is_connect(), builder=e.is_builder(), error=%e.without_url(), "school HTTP transport failed");
                network(timeout, write)
            })?;

        let status = response.status();
        if status.as_u16() == 401 {
            return Err(rejection(&json!({"code":"12"})));
        }
        if status.as_u16() == 429 {
            let mut e = ApiError::new(429, "RATE_LIMITED", "学校请求频率受限");
            e.kind = "rate".into();
            e.retryable = !write;
            return Err(e);
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|e| network(e.is_timeout(), write))?
        {
            if bytes.len() + chunk.len() > 4 * 1024 * 1024 {
                return Err(protocol());
            }
            bytes.extend_from_slice(&chunk);
        }
        let v: Value = serde_json::from_slice(&bytes).map_err(|_| protocol())?;

        if !v.is_object() {
            return Err(protocol());
        }
        if matches!(text(&v["code"]).as_str(), "12" | "20") {
            return Err(rejection(&v));
        }
        if !status.is_success() {
            tracing::warn!(
                effect,
                status = status.as_u16(),
                "school HTTP response rejected"
            );
            return Err(network(false, write));
        }
        measurement.success = ok(&v) || path == "/auth/createCaptcha";
        Ok(v)
    }
    pub async fn data(
        &self,
        path: &str,
        session: &Session,
        q: Vec<(&str, String)>,
    ) -> Result<Value> {
        let v = self
            .request(path, Method::GET, session, q, None, true, "read", None)
            .await?;

        if !ok(&v) {
            return Err(rejection(&v));
        }
        Ok(v["data"].clone())
    }
    pub async fn login_captcha(&self) -> Result<Value> {
        let v = self
            .request(
                "/auth/createCaptcha",
                Method::GET,
                &Session::default(),
                vec![],
                None,
                false,
                "captcha",
                None,
            )
            .await?;

        if text(&v["captchaId"]).is_empty() || text(&v["captchaImage"]).is_empty() {
            return Err(protocol());
        }
        Ok(json!({"token":text(&v["captchaId"]),"image":text(&v["captchaImage"])}))
    }
    pub async fn login(
        &self,
        username: &str,
        password: &str,
        captcha: &str,
        answer: &str,
    ) -> Result<String> {
        use aes::cipher::{BlockEncryptMut, KeyIvInit, block_padding::Pkcs7};
        let encrypt = |plain: &str| {
            cbc::Encryptor::<aes::Aes128>::new(
                self.0.config.aes_key.as_bytes().into(),
                self.0.config.aes_iv.as_bytes().into(),
            )
            .encrypt_padded_vec_mut::<Pkcs7>(plain.as_bytes())
        };
        let v = self
            .request(
                "/rest/auth",
                Method::GET,
                &Session::default(),
                vec![
                    (
                        "username",
                        format!("{}_encrypt", STANDARD.encode(encrypt(username))),
                    ),
                    (
                        "password",
                        format!("{}_encrypt", STANDARD.encode(encrypt(password))),
                    ),
                    ("captchaId", captcha.into()),
                    ("answer", answer.into()),
                ],
                None,
                true,
                "authenticate",
                None,
            )
            .await?;

        if !ok(&v) {
            let mut e = rejection(&v);
            if e.kind == "rejected" {
                e.kind = "auth".into();
                e.code = "SCHOOL_AUTH_FAILED".into();
                e.status = 422;
            }
            return Err(e);
        }
        let token = text(&v["data"]["token"]);
        if token.is_empty() {
            return Err(protocol());
        }
        Ok(token)
    }
    pub async fn user(&self, session: &Session) -> Result<Value> {
        let v = self.data("/rest/v2/user", session, vec![]).await?;

        if text(&v["id"]).is_empty() || text(&v["username"]).is_empty() {
            return Err(protocol());
        }
        Ok(json!({"id":text(&v["id"]),"username":text(&v["username"]),"name":text(&v["name"])}))
    }
    pub async fn settings(&self) -> Result<Value> {
        let v = self
            .request(
                "/rest/v2/settings",
                Method::GET,
                &Session::default(),
                vec![],
                None,
                false,
                "read",
                None,
            )
            .await?;

        if !ok(&v) {
            return Err(rejection(&v));
        }
        let v = &v["data"];
        let mut windows = vec![];
        for w in array(&v["buildingOpenClose"]) {
            let a = array(w);
            if a.len() < 3 || domain::hm(&text(&a[2]), true)? <= domain::hm(&text(&a[1]), false)? {
                return Err(protocol());
            }
            windows.push(json!({"building_id":text(&a[0]),"open":text(&a[1]),"close":text(&a[2])}));
        }
        let max = text(&v["maxHour"]).parse::<i64>().unwrap_or(6) * 60;
        let min = text(&v["minHour"]).parse::<i64>().unwrap_or(1) * 60;
        Ok(
            json!({"min_duration_minutes":min.max(60),"max_duration_minutes":if max>0{max.min(360)}else{360},"booking_captcha_required":v["isCaptchaOpen"]!=false,"login_captcha_required":true,"building_open_close":windows,"booking_release_time":null,"checked_at":crate::database::timestamp(now())}),
        )
    }
    pub async fn filters(&self, session: &Session) -> Result<Value> {
        let v = self.data("/rest/v2/free/filters", session, vec![]).await?;

        let mut buildings = vec![];
        let mut rooms = vec![];
        for v in array(&v["buildings"]) {
            let a = array(v);
            if a.len() < 2 {
                return Err(protocol());
            }
            buildings.push(json!({"id":text(&a[0]),"name":text(&a[1])}));
        }
        for v in array(&v["rooms"]) {
            let a = array(v);
            if a.len() < 4 {
                return Err(protocol());
            }
            rooms.push(json!({"id":text(&a[0]),"name":text(&a[1]),"building_id":text(&a[2]),"floor":text(&a[3]).parse::<i64>().unwrap_or(0),"max_duration_minutes":360,"statistics":{}}));
        }
        Ok(
            json!({"dates":if v["dates"].is_array(){v["dates"].clone()}else{json!([])},"buildings":buildings,"rooms":rooms}),
        )
    }
    pub async fn rooms(&self, session: &Session, building: &str, date: &str) -> Result<Vec<Value>> {
        let v = self
            .data(
                &format!("/rest/v2/room/stats2/{building}/{date}"),
                session,
                vec![],
            )
            .await?;

        let mut out = vec![];
        for v in array(&v) {
            let mut stats = json!({});
            for k in [
                "reserved",
                "inUse",
                "away",
                "totalSeats",
                "free",
                "disableSeat",
            ] {
                if v.get(k).is_some() {
                    stats[k] = json!(text(&v[k]).parse::<i64>().unwrap_or(0));
                }
            }
            let max = text(&v["maxHour"]).parse::<i64>().unwrap_or(6) * 60;
            out.push(json!({"id":text(&v["roomId"]),"name":text(&v["room"]),"building_id":building,"floor":text(&v["floor"]).parse::<i64>().unwrap_or(0),"max_duration_minutes":if max>0{max.min(360)}else{360},"statistics":stats}));
        }
        Ok(out)
    }
    pub async fn floors(&self, session: &Session, building: &str) -> Result<Vec<Value>> {
        let v = self
            .request(
                &format!("/rest/v2/room/floors/{building}"),
                Method::POST,
                session,
                vec![],
                Some(vec![]),
                true,
                "read",
                None,
            )
            .await?;

        if !ok(&v) {
            return Err(rejection(&v));
        }
        Ok(array(&v["data"]).iter().map(|v|json!({"id":text(&v["floorId"]),"name":text(&v["floorName"]),"number":text(&v["floorNum"]).parse::<i64>().unwrap_or(0),"building_id":text(&v["buildingId"])})).collect())
    }
    pub async fn layout(&self, session: &Session, room: &str, date: &str) -> Result<Value> {
        let v = self
            .data(
                &format!("/rest/v2/room/layoutByDate/{room}/{date}"),
                session,
                vec![],
            )
            .await?;

        let cells = v["layout"].as_object().ok_or_else(protocol)?;

        let mut out = json!({});
        for (k, v) in cells {
            let mut cell = json!({});
            for f in [
                "id",
                "name",
                "type",
                "status",
                "enabled",
                "direction",
                "window",
                "power",
                "computer",
                "local",
                "x",
                "y",
            ] {
                if let Some(v) = v.get(f) {
                    cell[f] = if f == "id" { json!(text(v)) } else { v.clone() };
                }
            }
            out[k] = cell;
        }
        Ok(
            json!({"id":text(&v["id"]),"name":text(&v["name"]),"cols":text(&v["cols"]).parse::<i64>().unwrap_or(0),"rows":text(&v["rows"]).parse::<i64>().unwrap_or(0),"layout":out}),
        )
    }
    pub async fn seats(
        &self,
        session: &Session,
        date: &str,
        start: i64,
        end: i64,
        building: &str,
        room: &str,
    ) -> Result<Vec<Value>> {
        let mut seen = HashSet::new();
        let mut accepted = HashSet::new();
        let mut out = vec![];
        for page in 1..=100 {
            let v = self
                .data(
                    &format!("/rest/v2/searchSeats/{date}/{start}/{end}"),
                    session,
                    vec![
                        ("batch", "300".into()),
                        ("page", page.to_string()),
                        ("buildingId", building.into()),
                        ("roomId", room.into()),
                    ],
                )
                .await?;

            let values = if v["seats"].is_array() {
                array(&v["seats"]).to_vec()
            } else if let Some(v) = v["seats"].as_object() {
                v.values().cloned().collect()
            } else if v["seats"].is_null() {
                vec![]
            } else {
                return Err(protocol());
            };
            let mut added = 0;
            for v in &values {
                let seat_id = text(&v["id"]);
                if seat_id.is_empty() {
                    continue;
                }
                if seen.insert(seat_id.clone()) {
                    added += 1;
                }
                if s(v, "type") != "seat" || !b(v, "enabled") || !accepted.insert(seat_id.clone()) {
                    continue;
                }
                out.push(json!({"id":seat_id,"name":text(&v["name"]),"room_id":text(&v["roomId"]),"room_name":text(&v["roomName"]),"building_id":text(&v["buildingId"]),"enabled":true,"status":text(&v["status"]),"window":b(v,"window"),"power":b(v,"power"),"computer":b(v,"computer"),"x":text(&v["x"]).parse::<i64>().ok(),"y":text(&v["y"]).parse::<i64>().ok()}));
            }
            if values.len() < 300 || added == 0 {
                return Ok(out);
            }
        }
        Err(protocol())
    }
    pub async fn times(
        &self,
        session: &Session,
        seat: &str,
        date: &str,
        start: Option<&str>,
    ) -> Result<Vec<Value>> {
        let (path, key) = if let Some(start) = start {
            (
                format!("/rest/v2/endTimesForSeat/{seat}/{date}/{start}"),
                "endTimes",
            )
        } else {
            (
                format!("/rest/v2/startTimesForSeat/{seat}/{date}"),
                "startTimes",
            )
        };
        let v = self.data(&path, session, vec![]).await?;

        Ok(array(&v[key])
            .iter()
            .map(|v| json!({"id":text(&v["id"]),"value":text(&v["value"])}))
            .collect())
    }
    pub async fn booking_captcha(&self, session: &Session) -> Result<Value> {
        let token =
            url::form_urlencoded::byte_serialize(session.token.as_bytes()).collect::<String>();
        let v = self
            .request(
                &format!("/cap/captcha/{token}"),
                Method::POST,
                session,
                vec![("username", session.username.clone())],
                Some(vec![]),
                true,
                "captcha",
                None,
            )
            .await?;

        if !ok(&v) {
            return Err(rejection(&v));
        }
        let count = text(&v["wordCheckCount"]).parse::<i64>().unwrap_or(0);
        if text(&v["token"]).is_empty()
            || text(&v["image"]).is_empty()
            || text(&v["wordImage"]).is_empty()
            || !(1..=3).contains(&count)
        {
            return Err(protocol());
        }
        Ok(
            json!({"token":text(&v["token"]),"image":text(&v["image"]),"hint_image":text(&v["wordImage"]),"required_count":count}),
        )
    }
    pub async fn check_captcha(
        &self,
        session: &Session,
        token: &str,
        clicks: &Value,
    ) -> Result<()> {
        let v = self
            .request(
                "/cap/checkCaptcha",
                Method::GET,
                session,
                vec![
                    ("a", STANDARD.encode(crypto::go_json(clicks))),
                    ("token", token.into()),
                    ("userId", session.user_id.clone()),
                    ("username", session.username.clone()),
                ],
                None,
                true,
                "captcha",
                None,
            )
            .await?;

        if !ok(&v) {
            let mut e = rejection(&v);
            e.kind = "captcha".into();
            e.code = "CAPTCHA_REJECTED".into();
            return Err(e);
        }
        Ok(())
    }
    pub async fn book(
        &self,
        session: &Session,
        actual: &Value,
        start: &str,
        end: &str,
        authid: &str,
        gate: Gate,
    ) -> Result<()> {
        let v = self
            .request(
                "/rest/v2/freeBook",
                Method::POST,
                session,
                vec![],
                Some(vec![
                    ("startTime", start.into()),
                    ("endTime", end.into()),
                    ("seat", s(actual, "seat_id").into()),
                    ("date", s(actual, "booking_date").into()),
                    ("userId", session.user_id.clone()),
                    ("username", session.username.clone()),
                    ("authid", authid.into()),
                ]),
                true,
                "write",
                Some(gate),
            )
            .await?;

        if !ok(&v) {
            return Err(rejection(&v));
        }
        Ok(())
    }
    pub async fn action(
        &self,
        session: &Session,
        upstream: &str,
        action: &str,
        gate: Gate,
    ) -> Result<()> {
        let path = match action {
            "check-in" | "return" => "checkIn",
            "leave" => "leave",
            "stop" => "stop",
            "cancel" => "cancel",
            _ => {
                return Err(ApiError::new(
                    422,
                    "PROVIDER_CAPABILITY_UNSUPPORTED",
                    "学校不支持此操作",
                ));
            }
        };
        let v = self
            .request(
                &format!("/rest/v2/{path}/{upstream}"),
                Method::GET,
                session,
                vec![],
                None,
                true,
                "write",
                Some(gate),
            )
            .await?;

        if !ok(&v) {
            return Err(rejection(&v));
        }
        Ok(())
    }
    pub async fn reservations(
        &self,
        session: &Session,
        history: Option<(i64, i64)>,
    ) -> Result<Vec<Value>> {
        let path = if let Some((page, size)) = history {
            format!("/rest/v2/history/{page}/{size}")
        } else {
            "/rest/v2/user/reservations".into()
        };
        let v = self.data(&path, session, vec![]).await?;

        let rows = if v.is_array() {
            array(&v).to_vec()
        } else if v.is_null() {
            vec![]
        } else if !text(&v["id"]).is_empty() {
            vec![v.clone()]
        } else if let Some(a) = ["reservations", "records", "items", "list"]
            .iter()
            .find_map(|k| v.get(k).and_then(Value::as_array))
        {
            a.clone()
        } else {
            return Err(protocol());
        };
        rows.into_iter()
            .map(|v| normalize_reservation(v, &session.account))
            .collect()
    }
    pub async fn ocr_health(&self) -> bool {
        if !self.ocr_available() {
            return false;
        }
        match self
            .0
            .read
            .get(format!(
                "{}/internal/healthz",
                self.0.config.ocr_url.trim_end_matches('/')
            ))
            .bearer_auth(&self.0.config.ocr_token)
            .timeout(Duration::from_secs(3))
            .send()
            .await
        {
            Ok(v) if v.status().is_success() => v
                .json::<Value>()
                .await
                .map(|v| b(&v, "ready"))
                .unwrap_or(false),
            _ => false,
        }
    }
    pub async fn solve(&self, ch: &Value, booking: bool) -> Result<Value> {
        let mut measurement = self.0.metrics.measure(if booking { 5 } else { 4 });
        let unavailable = || {
            let mut e = ApiError::new(503, "OCR_UNAVAILABLE", "自动验证码识别服务不可用");
            e.kind = "ocr".into();
            e.retryable = true;
            e
        };
        if !self.ocr_available()
            || self
                .0
                .circuit
                .lock()
                .unwrap()
                .1
                .is_some_and(|at| Instant::now() < at)
        {
            return Err(unavailable());
        }
        let (bytes, _, _) = image_bytes(s(ch, "image"))?;

        let expiry = if booking {
            domain::time(ch, "expires_at")?
        } else {
            now() + 20000
        };
        let deadline = expiry.min(now() + self.0.config.ocr_timeout.as_millis() as i64);
        if deadline - now() < if booking { 2000 } else { 1 } {
            return Err(ApiError::new(
                410,
                "CHALLENGE_EXPIRED",
                "验证码剩余时间不足",
            ));
        }
        let mut payload = json!({"image_base64":STANDARD.encode(bytes),"request_id":id("ocr_"),"deadline":crate::database::timestamp(deadline)});
        if booking {
            payload["hint_image_base64"] =
                json!(STANDARD.encode(image_bytes(s(ch, "hint_image"))?.0));
            payload["required_count"] = ch["required_count"].clone();
        }
        let operation = async {
            let _slot = self.0.ocr.acquire().await.map_err(|_| unavailable())?;

            let response = self
                .0
                .ocr_client
                .post(format!(
                    "{}/internal/v1/solve/{}",
                    self.0.config.ocr_url.trim_end_matches('/'),
                    if booking { "booking" } else { "login" }
                ))
                .bearer_auth(&self.0.config.ocr_token)
                .json(&payload)
                .timeout(self.0.config.ocr_timeout)
                .send()
                .await
                .map_err(|_| unavailable())?;

            if !response.status().is_success() {
                return Err(unavailable());
            }
            let body = response.bytes().await.map_err(|_| unavailable())?;

            if body.len() > 16384 {
                return Err(unavailable());
            }
            serde_json::from_slice::<Value>(&body).map_err(|_| unavailable())
        };
        let result = tokio::time::timeout(
            Duration::from_millis((deadline - now()).max(1) as u64),
            operation,
        )
        .await
        .map_err(|_| unavailable())
        .and_then(|v| v);
        {
            let mut c = self.0.circuit.lock().unwrap();
            if result.is_ok() {
                *c = (0, None);
            } else {
                c.0 += 1;
                if c.0 >= 3 {
                    c.1 = Some(Instant::now() + Duration::from_secs(30));
                }
            }
        }
        let v = result?;

        if s(&v, "status") != "solved" {
            measurement.abstained = true;
            let mut e = ApiError::new(422, "CAPTCHA_ABSTAINED", "自动识别证据不足，已放弃此图");
            e.kind = "captcha".into();
            e.retryable = true;
            return Err(e);
        }
        if booking {
            validate_clicks(ch, &v["clicks"])?;
            measurement.success = true;

            Ok(v["clicks"].clone())
        } else {
            let answer = s(&v, "answer");
            if answer.len() != 4 || !answer.bytes().all(|c| c.is_ascii_alphanumeric()) {
                return Err(ApiError::invalid());
            }
            measurement.success = true;
            Ok(json!(answer))
        }
    }
}
fn first(v: &Value, keys: &[&str]) -> String {
    keys.iter()
        .map(|k| text(&v[*k]))
        .find(|v| !v.is_empty())
        .unwrap_or_default()
}
fn normalize_time(v: String) -> String {
    if domain::hm(&v, true).is_ok() {
        v
    } else if let Ok(n) = v.parse::<i64>() {
        if (0..=1440).contains(&n) {
            domain::clock(n)
        } else {
            String::new()
        }
    } else if let Ok(d) = DateTime::parse_from_rfc3339(&v) {
        d.with_timezone(&chrono_tz::Asia::Shanghai)
            .format("%H:%M")
            .to_string()
    } else {
        String::new()
    }
}
fn normalize_reservation(v: Value, account: &str) -> Result<Value> {
    let upstream = first(&v, &["id", "reservationId"]);
    if upstream.is_empty() {
        return Err(protocol());
    }
    let date = first(&v, &["onDate", "date", "bookingDate"])
        .split(['T', ' '])
        .next()
        .unwrap_or("")
        .to_string();
    let date = chrono::NaiveDate::parse_from_str(&date, "%Y-%m-%d")
        .map(|d| d.format("%Y-%m-%d").to_string())
        .unwrap_or(date);
    let upstatus = first(&v, &["status", "state", "stat"]);
    let (status, actions) = domain::reservation_status(&upstatus);
    let mut out = json!({"id":"","provider_account_id":account,"upstream_reservation_id":upstream,"booking_date":date,"timezone":"Asia/Shanghai","building_id":first(&v,&["buildingId"]),"building_name":first(&v,&["buildingName","building"]),"room_id":first(&v,&["roomId"]),"room_name":first(&v,&["roomName","room"]),"seat_id":first(&v,&["seatId","seat"]),"seat_name":first(&v,&["seatName"]),"location":first(&v,&["location","loc"]),"start_time":normalize_time(first(&v,&["begin","startTime","start"])),"end_time":normalize_time(first(&v,&["end","endTime"])),"status":status,"upstream_status":upstatus,"allowed_actions":actions,"synced_at":crate::database::timestamp(now()),"sync_state":"synced","check_in_deadline":v["checkInDeadline"].as_str().and_then(|v|DateTime::parse_from_rfc3339(v).ok()).map(|d|d.with_timezone(&Utc).to_rfc3339()),"return_deadline":v["returnDeadline"].as_str().and_then(|v|DateTime::parse_from_rfc3339(v).ok()).map(|d|d.with_timezone(&Utc).to_rfc3339()),"created_at":crate::database::timestamp(now())});
    let location = s(&out, "location");
    static PATTERN: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    static PREFIX: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    static COMPACT: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    static FLOOR: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    let pattern = PATTERN.get_or_init(|| {
        regex::Regex::new(r"^(.*?图书馆)(?:[0-9]+层)?(.*?)[，,]\s*座位号\s*(.+)$").unwrap()
    });
    let prefix =
        PREFIX.get_or_init(|| regex::Regex::new(r"^(.*?图书馆)(?:[0-9]+层)?(.*)$").unwrap());
    let compact = COMPACT
        .get_or_init(|| regex::Regex::new(r"^((?:704|706|708)|.*[^0-9])([0-9]+)号$").unwrap());
    let mut parts = None;
    if let Some(c) = pattern.captures(location) {
        parts = Some((c[1].to_owned(), c[2].to_owned(), c[3].trim().to_owned()));
    } else if let Some(c) = prefix.captures(location)
        && let Some(seat) = compact.captures(c[2].trim())
    {
        parts = Some((c[1].to_owned(), seat[1].to_owned(), seat[2].to_owned()));
    }
    if let Some((building, room, seat)) = parts {
        if s(&out, "building_name").is_empty() {
            out["building_name"] = json!(building);
        }
        if s(&out, "room_name").is_empty() {
            out["room_name"] = json!(
                FLOOR
                    .get_or_init(|| regex::Regex::new(r"^[0-9]+层").unwrap())
                    .replace(&room, "")
                    .to_string()
            );
        }
        if s(&out, "seat_name").is_empty() {
            out["seat_name"] = json!(seat);
        }
    }
    Ok(out)
}
