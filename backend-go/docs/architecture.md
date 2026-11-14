# Go 服务端架构

本服务按项目的 Go 开发要求及 App API 草案实现，入口为 `/api/v1`。App 手动服务在手机直连学校，自动服务由本服务执行。旧 Node/PWA 已归档到 `archive/legacy/`；本服务不会读取、导入或覆盖根目录 `data/`。

Go 负责认证、学校协议、规划、持久化任务、核验和 API，Python 常驻进程负责本地验证码识别。SQLite 使用本地磁盘、WAL、foreign_keys 和 busy_timeout，网络与 OCR 调用始终在数据库事务之外。首版支持单主机运行，PostgreSQL 需要另写 repository 和迁移，目前没有实现。

```mermaid
flowchart LR
  App[手机 App] --> API[Go HTTP API]
  API --> Service[业务服务]
  Service --> DB[(SQLite)]
  Worker[持久化任务执行器] --> Service
  Service --> LNU[辽宁大学 provider]
  Service --> OCR[Python OCR]
  DB --> Events[事件 / outbox / 站内通知]
  Events --> App
```

`internal/domain` 定义资源、错误、状态和时间约束；`internal/provider/lnu` 只处理学校协议；`internal/planner` 不依赖 HTTP；`internal/repository/sqlite` 管理事务、迁移、资源、租约和 ledger；`internal/service` 协调业务；`internal/worker` 扫描和执行；`internal/httpapi` 校验并映射请求。学校会话以不可变参数传给 provider，没有共享可切换的全局学校 token。

用户和学校身份由数据库唯一约束关联。App session 保存 token 哈希，refresh 一次性轮换，重复消费撤销整个 family。学校密码只在用户授权后保存，学校 token 始终加密；AEAD 的 AAD 绑定用户、账号、provider 与秘密类型。密码、学校 token、验证码内部 token 不进入公开资源 JSON、事件、幂等结果或日志。

任务、计划和尝试保存具体日期、时段和房间顺序。周期规则按每次计划执行日生成独立任务，生成 occurrence 与推进下一执行时间在同一事务中完成。修改默认偏好不会影响既有任务。与旧 Node 规划行为冲突时，采用新契约：缩短和顺延必须明确授权，未来日期禁止 `now`，不静默切换日期。

```mermaid
stateDiagram-v2
  [*] --> scheduled
  scheduled --> waiting_open
  waiting_open --> authenticating
  authenticating --> planning
  planning --> verifying
  verifying --> submitting
  submitting --> reconciling
  reconciling --> succeeded
  planning --> retry_wait
  verifying --> retry_wait
  retry_wait --> waiting_open
  scheduled --> paused
  paused --> scheduled
  waiting_open --> failed
  retry_wait --> expired
  scheduled --> cancelled
```

执行器在数据库原子领取任务，使用 owner、lease_until 和递增 fence，并定期续约。学校账号的持久化执行锁覆盖任务、人工尝试、学校会话更新和预约动作。普通租约过期可以由同一资源接管；持有未知学校操作的锁不会随租约自动释放。旧 worker 无法提交通过 fence 校验的数据库变更，但 fence 无法撤回已经发到学校的请求。

每次学校预约或动作发出前，先在短事务中记录 `submitting` ledger 并设置账号未知结果标志。该事务失败则不发请求。恢复发现 ledger 时只查询核验，绝不再次发送。学校明确拒绝可以终结或在授权预算内重新规划；超时、断流、非 JSON 和预约列表尚未同步均保留 `reconciling`。核验匹配账号、日期、座位与时段，动作匹配真实预约 ID 和目标状态，不能用列表第一条或记录消失推断成功。

deadline 禁止新的预约写尝试，已发操作在 deadline 之后继续核验。取消与暂停在提交前的安全检查点生效；提交后继续核验，取消来不及可能得到 `succeeded` 与 `cancel_requested=true`，不会自动退座。无法证明未提交的操作会保留账号锁与可查询资源，需要恢复学校连接后继续核验。

业务状态、事件和 outbox 在同一事务落库。站内通知异步产生，失败不回滚预约。SSE 从持久化事件分页补偿，按 event_id 去重，逐次写入设置超时，慢连接不会阻塞执行器。原生推送保留适配器边界，未配置时能力明确为禁用。

## 目录

| 路径 | 内容 |
|---|---|
| `cmd/server` | API + 执行器入口；`server healthcheck` 供容器健康检查 |
| `cmd/migrate`、`cmd/backup`、`cmd/keygen`、`cmd/apidoc` | 迁移、在线一致快照、密钥生成、接口文档生成 |
| `internal/domain` | 资源、错误、日期/时段与安排校验 |
| `internal/auth` | AEAD 密钥环、不透明 token、签名游标、指纹 HMAC |
| `internal/provider/lnu` | 辽宁大学协议（AES-CBC、HMAC 签名、请求只读/副作用分类、类型化错误） |
| `internal/planner` | 选座与时段回退规划，不依赖 HTTP |
| `internal/captcha` | OCR HTTP 客户端，Go 侧复核坐标、数量和剩余时间 |
| `internal/service` | 业务协调：认证、账号、即时预约、任务、周期规则、预约动作、核验、通知 |
| `internal/repository/sqlite` | 迁移、事务、租约/fence、ledger、幂等、事件与 outbox |
| `internal/worker` | 扫描到期资源、精确定时、有界并发、优雅关闭 |
| `internal/httpapi` | 路由目录 `Routes()`（同时驱动 chi 注册、OpenAPI、Markdown 与覆盖测试）、严格 JSON、鉴权、限流、SSE |
| `internal/testutil` | 模拟学校 HTTP 服务、假时钟、模拟 OCR |
| `migrations/` | 版本化 SQL，嵌入二进制并校验 checksum |
| `ocr/` | Python 常驻识别服务 |

与开发提示中的建议目录相比：`reconcile`、`event` 没有单独成包，分别位于 `service/execution*.go` 与 `repository/sqlite/events.go`、`service/notifications.go`，因为它们与事务边界紧密耦合；HTTP handler 与 middleware 合并在 `internal/httpapi`。

## 数据关系

```mermaid
erDiagram
  users ||--o{ provider_accounts : owns
  users ||--o{ app_sessions : devices
  app_sessions ||--o{ refresh_tokens : "family rotation"
  provider_accounts ||--o{ encrypted_credentials : "password / token (AEAD)"
  provider_accounts ||--o| account_execution_leases : "per-account write lock"
  provider_accounts ||--o| school_operations : "unknown-result ledger (unique)"
  users ||--o{ booking_plans : ""
  booking_plans ||--o| booking_attempts : "one active per plan"
  tasks ||--o{ booking_attempts : "attempt history"
  schedules ||--o{ schedule_occurrences : "unique per run time"
  schedule_occurrences ||--|| tasks : generates
  provider_accounts ||--o{ reservations : "upstream id unique per account"
  reservations ||--o{ reservation_operations : actions
  users ||--o{ events : "seq ordered"
  events ||--o{ outbox : "async delivery"
  events ||--o| notifications : "in-app"
  users ||--o{ devices : ""
  devices ||--o| device_credentials : "push token (AEAD)"
  users ||--o{ idempotency_records : "user+method+path+key"
```

关键约束：

- `provider_accounts` 对 (provider, 学校账号) 唯一，首次并发登录由唯一约束裁决；`encrypted_credentials` 主键 (account_id, kind)，存 `key_id`、nonce、密文。
- `school_operations` 对 `account_id` 唯一：同一学校账号同时最多一个未知结果的学校写操作；`account_execution_leases` 带 owner、lease_until、fence。
- `booking_attempts` 的部分唯一索引保证同一计划只有一个非终态尝试；`schedule_occurrences` 防止重复生成。
- 领取索引 `tasks_due`、`attempts_due`、`operations_due` 覆盖 (status, next_at, lease_until)；用户列表索引统一为 (user_id, created_at DESC, id DESC)，与游标排序一致。
- 资源 JSON 存在 `data` 列（带 `json_valid` 检查），不对 App 公开的字段放在 `private_data`；状态、归属、时间等需要约束和索引的字段是独立列，不依赖 JSON 文本。

## 扩展范围

- **PostgreSQL**：未实现。需要新的 `repository` 实现与迁移；领取可改为 `SELECT … FOR UPDATE SKIP LOCKED`，fence 语义不变。
- **多实例**：未支持。当前限流与 SSE 轮询在进程内；多实例需要共享限流与领取协调，并重新验证 lease/fence。
- **其他学校**：在 `internal/provider` 下新增适配器并在 `/providers` 中声明能力与真实验证范围；App 只能选择 `provider_id`，上游地址只来自服务端配置。
- **原生推送**：`internal/notification` 保留适配器边界；当前未接入 APNs/FCM，`capabilities.notifications.native_push=false`。
