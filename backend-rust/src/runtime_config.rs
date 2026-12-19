use crate::crypto::decode_key;
use ipnet::IpNet;
use std::{collections::HashMap, env, net::SocketAddr, path::PathBuf, time::Duration};

#[derive(Clone)]
pub struct Config {
    pub addr: SocketAddr,
    pub database: PathBuf,
    pub timezone: String,
    pub key_id: String,
    pub keys: HashMap<String, Vec<u8>>,
    pub fingerprint_key: Vec<u8>,
    pub ops_token: String,
    pub access_ttl: Duration,
    pub refresh_ttl: Duration,
    pub provider_url: String,
    pub provider_secret: String,
    pub aes_key: String,
    pub aes_iv: String,
    pub provider_timeout: Duration,
    pub provider_interval: Duration,
    pub account_interval: Duration,
    pub ocr_url: String,
    pub ocr_token: String,
    pub ocr_timeout: Duration,
    pub ocr_required: bool,
    pub concurrency: usize,
    pub scan_interval: Duration,
    pub lease_ttl: Duration,
    pub reconcile_interval: Duration,
    pub max_window: Duration,
    pub event_retention: Duration,
    pub idem_retention: Duration,
    pub origins: Vec<String>,
    pub trusted_proxies: Vec<IpNet>,
    pub readers: usize,
}
pub fn env_value(k: &str, d: &str) -> String {
    env::var(k)
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| d.into())
}
pub fn duration(text: &str) -> std::result::Result<Duration, String> {
    let mut seconds = 0f64;
    let mut pos = 0;
    while pos < text.len() {
        let start = pos;
        while pos < text.len()
            && (text.as_bytes()[pos].is_ascii_digit() || text.as_bytes()[pos] == b'.')
        {
            pos += 1;
        }
        if pos == start {
            return Err("invalid duration".into());
        }
        let n = text[start..pos]
            .parse::<f64>()
            .map_err(|_| "invalid duration")?;

        let tail = &text[pos..];
        let (suffix, factor) = if tail.starts_with("ms") {
            ("ms", 0.001)
        } else if tail.starts_with("us") {
            ("us", 0.000001)
        } else if tail.starts_with("ns") {
            ("ns", 0.000000001)
        } else if tail.starts_with('s') {
            ("s", 1.)
        } else if tail.starts_with('m') {
            ("m", 60.)
        } else if tail.starts_with('h') {
            ("h", 3600.)
        } else {
            return Err("invalid duration unit".into());
        };
        pos += suffix.len();
        seconds += n * factor;
    }
    if !seconds.is_finite() || seconds <= 0. || seconds > 3650. * 86400. {
        return Err("invalid duration range".into());
    }
    Ok(Duration::from_secs_f64(seconds))
}
fn trusted_url(s: &str) -> std::result::Result<(), String> {
    let u = url::Url::parse(s).map_err(|_| "invalid trusted URL")?;

    if !matches!(u.scheme(), "http" | "https")
        || u.host_str().is_none()
        || !u.username().is_empty()
        || u.password().is_some()
        || u.query().is_some()
        || u.fragment().is_some()
        || u.path() != "/"
    {
        return Err("invalid trusted URL".into());
    }
    Ok(())
}
impl Config {
    pub fn load() -> std::result::Result<Self, String> {
        let d = |name: &str, default: &str| {
            duration(&env_value(name, default)).map_err(|_| format!("invalid {name}"))
        };
        let key_id = env_value("MASTER_KEY_ID", "v1");
        let master = decode_key(&env_value("MASTER_KEY", ""))?;

        let fingerprint_key = decode_key(&env_value("IDEMPOTENCY_HMAC_KEY", ""))?;

        if master == fingerprint_key {
            return Err("master and idempotency keys must differ".into());
        }
        let mut keys = HashMap::from([(key_id.clone(), master)]);
        if let Ok(text) = env::var("MASTER_PREVIOUS_KEYS") {
            let extra: HashMap<String, String> =
                serde_json::from_str(&text).map_err(|_| "invalid previous keys")?;

            for (id, key) in extra {
                if id.is_empty() || keys.contains_key(&id) {
                    return Err("invalid previous key ID".into());
                }
                keys.insert(id, decode_key(&key)?);
            }
        }
        let timezone = env_value("TZ", "Asia/Shanghai");
        timezone
            .parse::<chrono_tz::Tz>()
            .map_err(|_| "invalid TZ")?;

        let origins = env_value("CORS_ORIGINS", "")
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .collect::<Vec<_>>();
        for o in &origins {
            trusted_url(o)?;

            if o.contains('*') {
                return Err("invalid CORS origin".into());
            }
        }
        let c = Self {
            addr: env_value("HTTP_ADDR", "127.0.0.1:7790")
                .parse()
                .map_err(|_| "invalid HTTP_ADDR")?,
            database: env_value("DATABASE_PATH", "var/libseat.db").into(),
            timezone,
            key_id,
            keys,
            fingerprint_key,
            ops_token: env_value("OPS_TOKEN", ""),
            access_ttl: d("APP_ACCESS_TTL", "15m")?,
            refresh_ttl: d("APP_REFRESH_TTL", "720h")?,
            provider_url: env_value("LNU_BASE_URL", "http://libseat.lnu.edu.cn"),
            provider_secret: env_value("LNU_HMAC_SECRET", "leos3cr3t"),
            aes_key: env_value("LNU_AES_KEY", "server_date_time"),
            aes_iv: env_value("LNU_AES_IV", "client_date_time"),
            provider_timeout: d("LNU_TIMEOUT", "20s")?,
            provider_interval: d("LNU_GLOBAL_INTERVAL", "250ms")?,
            account_interval: d("LNU_ACCOUNT_INTERVAL", "250ms")?,
            ocr_url: env_value("OCR_URL", ""),
            ocr_token: env_value("OCR_INTERNAL_TOKEN", ""),
            ocr_timeout: d("OCR_TIMEOUT", "10s")?,
            ocr_required: env_value("OCR_REQUIRED_FOR_READY", "false")
                .parse()
                .map_err(|_| "invalid OCR_REQUIRED_FOR_READY")?,
            concurrency: env_value("WORKER_CONCURRENCY", "2")
                .parse()
                .map_err(|_| "invalid worker concurrency")?,
            scan_interval: d("TASK_SCAN_INTERVAL", "1s")?,
            lease_ttl: d("TASK_LEASE_TTL", "60s")?,
            reconcile_interval: d("RECONCILE_INTERVAL", "5s")?,
            max_window: d("TASK_MAX_WINDOW", "10m")?,
            event_retention: d("EVENT_RETENTION", "720h")?,
            idem_retention: d("IDEMPOTENCY_RETENTION", "720h")?,
            origins,
            trusted_proxies: env_value("TRUSTED_PROXY_CIDRS", "")
                .split(',')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| s.parse().map_err(|_| "invalid TRUSTED_PROXY_CIDRS"))
                .collect::<std::result::Result<_, _>>()?,
            readers: env_value("RUST_DB_READERS", "4")
                .parse()
                .map_err(|_| "invalid readers")?,
        };
        trusted_url(&c.provider_url)?;

        if !c.ocr_url.is_empty() {
            trusted_url(&c.ocr_url)?;

            if c.ocr_token.len() < 32 {
                return Err("OCR token too short".into());
            }
        }
        if c.ops_token.len() < 32
            || c.aes_key.len() != 16
            || c.aes_iv.len() != 16
            || c.provider_secret.is_empty()
            || !(1..=8).contains(&c.concurrency)
            || !(1..=8).contains(&c.readers)
            || c.access_ttl > Duration::from_secs(86400)
            || c.refresh_ttl < c.access_ttl
            || c.refresh_ttl > Duration::from_secs(365 * 86400)
            || c.lease_ttl < c.provider_timeout * 3
            || c.lease_ttl < c.ocr_timeout * 3
            || c.provider_interval < Duration::from_millis(50)
            || c.account_interval < Duration::from_millis(50)
            || c.max_window > Duration::from_secs(3600)
            || c.idem_retention < Duration::from_secs(86400)
            || c.ocr_required && c.ocr_url.is_empty()
        {
            return Err("invalid runtime configuration limits".into());
        }
        Ok(c)
    }
}
