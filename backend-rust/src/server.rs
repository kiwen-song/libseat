use libseat_server::{api::State, runtime_config::Config, service::Service};
use tracing_subscriber::EnvFilter;
fn main() {
    tracing_subscriber::fmt()
        .json()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .init();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(
            std::thread::available_parallelism()
                .map(|n| n.get())
                .unwrap_or(2)
                .clamp(1, 8),
        )
        .enable_all()
        .build()
        .expect("runtime initialization");
    if let Err(e) = runtime.block_on(run()) {
        eprintln!("{e}");
        std::process::exit(1)
    }
}
async fn run() -> Result<(), String> {
    let command = std::env::args().nth(1).unwrap_or_else(|| "serve".into());
    if command == "keygen" {
        use base64::Engine;
        use rand::RngCore;
        let mut key = [0; 32];
        rand::rngs::OsRng.fill_bytes(&mut key);
        println!(
            "MASTER_KEY_ID=v1\nMASTER_KEY={}",
            base64::engine::general_purpose::STANDARD.encode(key)
        );
        rand::rngs::OsRng.fill_bytes(&mut key);
        println!(
            "IDEMPOTENCY_HMAC_KEY={}\nOPS_TOKEN={}\nOCR_INTERNAL_TOKEN={}",
            base64::engine::general_purpose::STANDARD.encode(key),
            libseat_server::crypto::token(),
            libseat_server::crypto::token()
        );
        return Ok(());
    }
    if command == "healthcheck" {
        let addr = std::env::var("HTTP_ADDR").unwrap_or_else(|_| "127.0.0.1:7790".into());
        let response = reqwest::Client::builder()
            .no_proxy()
            .build()
            .map_err(|_| "healthcheck client failed")?
            .get(format!("http://{addr}/health/live"))
            .timeout(std::time::Duration::from_secs(2))
            .send()
            .await
            .map_err(|_| "healthcheck failed")?;

        if !response.status().is_success() {
            return Err("healthcheck failed".into());
        }
        return Ok(());
    }
    let config = Config::load()?;

    if command == "probe" {
        let c = rusqlite::Connection::open_with_flags(
            &config.database,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .map_err(|_| "probe database unavailable")?;
        let cipher = libseat_server::crypto::Cipher::new(config.keys.clone())
            .map_err(|_| "probe cipher failed")?;
        let provider = libseat_server::provider::Provider::new(config.clone())
            .map_err(|_| "probe client failed")?;
        let rows = c.prepare("SELECT a.user_id,a.id,a.provider_id,a.school_username,a.school_user_id,a.generation,e.key_id,e.nonce,e.ciphertext FROM provider_accounts a JOIN encrypted_credentials e ON e.account_id=a.id AND e.kind='token' WHERE a.deleted=0 AND EXISTS(SELECT 1 FROM schedules s WHERE s.account_id=a.id AND json_extract(s.data,'$.enabled')=1)")
            .map_err(|_| "probe query failed")?.query_map([], |r| Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,String>(3)?,r.get::<_,String>(4)?,r.get::<_,i64>(5)?,r.get::<_,String>(6)?,r.get::<_,Vec<u8>>(7)?,r.get::<_,Vec<u8>>(8)?)))
            .map_err(|_| "probe query failed")?.collect::<Result<Vec<_>,_>>().map_err(|_| "probe rows failed")?;
        for (user, account, origin, username, user_id, generation, key, nonce, data) in rows {
            let token = cipher
                .open(
                    &key,
                    &nonce,
                    &data,
                    &libseat_server::crypto::aad(&user, &account, &origin, "token"),
                )
                .map_err(|_| "probe credential failed")?;
            let session = libseat_server::provider::Session {
                token: String::from_utf8(token).map_err(|_| "probe credential format failed")?,
                username: username.clone(),
                user_id,
                account,
                generation,
            };
            let suffix = username
                .chars()
                .rev()
                .take(2)
                .collect::<Vec<_>>()
                .into_iter()
                .rev()
                .collect::<String>();
            match provider.user(&session).await {
                Ok(_) => println!("account **{suffix}: school session confirmed"),
                Err(e) => println!("account **{suffix}: code={} kind={}", e.code, e.kind),
            }
            match provider.booking_captcha(&session).await {
                Ok(_) => println!("account **{suffix}: booking captcha confirmed"),
                Err(e) => println!(
                    "account **{suffix}: captcha code={} kind={}",
                    e.code, e.kind
                ),
            }
        }
        return Ok(());
    }

    if command == "backup" {
        let args = std::env::args().collect::<Vec<_>>();
        let output = args
            .windows(2)
            .find(|v| v[0] == "--output")
            .map(|v| v[1].clone());
        let dir = std::env::var("BACKUP_DIR").unwrap_or_else(|_| "/var/backups/libseat".into());
        let path = output.map(std::path::PathBuf::from).unwrap_or_else(|| {
            std::path::Path::new(&dir).join(format!(
                "libseat-{}.db",
                chrono::Local::now().format("%Y%m%d-%H%M%S")
            ))
        });
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).map_err(|_| "cannot create backup directory")?;
        }
        let connection = rusqlite::Connection::open_with_flags(
            &config.database,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .map_err(|_| "cannot open backup source")?;
        let migrations: i64 = connection
            .query_row("SELECT count(*) FROM schema_migrations", [], |r| r.get(0))
            .map_err(|_| "backup source is not a migrated libseat database")?;
        if migrations < 4 {
            return Err("backup source is not a migrated libseat database".into());
        }

        connection
            .execute(
                "VACUUM INTO ?",
                [path.to_str().ok_or("invalid backup path")?],
            )
            .map_err(|_| "backup failed")?;

        let checked = rusqlite::Connection::open(&path)
            .map_err(|_| "backup validation failed")?
            .query_row("PRAGMA quick_check", [], |r| r.get::<_, String>(0))
            .map_err(|_| "backup validation failed")?;

        if checked != "ok" {
            return Err("backup validation failed".into());
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))
                .map_err(|_| "backup permissions failed")?;
        }
        println!("backup created: {}", path.display());
        return Ok(());
    }
    if !matches!(
        command.as_str(),
        "serve" | "migrate" | "audit" | "retry-task"
    ) {
        return Err("usage: libseat-server [serve|migrate|backup|keygen|healthcheck|audit|probe|retry-task TASK_ID]".into());
    }
    let svc = Service::new(config).map_err(|_| "service initialization failed")?;
    if command == "retry-task" {
        let tid = std::env::args()
            .nth(2)
            .ok_or("retry-task requires a task id")?;
        let old = svc
            .read_record("tasks", &tid, "")
            .await
            .map_err(|_| "task unavailable")?;
        let input = serde_json::json!({"run_at":libseat_server::database::timestamp(libseat_server::store::now()+1000),"deadline_at":libseat_server::database::timestamp(libseat_server::store::now()+300000)});
        let cmd = libseat_server::service::Command {
            user: old.user,
            method: "POST".into(),
            path: format!("/api/v1/tasks/{tid}/retry"),
            key: format!("operator-retry:{tid}"),
            fingerprint: libseat_server::crypto::hash(&format!("operator-retry:{tid}")),
        };
        let result = libseat_server::commands::apply(
            &svc,
            cmd,
            "task_retry".into(),
            std::collections::HashMap::from([("task_id".into(), tid)]),
            -1,
            input,
            201,
        )
        .await
        .map_err(|e| format!("retry refused: {}", e.code))?;
        println!(
            "retry task created: {}",
            libseat_server::domain::s(&result, "id")
        );
        return Ok(());
    }
    if command == "audit" {
        let cipher = svc.cipher.clone();
        let count=svc.db.readers.run(move|c|{
            let rows=c.prepare("SELECT a.user_id,a.id,a.provider_id,e.kind,e.key_id,e.nonce,e.ciphertext FROM encrypted_credentials e JOIN provider_accounts a ON a.id=e.account_id")?.query_map([],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,String>(3)?,r.get::<_,String>(4)?,r.get::<_,Vec<u8>>(5)?,r.get::<_,Vec<u8>>(6)?)))?.collect::<std::result::Result<Vec<_>,_>>()?;
            for(user,account,provider,kind,key,nonce,data)in &rows {cipher.open(key,nonce,data,&libseat_server::crypto::aad(user,account,provider,kind))?;}
            Ok(rows.len())
        }).await.map_err(|_|"credential compatibility audit failed")?;
        println!("credential compatibility audit passed: {count} encrypted records");
        return Ok(());
    }

    if command == "migrate" {
        return Ok(());
    }
    svc.maintain()
        .await
        .map_err(|_| "restart maintenance failed")?;

    svc.reschedule_school_opening()
        .await
        .map_err(|_| "restart schedule refresh failed")?;

    let listener = tokio::net::TcpListener::bind(svc.config.addr)
        .await
        .map_err(|_| "cannot bind HTTP listener")?;

    let (addr, worker_svc) = (svc.config.addr, svc.clone());
    let (tx, rx) = tokio::sync::watch::channel(false);
    let worker = tokio::spawn(async move {
        worker_svc.worker(rx).await;
    });
    tracing::info!(%addr,"Rust API and task worker started");
    let tx2 = tx.clone();
    let server = axum::serve(
        listener,
        libseat_server::api::router(State::new(svc))
            .into_make_service_with_connect_info::<std::net::SocketAddr>(),
    )
    .with_graceful_shutdown(async move {
        shutdown().await;
        let _ = tx2.send(true);
    });
    let result = server.await;
    let _ = tx.send(true);
    let _ = worker.await;
    result.map_err(|_| "HTTP server failed".into())
}
async fn shutdown() {
    #[cfg(unix)]
    {
        let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            .expect("SIGTERM registration");
        tokio::select! {_=tokio::signal::ctrl_c()=>{},_=term.recv()=>{}}
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}
