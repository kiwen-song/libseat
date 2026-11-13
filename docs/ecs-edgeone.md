# 阿里云 ECS 2 核 2 GB + EdgeOne 部署

推荐 **Nginx + systemd + Go/SQLite + 单进程 OCR**。不需要 Docker、宝塔或 1Panel。App 使用 `https://api.example.com` 连接 EdgeOne，自动预约由 ECS 的 Go 执行器负责，手机退出或离线不影响已经保存的规则。

Linux amd64/Python 3.13 提供带 SHA-256 的 [Python 依赖锁定文件](../deploy/ocr-linux-amd64-py313.lock)。实际域名、源站、密钥和运行数据由各部署者独立配置，仓库仅提供通用模板。

Nginx 和 Caddy 都能满足这个规模的反向代理需求。你已经使用 EdgeOne，并且不需要自动签发证书，Nginx 的少量静态配置就够用；这项选择的主要依据是部署方式，二者的空闲资源差异不会是这台机器的主要负担。OCR 模型和同时执行的任务数更需要控制。

## 资源配置

使用 [`.env.example`](../.env.example) 和 [`deploy/systemd/`](../deploy/systemd/) 的配置：

| 项目 | 建议值 | 用途 |
|---|---|---|
| `WORKER_CONCURRENCY` | `1` | 同时只执行一个预约任务 |
| `OCR_MODEL_THREADS` | `1` | 模型限制为一个推理线程，模型只加载一次 |
| `GOMAXPROCS` | `2` | Go 使用两核 |
| `GOMEMLIMIT` | `192MiB` | Go 的 GC 软内存目标 |
| API `MemoryHigh` / `MemoryMax` | `256M` / `384M` | systemd 内存回收阈值 / 硬上限 |
| OCR `MemoryHigh` / `MemoryMax` | `512M` / `768M` | 给 Python 模型留出余量 |

SQLite 使用本地磁盘和单实例。虚拟内存可以缓解短时内存压力，但频繁换页会拖慢验证码识别；在 ECS 上用 `free -h`、`vmstat 1` 和 `systemctl status libseat-api libseat-ocr` 观察实际占用。此前开发机 OCR 预热后约 212 MiB，API 空闲约 16 MiB，ECS 的实际值需要以运行结果为准。

## 直接运行服务

以下以 Ubuntu / Debian 为例。可以在开发电脑构建 Linux 二进制后上传到服务器，让 ECS 只运行服务，不承担 Go 编译的峰值内存：

```bash
# 在开发电脑的仓库根目录构建，按 ECS 架构选择 amd64 或 arm64
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -o bin/ ./cmd/...
# 将 bin/、ocr/、deploy/ 和 .env.example 上传到 ECS 的暂存目录
```

先检查 ECS 已安装的软件、端口和服务。复用现有 Python、pip、Nginx、systemd、时区和 swap，不做全局升级。以下以尚未安装 Nginx、已有 Python 和 pip 的主机为例，只安装缺少的组件：

```bash
sudo apt-get update
sudo apt-get install --no-install-recommends --no-upgrade -y nginx
sudo useradd --system --home /var/lib/libseat --shell /usr/sbin/nologin libseat
sudo install -d -o libseat -g libseat -m 0700 /var/lib/libseat /var/backups/libseat
sudo install -d /opt/libseat/bin /etc/libseat
sudo install bin/server bin/migrate bin/backup bin/keygen /opt/libseat/bin/
sudo cp -r ocr /opt/libseat/ocr
sudo python3 -m venv --without-pip /opt/libseat/.venv
sudo python3 -m pip --python /opt/libseat/.venv/bin/python install --only-binary=:all: --no-cache-dir -r /opt/libseat/ocr/requirements.txt
sudo install -o root -g root -m 0600 .env.example /etc/libseat/libseat.env
sudo install -o root -g root -m 0600 deploy/ocr.env.example /etc/libseat/ocr.env
sudo sh -c 'umask 077; /opt/libseat/bin/keygen > /etc/libseat/generated-keys.env'
sudoedit /etc/libseat/libseat.env
```

把 `generated-keys.env` 的秘密填入 `libseat.env`，并设置 `DATABASE_PATH=/var/lib/libseat/libseat.db`。保留 `HTTP_ADDR=127.0.0.1:7790`、`OCR_URL=http://127.0.0.1:7791` 和上面的低资源配置。`ocr.env` 只填写相同的 `OCR_INTERNAL_TOKEN`、OCR 监听与线程配置，不放 API 的主密钥、幂等密钥或运维 token。systemd 读取 root 所有的环境文件后向各进程注入所需配置。主密钥与数据库分别备份。

已有系统 pip 时，`venv --without-pip` 加 `pip --python` 可以省去 `python3-venv` 和虚拟环境内额外的 pip 安装。若这两个命令在目标系统不可用，再补充缺失组件。优先在本机按目标 Python 版本和架构下载 wheel 后上传，使用 `--no-index --find-links` 离线安装，避免 ECS 编译依赖。

```bash
sudo install deploy/systemd/*.service deploy/systemd/*.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now libseat-ocr libseat-api libseat-backup.timer
curl --fail http://127.0.0.1:7790/health/live
sudo journalctl -u libseat-api -u libseat-ocr -n 50 --no-pager
```

可以将 [`deploy/check-health.py`](../deploy/check-health.py) 安装为 `/opt/libseat/bin/check-health`（0755，root 所有），使用 `sudo /opt/libseat/bin/check-health` 同时验证 API 存活、数据库/执行器/OCR 就绪状态。脚本内部读取 token，只输出健康状态，不把 token 放进命令行或终端输出。

API 启动前会校验迁移。任务和周期规则保存在 `/var/lib/libseat/libseat.db`，重启会恢复待执行任务；结果不确定的预约只核验，不重复提交。

备份 timer 明确使用上海时间每天 03:30，成功生成一致快照后，仅清理 `/var/backups/libseat/` 第一层中匹配本服务快照名称、已满七天的普通文件。现有系统时区和全局日志配置无需修改；Nginx 日志沿用发行版提供的 logrotate。

## Nginx 与 EdgeOne

EdgeOne 的域名证书覆盖 **App → EdgeOne**。**EdgeOne → ECS** 使用哪种协议，需要在回源设置中明确选择：

| 回源方式 | ECS 的 Nginx 配置 | ECS 是否需要证书 |
|---|---|---|
| HTTP | 监听 80，使用仓库的 `nginx.conf` | 不需要；这段回源链路不加密 |
| HTTPS | 监听 443，配置源站证书并启用 EdgeOne 的证书校验 | 需要手动安装有效的源站证书；不要求自动签发 |

对于 HTTP 回源，复制 [`deploy/nginx.conf`](../deploy/nginx.conf) 到发行版 Nginx 的 `http {}` include 目录，例如 `/etc/nginx/conf.d/libseat.conf`，把 `api.example.com` 改为自己的域名。ECS 安全组只允许 EdgeOne 当前公布的回源 IP 网段访问源站端口；7790、7791 不对公网开放。SSH 保留自己的管理来源。

API 的 `TRUSTED_PROXY_CIDRS=127.0.0.1/32,::1/128` 只信任本机 Nginx。Nginx 覆盖 `X-Real-IP` 和 `X-Forwarded-For`，不透传客户端伪造值；接入 EdgeOne 后，在本服务的 `server {}` 中配置官方当前回源网段的 `set_real_ip_from`、`real_ip_header X-Forwarded-For` 与 `real_ip_recursive on`，再将已验证的 `$remote_addr` 交给 API。不要用 `0.0.0.0/0` 信任任意转发来源。

若选择 HTTPS 回源，把同一个 `server {}` 的 `listen 80;` 改成以下配置，上传自己的证书和私钥：

```nginx
listen 443 ssl;
ssl_certificate     /etc/nginx/certs/libseat-fullchain.pem;
ssl_certificate_key /etc/nginx/certs/libseat-privkey.pem;
```

不需要 certbot，也不需要 Caddy。证书要覆盖回源域名，并在到期前手动更新。ECS 安全组相应允许 EdgeOne 回源 IP 访问 443。

```bash
sudo nginx -t
sudo systemctl enable --now nginx
sudo systemctl reload nginx
```

在 EdgeOne 中设置：

1. 为 API 域名启用对外 HTTPS，回源地址指向 ECS，协议和端口与 Nginx 一致；Host 使用 Nginx 配置的域名。
2. `/api/*` 和 `/health/*` 设置为不缓存。账号、预约结果和事件属于动态数据，不能共用 CDN 缓存。
3. `/api/v1/events` 透传 SSE，不缓冲或压缩。Nginx 已关闭缓冲并配置长读超时；EdgeOne 若断开长连接，App 会重连，按事件游标补齐，恢复前台时也会重新查询结果。

App 中打开 **我的 → 自动预约 → 服务器**，保存 `https://api.example.com`。地址长久保存在本机，关闭 App 或退出登录后仍保留，修改地址或清除 App 数据时才会改变。登录凭证保存在 Android 安全存储。

## 重复任务与结果

选择星期和自习开始、结束时间并保存后，服务器保留这条周期规则。每个选定的星期都预约当日座位，通常在上海时间 06:30–07:00 内选择一个时刻触发；若自习早于 07:00 开始，触发窗口会缩小到开始之前。相同规则和日期的触发时刻保持稳定，并写入 SQLite，重启和重新查看不会再次抽取或生成重复任务。

每次自习为 1–6 小时，起止时间在同一天；最终可预约时段仍须满足学校返回的合法时间项。改变规则只影响之后生成的任务，已经预约成功的座位需要通过首页管理。

第二天重新打开 App，或从后台回到前台，会查询服务器确认的预约，首页显示座位、开始与结束时间。即使当前选择手动服务，也会同步已经连接的服务器结果；手机直连学校与服务器的登录和偏好仍分别保存。两条服务读到同一次学校预约时，只显示一张卡片，优先使用手机刚读到的学校状态。

Android 通过“预约实况”持续通知显示座位和时段，支持的 Android 16 / 厂商系统可以显示在系统胶囊、超级岛或流体云，锁屏也可显示。用户需要允许系统通知；厂商实况开关在 **我的 → 实况通知 → 系统设置** 中配置。小胶囊空间有限，完整座位与时段在展开的实况卡片中显示。

本版没有后台原生推送：App 完全退出期间，服务器仍会预约，新结果在重新打开 App 后同步到通知；已经同步过的通知时间线由 Android 闹钟维护，App 退到后台后倒计时仍运行。
