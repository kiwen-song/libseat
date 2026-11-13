# 运维手册

适用于单台 Linux 主机（目标规格 2 核 2 GB）。本版只支持单实例 + 本地磁盘 SQLite；不要让两个 API 进程共用一个数据库文件，也不要把数据库放在 NFS/SMB 等网络文件系统上。

阿里云 ECS 2 核 2 GB、使用 EdgeOne 且无需自动签证书时，推荐按 [ecs-edgeone.md](ecs-edgeone.md) 使用 Nginx + systemd 直接部署。下文保留通用部署方式。

## 1. 组件

| 进程 | 作用 | 默认监听 |
|---|---|---|
| `server`（Go） | HTTP API + 持久化任务执行器（同进程） | `127.0.0.1:7790` |
| `ocr/server.py`（Python） | 常驻 ddddocr 验证码识别，启动时加载一次模型 | `127.0.0.1:7791` |
| Caddy / Nginx | HTTPS 终止、SSE 透传 | 443 |

本机实测（WSL2，非 2C2G 限制环境）：OCR 预热后 RSS 约 212 MiB，单字点选约 0.55 s/次、登录约 25 ms/次；Go API 空闲 RSS 约 16 MiB。这些数字只说明数量级，**不是**廉价云服务器上的保证，上线前请在目标机器复测（见 [validation.md](validation.md)）。

## 2. 准备密钥

```bash
# 在仓库根目录执行
(umask 077; go run ./cmd/keygen > /tmp/libseat-keys.env)   # MASTER_KEY、IDEMPOTENCY_HMAC_KEY、OPS_TOKEN、OCR_INTERNAL_TOKEN
```

- 把输出合并进 `.env`（compose）或 `/etc/libseat/libseat.env`（systemd），文件权限 `0600`。systemd 环境文件由 root 保存和读取；OCR 使用独立 `/etc/libseat/ocr.env`，只取得它所需的内部 token 与资源配置。
- **主密钥与数据库分开备份**。丢失 `MASTER_KEY` 后，已保存的学校密码/token 无法解密：服务会失败关闭（返回 `KEY_UNAVAILABLE`），用户需重新登录并重新授权保存凭证。
- `IDEMPOTENCY_HMAC_KEY` 必须与 `MASTER_KEY` 不同；更换它会使在途的幂等指纹失配（同键请求返回 `IDEMPOTENCY_CONFLICT`），应在无活动任务时更换。

### 主密钥轮换

1. 生成新密钥；把旧密钥移入 `MASTER_PREVIOUS_KEYS`，例如 `{"v1":"<旧 base64>"}`，新密钥设为 `MASTER_KEY`，`MASTER_KEY_ID=v2`。
2. 重启。新写入使用 `v2`；旧记录凭 `key_id` 用旧密钥解密。
3. 本版**没有**批量重加密命令。旧记录在用户更新凭证或学校会话刷新时才会以新密钥重写。只有确认 `encrypted_credentials`、`device_credentials` 中不再有旧 `key_id` 后才能删除旧密钥：

```bash
sqlite3 /var/lib/libseat/libseat.db "SELECT key_id, count(*) FROM encrypted_credentials GROUP BY key_id; SELECT key_id, count(*) FROM device_credentials GROUP BY key_id;"
```

## 3. 部署方式 A：Docker Compose

```bash
# 在仓库根目录执行
cp .env.example .env && $EDITOR .env      # 填入 keygen 输出；OCR_URL 由 compose 覆盖为 http://ocr:7791
docker compose build
docker compose up -d
docker compose ps                          # 两个服务都应为 healthy
curl -s http://127.0.0.1:7790/health/live
curl -s -H "Authorization: Bearer $OPS_TOKEN" http://127.0.0.1:7790/health/ready
```

- `api` 镜像基于 distroless `nonroot`，`ocr` 以 UID 10001 运行；根文件系统只读，数据在 volume `libseat-data`（容器内 `/data`）。
- OCR 只在 `internal` 网络中，不映射端口；API 只映射到宿主机回环 `127.0.0.1:7790`，由宿主机反代对外。
- API 进程启动时自动执行迁移；也可单独运行 `docker compose run --rm --entrypoint /usr/local/bin/libseat-migrate api`。
- 资源限制：API 512 MiB / 1 CPU，OCR 1 GiB / 1 CPU，2 GB 机器上给系统留出余量。`OCR_MODEL_THREADS` 默认 1。

## 4. 部署方式 B：systemd

```bash
# 构建（任意 Go 1.27.3 环境，无需 CGO）
make build                                # 在仓库根目录执行，产物在 bin/
sudo useradd --system --home /var/lib/libseat --shell /usr/sbin/nologin libseat
sudo install -d -o libseat -g libseat -m 0700 /var/lib/libseat /var/backups/libseat
sudo install -d /opt/libseat/bin /etc/libseat
sudo install bin/server bin/migrate bin/backup /opt/libseat/bin/
sudo cp -r ocr /opt/libseat/ocr
sudo python3 -m venv --without-pip /opt/libseat/.venv && sudo python3 -m pip --python /opt/libseat/.venv/bin/python install -r /opt/libseat/ocr/requirements.txt
sudo install -o root -g root -m 0600 .env /etc/libseat/libseat.env   # DATABASE_PATH=/var/lib/libseat/libseat.db
sudo install -o root -g root -m 0600 deploy/ocr.env.example /etc/libseat/ocr.env
# 填入与 API 相同的 OCR_INTERNAL_TOKEN，OCR 不取得 API 主密钥。
sudoedit /etc/libseat/ocr.env
sudo cp deploy/systemd/*.service deploy/systemd/*.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now libseat-ocr libseat-api libseat-backup.timer
```

`libseat-api.service` 在 `ExecStartPre` 中运行迁移；`KillSignal=SIGTERM` + `TimeoutStopSec=45`：收到 SIGTERM 后停止领取新任务，HTTP 最多等待 10 秒，进行中的执行最多等待 30 秒后在安全检查点停止；已发出的学校请求靠 ledger 在重启后核验。

systemd 示例为 API 设置 `MemoryHigh=256M` / `MemoryMax=384M`，OCR 设置 `512M` / `768M`。2 核 2 GB 使用 `.env.example` 中的 `WORKER_CONCURRENCY=1`、`OCR_MODEL_THREADS=1` 和 `GOMEMLIMIT=192MiB`。

## 5. HTTPS 反向代理

示例：[`deploy/Caddyfile`](../deploy/Caddyfile)、[`deploy/nginx.conf`](../deploy/nginx.conf)。要点：

Nginx 示例使用 EdgeOne HTTP 回源并监听 80；App 到 EdgeOne 使用 HTTPS。HTTPS 回源的手动证书配置见 [ECS 说明](ecs-edgeone.md)。

- **SSE 不缓冲、不压缩、长读超时**：Caddy `flush_interval -1`；Nginx `proxy_buffering off`、`gzip off`、`proxy_read_timeout 1h`。Go 侧已设置 `X-Accel-Buffering: no`，HTTP `WriteTimeout=0`（每次写事件单独 5 秒写超时），并每 15 秒发心跳。
- **访问日志不记录查询串**：SSE 票据在 `?ticket=` 中，示例日志格式去掉了查询串、`Authorization` 和 `X-Challenge-Token`。
- `/health/ready`、`/metrics` 只对内网开放，同时仍要求 `OPS_TOKEN`。`/health/live` 可给负载均衡探测。
- 学校上游是 HTTP（`LNU_BASE_URL`），这是学校站点的现状；服务端不会全局关闭 TLS 校验，App 与服务器之间必须是 HTTPS。
- 请求体上限 1 MiB，反代 `client_max_body_size 1m` 与之对齐。

## 6. 备份与恢复

SQLite 运行在 WAL 模式，**不能**在服务运行时直接复制 `libseat.db`（会漏掉 `-wal` 中的已提交数据）。使用一致快照：

```bash
# 在线一致快照（VACUUM INTO，目标文件必须不存在，权限 0600）
DATABASE_PATH=/var/lib/libseat/libseat.db /opt/libseat/bin/backup --output /var/backups/libseat/libseat-$(date +%F).db
# compose：
docker compose exec api /usr/local/bin/libseat-backup --output /data/backup-$(date +%F).db
```

`deploy/systemd/libseat-backup.timer` 每天 03:30 执行一次。把快照与主密钥分别拷到不同的异地位置，并定期清理旧快照。

恢复：

```bash
sudo systemctl stop libseat-api
sudo -u libseat mv /var/lib/libseat/libseat.db /var/lib/libseat/libseat.db.broken
sudo -u libseat rm -f /var/lib/libseat/libseat.db-wal /var/lib/libseat/libseat.db-shm
sudo -u libseat cp /var/backups/libseat/libseat-2026-11-06.db /var/lib/libseat/libseat.db
sudo systemctl start libseat-api      # 迁移校验 checksum；重启恢复会接管非终态任务
```

恢复到旧快照意味着快照之后的学校写操作 ledger 丢失：服务器无法再核验那段时间发出的预约/取消。恢复后请让用户在 App 中核对“当前预约”，必要时对相关账号执行 `POST /reservations/{id}/sync`。

## 7. 升级与回滚

- 迁移为版本化 SQL（`migrations/*.sql`，嵌入二进制），记录在 `schema_migrations` 并校验 checksum；已应用的迁移文件被修改时启动失败。
- 迁移**只向前**，没有 down 脚本，也不提供自动回退。升级前先做第 6 节的快照。
- 回滚步骤：停服务 → 换回旧二进制 → 若新版本添加过迁移，则恢复升级前的快照（会丢失升级后的数据，见上文）。仅在新版本没有新增迁移时可以直接换回旧二进制。
- 升级时先 `systemctl stop`（或 `docker compose stop`）等待优雅关闭完成，再替换；重启后执行器会扫描所有非终态任务、`submitting` ledger 只做核验不重发。

## 8. 日志、指标与告警

- 日志为 `slog` JSON，输出到 stdout（journald / docker logs）。日志不包含学校账号密码、学校 token、签名、验证码图片和带 token 的 URL；排查时以 `request_id`、`operation`、`error_code` 关联。
- `GET /metrics`（Prometheus 文本，`Authorization: Bearer $OPS_TOKEN`）：请求耗时、错误计数、provider 调用耗时与错误、OCR 耗时与 solved/abstained 计数、`libseat_queue_*` 队列深度（含 reconciling 数量）、`libseat_worker_ready`。标签不含学号、任务 ID 等高基数字段。

建议告警：

| 条件 | 含义 |
|---|---|
| `/health/ready` 非 200 持续 2 分钟 | 数据库、执行器或（必需的）OCR 不可用 |
| reconciling 队列长期 > 0 | 学校写操作结果未确认，检查学校网络 |
| provider 错误计数突增 | 学校接口变化、签名失败或网络问题 |
| OCR abstained 比例升高 | 验证码样式可能变化，自动任务会失败并通知用户 |
| 磁盘使用 > 80% | SQLite 与备份空间 |

## 9. 时钟与学校网络排查

- **时钟**：任务按绝对时间（UTC 存储）执行，主机必须启用 NTP（`timedatectl` 显示 `System clock synchronized: yes`）。执行器每 `TASK_SCAN_INTERVAL` 扫描数据库并在临近 `run_at` 时用精确定时器，系统时钟跳变后以数据库中的时间为准重新计算。
- **时区**：`TZ` 是默认任务时区；学校日期总是按 `Asia/Shanghai` 解释。容器镜像内置 zoneinfo。
- **学校不可达**：`curl -sv --max-time 5 http://libseat.lnu.edu.cn/ -o /dev/null` 检查连通（不要附带账号信息）。若校外网络无法访问，需要部署在可访问学校站点的网络中。
- **签名/协议错误**（`UPSTREAM_PROTOCOL_ERROR`、`SCHOOL_AUTH_FAILED` 激增）：学校可能更新了前端参数，对照学校 Web 客户端的公开协议与 `internal/provider/lnu/`，更新 `LNU_HMAC_SECRET`、`LNU_AES_KEY`、`LNU_AES_IV`。
- **OCR 故障**：`curl -s -H "Authorization: Bearer $OCR_INTERNAL_TOKEN" http://127.0.0.1:7791/internal/healthz`。OCR 不可用时人工验证码仍可用，自动任务会按预算失败并通知。

## 10. 安全清单

- [ ] `.env` / `libseat.env` 权限 0600，未进入版本库或镜像（`.dockerignore` 已排除）。
- [ ] API 与 OCR 只监听回环或容器内网，公网只暴露反代 443。
- [ ] `OPS_TOKEN` 只给运维；`/health/ready`、`/metrics` 在反代层限制来源。
- [ ] 主密钥异地单独备份，并验证可以用快照 + 密钥在另一台机器上恢复。
- [ ] 主机启用 NTP 与自动安全更新。
