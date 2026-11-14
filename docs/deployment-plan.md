# 座约首次部署方案 · 2026-11-13

目标机器为阿里云 ECS 2 核 2 GB，已开启 swap，域名使用腾讯云 EdgeOne。采用 **Nginx + systemd + 单实例 Go/SQLite + 单进程 Python OCR** 直接部署。本文件保留部署前的审阅方案，方案中的域名以 `api.example.com` 占位。2026-11-13 已按用户确认的最小安装原则实施，实际地址为 `https://libseat.leafzen.xyz`，HTTP 80 回源；完成情况、差异与验收边界见 [部署记录](deployment-report.md)。

## 运行关系

```mermaid
flowchart LR
    App[Android App] -->|HTTPS| Edge[EdgeOne API 域名]
    Edge -->|HTTPS 回源，手动源站证书| Nginx[ECS Nginx :443]
    Nginx -->|本机 HTTP| API[Go API + 定时执行器\n127.0.0.1:7790]
    API --> DB[(本地 SQLite)]
    API --> OCR[常驻 Python OCR\n127.0.0.1:7791]
    API -->|学校现有 HTTP 协议| School[图书馆预约接口]
```

Android 1.1.5 可以在“我的 → 自动预约 → 服务器”填写服务根地址，无需为部署域名重新编译 APK。手动预约继续由手机直接请求学校。

## 组件与资源

| 组件 | 部署方式 | 初始资源配置 |
|---|---|---|
| Nginx | 系统包，负责反向代理与 SSE | 初期 1 个 worker |
| Go API 与执行器 | 一个二进制，一个 systemd 服务 | `GOMAXPROCS=2`、`GOMEMLIMIT=192MiB`、`MemoryHigh=256M`、`MemoryMax=384M` |
| OCR | Python 虚拟环境，一个常驻进程 | `OCR_MODEL_THREADS=1`、`MemoryHigh=512M`、`MemoryMax=768M`，同一时间一次推理 |
| 任务队列 | Go 进程内执行，任务落库 | `WORKER_CONCURRENCY=1`，初期面向个人或少量用户 |
| 数据库 | 本地磁盘 SQLite，WAL 模式 | 一个 API 实例，写连接数 1 |
| 备份 | systemd timer 调用一致快照工具 | 上海时间每天 03:30；初期本地保留 7 天 |

以上内存设置是回收阈值和上限，不代表实际占用。开发机历史测量为 OCR 预热后约 212 MiB、API 空闲约 16 MiB；上线时复测峰值、换页情况与预约耗时。swap 用于缓冲短时压力，运行目标是避免持续换页。ECS 不承担 Go 编译、Flutter 构建或 Python 原生依赖源码编译。

## 域名、证书与 EdgeOne

使用独立 API 子域名，例如 `api.example.com`，由 EdgeOne 回源到 ECS。首选 **HTTPS 回源 + 手动安装源站证书**：手机到 EdgeOne、EdgeOne 到 ECS 两段均使用 HTTPS；不部署自动签证书服务。源站证书须覆盖回源 Host/SNI，开启 EdgeOne 的源站证书校验，并记录到期时间供手动更新。

若采用完全不维护源站证书的方式，可改为 HTTP 回源到 80，使用现有 Nginx 示例；这会使 EdgeOne 到 ECS 的登录和 API 流量通过未加密连接传输。EdgeOne 的边缘证书不会自动加密这段回源链路。

EdgeOne 配置要匹配原生 App 的动态 API：

- `/api/*`、`/health/*` 禁用缓存，保留鉴权和业务请求头。
- `/api/v1/events` 透传 SSE，避免缓冲和压缩；断线后 App 按事件游标恢复，前台刷新仍会查询结果。
- API 路径不套用需要浏览器执行 JavaScript 的验证挑战。
- 回源地址、协议、端口、Host 与 TLS SNI 和 Nginx 一致。
- ECS 源站端口仅允许 EdgeOne 官方当前回源网段访问；SSH 允许实际管理来源。7790、7791 只监听回环。
- `/health/ready` 和 `/metrics` 仅作内部运维接口，继续要求 `OPS_TOKEN`。

## 文件与持久化

| 路径 | 内容 |
|---|---|
| `/opt/libseat/bin/` | `server`、`migrate`、`backup`、`keygen` |
| `/opt/libseat/ocr/` | OCR 代码与固定版本依赖清单 |
| `/opt/libseat/.venv/` | 与 ECS 系统及架构匹配的 Python 环境 |
| `/etc/libseat/libseat.env` | API 配置、数据库路径、加密密钥及内部 token，权限 0600 |
| `/etc/libseat/ocr.env` | OCR 需要的内部 token、监听和线程配置，单独保存 |
| `/var/lib/libseat/libseat.db` | 用户、加密凭证、重复规则、任务、预约结果、事件和提交日志 |
| `/var/backups/libseat/` | SQLite 在线一致快照 |
| `/etc/nginx/conf.d/libseat.conf` | 具体 API 域名及反向代理配置 |
| `/etc/nginx/certs/` | HTTPS 回源证书和私钥 |

服务使用独立 `libseat` 系统账号。运行文件与数据库分开，主密钥与数据库分开备份；旧项目根目录 `data/` 不参与部署。数据库使用一致快照工具，不能在运行中只复制 `.db` 文件而漏掉 WAL。

重复规则保存在服务器。手机离线后，服务器仍按所选星期在 06:30–07:00 的窗口触发当日预约，最终时段服从学校合法时间项。服务器重启后恢复任务；已提交但结果未知的操作只查询核验，不重复提交。修改规则影响之后生成的任务，已生成任务与成功预约保留。

## 部署前需完成的配置调整

审阅现有代码和示例发现以下具体事项，正式部署前完成并验证：

- 匿名接口目前按 `RemoteAddr` 限流，经 Nginx 后所有匿名用户会共用回环地址的额度。须补齐可信反向代理客户端 IP 处理，并验证伪造头和不同用户的隔离；具体 EdgeOne 转发头及可信网段以实际配置为准。
- API 与 OCR 示例目前读取同一环境文件。生成 OCR 专用环境文件及对应 systemd 配置，使 OCR 只拿到所需 token 和资源配置。
- 现有每日备份 timer 没有保留期清理。补充仅针对本服务备份目录的 7 天保留策略，并控制 journald/Nginx 日志体积。
- HTTPS 回源时生成具体 Nginx 配置并执行 `nginx -t`；源站证书可用性、Host/SNI 和 EdgeOne 不缓存规则逐项验证。

## 实施顺序与验收

1. 查看 ECS 系统、CPU 架构、Python 版本、磁盘、现有服务和端口；确认学校站点可从 ECS 访问，并检查 NTP 与上海时区。先完成网络和依赖可用性检查。
2. 在开发机完成上述配置兼容调整及对应测试，按服务器架构构建 Go 产物，整理带校验值的部署文件；ECS 上安装 Nginx 和 Python 环境，使用可用的二进制依赖包。
3. 创建服务用户、目录和服务器专用密钥，填写具体环境配置；启动 OCR，核对模型加载和实际内存，再启动 API、执行迁移并检查 live/ready。
4. 配置 Nginx、源站证书和 EdgeOne；验证域名 HTTPS、鉴权接口、SSE、缓存、端口和资源占用。执行一次备份并验证可以打开快照。
5. Android App 保存服务地址，通过用户指定的学校账号登录，读取和修改规则。真实自动预约试运行需要用户确定账号、房间与时段，再执行受控验收；服务健康不等于真实预约已验证。
6. 业务确认后启用重复规则，观察首次早晨执行的任务状态、耗时和 OCR 结果；重启服务后验证规则及结果仍可读取。

服务配置开机自启与故障重启。后续更新先做一致快照，在预约执行窗口以外优雅停止，替换二进制后启动；数据库迁移只向前，有新增迁移时回滚需要旧快照，并会影响快照之后的数据。

## 当前验证边界与待提供信息

Go 服务端完整自动预约链路已通过模拟学校测试，真实 OCR 有历史旧图离线验证，但尚未完成 Go 服务端对真实学校的自动预约验收。ECS 能否访问学校、当前验证码识别效果和 2 核 2 GB 的实际负载，需要在目标机器上验证。

服务器预约结果在重新打开 App 后同步到首页和 Android 实况通知。当前没有原生后台推送，App 完全退出期间新生成的结果不能立即送到手机锁屏；此前同步的通知时间线由 Android 维护。

上述是审阅时的待提供信息。SSH、系统与架构、API 子域名及回源方式已在实际部署中确定；服务器基础部署与密钥异地备份已完成，实际验证边界以 [部署记录](deployment-report.md) 为准。

实施参考：[ECS 部署说明](../backend-go/docs/ecs-edgeone.md)、[现有 Nginx 示例](../backend-go/deploy/nginx.conf)、[systemd 配置](../backend-go/deploy/systemd/)、[验证记录](../backend-go/docs/validation.md)。
