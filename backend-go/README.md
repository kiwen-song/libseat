# 座约服务端（Libseat Server）

为手机 App 提供 `/api/v1` 接口，并在服务器上完成无人值守的图书馆预约：App 晚上下达一条具体日期、时段和座位偏好的任务，服务器保存后在第二天指定窗口内等待学校开放，必要时自动恢复登录、查询座位、识别验证码、提交预约，再查询学校真实预约记录确认结果。App 退出、关屏、掉线都不影响已保存的任务。

App 的重复规则选择星期与自习起止时间，使用 `school_opening` 策略在所选星期预约当日座位，由服务器在上海时间 06:30–07:00 内分散触发；执行点稳定并持久化，重启不会再次抽取。阿里云 2 核 2 GB、已使用 EdgeOne 的环境推荐 **Nginx + systemd + SQLite + 单进程 OCR**，直接部署见 [ecs-edgeone.md](docs/ecs-edgeone.md)。

App 的手动服务在手机直连学校；本服务负责自动预约与无人值守任务。本仓库包含 Go 服务端、Python OCR、API 文档、测试和通用部署示例，手机 App 独立管理。运行配置、账号数据、数据库、备份和实例专属配置不随源码发布。

项目采用 [MIT 许可](LICENSE)。Go/Python 依赖及其模型遵循各自上游许可，仓库不包含这些依赖或模型的副本。

## 已实现范围

- 辽宁大学 provider：登录验证码、学校认证、设置、日期、楼馆/楼层/房间、座位图、时段检索、合法起止项、预约验证码、提交预约、当前预约与历史、签到/暂离/返座/结束/取消。
- App 身份：学校验证后创建/关联用户；随机 access/refresh（只存哈希），refresh 一次性轮换和重放检测；设备列表、单设备/全部退出立即生效。
- 学校凭证：用户明确授权后用 AES-GCM 加密保存，AAD 绑定用户/账号/provider/类型；支持密钥环与 key_id。
- 即时预约：只读计划 → 后台尝试（自动或人工验证码）→ 核验。
- 一次性任务与周期规则：持久化、原子领取、租约 + fence、每账号写锁、提交前 ledger、未知结果只核验不重发、deadline 后继续核验、重启恢复。
- 幂等（与业务同事务）、If-Match 版本、稳定游标分页、严格 JSON。
- 事件：业务/事件/outbox 同事务；SSE（Bearer 或一次性票据、Last-Event-ID、心跳、reset_required）；事件补偿查询；站内通知与订阅偏好。
- Python OCR：常驻进程、双模型登录交叉验证、点选 1–3 字有序唯一分配、不确定即放弃。
- 运维：live/ready/metrics、结构化脱敏日志、迁移、在线一致备份、Docker/compose/systemd/Caddy/Nginx 示例。

未实现：原生推送（APNs/FCM/厂商通道，设备可登记但不会推送）、PostgreSQL、多实例、旧数据导入。仓库的自动化测试使用模拟学校，不会登录真实账号或发起真实预约；历史模拟与离线验证范围见 [docs/validation.md](docs/validation.md)。

## 快速开始（开发）

需要 Go 1.27.3、Python 3.12 或 3.13。在仓库根目录执行：

```bash
make py-venv                         # 创建 .venv，安装 ddddocr 等依赖
cp .env.example .env
go run ./cmd/keygen                  # 把输出的 5 个秘密填进 .env
# 开发时建议 APP_ENV=development

# 终端 1：OCR（首次启动加载模型需要几秒）
set -a; . ./.env; set +a; cd ocr && ../.venv/bin/python -s server.py

# 终端 2：API + 执行器（启动时自动迁移）
make run-dev
curl -s http://127.0.0.1:7790/health/live
curl -s http://127.0.0.1:7790/api/v1/capabilities
```

不配置 `OCR_URL` 时服务仍可运行，只提供人工验证码，自动任务会被拒绝（`OCR_UNAVAILABLE`）。

部署到低配 Linux 主机时，优先在开发电脑构建 Go 二进制再上传。Linux amd64/Python 3.13 可使用带 SHA-256 的 [OCR 依赖锁定文件](deploy/ocr-linux-amd64-py313.lock)；其他架构或 Python 版本使用 `ocr/requirements.txt`。部署前先检查并复用已有组件，按 [ECS 部署说明](docs/ecs-edgeone.md) 只安装缺少的软件。

## 配置

全部配置见 [.env.example](.env.example)。必填秘密：`MASTER_KEY`、`IDEMPOTENCY_HMAC_KEY`（base64 32 字节，二者不同）、`OPS_TOKEN`（≥32 字符）；启用 OCR 时还需 `OCR_INTERNAL_TOKEN`。缺失或格式错误时服务拒绝启动。学校协议参数 `LNU_*` 默认取自学校 Web 客户端的公开实现。

## 常用命令

| 命令 | 作用 |
|---|---|
| `make build` | 构建 `bin/server`、`migrate`、`backup`、`keygen`、`apidoc`（CGO_ENABLED=0） |
| `make test` / `make race` / `make vet` | Go 测试、竞态检测、静态检查 |
| `make py-test` | OCR 单元测试 |
| `make docs` | 由路由表重新生成 `api/openapi.yaml` 与 `docs/api.md` |
| `make check` | gofmt + vet + test + race + 文档一致性 + Python 测试 + OpenAPI 校验 |
| `make migrate` | 对 `DATABASE_PATH` 执行/校验迁移 |
| `make backup` | 在线一致快照到 `var/backup-*.db` |
| `systemctl start libseat-api libseat-ocr` | 直接运行 API 与 OCR（见 ECS 部署说明） |

修改 `internal/httpapi/routes.go` 或 DTO 后必须运行 `make docs`，否则 `TestGeneratedAPIDocumentsAreCurrent` 失败。

## App 接入示例

```bash
# 登录（自动识别登录验证码，授权保存学校凭证）
curl -s -X POST $API/api/v1/auth/login -H 'Content-Type: application/json' -d '{
  "provider_id":"lnu","school_username":"<school-username>","password":"<school-password>","remember_credential":true,
  "device":{"installation_id":"ins_demo","platform":"android"},"verification":{"mode":"auto"}}'

# 下达明早的自动任务
curl -s -X POST $API/api/v1/tasks -H "Authorization: Bearer <access-token>" \
  -H 'Content-Type: application/json' -H 'Idempotency-Key: task-2026-11-07-a' -d '{
  "kind":"reservation","provider_account_id":"acc_demo",
  "run_at":"2026-11-07T06:59:30+08:00","deadline_at":"2026-11-07T07:05:00+08:00",
  "arrangement":{"booking_date":"2026-11-07","start_mode":"fixed","start_time":"08:00","duration_minutes":240,
    "targets":[{"building_id":"1","room_id":"101","seat_names":["A012"]}],
    "fallback":{"allow_shorter":true,"min_duration_minutes":120,"allow_later_start":false}}}'
```

完整流程见 [docs/app-integration.md](docs/app-integration.md)。
示例中的日期、账号 ID 和 token 均需替换为当前有效值。

## 开发与贡献

运行 `make check` 完成现有 Go、Python 和 API 文档检查，运行 `make build` 编译所有命令。GitHub Actions 执行同样的检查。修改 API 路由或 DTO 时运行 `make docs` 并提交生成的文档。详细流程见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 文档

| 文档 | 内容 |
|---|---|
| [docs/api.md](docs/api.md) | 全量接口：鉴权、请求头、字段表、示例、主要失败、状态机、错误码（生成） |
| [api/openapi.yaml](api/openapi.yaml) | OpenAPI 3.1 契约（生成，已校验） |
| [docs/app-integration.md](docs/app-integration.md) | App 调用顺序、refresh、人工/自动验证、SSE 与断线恢复 |
| [docs/app-integration-transcript.md](docs/app-integration-transcript.md) | 对模拟学校生成的完整请求/响应记录 |
| [docs/architecture.md](docs/architecture.md) | 模块边界、状态机、幂等与租约、未知结果恢复、数据关系、扩展范围 |
| [docs/operations.md](docs/operations.md) | 部署、HTTPS、密钥、备份恢复、升级回滚、告警、排查 |
| [docs/ecs-edgeone.md](docs/ecs-edgeone.md) | 阿里云 2 核 2 GB 的 Nginx + EdgeOne + systemd 部署与任务恢复 |
| [docs/validation.md](docs/validation.md) | 实际执行的检查与结果、模拟与真实的边界、未完成项 |
