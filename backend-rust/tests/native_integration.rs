use axum::{
    Router,
    body::Body,
    extract::State as ExtractState,
    http::{Request, Response},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use libseat_server::{
    api::{self, State},
    contract, crypto,
    database::timestamp,
    domain::s,
    runtime_config::Config,
    service::Service,
    store::now,
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, atomic::Ordering},
    time::Duration,
};
#[derive(Default)]
struct School {
    tokens: HashMap<String, String>,
    records: HashMap<String, Vec<Value>>,
    books: usize,
    actions: usize,
    drop_book: bool,
    hide_records: bool,
    delay: usize,
    captcha_failures: usize,
    captcha_calls: usize,
    user_gate: Option<Arc<SchoolGate>>,
    login_gate: Option<Arc<SchoolGate>>,
    now_slots: bool,
}
#[derive(Default)]
struct SchoolGate {
    entered: tokio::sync::Notify,
    resume: tokio::sync::Notify,
}
#[derive(Clone)]
struct Fake(Arc<Mutex<School>>);
fn image(w: u32, h: u32) -> String {
    let img = image::RgbImage::from_pixel(w, h, image::Rgb([255, 255, 255]));
    let mut bytes = std::io::Cursor::new(vec![]);
    image::DynamicImage::ImageRgb8(img)
        .write_to(&mut bytes, image::ImageFormat::Png)
        .unwrap();
    format!(
        "data:image/png;base64,{}",
        STANDARD.encode(bytes.into_inner())
    )
}
fn decode(value: &str) -> String {
    use aes::cipher::{BlockDecryptMut, KeyIvInit, block_padding::Pkcs7};
    let bytes = STANDARD.decode(value.trim_end_matches("_encrypt")).unwrap();
    String::from_utf8(
        cbc::Decryptor::<aes::Aes128>::new(b"server_date_time".into(), b"client_date_time".into())
            .decrypt_padded_vec_mut::<Pkcs7>(&bytes)
            .unwrap(),
    )
    .unwrap()
}
async fn school(ExtractState(fake): ExtractState<Fake>, request: Request<Body>) -> Response<Body> {
    let path = request.uri().path().to_owned();
    let gate = {
        let f = fake.0.lock().unwrap();
        match path.as_str() {
            "/rest/v2/user" => f.user_gate.clone(),
            "/rest/auth" => f.login_gate.clone(),
            _ => None,
        }
    };
    if let Some(gate) = gate {
        gate.entered.notify_one();
        gate.resume.notified().await;
    }
    let q = url::form_urlencoded::parse(request.uri().query().unwrap_or("").as_bytes())
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect::<HashMap<_, _>>();
    assert!(
        q.values().all(|value| !value.is_empty()),
        "school query must omit empty optional filters"
    );
    let headers = request.headers().clone();
    let method = request.method().clone();
    let bytes = axum::body::to_bytes(request.into_body(), 1 << 20)
        .await
        .unwrap();
    let form = url::form_urlencoded::parse(&bytes)
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect::<HashMap<_, _>>();
    let h = |k: &str| headers.get(k).and_then(|v| v.to_str().ok()).unwrap_or("");
    let mut f = fake.0.lock().unwrap();
    if f.now_slots && path.starts_with("/rest/v2/startTimesForSeat/") {
        return Response::new(Body::from(
            json!({"status":"success","data":{"startTimes":[{"id":"now","value":"现在"}]}})
                .to_string(),
        ));
    }
    if f.now_slots && path.starts_with("/rest/v2/endTimesForSeat/") {
        return Response::new(Body::from(
            json!({"status":"success","data":{"endTimes":[{"id":"1440","value":"24:00"}]}})
                .to_string(),
        ));
    }
    if path.starts_with("/cap/captcha/") {
        f.captcha_calls += 1;
        let duplicate_content_type = headers.get_all("content-type").iter().count() != 1;
        if duplicate_content_type || f.captcha_failures > 0 {
            f.captcha_failures = f.captcha_failures.saturating_sub(1);
            return Response::builder()
                .status(if duplicate_content_type { 400 } else { 503 })
                .body(Body::from(
                    json!({"status":"fail","message":"invalid or temporarily unavailable request"})
                        .to_string(),
                ))
                .unwrap();
        }
    }
    let reply = |v: Value| {
        Response::builder()
            .header("content-type", "application/json")
            .body(Body::from(
                json!({"status":"success","data":v,"code":0}).to_string(),
            ))
            .unwrap()
    };
    if path == "/internal/healthz" {
        return Response::new(Body::from(json!({"ready":true}).to_string()));
    }
    if path.starts_with("/internal/v1/solve/") {
        return Response::new(Body::from(
            json!({"status":"solved","answer":"abcd","clicks":[{"x":10,"y":10}]}).to_string(),
        ));
    }
    if path == "/auth/createCaptcha" {
        return Response::new(Body::from(
            json!({"captchaId":"login-cap","captchaImage":image(100,40)}).to_string(),
        ));
    }
    if path == "/rest/v2/settings" {
        return reply(
            json!({"isCaptchaOpen":true,"maxHour":6,"buildingOpenClose":[["2","06:00","22:00"]]}),
        );
    }
    let signature = crypto::fingerprint(
        b"synthetic-signing-key",
        format!(
            "seat::{}::{}::{}",
            h("X-request-id"),
            h("X-request-date"),
            method
        )
        .as_bytes(),
    );
    assert_eq!(h("X-hmac-request-key"), signature);
    assert_eq!(h("loginType"), "PC");
    if path == "/rest/auth" {
        let username = decode(h("username"));
        assert_eq!(decode(h("password")), "pw");
        assert_eq!(q.get("username").unwrap(), h("username"));
        assert_eq!(q.get("answer").unwrap(), "abcd");
        let token = format!("school-{username}");
        f.tokens.insert(token.clone(), username);
        return reply(json!({"token":token}));
    }
    let token = h("authorization");
    let Some(username) = f.tokens.get(token).cloned() else {
        return Response::new(Body::from(json!({"status":"fail","code":12}).to_string()));
    };
    if path != "/cap/checkCaptcha" {
        assert_eq!(q.get("token").unwrap(), token);
    }
    let action_status = if path.starts_with("/rest/v2/checkIn/") {
        Some("CHECK_IN")
    } else if path.starts_with("/rest/v2/leave/") {
        Some("AWAY")
    } else if path.starts_with("/rest/v2/stop/") {
        Some("END")
    } else if path.starts_with("/rest/v2/cancel/") {
        Some("CANCEL")
    } else {
        None
    };
    if let Some(status) = action_status {
        f.actions += 1;
        let rid = path.rsplit('/').next().unwrap();
        for v in f.records.get_mut(&username).unwrap() {
            if s(v, "id") == rid {
                v["status"] = json!(status);
            }
        }
        return reply(Value::Null);
    }
    let today = chrono::Utc::now()
        .with_timezone(&chrono_tz::Asia::Shanghai)
        .date_naive();
    let tomorrow = (today + chrono::Duration::days(1))
        .format("%Y-%m-%d")
        .to_string();
    let data=match path.as_str(){"/rest/v2/user"=>json!({"id":format!("school-{username}"),"username":username,"name":"Test reader"}),"/rest/v2/free/filters"=>json!({"dates":[today.format("%Y-%m-%d").to_string(),tomorrow],"buildings":[["2","Library"]],"rooms":[["29","Room","2",3],["30","Room2","2",3]]}),"/rest/v2/user/reservations"=>{if f.hide_records{json!([])}else if f.delay>0{f.delay-=1;json!([])}else{json!(f.records.get(&username).cloned().unwrap_or_default())}},"/rest/v2/freeBook"=>{f.books+=1;assert_eq!(form.get("username").unwrap(),&username);assert!(!form.get("authid").unwrap().is_empty());let number=f.books;f.records.entry(username.clone()).or_default().push(json!({"id":format!("up-{username}-{number}"),"onDate":form["date"],"begin":form["startTime"].parse::<i64>().unwrap(),"end":form["endTime"].parse::<i64>().unwrap(),"seatId":form["seat"],"seatName":"64","roomId":"29","roomName":"Room","buildingId":"2","buildingName":"Library","status":"RESERVE"}));if f.drop_book{return Response::new(Body::from("lost-response"));}json!({"id":"untrusted"})},"/cap/checkCaptcha"=>{assert_eq!(q["username"],username);assert_eq!(q["userId"],format!("school-{username}"));let clicks:Value=serde_json::from_slice(&STANDARD.decode(&q["a"]).unwrap()).unwrap();assert_eq!(clicks,json!([{"x":10,"y":10}]));Value::Null},_ if path.starts_with("/cap/captcha/")=>return Response::new(Body::from(json!({"status":"OK","token":"book-cap","image":image(330,160),"wordImage":image(60,30),"wordCheckCount":1}).to_string())),_ if path.starts_with("/rest/v2/room/stats2/")=>json!([{"roomId":"29","room":"Room","floor":3,"maxHour":6,"free":100}]),_ if path.starts_with("/rest/v2/searchSeats/")=>json!({"seats":[{"id":"seat-64","name":"64","roomId":"29","buildingId":"2","type":"seat","enabled":true}]}),_ if path.starts_with("/rest/v2/startTimesForSeat/")=>json!({"startTimes":[{"id":"480","value":"08:00"},{"id":"540","value":"09:00"}]}),_ if path.starts_with("/rest/v2/endTimesForSeat/")=>json!({"endTimes":[{"id":"660","value":"11:00"}]}),_ if path.starts_with("/rest/v2/history/")=>if f.hide_records{json!([])}else{json!(f.records.get(&username).cloned().unwrap_or_default())},_ if path.starts_with("/rest/v2/checkIn/")=>{f.actions+=1;for v in f.records.get_mut(&username).unwrap(){v["status"]=json!("IN_USE");}Value::Null},_ if path.starts_with("/rest/v2/room/floors/")=>json!([{"floorId":"3","floorNum":3,"floorName":"3F","buildingId":"2"}]),_ if path.starts_with("/rest/v2/room/layoutByDate/")=>json!({"id":"29","name":"Room","cols":1,"rows":1,"layout":{"0":{"id":"seat-64","name":"64","type":"seat","enabled":true}}}),_=>panic!("unexpected mock request {path}")};
    reply(data)
}
fn config(path: std::path::PathBuf, origin: String) -> Config {
    Config {
        addr: "127.0.0.1:0".parse().unwrap(),
        database: path,
        timezone: "Asia/Shanghai".into(),
        key_id: "v1".into(),
        keys: HashMap::from([("v1".into(), vec![1; 32])]),
        fingerprint_key: vec![2; 32],
        ops_token: "test-operations-token-1234567890123456789".into(),
        access_ttl: Duration::from_secs(900),
        refresh_ttl: Duration::from_secs(2592000),
        provider_url: origin.clone(),
        provider_secret: "synthetic-signing-key".into(),
        aes_key: "server_date_time".into(),
        aes_iv: "client_date_time".into(),
        provider_timeout: Duration::from_secs(3),
        provider_interval: Duration::from_millis(1),
        account_interval: Duration::from_millis(1),
        ocr_url: origin,
        ocr_token: "test-ocr-token-1234567890123456789012345".into(),
        ocr_timeout: Duration::from_secs(3),
        ocr_required: true,
        concurrency: 2,
        scan_interval: Duration::from_millis(10),
        lease_ttl: Duration::from_secs(30),
        reconcile_interval: Duration::from_millis(10),
        max_window: Duration::from_secs(600),
        event_retention: Duration::from_secs(2592000),
        idem_retention: Duration::from_secs(2592000),
        origins: vec![],
        trusted_proxies: vec!["127.0.0.1/32".parse().unwrap()],
        readers: 2,
    }
}
struct Harness {
    _dir: tempfile::TempDir,
    svc: Service,
    origin: String,
    fake: Fake,
    client: reqwest::Client,
    servers: Vec<tokio::task::JoinHandle<()>>,
}
impl Drop for Harness {
    fn drop(&mut self) {
        for task in &self.servers {
            task.abort();
        }
    }
}
impl Harness {
    async fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let fake = Fake(Arc::new(Mutex::new(School::default())));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mock = format!("http://{}", listener.local_addr().unwrap());
        let f = fake.clone();
        let a = tokio::spawn(async move {
            axum::serve(listener, Router::new().fallback(school).with_state(f))
                .await
                .unwrap()
        });
        let svc = Service::new(config(dir.path().join("test.db"), mock)).unwrap();
        svc.ready.store(true, Ordering::Release);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let app = api::router(State::new(svc.clone()));
        let b = tokio::spawn(async move {
            axum::serve(
                listener,
                app.into_make_service_with_connect_info::<std::net::SocketAddr>(),
            )
            .await
            .unwrap()
        });
        Self {
            _dir: dir,
            svc,
            origin,
            fake,
            client: reqwest::Client::new(),
            servers: vec![a, b],
        }
    }
    async fn call(
        &self,
        method: &str,
        path: &str,
        body: Value,
        access: &str,
        rev: Option<i64>,
        key: Option<&str>,
    ) -> (u16, Value, reqwest::header::HeaderMap) {
        let mut req = self
            .client
            .request(
                method.parse::<reqwest::Method>().unwrap(),
                format!("{}{path}", self.origin),
            )
            .json(&body);
        if !access.is_empty() {
            req = req.bearer_auth(access);
        }
        if let Some(rev) = rev {
            req = req.header("If-Match", format!("\"{rev}\""));
        }
        if let Some(key) = key {
            req = req.header("Idempotency-Key", key);
        }
        let response = req.send().await.unwrap();
        let status = response.status().as_u16();
        let headers = response.headers().clone();
        let v = response.json().await.unwrap();
        (status, v, headers)
    }
    async fn login(&self, name: &str) -> Value {
        let(status,data,_)=self.call("POST","/api/v1/auth/login",json!({"provider_id":"lnu","school_username":name,"password":"pw","remember_credential":true,"device":{"installation_id":format!("device-{name}"),"platform":"android"},"verification":{"mode":"auto"}}),"",None,None).await;
        assert_eq!(status, 200, "{data}");
        data["data"].clone()
    }
}
fn arrangement(account: &str) -> Value {
    let tomorrow = (chrono::Utc::now()
        .with_timezone(&chrono_tz::Asia::Shanghai)
        .date_naive()
        + chrono::Duration::days(1))
    .format("%Y-%m-%d")
    .to_string();
    json!({"provider_account_id":account,"booking_date":tomorrow,"timezone":"Asia/Shanghai","start_mode":"fixed","start_time":"08:00","duration_minutes":180,"targets":[{"building_id":"2","room_id":"29","seat_names":["64"]}],"fallback":{"allow_shorter":false,"allow_later_start":false,"min_duration_minutes":60}})
}
#[test]
fn review_school_rejections_keep_retryable_codes() {
    use libseat_server::provider::rejection;
    let occupied = rejection(&json!({"code":1,"message":"seat unavailable"}));
    assert_eq!(occupied.code, "SEAT_UNAVAILABLE");
    assert_eq!(occupied.kind, "occupied");
    assert!(occupied.retryable && occupied.rejected);
    let not_open = rejection(&json!({"message":"当前未放开预约"}));
    assert_eq!(not_open.kind, "not_open");
    assert!(not_open.retryable);
    assert_eq!(rejection(&json!({"code":12})).kind, "auth");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_session_check_rejects_stale_generation() {
    let h = Harness::new().await;
    let auth = h.login("review-stale").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let gate = Arc::new(SchoolGate::default());
    h.fake.0.lock().unwrap().user_gate = Some(gate.clone());
    let path = format!("/api/v1/provider-accounts/{account}/session/check");
    let request = h.call("POST", &path, json!({}), token, None, None);
    let change = async {
        gate.entered.notified().await;
        let aid = account.to_owned();
        h.svc.db.write(move|c|{c.execute("UPDATE provider_accounts SET generation=generation+1,session_status='unknown',revision=revision+1 WHERE id=?",[aid])?;Ok(())}).await.unwrap();
        gate.resume.notify_one();
    };
    let ((status, v, _), ()) = tokio::join!(request, change);
    assert_eq!(status, 409, "{v}");
    let aid = account.to_owned();
    let status = h
        .svc
        .db
        .readers
        .run(move |c| {
            Ok(c.query_row(
                "SELECT session_status FROM provider_accounts WHERE id=?",
                [aid],
                |r| r.get::<_, String>(0),
            )?)
        })
        .await
        .unwrap();
    assert_eq!(status, "unknown");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_credentials_recheck_revision_after_school_login() {
    let h = Harness::new().await;
    let auth = h.login("review-revision").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let gate = Arc::new(SchoolGate::default());
    h.fake.0.lock().unwrap().login_gate = Some(gate.clone());
    let path = format!("/api/v1/provider-accounts/{account}/credentials");
    let request = h.call(
        "PATCH",
        &path,
        json!({"password":"pw","remember_credential":true,"verification":{"mode":"auto"}}),
        token,
        Some(1),
        Some("revision-race"),
    );
    let change = async {
        tokio::time::timeout(Duration::from_secs(5), gate.entered.notified())
            .await
            .unwrap();
        let check = format!("/api/v1/provider-accounts/{account}/session/check");
        let (status, v, _) = h.call("POST", &check, json!({}), token, None, None).await;
        assert_eq!(status, 200, "{v}");
        gate.resume.notify_one();
    };
    let ((status, v, _), ()) = tokio::join!(request, change);
    assert_eq!(status, 412, "{v}");
    assert_eq!(
        h.svc.account("", account, false).await.unwrap().generation,
        1
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_restart_retains_failure_retry_classification() {
    let h = Harness::new().await;
    let auth = h.login("review-restart").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let mut a = arrangement(account);
    a.as_object_mut().unwrap().remove("provider_account_id");
    a.as_object_mut().unwrap().remove("timezone");
    let body = json!({"kind":"reservation","provider_account_id":account,"run_at":timestamp(now()+1000),"deadline_at":timestamp(now()+240000),"timezone":"Asia/Shanghai","arrangement":a,"retry_policy":{}});
    let (status, v, _) = h
        .call(
            "POST",
            "/api/v1/tasks",
            body,
            token,
            None,
            Some("restart-failure"),
        )
        .await;
    assert_eq!(status, 201, "{v}");
    let tid = s(&v["data"], "id");
    h.fake.0.lock().unwrap().captcha_failures = 1;
    h.svc.execute("tasks", tid).await.unwrap();
    let task_id = tid.to_owned();
    h.svc
        .db
        .write(move |c| {
            let mut t = libseat_server::store::Record::get(c, "tasks", &task_id, "")?;
            let mut a = libseat_server::store::Record::get(
                c,
                "booking_attempts",
                s(&t.data, "booking_attempt_id"),
                "",
            )?;
            a.data["last_error"] =
                json!({"code":"SEAT_UNAVAILABLE","message":"seat occupied","retryable":true});
            a.private.as_object_mut().unwrap().remove("last_error_kind");
            a.update(c)?;
            t.status = "verifying".into();
            t.next = None;
            t.update(c)
        })
        .await
        .unwrap();
    let restarted = Service::new((*h.svc.config).clone()).unwrap();
    restarted.execute("tasks", tid).await.unwrap();
    assert_eq!(
        restarted
            .read_record("tasks", tid, "")
            .await
            .unwrap()
            .status,
        "retry_wait"
    );
    restarted.execute("tasks", tid).await.unwrap();
    assert_eq!(
        restarted
            .read_record("tasks", tid, "")
            .await
            .unwrap()
            .status,
        "succeeded"
    );
    assert_eq!(h.fake.0.lock().unwrap().books, 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_explicit_refresh_recovers_uncertain_booking_without_resending() {
    let h = Harness::new().await;
    let auth = h.login("review-reconcile").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let (status, plan, _) = h
        .call(
            "POST",
            "/api/v1/booking-plans",
            arrangement(account),
            token,
            None,
            None,
        )
        .await;
    assert_eq!(status, 201, "{plan}");
    let (status, attempt, _) = h
        .call(
            "POST",
            "/api/v1/booking-attempts",
            json!({"plan_id":plan["data"]["id"],"plan_revision":1,"verification_mode":"auto"}),
            token,
            None,
            Some("refresh-reconcile-book"),
        )
        .await;
    assert_eq!(status, 202, "{attempt}");
    let rid = s(&attempt["data"], "id");
    {
        let mut f = h.fake.0.lock().unwrap();
        f.drop_book = true;
        f.hide_records = true;
    }
    h.svc.execute("booking_attempts", rid).await.unwrap();
    assert_eq!(
        h.svc
            .read_record("booking_attempts", rid, "")
            .await
            .unwrap()
            .status,
        "reconciling"
    );
    {
        let mut f = h.fake.0.lock().unwrap();
        f.tokens.clear();
        f.hide_records = false;
        f.drop_book = false;
    }
    let path = format!("/api/v1/provider-accounts/{account}/session/refresh");
    let (status, v, _) = h
        .call(
            "POST",
            &path,
            json!({"verification":{"mode":"auto"}}),
            token,
            None,
            Some("explicit-recovery"),
        )
        .await;
    assert_eq!(status, 200, "{v}");
    h.svc.execute("booking_attempts", rid).await.unwrap();
    assert_eq!(
        h.svc
            .read_record("booking_attempts", rid, "")
            .await
            .unwrap()
            .status,
        "succeeded"
    );
    assert_eq!(h.fake.0.lock().unwrap().books, 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_device_credentials_and_notification_arrays() {
    let h = Harness::new().await;
    let auth = h.login("review-device").await;
    let token = s(&auth, "access_token");
    let(status,v,_)=h.call("POST","/api/v1/devices",json!({"installation_id":"bad-none","platform":"android","push_provider":"none","push_token":"secret"}),token,None,Some("bad-none")).await;
    assert_eq!(status, 400, "{v}");
    let(status,device,_)=h.call("POST","/api/v1/devices",json!({"installation_id":"fcm-device","platform":"android","push_provider":"fcm","push_token":"secret"}),token,None,Some("valid-fcm")).await;
    assert_eq!(status, 201, "{device}");
    assert_eq!(device["data"]["push_configured"], true);
    let did = s(&device["data"], "id");
    let path = format!("/api/v1/devices/{did}");
    let (status, v, _) = h
        .call(
            "PATCH",
            &path,
            json!({"enabled":false,"push_token":""}),
            token,
            None,
            None,
        )
        .await;
    assert_eq!(status, 200, "{v}");
    assert_eq!(v["data"]["enabled"], false);
    assert_eq!(v["data"]["push_configured"], false);
    let (status, v, _) = h
        .call(
            "PATCH",
            &path,
            json!({"push_provider":"none"}),
            token,
            None,
            Some("disable-fcm"),
        )
        .await;
    assert_eq!(status, 200, "{v}");
    let device_id = did.to_owned();
    let count = h
        .svc
        .db
        .readers
        .run(move |c| {
            Ok(c.query_row(
                "SELECT count(*) FROM device_credentials WHERE device_id=?",
                [device_id],
                |r| r.get::<_, i64>(0),
            )?)
        })
        .await
        .unwrap();
    assert_eq!(count, 0);
    let (status, v, _) = h
        .call(
            "PUT",
            "/api/v1/me/notification-preferences",
            json!({"event_types":null,"timezone":"Asia/Shanghai"}),
            token,
            Some(1),
            Some("null-events"),
        )
        .await;
    assert_eq!(status, 400, "{v}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_now_time_slots_keep_school_now_value() {
    let h = Harness::new().await;
    let auth = h.login("review-now").await;
    h.fake.0.lock().unwrap().now_slots = true;
    let date = chrono::Utc::now()
        .with_timezone(&chrono_tz::Asia::Shanghai)
        .format("%Y-%m-%d")
        .to_string();
    let path = format!(
        "/api/v1/provider-accounts/{}/library/seats/seat-64/time-slots?date={date}&start_time=now",
        s(&auth["provider_account"], "id")
    );
    let (status, v, _) = h
        .call(
            "GET",
            &path,
            json!({}),
            s(&auth, "access_token"),
            None,
            None,
        )
        .await;
    assert_eq!(status, 200, "{v}");
    assert_eq!(v["data"]["start_options"][0]["value"], "now");
    assert_eq!(v["data"]["end_options"][0]["value"], "24:00");
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_session_check_keeps_auto_login_available() {
    let h = Harness::new().await;
    let auth = h.login("review-auto").await;
    let path = format!(
        "/api/v1/provider-accounts/{}/session/check",
        s(&auth["provider_account"], "id")
    );
    let (status, v, _) = h
        .call(
            "POST",
            &path,
            json!({}),
            s(&auth, "access_token"),
            None,
            None,
        )
        .await;
    assert_eq!(status, 200, "{v}");
    assert_eq!(v["data"]["auto_login_available"], true);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_account_and_credentials_removal_block_active_login() {
    let h = Harness::new().await;
    let auth = h.login("review-remove").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let gate = Arc::new(SchoolGate::default());
    h.fake.0.lock().unwrap().login_gate = Some(gate.clone());
    let path = format!("/api/v1/provider-accounts/{account}/session/refresh");
    let refresh = h.call(
        "POST",
        &path,
        json!({"verification":{"mode":"auto"}}),
        token,
        None,
        Some("remove-active-login"),
    );
    let remove = async {
        tokio::time::timeout(Duration::from_secs(5), gate.entered.notified())
            .await
            .unwrap();
        let path = format!("/api/v1/provider-accounts/{account}");
        let (status, v, _) = h
            .call(
                "DELETE",
                &path,
                json!({}),
                token,
                None,
                Some("remove-account"),
            )
            .await;
        assert_eq!(status, 409, "{v}");
        assert_eq!(v["error"]["code"], "ACCOUNT_BUSY");
        let path = format!("/api/v1/provider-accounts/{account}/credentials");
        let (status, v, _) = h
            .call(
                "PATCH",
                &path,
                json!({"remember_credential":false}),
                token,
                Some(1),
                Some("remove-credential"),
            )
            .await;
        assert_eq!(status, 409, "{v}");
        assert_eq!(v["error"]["code"], "ACCOUNT_BUSY");
        gate.resume.notify_one();
    };
    let ((status, v, _), ()) = tokio::join!(refresh, remove);
    assert_eq!(status, 200, "{v}");
    let a = h.svc.account("", account, false).await.unwrap();
    assert!(!a.deleted && a.stored);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_removing_credentials_invalidates_old_booking_plan() {
    let h = Harness::new().await;
    let auth = h.login("review-clear").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let (status, plan, _) = h
        .call(
            "POST",
            "/api/v1/booking-plans",
            arrangement(account),
            token,
            None,
            None,
        )
        .await;
    assert_eq!(status, 201, "{plan}");
    let path = format!("/api/v1/provider-accounts/{account}/credentials");
    let (status, v, _) = h
        .call(
            "PATCH",
            &path,
            json!({"remember_credential":false}),
            token,
            Some(1),
            Some("clear-credential"),
        )
        .await;
    assert_eq!(status, 200, "{v}");
    let (status, v, _) = h
        .call(
            "POST",
            "/api/v1/booking-attempts",
            json!({"plan_id":plan["data"]["id"],"plan_revision":1,"verification_mode":"manual"}),
            token,
            None,
            Some("cleared-plan"),
        )
        .await;
    assert_eq!(status, 410, "{v}");
    assert_eq!(
        h.svc.account("", account, false).await.unwrap().generation,
        2
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_disabling_schedule_preserves_explicit_false() {
    let h = Harness::new().await;
    let auth = h.login("review-disable").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let template = json!({"start_mode":"fixed","start_time":"08:00","duration_minutes":180,"targets":[{"building_id":"2","room_id":"29","seat_names":[]}],"fallback":{"min_duration_minutes":60,"allow_shorter":false,"allow_later_start":false}});
    let(status,created,_)=h.call("POST","/api/v1/schedules",json!({"provider_account_id":account,"timezone":"Asia/Shanghai","weekdays":[1,2,3,4,5,6,7],"timing_mode":"school_opening","arrangement":template,"window_seconds":300,"retry_policy":{}}),token,None,Some("disable-schedule-create")).await;
    assert_eq!(status, 201, "{created}");
    let path = format!("/api/v1/schedules/{}", s(&created["data"], "id"));
    let (status, disabled, _) = h
        .call(
            "PATCH",
            &path,
            json!({"enabled":false}),
            token,
            Some(1),
            None,
        )
        .await;
    assert_eq!(status, 200, "{disabled}");
    assert_eq!(disabled["data"]["enabled"], false);
    assert!(disabled["data"]["next_run_at"].is_null());
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_unscoped_availability_omits_empty_optional_filters() {
    let h = Harness::new().await;
    let auth = h.login("review-unscoped").await;
    let date = chrono::Utc::now()
        .with_timezone(&chrono_tz::Asia::Shanghai)
        .date_naive()
        + chrono::Duration::days(1);
    let path = format!(
        "/api/v1/provider-accounts/{}/library/availability?date={}&start_time=08:00&duration_minutes=180",
        s(&auth["provider_account"], "id"),
        date.format("%Y-%m-%d")
    );
    let (status, v, _) = h
        .call(
            "GET",
            &path,
            json!({}),
            s(&auth, "access_token"),
            None,
            None,
        )
        .await;
    assert_eq!(status, 200, "{v}");
    assert_eq!(v["data"]["items"].as_array().unwrap().len(), 2);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_all_reservation_actions_reconcile_school_state() {
    let h = Harness::new().await;
    let auth = h.login("review-actions").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    for round in 0..2 {
        let (status, plan, _) = h
            .call(
                "POST",
                "/api/v1/booking-plans",
                arrangement(account),
                token,
                None,
                None,
            )
            .await;
        assert_eq!(status, 201, "{plan}");
        let (status, attempt, _) = h
            .call(
                "POST",
                "/api/v1/booking-attempts",
                json!({"plan_id":plan["data"]["id"],"plan_revision":1,"verification_mode":"auto"}),
                token,
                None,
                Some(&format!("actions-book-{round}")),
            )
            .await;
        assert_eq!(status, 202, "{attempt}");
        let rid = s(&attempt["data"], "id");
        h.svc.execute("booking_attempts", rid).await.unwrap();
        let booked = h
            .svc
            .read_record("booking_attempts", rid, "")
            .await
            .unwrap();
        let reservation = s(&booked.data, "reservation_id");
        let actions = if round == 0 {
            vec![
                ("check-in", "in_use"),
                ("leave", "away"),
                ("return", "in_use"),
                ("stop", "completed"),
            ]
        } else {
            vec![("cancel", "cancelled")]
        };
        for (action, expected) in actions {
            let path = format!("/api/v1/reservations/{reservation}/actions/{action}");
            let (status, op, _) = h
                .call(
                    "POST",
                    &path,
                    json!({}),
                    token,
                    None,
                    Some(&format!("actions-{round}-{action}")),
                )
                .await;
            assert_eq!(status, 202, "{op}");
            let oid = s(&op["data"], "id");
            h.svc.execute("reservation_operations", oid).await.unwrap();
            assert_eq!(
                h.svc
                    .read_record("reservation_operations", oid, "")
                    .await
                    .unwrap()
                    .status,
                "succeeded"
            );
            assert_eq!(
                h.svc
                    .read_record("reservations", reservation, "")
                    .await
                    .unwrap()
                    .status,
                expected
            );
        }
    }
    let f = h.fake.0.lock().unwrap();
    assert_eq!(f.books, 2);
    assert_eq!(f.actions, 5);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn review_backup_requires_existing_migrated_database() {
    use std::process::Command;
    let h = Harness::new().await;
    h.login("review-backup").await;
    let snapshot = h._dir.path().join("snapshot.db");
    let output = Command::new(env!("CARGO_BIN_EXE_libseat-server"))
        .args(["backup", "--output", snapshot.to_str().unwrap()])
        .env("DATABASE_PATH", &h.svc.config.database)
        .env("MASTER_KEY", STANDARD.encode([1; 32]))
        .env("IDEMPOTENCY_HMAC_KEY", STANDARD.encode([2; 32]))
        .env("OPS_TOKEN", "test-operations-token-1234567890123456789")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let c = rusqlite::Connection::open(&snapshot).unwrap();
    assert_eq!(
        c.query_row("SELECT count(*) FROM users", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        1
    );
    let missing = h._dir.path().join("missing.db");
    let rejected = h._dir.path().join("rejected.db");
    let output = Command::new(env!("CARGO_BIN_EXE_libseat-server"))
        .args(["backup", "--output", rejected.to_str().unwrap()])
        .env("DATABASE_PATH", &missing)
        .env("MASTER_KEY", STANDARD.encode([1; 32]))
        .env("IDEMPOTENCY_HMAC_KEY", STANDARD.encode([2; 32]))
        .env("OPS_TOKEN", "test-operations-token-1234567890123456789")
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(!missing.exists());
    assert!(!rejected.exists());
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn captcha_form_sends_one_content_type_header() {
    let h = Harness::new().await;
    let auth = h.login("student-header").await;
    let a = h
        .svc
        .account("", s(&auth["provider_account"], "id"), false)
        .await
        .unwrap();
    let session = h.svc.session(&a).await.unwrap();
    h.svc.provider.booking_captcha(&session).await.unwrap();
    assert_eq!(h.fake.0.lock().unwrap().captcha_calls, 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn captcha_network_failure_persists_retry_and_recovers_without_duplicate_booking() {
    let h = Harness::new().await;
    let auth = h.login("student-retry").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let mut a = arrangement(account);
    a.as_object_mut().unwrap().remove("provider_account_id");
    a.as_object_mut().unwrap().remove("timezone");
    let body = json!({"kind":"reservation","provider_account_id":account,"run_at":timestamp(now()+1000),"deadline_at":timestamp(now()+240000),"timezone":"Asia/Shanghai","arrangement":a,"retry_policy":{}});
    let (status, v, _) = h
        .call(
            "POST",
            "/api/v1/tasks",
            body,
            token,
            None,
            Some("captcha-retry-task"),
        )
        .await;
    assert_eq!(status, 201, "{v}");
    let tid = s(&v["data"], "id");
    h.fake.0.lock().unwrap().captcha_failures = 1;
    h.svc.execute("tasks", tid).await.unwrap();
    let failed = h.svc.read_record("tasks", tid, "").await.unwrap();
    assert_eq!(failed.status, "retry_wait", "{}", failed.data);
    assert_eq!(failed.data["last_error"]["code"], "PROVIDER_UNAVAILABLE");
    assert!(failed.next.is_some());
    assert_eq!(h.fake.0.lock().unwrap().books, 0);
    h.svc.execute("tasks", tid).await.unwrap();
    let done = h.svc.read_record("tasks", tid, "").await.unwrap();
    assert_eq!(done.status, "succeeded", "{}", done.data);
    let f = h.fake.0.lock().unwrap();
    assert_eq!(f.books, 1);
    assert_eq!(f.captcha_calls, 2);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn native_booking_reconciles_lost_response_and_never_resubmits() {
    let h = Harness::new().await;
    let auth = h.login("student1").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let (status, v, _) = h
        .call(
            "POST",
            "/api/v1/booking-plans",
            arrangement(account),
            token,
            None,
            None,
        )
        .await;
    assert_eq!(status, 201, "{v}");
    let plan = v["data"].clone();
    let body = json!({"plan_id":plan["id"],"plan_revision":1,"verification_mode":"auto"});
    let (status, v, _) = h
        .call(
            "POST",
            "/api/v1/booking-attempts",
            body.clone(),
            token,
            None,
            Some("book1"),
        )
        .await;
    assert_eq!(status, 202, "{v}");
    let rid = s(&v["data"], "id").to_owned();
    h.fake.0.lock().unwrap().drop_book = true;
    h.svc.execute("booking_attempts", &rid).await.unwrap();
    let r = h
        .svc
        .read_record("booking_attempts", &rid, "")
        .await
        .unwrap();
    assert_eq!(r.status, "succeeded", "{}", r.data);
    assert_eq!(h.fake.0.lock().unwrap().books, 1);
    let (_, replay, headers) = h
        .call(
            "POST",
            "/api/v1/booking-attempts",
            body,
            token,
            None,
            Some("book1"),
        )
        .await;
    assert_eq!(headers["idempotency-replayed"], "true");
    assert_eq!(replay["data"]["status"], "succeeded");
    assert_eq!(h.fake.0.lock().unwrap().books, 1);
    let res = s(&r.data, "reservation_id");
    let (status, op, _) = h
        .call(
            "POST",
            &format!("/api/v1/reservations/{res}/actions/check-in"),
            json!({}),
            token,
            None,
            Some("check1"),
        )
        .await;
    assert_eq!(status, 202, "{op}");
    let op = s(&op["data"], "id");
    h.svc.execute("reservation_operations", op).await.unwrap();
    assert_eq!(
        h.svc
            .read_record("reservation_operations", op, "")
            .await
            .unwrap()
            .status,
        "succeeded"
    );
    assert_eq!(h.fake.0.lock().unwrap().actions, 1);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_commands_schedules_and_session_rotation_are_native() {
    let h = Harness::new().await;
    let auth = h.login("student2").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let body = json!({"kind":"reservation","provider_account_id":account,"run_at":timestamp(now()+1000),"deadline_at":timestamp(now()+240000),"timezone":"Asia/Shanghai","arrangement":({let mut a=arrangement(account);a.as_object_mut().unwrap().remove("provider_account_id");a.as_object_mut().unwrap().remove("timezone");a}),"retry_policy":{}});
    let (status, v, _) = h
        .call("POST", "/api/v1/tasks", body, token, None, Some("task1"))
        .await;
    assert_eq!(status, 201, "{v}");
    let tid = s(&v["data"], "id");
    let (_, paused, _) = h
        .call(
            "POST",
            &format!("/api/v1/tasks/{tid}/pause"),
            json!({}),
            token,
            Some(1),
            None,
        )
        .await;
    assert_eq!(paused["data"]["status"], "paused", "{paused}");
    let (_, resumed, _) = h
        .call(
            "POST",
            &format!("/api/v1/tasks/{tid}/resume"),
            json!({}),
            token,
            Some(2),
            None,
        )
        .await;
    assert_eq!(resumed["data"]["status"], "scheduled", "{resumed}");
    h.svc.execute("tasks", tid).await.unwrap();
    assert_eq!(
        h.svc.read_record("tasks", tid, "").await.unwrap().status,
        "succeeded"
    );
    let template = json!({"start_mode":"fixed","start_time":"08:00","duration_minutes":180,"targets":[{"building_id":"2","room_id":"29","seat_names":[]}],"fallback":{"min_duration_minutes":60,"allow_shorter":false,"allow_later_start":false}});
    let(status,schedule,_)=h.call("POST","/api/v1/schedules",json!({"provider_account_id":account,"timezone":"Asia/Shanghai","weekdays":[1,2,3,4,5,6,7],"timing_mode":"school_opening","arrangement":template,"retry_policy":{},"window_seconds":300}),token,None,Some("schedule1")).await;
    assert_eq!(status, 201, "{schedule}");
    assert_eq!(schedule["data"]["times"], json!([]));
    assert_eq!(schedule["data"]["window_seconds"], 600);
    let (_, rotated, _) = h
        .call(
            "POST",
            "/api/v1/auth/refresh",
            json!({"refresh_token":auth["refresh_token"]}),
            "",
            None,
            None,
        )
        .await;
    assert_eq!(rotated["ok"], true, "{rotated}");
    let (status, reused, _) = h
        .call(
            "POST",
            "/api/v1/auth/refresh",
            json!({"refresh_token":auth["refresh_token"]}),
            "",
            None,
            None,
        )
        .await;
    assert_eq!(status, 401);
    assert_eq!(reused["error"]["code"], "REFRESH_TOKEN_REUSED");
    let (status, _, _) = h
        .call(
            "GET",
            "/api/v1/me",
            json!({}),
            s(&rotated["data"], "access_token"),
            None,
            None,
        )
        .await;
    assert_eq!(status, 401);
}
#[test]
fn strict_contract_and_dst_jitter_are_compatible() {
    assert_eq!(contract::catalogue().routes.len(), 87);
    assert!(contract::parse(br#"{"x":1,"x":2}"#).is_err());
    let v = json!({"id":"sch_fixed","timezone":"America/New_York","weekdays":[7],"timing_mode":"clock","times":["02:30"]});
    let after = chrono::DateTime::parse_from_rfc3339("2026-03-08T00:00:00Z")
        .unwrap()
        .timestamp_millis();
    let (next, skipped) = libseat_server::domain::next_occurrence(&v, after).unwrap();
    assert_eq!(next.date, "2026-03-15");
    assert!(!skipped.is_empty());
    let v = json!({"id":"sch_stable","timezone":"Asia/Shanghai","weekdays":[1,2,3,4,5,6,7],"timing_mode":"school_opening","times":[],"arrangement":{"start_time":"07:00"}});
    let a = libseat_server::domain::next_occurrence(&v, now())
        .unwrap()
        .0;
    let b = libseat_server::domain::next_occurrence(&v, now())
        .unwrap()
        .0;
    assert_eq!(a.at, b.at);
    assert!(a.clock.as_str() >= "06:35:00" && a.clock.as_str() < "06:45:00");
}
#[test]
fn explicit_targets_keep_priority_before_same_room_fallback() {
    let targets = vec![
        json!({"building_id":"2","room_id":"29","seat_names":["58","68"]}),
        json!({"building_id":"2","room_id":"30","seat_names":["180"]}),
    ];
    assert_eq!(
        libseat_server::domain::expand_targets(&targets),
        vec![
            json!({"building_id":"2","room_id":"29","seat_names":["58","68"]}),
            json!({"building_id":"2","room_id":"30","seat_names":["180"]}),
            json!({"building_id":"2","room_id":"29","seat_names":[]}),
            json!({"building_id":"2","room_id":"30","seat_names":[]}),
        ]
    );
    let explicit_fallback = vec![
        json!({"building_id":"2","room_id":"29","seat_names":["58"]}),
        json!({"building_id":"2","room_id":"29","seat_names":[]}),
        json!({"building_id":"2","room_id":"30","seat_names":[]}),
    ];
    assert_eq!(
        libseat_server::domain::expand_targets(&explicit_fallback),
        explicit_fallback
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn booking_plan_falls_back_to_any_seat_in_same_room() {
    let h = Harness::new().await;
    let auth = h.login("fallback-plan").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let mut a = arrangement(account);
    a["targets"] = json!([{
        "building_id":"2",
        "room_id":"29",
        "seat_names":["99"]
    }]);
    let (status, plan, _) = h
        .call("POST", "/api/v1/booking-plans", a, token, None, None)
        .await;
    assert_eq!(status, 201, "{plan}");
    assert_eq!(plan["data"]["actual"]["seat_name"], "64", "{plan}");
    assert_eq!(
        plan["data"]["arrangement_snapshot"]["targets"][0]["seat_names"],
        json!(["99"])
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opening_confirmation_releases_waiting_schedules_only_for_today() {
    let h = Harness::new().await;
    let auth = h.login("release-test").await;
    let user = s(&auth["user"], "id").to_owned();
    let at = now();
    let svc = h.svc.clone();
    h.svc
        .db
        .write(move |c| {
            let insert = |id: &str,
                          status: &str,
                          timing_mode: &str,
                          next_at: i64|
             -> Result<(), libseat_server::error::ApiError> {
                let mut r = libseat_server::store::Record::new(
                    "schedules",
                    &user,
                    None,
                    status,
                    json!({
                        "id": id,
                        "timing_mode": timing_mode,
                        "enabled": status == "enabled",
                        "deleted": false,
                        "next_run_at": timestamp(next_at)
                    }),
                );
                r.next = Some(next_at);
                r.insert(c)
            };
            insert("sch_done", "enabled", "school_opening", at)?;
            insert("sch_wait", "enabled", "school_opening", at + 5000)?;
            insert("sch_disabled", "disabled", "school_opening", at + 5000)?;
            insert("sch_tomorrow", "enabled", "school_opening", at + 86400000)?;
            insert("sch_clock", "enabled", "clock", at + 5000)?;
            svc.release_school_opening_schedules(c, Some("sch_done"))?;
            Ok(())
        })
        .await
        .unwrap();
    let wait = h
        .svc
        .read_record("schedules", "sch_wait", "")
        .await
        .unwrap();
    assert!(wait.next.unwrap() <= now());
    for id in ["sch_disabled", "sch_tomorrow", "sch_clock"] {
        let r = h.svc.read_record("schedules", id, "").await.unwrap();
        assert!(r.next.unwrap() > now(), "{id} should not be released");
    }
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn manual_challenges_library_devices_and_events() {
    let h = Harness::new().await;
    let (status, ch, _) = h
        .call(
            "POST",
            "/api/v1/auth/challenges",
            json!({"provider_id":"lnu","school_username":"manual"}),
            "",
            None,
            None,
        )
        .await;
    assert_eq!(status, 201, "{ch}");
    let ch = &ch["data"];
    let auth=h.call("POST","/api/v1/auth/login",json!({"provider_id":"lnu","school_username":"manual","password":"pw","remember_credential":true,"device":{"installation_id":"manual","platform":"android"},"verification":{"mode":"manual","challenge_id":ch["id"],"challenge_version":1,"challenge_ticket":ch["challenge_ticket"],"answer":"abcd"}}),"",None,None).await.1["data"].clone();
    assert!(auth["access_token"].is_string(), "{auth}");
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    for path in [
        "/api/v1/me".into(),
        "/api/v1/me/preferences".into(),
        "/api/v1/me/notification-preferences".into(),
        "/api/v1/auth/sessions".into(),
        "/api/v1/provider-accounts".into(),
        format!("/api/v1/provider-accounts/{account}"),
        format!("/api/v1/provider-accounts/{account}/library/settings"),
        format!("/api/v1/provider-accounts/{account}/library/filters"),
        format!("/api/v1/provider-accounts/{account}/library/buildings"),
        format!("/api/v1/provider-accounts/{account}/library/buildings/2/floors"),
        format!("/api/v1/provider-accounts/{account}/library/rooms"),
        format!("/api/v1/provider-accounts/{account}/library/rooms/29"),
        format!("/api/v1/provider-accounts/{account}/library/rooms/29/layout"),
        "/api/v1/event-log".into(),
        "/api/v1/tasks".into(),
        "/api/v1/schedules".into(),
        "/api/v1/booking-attempts".into(),
        "/api/v1/reservation-operations".into(),
        "/api/v1/devices".into(),
        "/api/v1/notifications".into(),
    ] {
        let (status, v, _) = h.call("GET", &path, json!({}), token, None, None).await;
        assert_eq!(status, 200, "{path}: {v}");
    }
    let (status, v, _) = h
        .call(
            "PATCH",
            "/api/v1/me",
            json!({"display_name":"Updated"}),
            token,
            Some(1),
            None,
        )
        .await;
    assert_eq!(status, 200, "{v}");
    let (_, plan, _) = h
        .call(
            "POST",
            "/api/v1/booking-plans",
            arrangement(account),
            token,
            None,
            None,
        )
        .await;
    let (status, attempt, _) = h
        .call(
            "POST",
            "/api/v1/booking-attempts",
            json!({"plan_id":plan["data"]["id"],"plan_revision":1,"verification_mode":"manual"}),
            token,
            None,
            Some("manualbook"),
        )
        .await;
    assert_eq!(status, 202, "{attempt}");
    let rid = s(&attempt["data"], "id");
    h.svc.execute("booking_attempts", rid).await.unwrap();
    let (status, ch, _) = h
        .call(
            "GET",
            &format!("/api/v1/booking-attempts/{rid}/challenge"),
            json!({}),
            token,
            None,
            None,
        )
        .await;
    assert_eq!(status, 200, "{ch}");
    let (status, ch, _) = h
        .call(
            "POST",
            &format!("/api/v1/booking-attempts/{rid}/challenge/refresh"),
            json!({"challenge_version":1}),
            token,
            None,
            None,
        )
        .await;
    assert_eq!(status, 200, "{ch}");
    let(status,v,_)=h.call("POST",&format!("/api/v1/booking-attempts/{rid}/challenge/answer"),json!({"challenge_id":ch["data"]["id"],"challenge_version":ch["data"]["version"],"clicks":[{"x":10,"y":10}]}),token,None,Some("answer1")).await;
    assert_eq!(status, 202, "{v}");
    h.svc.execute("booking_attempts", rid).await.unwrap();
    assert_eq!(
        h.svc
            .read_record("booking_attempts", rid, "")
            .await
            .unwrap()
            .status,
        "succeeded"
    );
    h.svc.maintain().await.unwrap();
    let (_, notifications, _) = h
        .call("GET", "/api/v1/notifications", json!({}), token, None, None)
        .await;
    assert!(
        !notifications["data"]["items"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    let id = s(&notifications["data"]["items"][0], "id");
    let (status, read, _) = h
        .call(
            "POST",
            &format!("/api/v1/notifications/{id}/read"),
            json!({}),
            token,
            None,
            None,
        )
        .await;
    assert_eq!(status, 200, "{read}");
    assert_eq!(read["data"]["read"], true);
    let (status, dev, _) = h
        .call(
            "POST",
            "/api/v1/devices",
            json!({"installation_id":"device1","platform":"android","push_provider":"none"}),
            token,
            None,
            Some("device1"),
        )
        .await;
    assert_eq!(status, 201, "{dev}");
    let (status, deleted, _) = h
        .call(
            "DELETE",
            &format!("/api/v1/devices/{}", s(&dev["data"], "id")),
            json!({}),
            token,
            None,
            None,
        )
        .await;
    assert_eq!(status, 200, "{deleted}");
    let stream = h
        .client
        .get(format!("{}/api/v1/events", h.origin))
        .bearer_auth(token)
        .send()
        .await
        .unwrap();
    assert_eq!(stream.status(), 200);
    drop(stream);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn fencing_rejects_stale_owner_and_unknown_results_protect_account() {
    let h = Harness::new().await;
    let auth = h.login("fence").await;
    let user = s(&auth["user"], "id").to_owned();
    let account = s(&auth["provider_account"], "id").to_owned();
    let a = account.clone();
    let u = user.clone();
    h.svc
        .db
        .write(move |c| {
            let mut r = libseat_server::store::Record::new(
                "reservation_operations",
                &u,
                Some(a.clone()),
                "queued",
                json!({"id":"op1","status":"queued"}),
            );
            r.parent = None;
            r.insert(c)?;
            Ok(())
        })
        .await
        .unwrap_err();
    let a = account.clone();
    let u = user.clone();
    h.svc
        .db
        .write(move |c| {
            let mut r = libseat_server::store::Record::new(
                "booking_plans",
                &u,
                Some(a.clone()),
                "active",
                json!({"id":"p1"}),
            );
            r.insert(c)?;
            let mut r = libseat_server::store::Record::new(
                "booking_attempts",
                &u,
                Some(a.clone()),
                "queued",
                json!({"id":"b1","status":"queued"}),
            );
            r.parent = Some("p1".into());
            r.insert(c)?;
            Ok(())
        })
        .await
        .unwrap();
    let first = h
        .svc
        .db
        .write(|c| libseat_server::store::Lease::claim(c, "booking_attempts", "b1", "first", 1000))
        .await
        .unwrap();
    let a = account.clone();
    h.svc
        .db
        .write(move |c| {
            c.execute(
                "UPDATE booking_attempts SET lease_until=0 WHERE id='b1'",
                [],
            )?;
            c.execute(
                "UPDATE account_execution_leases SET lease_until=0 WHERE account_id=?",
                [a],
            )?;
            Ok(())
        })
        .await
        .unwrap();
    let second = h
        .svc
        .db
        .write(|c| libseat_server::store::Lease::claim(c, "booking_attempts", "b1", "second", 1000))
        .await
        .unwrap();
    assert!(second.fence > first.fence);
    let stale = first.clone();
    assert_eq!(
        h.svc
            .db
            .write(move |c| stale.check(c))
            .await
            .unwrap_err()
            .code,
        "LEASE_LOST"
    );
    assert!(h.svc.db.write(move |c| first.yield_lease(c)).await.is_err());
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn all_protected_routes_are_registered_and_require_authentication() {
    let h = Harness::new().await;
    for route in &contract::catalogue().routes {
        if !matches!(route.auth.as_str(), "app" | "event") {
            continue;
        }
        let mut path = route.path.clone();
        while let Some(start) = path.find('{') {
            let end = path[start..].find('}').unwrap() + start;
            path.replace_range(start..=end, "id1");
        }
        let mut query = vec![];
        for q in &route.query {
            if !q.required {
                continue;
            }
            let value = match q.name.as_str() {
                "date" => "2030-01-01",
                "start_time" => "08:00",
                "end_time" => "11:00",
                "duration_minutes" => "180",
                _ => "id1",
            };
            query.push((q.name.as_str(), value));
        }
        if !query.is_empty() {
            path.push('?');
            path.push_str(
                &url::form_urlencoded::Serializer::new(String::new())
                    .extend_pairs(query)
                    .finish(),
            );
        }
        let (status, data, _) = h
            .call(&route.method, &path, json!({}), "", None, None)
            .await;
        assert_eq!(status, 401, "{} {}: {data}", route.method, path);
    }
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn worker_executes_two_accounts_and_shuts_down_cleanly() {
    let h = Harness::new().await;
    let mut ids = vec![];
    for name in ["parallel1", "parallel2"] {
        let auth = h.login(name).await;
        let account = s(&auth["provider_account"], "id");
        let mut a = arrangement(account);
        a.as_object_mut().unwrap().remove("provider_account_id");
        a.as_object_mut().unwrap().remove("timezone");
        let(status,v,_)=h.call("POST","/api/v1/tasks",json!({"kind":"reservation","provider_account_id":account,"timezone":"Asia/Shanghai","run_at":timestamp(now()+100),"deadline_at":timestamp(now()+240000),"arrangement":a,"retry_policy":{}}),s(&auth,"access_token"),None,Some(name)).await;
        assert_eq!(status, 201, "{v}");
        ids.push(s(&v["data"], "id").to_owned());
    }
    let (tx, rx) = tokio::sync::watch::channel(false);
    let svc = h.svc.clone();
    let worker = tokio::spawn(async move {
        svc.worker(rx).await;
    });
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let mut done = true;
            for id in &ids {
                done &= h.svc.read_record("tasks", id, "").await.unwrap().status == "succeeded";
            }
            if done {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    tx.send(true).unwrap();
    tokio::time::timeout(Duration::from_secs(2), worker)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(h.fake.0.lock().unwrap().books, 2);
    assert!(!h.svc.ready.load(Ordering::Acquire));
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn restart_recovers_persisted_submission_without_another_school_write() {
    let h = Harness::new().await;
    let auth = h.login("restart").await;
    let token = s(&auth, "access_token");
    let account = s(&auth["provider_account"], "id");
    let (_, plan, _) = h
        .call(
            "POST",
            "/api/v1/booking-plans",
            arrangement(account),
            token,
            None,
            None,
        )
        .await;
    let (_, attempt, _) = h
        .call(
            "POST",
            "/api/v1/booking-attempts",
            json!({"plan_id":plan["data"]["id"],"plan_revision":1,"verification_mode":"auto"}),
            token,
            None,
            Some("restart1"),
        )
        .await;
    let rid = s(&attempt["data"], "id");
    {
        let mut f = h.fake.0.lock().unwrap();
        f.drop_book = true;
        f.hide_records = true;
    }
    h.svc.execute("booking_attempts", rid).await.unwrap();
    assert_eq!(
        h.svc
            .read_record("booking_attempts", rid, "")
            .await
            .unwrap()
            .status,
        "reconciling"
    );
    h.fake.0.lock().unwrap().hide_records = false;
    let restarted = Service::new(h.svc.config.as_ref().clone()).unwrap();
    restarted.execute("booking_attempts", rid).await.unwrap();
    assert_eq!(
        restarted
            .read_record("booking_attempts", rid, "")
            .await
            .unwrap()
            .status,
        "succeeded"
    );
    assert_eq!(h.fake.0.lock().unwrap().books, 1);
}
