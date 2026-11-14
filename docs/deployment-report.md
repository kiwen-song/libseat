# 座约 ECS 部署记录 · 2026-11-13

**服务已部署并通过基础验收。** App 使用根地址 **https://libseat.leafzen.xyz**，在 **我的 → 自动预约 → 服务器** 保存，不追加 `/api/v1`。浏览器访问根地址会转到公开健康检查。

最后服务器检查时间：2026-11-13 16:56，Asia/Shanghai。

## 最小安装的实际结果

目标：`song@aliyun-bj.260776.xyz`，阿里云 ECS，Debian 13，x86_64，2 核，约 1.7 GiB 可见内存，已有 4 GiB swap。

系统包只新增两个，版本均为 `1.26.3-3+deb13u10`：`nginx`、`nginx-common`。安装前刷新了 APT 索引，使用 `--no-install-recommends --no-upgrade`，没有升级或移除其他系统包。

复用现有 Python 3.13.5、pip 25.1.1、systemd、logrotate 和 chrony。Python 使用 `venv --without-pip` 与系统 `pip --python`，没有补装 venv 包或虚拟环境内的 pip。Go 1.27.3 在开发电脑构建 Linux amd64 静态二进制，ECS 只运行 `server`、`migrate`、`backup`、`keygen`。

OCR 的 8 个 Python 依赖通过 wheel 离线安装并验证 SHA-256，没有源码编译。完整固定版本与 wheel 校验在 [Python 3.13 amd64 依赖清单](../backend-go/deploy/ocr-linux-amd64-py313.lock)。

保留现有上海时区、NTP、swap、SSH、系统防火墙与云安全组。没有修改 Nginx 主配置或默认站点；部署前后两个文件的 SHA-256 一致。Nginx worker 沿用发行版的 `auto`，这台机器运行两个 worker；日志沿用已有的发行版 logrotate。

## 当前运行关系

| 组件 | 监听 / 保存位置 | 运行方式 |
|---|---|---|
| EdgeOne | `https://libseat.leafzen.xyz` | 公网 HTTPS，证书有效，已验证 TLS 1.3 |
| Nginx | ECS HTTP 80 | 新增 `/etc/nginx/conf.d/libseat.conf` |
| Go API 与执行器 | `127.0.0.1:7790` | `libseat-api.service`，开机自启 |
| OCR | `127.0.0.1:7791` | `libseat-ocr.service`，开机自启 |
| SQLite | `/var/lib/libseat/libseat.db` | WAL、本地磁盘、一个 API 实例 |
| 数据库快照 | `/var/backups/libseat/` | 上海时间每天 03:30，成功后清理已满七天的本服务快照 |

EdgeOne **以 HTTP 80 回源**。App 到 EdgeOne 使用 HTTPS；EdgeOne 到 ECS 这一段没有 TLS。源站没有安装证书或自动签证书工具。当前 EdgeOne 域名证书到期时间为 2027-02-10 23:59:59 UTC，由 EdgeOne 侧管理。

Nginx 同时匹配 `libseat.leafzen.xyz` 和 `aliyun-bj.260776.xyz`，后者继续直接指向 ECS 用于 SSH。实际站点配置保存在 [Nginx 配置](../backend-go/deploy/nginx.libseat.leafzen.xyz.conf)。

## 应用文件、权限与资源

新增独立系统账号 `libseat`（UID 999），API 与 OCR 均以此账号运行，不能交互登录。文件位置：

- `/opt/libseat/bin/`：四个 Go 二进制及 `check-health` 运维脚本。
- `/opt/libseat/ocr/`、`/opt/libseat/.venv/`：OCR 代码、模型及专用环境，运行文件归 root 所有。
- `/etc/libseat/libseat.env`、`/etc/libseat/ocr.env`：root 所有，0600；配置目录 0700。由 systemd 分别注入环境。
- `/var/lib/libseat/`、`/var/backups/libseat/`：libseat 所有，0700；服务 `UMask=0077`。
- `/etc/systemd/system/libseat-{api,ocr,backup}.service`、`libseat-backup.timer`：本服务的四个单元文件。

OCR 环境只包含内部 OCR token、监听地址和线程配置，未取得 API 主密钥、幂等密钥或运维 token。

API 配置 `GOMAXPROCS=2`、`GOMEMLIMIT=192MiB`、`WORKER_CONCURRENCY=1`；OCR 模型与数值库线程均限制为 1。systemd API 内存高水位 / 硬上限为 256 / 384 MiB，OCR 为 512 / 768 MiB。

最后空闲负载测量：API RSS 约 **21 MiB**，OCR RSS 约 **223 MiB**；整机已用约 500 MiB，可用约 **1.2 GiB**，swap 使用 **0**。应用运行目录约 403 MiB，数据库含 WAL 约 916 KiB，首个备份约 388 KiB。这是部署时的空闲测量，真实早晨预约的峰值与耗时尚未验收。

服务器安装暂存目录及上传的 wheel/压缩包已清理。

## 验证结果

- 本地完整 `make check` 通过：Go fmt、vet、测试、race、生成文档一致性、6 项 Python OCR 测试与 OpenAPI 校验。新增测试验证可信代理的 IP 隔离和伪造、重复、非法转发头不会绕过限流。
- ECS 成功加载 OCR 两个识别模型和检测模型，预热完成；目标 Python 3.13 环境的 6 项 OCR 测试通过。
- ECS 无账号访问学校首页返回 HTTP 200。没有读取、导入项目根目录 `data/`，没有使用历史账号或密码。
- 公开 `/health/live` 返回 200；内部 `/health/ready` 和 OCR health 返回 200，数据库、OCR 与执行器均就绪。
- 经 EdgeOne，`/api/v1/capabilities` 返回 200，包含 `manual`、`auto` 和最长 360 分钟能力。
- 未登录的个人资料、任务与事件接口返回 401。携带测试无效 Bearer 的 GET 与 POST 都返回 `APP_SESSION_EXPIRED`，确认鉴权头和 POST 到达 API，没有执行学校业务操作。
- 连续请求相同 capabilities URL，各自请求 ID 正确，响应为 `Cache-Control: no-store`，EdgeOne 均为 `MISS`，未观察到缓存命中。Android 使用的 Dart User-Agent 也能正常访问。
- 公网 `/health/ready`、`/metrics` 返回 403；7790、7791 实际仅监听回环。
- OCR 与 API 分别重启后，所有本机健康检查恢复正常；SQLite 文件保留，完整性检查为 `ok`。
- 手动触发备份成功，`libseat-20261113-164745.db` 为 397,312 字节，SQLite `quick_check=ok`。每日 timer 的下一次执行为 2026-11-14 03:30 上海时间。备份服务一次执行后显示 inactive 是正常状态。

公网检查证据：[初次检查](deployment/20261113-public.json)、[重启后检查](deployment/20261113-public-final.json)。运行文件校验：[SHA-256](deployment/20261113-runtime-sha256.txt)。

## 密钥备份与运维

主密钥配置已单独备份到开发电脑，目录与文件权限分别为 0700、0600，内容与服务器对应文件一致：

```text
/home/song/.local/share/libseat-deployment/aliyun-bj-20261113/private-config.tar
```

该备份包含 `libseat.env` 与 `ocr.env`，属于秘密文件，不应公开或放进项目仓库。主密钥丢失后无法解密已保存的学校凭证；数据库快照与此配置备份需要分别保管。

服务器上可直接运行：

```bash
sudo /opt/libseat/bin/check-health
systemctl status libseat-api libseat-ocr libseat-backup.timer
sudo systemctl start libseat-backup.service
```

`check-health` 只输出状态，在内部读取 token，不把 token 放进命令行或输出。源文件在 [check-health.py](../backend-go/deploy/check-health.py)。

## 当前边界

这次验收覆盖部署与基础运行，**未用真实学校账号登录或创建真实预约**。周期规则、跨重启恢复及完整预约状态机已有模拟学校测试；真实验证码识别成功率、真实预约、登录后的 EdgeOne SSE 长连接和 Android 通知仍须用你的账号实际验证。

App 1.1.5 保存服务器地址后，重复规则由服务器持久化并执行，手机退出不影响已保存规则。重新打开 App 时同步确认的预约到首页与 Android 实况通知；当前没有原生后台推送，App 完全退出期间的新结果不能立即推送到锁屏。

匿名限流只信任本机 Nginx 覆盖的 `X-Real-IP`，不信任任意客户端转发头。尚未取得 EdgeOne 此站点的官方回源网段，因此 Nginx 保留可靠的连接 IP；**未登录配额会按 CDN 回源节点共用，已登录配额按用户独立计算**。若需要按真实客户端 IP 隔离匿名配额或限制源站仅允许 EdgeOne，须先从 EdgeOne 源站防护导出专用回源网段，再添加本服务的代理信任配置与对应安全组规则。本次没有盲目信任所有转发头，也没有调整全局防火墙。

后续操作参考 [ECS/EdgeOne 说明](../backend-go/docs/ecs-edgeone.md) 与 [运维手册](../backend-go/docs/operations.md)。
