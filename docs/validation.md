# 验证记录

记录服务端实际执行过的检查、结果和尚未完成的验证。所有结论都区分 **模拟/离线** 与 **真实学校**。

2026-11-07 的 Flutter 联调补充了学校 JPG 验证码、整点结束时间及历史字段 `stat` / `loc` / 未补零日期的回归。历史位置兼容“房间117号”和旧逗号格式，9 种位置 × 2 种取消状态通过测试；Go 全部测试、vet 和构建通过。原生客户端验收记录与安装包独立管理，不包含在本服务端仓库中。

## 1. 环境

| 项 | 值 |
|---|---|
| 日期 | 2026-11-06 ~ 2026-11-07 |
| 主机 | Linux 6.18 (WSL2)，x86_64；**不是** 2 核 2 GB 限制环境 |
| Go | go1.27.3 linux/amd64（`go.mod` 固定 `go 1.27.3`） |
| 主要依赖 | `github.com/go-chi/chi/v5 v5.5.0`、`modernc.org/sqlite v1.61.1`（无 CGO） |
| Python | 3.12.3；`ddddocr==1.6.1`、`opencv-python-headless==5.0.0.93`（venv：`.venv`） |
| OpenAPI 校验 | `openapi-spec-validator`（安装于同一 venv） |
| Docker | 本机未安装，未执行镜像构建 |

## 2. 实际执行的命令与结果

在仓库根目录执行：

| 命令 | 结果 |
|---|---|
| `gofmt -l .` | 无输出（通过） |
| `go vet ./...` | 通过 |
| `go test ./...` | 通过，43 个测试函数（含 App 联调新增回归） |
| `go test -race ./...` | 通过 |
| `go mod tidy -diff` | 已执行 `go mod tidy`，chi 由 indirect 改为直接依赖 |
| `go run ./cmd/apidoc` | 生成 `api/openapi.yaml`（87 个操作 / 73 个路径）与 `docs/api.md` |
| `TestGeneratedAPIDocumentsAreCurrent` 等 3 个文档测试 | 通过：生成物与代码一致；每个实现路由都有文档，每个文档路由都已实现；无悬空 `$ref` |
| `openapi-spec-validator api/openapi.yaml` | 通过（OpenAPI 3.1.0） |
| `.venv/bin/python -m unittest discover -s ocr -v` | 6 个测试通过 |
| `make check` | 以上全部串联执行，通过 |
| `LIBSEAT_WRITE_TRANSCRIPT=1 go test ./internal/httpapi -run TestAppIntegrationTranscript` | 通过，生成 [app-integration-transcript.md](app-integration-transcript.md) |

### 2.1 本地进程冒烟（真实二进制，学校地址指向不可达端口，未访问学校）

`bin/keygen` 生成合成密钥 → 启动 `ocr/server.py`（真实模型）→ `bin/migrate` → `bin/server`：

| 检查 | 结果 |
|---|---|
| 空库迁移 | `migrations verified and applied` |
| `GET /health/live` | 200 `{"status":"alive"}` |
| `GET /health/ready`（OPS_TOKEN） | 200，database/worker/ocr 均为 true，`ocr_required=true` |
| `GET /health/ready`（无 token） | 401 |
| `GET /api/v1/capabilities` | 200，`verification_modes` 含 `auto` |
| `GET /api/v1/me`（无 token） | 401 `UNAUTHENTICATED` |
| 含未知字段的 `POST /auth/refresh` | 400 `INVALID_ARGUMENT`（请求包含未知可写字段） |
| `GET /metrics` | Prometheus 文本，含 `libseat_worker_ready 1` |
| SIGTERM | 日志 `Go API stopped`，优雅退出 |
| `bin/backup` | 生成 0600 一致快照 |

### 2.2 OCR 离线验收（生产 HTTP 接口 + 真实模型，项目已有人工标注旧图）

通过 `POST /internal/v1/solve/login` 与 `/internal/v1/solve/booking` 调用，输入为 `archive/legacy/_recon/` 中已人工标注的旧图片，生产代码不含任何标签或固定坐标：

| 类型 | 样本 | 结果 | 单次耗时（本机，1 线程） |
|---|---|---|---|
| 登录 4 位字符 | 4 张 | 4/4 正确，两模型一致 | 24–38 ms |
| 预约点选，单字 | 6 组 | 6/6 点击落在人工标注框内，0 放弃 | 517–564 ms |

OCR 进程预热后 RSS 约 212 MiB（VmRSS 217488 kB，10 次请求后 VmHWM 相同）；Go API 空闲 RSS 约 16 MiB。这是本机测量，不代表 2C2G 云主机表现。

## 3. 需求覆盖（自动化测试）

| 要求 | 覆盖测试 |
|---|---|
| AES/HMAC 与 Node 固定向量一致 | `TestNodeAESAndHMACVectors` |
| 成功形式、null、字符串 ID、重复页、非 JSON/401/签名错误类型化 | `TestBusinessSuccessFormsAndNull`、`TestSearchPaginationRepeatsAndStringIDs`、`TestErrorsAreTypedAndRedacted` |
| GET 副作用不自动重试；跳转不能到其他源 | `TestGETSideEffectIsSentOnceEvenAfterLostResponse`、`TestRedirectCannotReachOtherOrigin` |
| 挑战证明/版本/过期、凭证删除 | `TestChallengeProofRotationExpiryAndCredentialRemoval`、`TestManualChallengeRefreshVersionConsumptionAndImmutablePlan` |
| refresh 轮换、重放检测、用户隔离 | `TestRefreshRotationReuseAndUserIsolation`、`TestStrictJSONRevisionsPaginationAndCrossUserIDs` |
| 全路由真实成功契约、未认证拒绝 | `TestAllRoutesHaveRealSuccessfulServiceContracts`、`TestEveryProtectedRouteRejectsUnauthenticatedClients` |
| AEAD round-trip、篡改/AAD/错误密钥、密钥环 | `TestCipherRoundTripTamperingAADAndWrongKey`、`TestCipherKeyringAndRandomNonce` |
| 规划：日期冻结、房间优先、座位顺序、缩短/顺延授权、候选被占、离散及整点时段、时区 | `internal/planner` 7 个测试 |
| 验证码坐标/预算/超时（Go 侧复核） | `TestGoOCRDeadlineBudgetAndCoordinatesRechecked`、`TestImageAndClickLimits` |
| 学校 JPG data URL、明确允许缩短时最长合法整点结束 | `TestSchoolJPEGDataURL`、`TestNowUsesLongestLegalWholeHourEndOnlyWithShorterAuthorization` |
| 1/2/3 字顺序、全局分配不贪心复用、低票/重复字放弃、畸形/超限图片、deadline | `ocr/test_solver.py`（合成候选） |
| 幂等并发创建、同键异参、非法重试 | `TestAtomicIdempotentTaskCreationAndExplicitInvalidRetry`、`TestAppIntegrationTranscript`（重放） |
| 原子领取、账号互斥、fencing、未知 ledger 跨租约保留 | `TestAtomicClaimAccountExclusionAndFencing`、`TestUnknownLedgerRetainsAccountAcrossLeaseExpiry` |
| 学校延迟同步、重启、deadline 后核验且不重发 | `TestDelayedVisibilityRestartAndDeadlineNeverResend` |
| 提交中取消仍核验 | `TestCancelWhileSchoolWriteInFlightKeepsReconciliation` |
| 明确拒绝可重试但不改日期 | `TestKnownRejectionRetriesButNeverChangesFrozenDate` |
| 恢复 planning、自动恢复过期学校会话 | `TestRecoverPlanningAndAutoRestoreExpiredSchoolSession`、`TestExplicitSessionRefreshRecoversUncertainReservationAction` |
| 自动任务完整链路（模拟学校）并核验预约 | `TestAutomaticTaskUsesRealProtocolAndConfirmsReservation`、`TestAppIntegrationTranscript` |
| 周期 occurrence 唯一、午夜、DST、重启不重复 | `TestPausedTaskExpiresAndSchedulesGenerateOnceAcrossRestart`、`TestMidnightOccurrenceIsStableAndStrictlyAdvances`、`TestDSTMissingTimesSkipAndRepeatedTimesUseEarlierOffset` |
| 事件/业务/outbox 同事务回滚 | `TestEventsOutboxRollbackTogether` |
| 迁移 checksum、WAL、外键、备份恢复 | `TestMigrationChecksumWALForeignKeysAndBackup` |
| 不透明 token、游标绑定 | `TestOpaqueTokensAndBoundCursors` |
| 周期 schedule 解析 | `internal/task` 测试 |

## 4. 模拟与真实的边界

- **学校协议**：Go provider 依据早期 Node 实现迁移，加解密与签名有固定向量测试；所有学校交互测试使用 `internal/testutil` 的模拟学校 HTTP 服务。**上述 Go 自动化验证没有对真实学校发起请求。**
- **自动登录**：项目早先记录过 1 次用学校新登录验证码完成的真实自动登录（Node/Python 探针），本次 Go 版本未重复真实验证。
- **预约点选**：6 组单字旧图离线定位正确；**预约点选自动识别从未经过学校真实 `checkCaptcha` 接口验证**；多字（2/3 字）只有合成候选的分配测试，没有学校真实多字样本。
- **自动预约全链路**：只在模拟学校中通过。

## 5. 未完成或无法完成的验证

| 项 | 状态与原因 |
|---|---|
| Docker 镜像构建（`Dockerfile`、`ocr/Dockerfile`、`compose.yaml`） | 本机没有 Docker，未构建、未运行。文件已编写，首次部署时需实际 `docker compose build` 验证 |
| 2 核 2 GB 容器压测（OCR 峰值 RSS、API 延迟、任务启动偏差、吞吐） | 未执行；只有第 2.2 节本机单次测量 |
| 真实学校验收（登录、自动预约、动作） | 未执行；需要显式授权、受控账号和限次。预约/取消/签到不会由测试自动触发 |
| 慢 SSE 客户端不阻塞执行器 | 设计保证（SSE 每连接独立从数据库读取事件，每次写有 5 秒超时，与执行器无共享队列），没有专门的慢客户端自动化测试 |
| 原生推送（APNs/FCM） | 未实现；设备可登记，`native_push=false` |
| PostgreSQL 后端 | 未实现；仅保留 repository 边界 |
| 旧 `data/` 导入命令 | 未提供；服务不会读取或修改根目录 `data/` |
| 多实例水平扩展 | 不支持；领取与限流协调仅在单进程 + SQLite 下验证 |

## 6. 复现

```bash
make py-venv            # 首次：创建 .venv 并安装 OCR 依赖与 openapi 校验器
make check              # gofmt、vet、test、race、文档一致性、Python 测试、OpenAPI 校验
```

## 7. 开源发布前复核（2026-11-13）

在 WSL 开发机使用 Go 1.27.3 / Python 3.12.3 对当前服务端源码执行：

| 检查 | 结果 |
|---|---|
| `make check` | 通过：格式、vet、Go 测试、race、API 文档一致性、6 个 OCR 单元测试与 OpenAPI 校验 |
| `make build` | 通过：静态构建全部 `cmd/` 命令 |
| Markdown 本地链接 | 通过：公开文档的本地链接均在仓库内 |
| GitHub Actions 配置 | YAML 与任务配置通过本地检查；云端运行结果以仓库 Actions 为准 |

本次复核只运行本地测试和构建，没有访问真实学校账号、执行真实预约或修改线上服务。
