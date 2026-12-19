use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ApiError {
    pub code: String,
    pub message: String,
    pub retryable: bool,
    #[serde(skip)]
    pub status: u16,
    #[serde(default, skip)]
    pub kind: String,
    #[serde(default, skip)]
    pub rejected: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<Box<serde_json::Value>>,
}
pub type Result<T> = std::result::Result<T, ApiError>;
impl ApiError {
    pub fn new(status: u16, code: &'static str, message: &'static str) -> Self {
        Self {
            status,
            code: code.into(),
            message: message.into(),
            retryable: false,
            kind: String::new(),
            rejected: false,
            details: None,
        }
    }
    pub fn invalid() -> Self {
        Self::new(400, "INVALID_ARGUMENT", "请求参数无效")
    }
    pub fn not_found() -> Self {
        Self::new(404, "RESOURCE_NOT_FOUND", "资源不存在")
    }
    pub fn expired() -> Self {
        Self::new(401, "APP_SESSION_EXPIRED", "App 会话无效或已过期")
    }
    pub fn internal() -> Self {
        Self::new(500, "INTERNAL_ERROR", "服务暂时无法处理请求")
    }
    pub fn restored(value: &serde_json::Value, private: &serde_json::Value) -> Self {
        let mut e: Self = serde_json::from_value(value.clone())
            .unwrap_or_else(|_| Self::new(422, "ATTEMPT_INTERRUPTED", "预约尝试已结束"));
        e.kind = private["last_error_kind"]
            .as_str()
            .unwrap_or(match e.code.as_str() {
                "PROVIDER_UNAVAILABLE" | "UPSTREAM_TIMEOUT" => "network",
                "SEAT_UNAVAILABLE" | "SEAT_OCCUPIED" => "occupied",
                "BOOKING_NOT_OPEN" => "not_open",
                "NO_SEATS_AVAILABLE" => "no_seats",
                "CAPTCHA_REJECTED" | "CAPTCHA_ABSTAINED" => "captcha",
                "OCR_UNAVAILABLE" => "ocr",
                "SCHOOL_AUTH_FAILED" => "auth",
                _ => "",
            })
            .into();
        e.status = private["last_error_status"]
            .as_u64()
            .filter(|s| (400..=599).contains(s))
            .unwrap_or(422) as u16;
        e
    }
}
impl From<rusqlite::Error> for ApiError {
    fn from(e: rusqlite::Error) -> Self {
        if matches!(e, rusqlite::Error::QueryReturnedNoRows) {
            Self::not_found()
        } else if matches!(&e,rusqlite::Error::SqliteFailure(f,_) if f.code==rusqlite::ErrorCode::ConstraintViolation)
        {
            Self::new(409, "TASK_STATE_CONFLICT", "资源状态或唯一约束发生冲突")
        } else {
            tracing::error!("database operation failed");
            Self::internal()
        }
    }
}
impl From<serde_json::Error> for ApiError {
    fn from(_: serde_json::Error) -> Self {
        Self::internal()
    }
}
