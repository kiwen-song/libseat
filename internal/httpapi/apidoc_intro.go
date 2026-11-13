package httpapi

// apiIntro is the hand-written part of docs/api.md. The per-route reference
// below it is generated from Routes() and the DTO types.
const apiIntro = "# 座约 Go 服务端 API 参考\n\n" +
	"本文是 `backend-go` **已实现** 接口的完整说明，由 `go run ./cmd/apidoc` 从可执行路由表 `internal/httpapi/routes.go` 和 Go DTO 生成，" +
	"与 [`api/openapi.yaml`](../api/openapi.yaml) 同源；`TestGeneratedAPIDocumentsAreCurrent` 保证二者与代码一致。完整调用顺序见 [App 对接指南](app-integration.md)。\n\n" +
	"## 1. 通用约定\n\n" +
	"### 1.1 地址与鉴权\n\n" +
	"- App 接口前缀 `/api/v1`；运维接口 `/health/live`、`/health/ready`、`/metrics` 不带前缀。生产必须经 HTTPS 反向代理暴露（见 [operations.md](operations.md)）。\n" +
	"- **App**：`Authorization: Bearer <access_token>`。access token 默认 15 分钟（`APP_ACCESS_TTL`），refresh token 默认 30 天（`APP_REFRESH_TTL`）。token 为 256 位随机量，服务端只存哈希。学校 token、学校密码永远不会出现在任何响应中。\n" +
	"- **Challenge**：登录验证码接口使用创建挑战时一次性返回的 `challenge_ticket`，放入 `X-Challenge-Token` 头。仅知道 `challenge_id` 无法读图或刷新。\n" +
	"- **Event**：SSE 可用 Bearer，或用 `POST /api/v1/events/tickets` 换取的 60 秒一次性 `?ticket=`，二者只能用一个。\n" +
	"- **Ops**：`Authorization: Bearer <OPS_TOKEN>`，与 App 用户体系无关；`/health/live` 公开。\n" +
	"- 所有资源 ID 都是字符串（`^[A-Za-z0-9_-]{1,128}$`）。访问不属于自己的资源一律返回 404 `RESOURCE_NOT_FOUND`，客户端无法传入 `user_id`。\n" +
	"- 浏览器跨域仅允许 `CORS_ORIGINS` 列出的 Origin，其余 Origin 返回 403 `ACCESS_DENIED`；原生 App 不发送 Origin，不受影响。\n\n" +
	"### 1.2 响应信封\n\n" +
	"成功：\n\n```json\n{\"ok\": true, \"data\": {}, \"request_id\": \"req_demo\", \"server_time\": \"2026-11-06T12:00:00Z\"}\n```\n\n" +
	"失败（HTTP 状态码与 `error.code` 一致地表达失败，不会用 200 包装失败）：\n\n" +
	"```json\n{\n  \"ok\": false,\n  \"error\": {\"code\": \"TASK_STATE_CONFLICT\", \"message\": \"当前任务状态不允许修改\", \"retryable\": false, \"details\": {\"status\": \"submitting\"}},\n  \"request_id\": \"req_demo\",\n  \"server_time\": \"2026-11-06T12:00:00Z\"\n}\n```\n\n" +
	"- `error.message` 为可直接展示的中文；`details` 可省略。上游原始 body、带 token 的 URL 和请求头不会进入错误。\n" +
	"- 每个响应带 `X-Request-ID`（客户端可传 `^[A-Za-z0-9_-]{1,64}$`，否则服务端生成）、`Cache-Control: no-store`。\n" +
	"- 429 带 `Retry-After` 秒数。\n\n" +
	"### 1.3 请求体与查询参数\n\n" +
	"- 有请求体时必须 `Content-Type: application/json`（否则 415 `JSON_REQUIRED`），UTF-8，单个 JSON 对象，默认上限 1 MiB（413 `REQUEST_TOO_LARGE`）。\n" +
	"- 拒绝：重复键、未知字段、类型错误、非空字段为 `null`、多余的 JSON 值，均返回 400 `INVALID_ARGUMENT`。\n" +
	"- 无请求体的 POST 命令可以不发 body，或发 `{}`。\n" +
	"- 查询参数不允许未知名称或重复出现；`date` 为 `YYYY-MM-DD`，`start_time`/`end_time` 为 `HH:MM`（`end_time` 可为 `24:00`，开始不可），`run_from`/`run_until` 为带时区 RFC 3339。\n\n" +
	"### 1.4 时间\n\n" +
	"- 响应时间戳均为 RFC 3339；数据库保存 UTC。业务日期 `YYYY-MM-DD`、当地时刻 `HH:MM`，并给出 IANA `timezone`（默认 `Asia/Shanghai`）。学校日期与离散时刻始终按学校时区解释。\n" +
	"- 学校开始项 `now` 只允许当天即时检索/预约；未来日期及所有自动任务必须 `start_mode=fixed`。日期从不静默切换。\n\n" +
	"### 1.5 分页\n\n" +
	"列表返回 `{\"items\": [], \"next_cursor\": null}`。`limit` 1–100，默认 20；`cursor` 为不透明签名游标，绑定当前用户与查询条件，换条件使用旧游标返回 400。排序稳定；空集合总是 `[]`。\n\n" +
	"### 1.6 幂等\n\n" +
	"- 创建任务/周期规则/预约尝试、绑定账号、学校写操作等接口要求 `Idempotency-Key`（`^[A-Za-z0-9._:-]{1,128}$`）。\n" +
	"- 作用域为 用户 + 方法 + 规范路径 + 键，并保存请求指纹（独立密钥 HMAC，不存明文密码）。同键同参数重放原结果并带 `Idempotency-Replayed: true`，不会再次发送验证码或学校写请求；同键不同参数返回 409 `IDEMPOTENCY_CONFLICT`；原请求仍在处理返回 409 `COMMAND_IN_PROGRESS`。\n" +
	"- 幂等记录与业务写入同事务提交；结果待核验的记录不会因 TTL 被清理。终态记录至少保留 `IDEMPOTENCY_RETENTION`（默认 30 天）。\n" +
	"- 登录与 refresh 不进入通用重放缓存（避免保存明文 token），各自遵循会话规则。\n\n" +
	"### 1.7 并发版本\n\n" +
	"带 `revision` 的资源响应 `ETag: \"<revision>\"`。标注 If-Match 必填的修改接口缺少时返回 428 `REVISION_REQUIRED`，版本不一致返回 412 `REVISION_CONFLICT`。GET 可带 `If-None-Match` 获得 304。\n\n" +
	"### 1.8 限流\n\n" +
	"每分钟固定窗口：已登录用户 120 次；未登录按 IP 240 次，其中登录与挑战接口 30 次。仅当直连代理地址属于 `TRUSTED_PROXY_CIDRS` 时，使用代理覆盖的单一 `X-Real-IP`；默认不信任任何转发头，Nginx 必须覆盖此头，CDN 的客户端地址也须先在 Nginx 验证来源。学校请求另有全局与每账号间隔（`LNU_GLOBAL_INTERVAL`、`LNU_ACCOUNT_INTERVAL`，默认 250ms），这是客户端自律默认值，不是学校公布的规则。\n\n" +
	"## 2. 状态机\n\n" +
	"### Task.status\n\n" +
	"| 状态 | 含义 | 终态 |\n|---|---|---|\n" +
	"| `scheduled` | 已持久化，等待 `run_at` | 否 |\n" +
	"| `paused` | 用户暂停；可 resume（未过 deadline） | 否 |\n" +
	"| `waiting_open` | 窗口内等待学校开放日期 | 否 |\n" +
	"| `authenticating` | 恢复学校登录（使用加密保存的凭证） | 否 |\n" +
	"| `planning` | 查询座位与合法时段 | 否 |\n" +
	"| `verifying` | 识别并校验预约验证码 | 否 |\n" +
	"| `submitting` | 已写 ledger，正在提交学校预约 | 否 |\n" +
	"| `reconciling` | 结果未知，按真实预约列表核验；deadline 后也会继续 | 否 |\n" +
	"| `retry_wait` | 明确失败后在预算内等待重试 | 否 |\n" +
	"| `succeeded` | 已在学校预约列表核验到对应预约 | 是 |\n" +
	"| `failed` | 明确失败（预算耗尽、凭证失效等） | 是 |\n" +
	"| `cancelled` | 提交前被取消 | 是 |\n" +
	"| `expired` | 到 deadline 仍未发出提交 | 是 |\n\n" +
	"`cancel_requested` / `pause_requested` 在提交前的安全检查点生效；提交已发出时继续核验，可能出现 `succeeded` + `cancel_requested=true`，服务器**不会**自动退座。\n\n" +
	"### BookingAttempt.status\n\n" +
	"`queued` → `planning` → (`awaiting_challenge` 人工) → `verifying` → `submitting` → `reconciling` → `succeeded`；失败分支 `failed` / `cancelled` / `expired`。只有在 `awaiting_challenge` 时人工验证码接口可用。\n\n" +
	"### ReservationOperation.status\n\n" +
	"`queued` → `running` → `reconciling` → `succeeded` / `failed`。学校签到、取消等 GET 请求也有副作用，服务端绝不自动重试；发送前写 ledger，响应丢失时只核验不重发。\n\n" +
	"## 3. 错误码\n\n" +
	"| HTTP | code | 含义 / App 处理 |\n|---|---|---|\n" +
	"| 400 | `INVALID_ARGUMENT` | 字段、查询参数、头格式不合法 |\n" +
	"| 401 | `UNAUTHENTICATED` | 缺少或无效凭证，重新登录或 refresh |\n" +
	"| 401 | `APP_SESSION_EXPIRED` | access/refresh 过期或会话已撤销 |\n" +
	"| 401 | `REFRESH_TOKEN_REUSED` | refresh 重复使用，整个设备 family 已撤销，需重新登录 |\n" +
	"| 403 | `ACCESS_DENIED` | Origin 未配置 |\n" +
	"| 404 | `RESOURCE_NOT_FOUND` | 不存在或不属于当前用户 |\n" +
	"| 405 | `METHOD_NOT_ALLOWED` | 方法不支持 |\n" +
	"| 409 | `ACCOUNT_ALREADY_BOUND` | 该学校账号已绑定到其他 App 用户 |\n" +
	"| 409 | `ACCOUNT_BUSY` | 该学校账号有正在执行或待核验的写操作 |\n" +
	"| 409 | `CHALLENGE_STATE_CONFLICT` | 验证码版本不匹配、已消费或正在刷新 |\n" +
	"| 409 | `COMMAND_IN_PROGRESS` | 同幂等键请求仍在处理 |\n" +
	"| 409 | `COMMAND_INTERRUPTED` | 服务重启中断了尚未发往学校的本地命令，可用新键重试 |\n" +
	"| 409 | `IDEMPOTENCY_CONFLICT` | 同键不同参数 |\n" +
	"| 409 | `LEASE_LOST` | 执行租约被接管（内部记录，可能出现在 last_error） |\n" +
	"| 409 | `REQUEST_NOT_SENT` | 可以证明请求未发到学校（内部记录） |\n" +
	"| 409 | `RESULT_UNCERTAIN` | 学校结果待核验，禁止再次提交或丢弃 |\n" +
	"| 409 | `TASK_STATE_CONFLICT` | 当前状态不允许该操作 |\n" +
	"| 410 | `CHALLENGE_EXPIRED` / `PLAN_EXPIRED` / `TASK_EXPIRED` | 本地有效期已过 |\n" +
	"| 412 | `REVISION_CONFLICT` | If-Match 版本过旧 |\n" +
	"| 413 | `REQUEST_TOO_LARGE` | 请求体超限 |\n" +
	"| 415 | `JSON_REQUIRED` | 非 JSON 请求体 |\n" +
	"| 422 | `BOOKING_NOT_OPEN` | 学校尚未开放该日期 |\n" +
	"| 422 | `NO_SEATS_AVAILABLE` / `SEAT_UNAVAILABLE` | 无满足条件的座位 / 候选已被占 |\n" +
	"| 422 | `START_TIME_PASSED` | 指定开始时间已过 |\n" +
	"| 422 | `CAPTCHA_ABSTAINED` / `CAPTCHA_BUDGET_EXHAUSTED` | 自动识别放弃 / 刷新预算耗尽 |\n" +
	"| 422 | `CREDENTIAL_REQUIRED` | 需要已授权保存的学校密码或有效学校会话 |\n" +
	"| 422 | `SCHOOL_AUTH_FAILED` | 学校拒绝账号、密码或验证码 |\n" +
	"| 422 | `PROVIDER_CAPABILITY_UNSUPPORTED` | 学校不支持该能力 |\n" +
	"| 422 | `RETRY_BUDGET_EXHAUSTED` / `ATTEMPT_INTERRUPTED` | 任务预算耗尽 / 执行被中断（出现在 last_error） |\n" +
	"| 428 | `REVISION_REQUIRED` | 缺少 If-Match |\n" +
	"| 429 | `RATE_LIMITED` | 超过限流，参考 Retry-After |\n" +
	"| 500 | `INTERNAL_ERROR` / `STREAM_UNAVAILABLE` | 服务内部错误 |\n" +
	"| 502 | `UPSTREAM_PROTOCOL_ERROR` / `UPSTREAM_REJECTED` | 学校响应格式异常 / 学校拒绝请求 |\n" +
	"| 503 | `PROVIDER_UNAVAILABLE` / `OCR_UNAVAILABLE` / `KEY_UNAVAILABLE` / `NOT_READY` | 依赖暂不可用；`retryable=true` 时可稍后重试 |\n\n" +
	"## 4. 能力与真实验证范围\n\n" +
	"- 当前唯一 provider 为 `lnu`（辽宁大学图书馆）。原生推送（APNs/FCM）尚未接入：设备可登记，`capabilities.notifications.native_push=false`，服务端不会声称已推送。\n" +
	"- 自动验证码依赖 `OCR_URL` 指向的 Python OCR 服务；未配置时 `verification_modes` 仅有 `manual`，创建自动任务返回 503 `OCR_UNAVAILABLE`。\n" +
	"- 预约点选自动识别、多字点选及 Go 版完整自动预约尚未在学校真实接口上验收；详见 [validation.md](validation.md)。\n"
