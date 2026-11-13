# App 对接指南

本文给 App 工程师说明从登录到无人值守预约的完整调用顺序。字段级说明见 [api.md](api.md)，机器可读契约见 [`api/openapi.yaml`](../api/openapi.yaml)，一份由真实路由代码对模拟学校生成的完整请求/响应记录见 [app-integration-transcript.md](app-integration-transcript.md)。

示例中的 `$API` 为服务根地址（如 `https://api.example.com`），账号、token 均为占位符。

## 0. 基本规则

- 每个请求都可以带 `X-Request-ID`，出问题时把响应里的 `request_id` 报给后端排查。
- 所有成功响应为 `{"ok":true,"data":...}`，失败为 `{"ok":false,"error":{code,message,retryable,details}}`，HTTP 状态码与之一致。按 `error.code` 分支，不要解析 `message`。
- 命令类接口需要 `Idempotency-Key`。**每个用户意图生成一次键并持久化在本地**，网络超时重发时复用同一个键；换参数必须换键。
- 修改类接口需要 `If-Match: "<revision>"`，revision 取自上次读到的资源（或响应头 `ETag`）。收到 412 时重新 GET 再决定。
- App 只保存 App 的 access/refresh token；学校密码只在登录或更新凭证时提交一次，App 不应在本地保存学校密码，服务端也绝不回传学校 token。

## 1. 启动时探测能力

```bash
curl -s $API/api/v1/capabilities
```

关注：

- `verification_modes` 包含 `auto` 才能提供无人值守任务；只有 `manual` 时说明服务端没有配置 OCR。
- `notifications.native_push=false`：当前没有原生推送，靠 SSE + 站内通知 + 回到前台时查询。
- `limits`：时长范围、任务窗口上限、房间数上限、分页上限。

`GET /api/v1/providers/lnu` 的 `validation_scope` 如实说明哪些能力已在真实学校验证，可直接展示给用户。

## 2. 登录

### 2.1 自动识别登录验证码（推荐）

```bash
curl -s -X POST $API/api/v1/auth/login \
  -H 'Content-Type: application/json' \
  -d '{
    "provider_id": "lnu",
    "school_username": "20240001",
    "password": "<school-password>",
    "remember_credential": true,
    "device": {"installation_id": "ins_demo", "platform": "ios", "name": "iPhone"},
    "verification": {"mode": "auto"}
  }'
```

返回 `AuthTokens`：`access_token`（默认 900 秒）、`refresh_token`（默认 30 天）、`user`、`provider_account`。

- `installation_id` 每次安装生成一次并长期保存；它标识设备会话。
- `remember_credential=true` 表示用户**明确授权**服务端加密保存学校密码。只有这样，学校会话失效后服务器才能在凌晨自动重新登录。界面上应让用户主动勾选并解释用途。
- `remember_credential=false` 时登录仍可用，但不会删除此前已保存的凭证；删除要调用 2.5 的显式接口。
- 失败：`422 SCHOOL_AUTH_FAILED`（账号/密码/验证码被学校拒绝）、`422 CAPTCHA_ABSTAINED`（自动识别没有把握，改用人工）、`503 OCR_UNAVAILABLE`、`409 ACCOUNT_ALREADY_BOUND`（该学校账号已属于另一个 App 用户）。

### 2.2 人工登录验证码

```bash
# 1) 创建挑战：返回图片与一次性 challenge_ticket（只返回这一次）
curl -s -X POST $API/api/v1/auth/challenges -H 'Content-Type: application/json' \
  -d '{"provider_id":"lnu","school_username":"20240001"}'

# 2) 看不清时换图：version 递增，并返回新的 challenge_ticket，旧的立即失效
curl -s -X POST $API/api/v1/auth/challenges/chl_demo/refresh -H 'X-Challenge-Token: <challenge-ticket>'

# 3) 提交登录
curl -s -X POST $API/api/v1/auth/login -H 'Content-Type: application/json' -d '{
  "provider_id":"lnu","school_username":"20240001","password":"<school-password>","remember_credential":true,
  "device":{"installation_id":"ins_demo","platform":"ios"},
  "verification":{"mode":"manual","challenge_id":"chl_demo","challenge_version":2,"challenge_ticket":"<challenge-ticket>","answer":"a1b2"}}'
```

`410 CHALLENGE_EXPIRED` 或 `409 CHALLENGE_STATE_CONFLICT` 时重新创建挑战。

### 2.3 refresh

```bash
curl -s -X POST $API/api/v1/auth/refresh -H 'Content-Type: application/json' \
  -d '{"refresh_token":"<refresh-token>"}'
```

- refresh 是**一次性**的：成功后立即用新的 access 和 refresh 覆盖本地存储。
- **客户端必须串行化 refresh**（全局只允许一个进行中的 refresh，其余请求等待它的结果）。同一个 refresh 被使用两次会被视为泄露：返回 `401 REFRESH_TOKEN_REUSED` 并撤销整个设备会话，用户需要重新登录。
- 推荐策略：收到 401 `UNAUTHENTICATED`/`APP_SESSION_EXPIRED` 时触发一次 refresh 再重放原请求；refresh 自身 401 时清空本地 token 并回到登录页。

### 2.4 设备与退出

- `GET /api/v1/auth/sessions`：设备列表，`is_current` 标识本机。
- `POST /api/v1/auth/logout`：退出本机，access 立即失效。
- `DELETE /api/v1/auth/sessions/{session_id}`：踢掉其他设备。
- `POST /api/v1/auth/logout-all`：退出全部设备。

退出 App 会话**不影响**已经保存的服务器任务：任务属于用户和学校账号，不属于设备。

### 2.5 学校账号与凭证

- `GET /api/v1/provider-accounts`：绑定的学校账号；`credentials_stored`、`auto_login_available` 决定能否创建自动任务，`session_status` 为 `active/expired/unknown/deleted`。
- `POST /api/v1/provider-accounts`（需 `Idempotency-Key`）：在已登录用户下再绑定一个学校账号。
- `PATCH /api/v1/provider-accounts/{id}/credentials`（需 `If-Match`、`Idempotency-Key`）：
  - `{"password":"...","remember_credential":true,"verification":{"mode":"auto"}}` 更新保存的密码（先向学校真实验证）。
  - `{"remember_credential":false}` **显式删除**保存的密码，并取消依赖它的未执行任务。
- `POST .../session/check`：只读核查学校会话；`POST .../session/refresh`（需 `Idempotency-Key`）：恢复学校登录。
- `DELETE /api/v1/provider-accounts/{id}`：解绑；若有学校写操作待核验返回 `409 RESULT_UNCERTAIN`，等待核验完成后再试。

## 3. 浏览场馆与座位

所有学校数据接口都挂在学校账号下：`/api/v1/provider-accounts/{account_id}/library/...`。

```bash
A="Authorization: Bearer <access-token>"
curl -s -H "$A" "$API/api/v1/provider-accounts/acc_demo/overview?date=2026-11-07"         # 首页聚合
curl -s -H "$A" "$API/api/v1/provider-accounts/acc_demo/library/filters"                   # 开放日期、楼馆、房间
curl -s -H "$A" "$API/api/v1/provider-accounts/acc_demo/library/availability?date=2026-11-07&start_time=08:00&duration_minutes=240"
curl -s -H "$A" "$API/api/v1/provider-accounts/acc_demo/library/seats?date=2026-11-07&start_time=08:00&end_time=12:00&room_id=101"
curl -s -H "$A" "$API/api/v1/provider-accounts/acc_demo/library/seats/2001/time-slots?date=2026-11-07&start_time=08:00"
```

- 所有结果带 `checked_at`，表示服务器读取学校的时刻；它们**不是锁座**。
- `422 BOOKING_NOT_OPEN`：学校还没开放该日期。服务端不会自动换日期。
- `time-slots` 不带 `start_time` 只返回开始项；带上后返回该开始项真实可用的结束项。`now` 仅当天可用。

## 4. 即时预约（用户在线）

```bash
# 1) 只读检索方案（2 分钟有效，不占座）
curl -s -X POST -H "$A" -H 'Content-Type: application/json' $API/api/v1/booking-plans -d '{
  "provider_account_id":"acc_demo","booking_date":"2026-11-06","timezone":"Asia/Shanghai",
  "start_mode":"now","duration_minutes":180,
  "targets":[{"building_id":"1","room_id":"101","seat_names":["A012","A013"]}],
  "fallback":{"allow_shorter":true,"min_duration_minutes":120,"allow_later_start":false}}'

# 2) 发起尝试（202，后台执行，HTTP 断开不会取消）
curl -s -X POST -H "$A" -H 'Content-Type: application/json' -H 'Idempotency-Key: att-<uuid>' \
  $API/api/v1/booking-attempts -d '{"plan_id":"pln_demo","plan_revision":1,"verification_mode":"auto"}'

# 3) 查询状态（或订阅 SSE booking.*）
curl -s -H "$A" $API/api/v1/booking-attempts/att_demo
```

- `plan.actual` 是实际检索到的座位与时段，`adjustments` 说明是否缩短或顺延（只在 `fallback` 明确授权时发生）。
- `verification_mode=manual`：尝试进入 `awaiting_challenge` 后，
  `GET /booking-attempts/{id}/challenge` 取图（`image` + `hint_image`，`required_count` 为需要按顺序点的字数），
  `POST .../challenge/answer`（需 `Idempotency-Key`）提交原图整数坐标 `clicks`，按提示顺序；
  看不清可 `POST .../challenge/refresh`（带当前 `challenge_version`），每次尝试最多 5 张图。
- `POST /booking-attempts/{id}/cancel` 只能取消尚未提交的尝试；已提交返回 `409 RESULT_UNCERTAIN`，服务器会继续核验，不会替你退座。
- `409 ACCOUNT_BUSY`：该学校账号有其他写操作在执行或待核验，稍后再试。

## 5. 无人值守自动任务（核心场景）

前提：`capabilities.verification_modes` 含 `auto`，且该学校账号 `auto_login_available=true`（用户授权保存了凭证）。否则创建会返回 `503 OCR_UNAVAILABLE` 或 `422 CREDENTIAL_REQUIRED`，App 应提示原因而不是假装能无人值守。

```bash
curl -s -X POST -H "$A" -H 'Content-Type: application/json' -H 'Idempotency-Key: task-2026-11-07-a' \
  $API/api/v1/tasks -d '{
  "kind":"reservation",
  "provider_account_id":"acc_demo",
  "run_at":"2026-11-07T06:59:30+08:00",
  "deadline_at":"2026-11-07T07:05:00+08:00",
  "timezone":"Asia/Shanghai",
  "arrangement":{
    "booking_date":"2026-11-07","start_mode":"fixed","start_time":"08:00","duration_minutes":240,
    "targets":[{"building_id":"1","room_id":"101","seat_names":["A012","A013"]},
               {"building_id":"1","room_id":"102","seat_names":[]}],
    "fallback":{"allow_shorter":true,"min_duration_minutes":120,"allow_later_start":false}},
  "retry_policy":{"max_booking_attempts":3},
  "client_reference":"app-local-1"}'
```

- 201 返回时任务**已经写入数据库**；之后 App 退出、断网、服务重启都不影响执行。
- `run_at`～`deadline_at` 是执行窗口（最长 `limits.max_task_window_seconds`，默认 10 分钟）。窗口内服务器等待学校开放该日期；不会把场馆开门时间当成预约开放时间，也不会换日期。
- 任务冻结 `arrangement`：之后修改默认偏好不会影响它。`targets` 按顺序尝试（房间优先于时长回退）；`seat_names` 非空时只尝试这些座位并保持顺序，空数组才表示该房间任意座位。
- 未来日期必须 `start_mode=fixed`。
- 网络超时后用**同一个** `Idempotency-Key` 重发，会得到同一个任务（响应带 `Idempotency-Replayed: true`）。

管理任务：

| 操作 | 接口 | 说明 |
|---|---|---|
| 查询 | `GET /tasks/{id}` | `status`、`last_error`、`next_attempt_at`、`reservation_id` |
| 列表 | `GET /tasks?status=&run_from=&run_until=` | 分页 |
| 修改 | `PATCH /tasks/{id}` + If-Match | 仅 `scheduled`/`paused` |
| 暂停/恢复 | `POST /tasks/{id}/pause`、`/resume` + If-Match | 运行中只设置 `pause_requested`，在安全检查点生效 |
| 取消 | `POST /tasks/{id}/cancel` + Idempotency-Key | 提交后取消只置 `cancel_requested=true`，可能仍然 `succeeded`，服务器不会自动退座 |
| 重试 | `POST /tasks/{id}/retry` + Idempotency-Key | 仅确认 `failed`/`expired` 且无未知结果；生成新任务 ID |
| 事件 | `GET /tasks/{id}/events` | 该任务的持久化事件与尝试摘要 |

界面展示建议：

- `succeeded` 才显示“已预约”，并以 `GET /reservations/{reservation_id}` 的学校数据为准。
- `submitting`/`reconciling` 显示“结果确认中”，不要显示成功或失败，也不要引导用户重复下单。
- `failed` 时展示 `last_error.message`；`expired` 表示窗口内没能发出提交。

周期规则：`POST /schedules`（需 `Idempotency-Key`）按 `weekdays` + `times` 在每个执行日生成**独立**任务，`booking_date_offset_days` 为 0 或 1（执行日当天或次日）。修改或删除规则只影响尚未生成的任务；`GET /schedules/{id}/tasks` 查看已生成的任务。

## 6. 预约动作

```bash
curl -s -X POST -H "$A" -H 'Idempotency-Key: op-<uuid>' $API/api/v1/reservations/rsv_demo/actions/check-in
curl -s -H "$A" $API/api/v1/reservation-operations/op_demo
```

`check-in` / `leave` / `return` / `stop` / `cancel` 都返回 202 + `ReservationOperation`，后台执行并在学校状态核验后才变为 `succeeded`。先看 `Reservation.allowed_actions` 决定显示哪些按钮。学校的取消可能计入违约次数，服务端保证不会重复发送。

## 7. 实时事件与断线恢复

```bash
# 原生 App：直接带 Authorization
curl -N -H "$A" -H 'Last-Event-ID: evt_demo' $API/api/v1/events

# 无法设置请求头的客户端（如浏览器 EventSource）：先换 60 秒一次性票据
curl -s -X POST -H "$A" $API/api/v1/events/tickets
curl -N "$API/api/v1/events?ticket=<event-ticket>"
```

- 每条事件：`id: <event_id>`、`event: <type>`、`data: <Event JSON>`；每 15 秒一行 `: heartbeat`。
- 按 `event_id` 去重（投递语义为至少一次）。本地持久化最后处理的 `event_id`。
- 不带 `Last-Event-ID` 时只推送连接之后的新事件；**补历史用** `GET /api/v1/event-log?cursor=...`。
- 收到 `event: events.reset_required` 表示断开太久超出保留期：丢弃本地增量状态，重新拉取 `/tasks`、`/reservations`、`/booking-attempts`。
- access 过期或会话被撤销时服务器关闭流；refresh 后重连（票据模式需要重新换票）。
- 回到前台时，无论 SSE 是否在线，都调用一次 `GET /overview` 或相关详情接口对账；UI 以服务器资源为准，SSE 只是加速。

## 8. 站内通知与设备

- `GET /notifications?read=false`、`POST /notifications/{id}/read`、`POST /notifications/read-all`（带 `through_event_id`，只标记该事件之前的）。
- `GET/PUT /me/notification-preferences`：订阅事件类型与安静时间。
- `POST /devices`（需 `Idempotency-Key`）可提前登记推送凭证（加密保存），但原生推送尚未接入，`push_configured` 只表示凭证已保存，不代表会收到推送。

## 9. 错误处理速查

| code | App 行为 |
|---|---|
| `UNAUTHENTICATED` / `APP_SESSION_EXPIRED` | 串行 refresh 后重放；refresh 失败回登录 |
| `REFRESH_TOKEN_REUSED` | 清空本地 token，重新登录 |
| `RATE_LIMITED` | 按 `Retry-After` 退避 |
| `IDEMPOTENCY_CONFLICT` | 本地 bug：同键发了不同参数 |
| `COMMAND_IN_PROGRESS` | 稍后用同一键重试 |
| `REVISION_CONFLICT` / `REVISION_REQUIRED` | 重新 GET，带最新 `If-Match` |
| `ACCOUNT_BUSY` | 该学校账号正忙，稍后重试 |
| `RESULT_UNCERTAIN` | 显示“确认中”，不要重复提交，等待事件或轮询 |
| `BOOKING_NOT_OPEN` | 提示尚未开放；可创建自动任务 |
| `CREDENTIAL_REQUIRED` | 引导用户授权保存凭证或重新登录学校 |
| `OCR_UNAVAILABLE` / `CAPTCHA_ABSTAINED` | 切换人工验证码 |
| `PROVIDER_UNAVAILABLE` / `UPSTREAM_*` | 学校异常，`retryable=true` 时稍后再试 |
