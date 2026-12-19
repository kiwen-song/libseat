# libseat Rust server

最新复查结果见 [2026-12-19 完整复查报告](../docs/rust-review-20261219.md)。最低 Rust 版本为 1.89。

原生 Rust API、预约执行器、周期调度和运维工具，覆盖原服务的 87 个接口。运行时不调用 Go 程序，也没有 Go 转发或兼容进程。现有 App 使用相同的 `/api/v1` 接口。

已部署到 `aliyun-bjs`，性能对照与验证见 [全量迁移报告](../docs/rust-migration-report.md)。

SQLite 表结构、访问令牌哈希、刷新令牌 family、分页 HMAC 和 AES-256-GCM 凭据格式保持兼容。第五个迁移仅增加队列和暂停任务的索引。OCR 使用现有独立识别服务。

## 构建和运行

```sh
cargo test --locked
cargo clippy --all-targets --locked -- -D warnings
cargo build --release --locked
./target/release/libseat-server serve
```

环境变量沿用现有生产配置，见 [配置实现](src/runtime_config.rs)。数据库默认 `var/libseat.db`，监听默认 `127.0.0.1:7790`。必须设置 `MASTER_KEY`、`IDEMPOTENCY_HMAC_KEY` 和 `OPS_TOKEN`。主密钥和幂等密钥为不同的 32 字节 base64 密钥。`RUST_DB_READERS` 默认 4，可配置为 1–8。

部署目标的 CPU 已验证支持 x86-64-v3，生产构建使用 `RUSTFLAGS='-C target-cpu=x86-64-v3'`。其他机器不应直接使用这个二进制，需按其 CPU 重新构建。

## 运维

```sh
libseat-server migrate
libseat-server audit
libseat-server probe
libseat-server retry-task TASK_ID
libseat-server backup
libseat-server backup --output /var/backups/libseat/snapshot.db
libseat-server healthcheck
libseat-server keygen
```

`probe` 使用只读数据库解密已有会话，检查学校会话和预约验证码接口，仅输出脱敏账号和错误码。`retry-task` 通过既有任务重试逻辑创建一个五分钟执行窗口的新任务，保留原预约安排，并检查原任务状态和学校提交账本；同一旧任务重复调用使用同一幂等键。

2026-12-19 预约验证码请求及重试修复见 [故障修复记录](../docs/rust-captcha-fix.md)。

`audit` 只输出凭据格式验证结果和数量。`backup` 使用 SQLite `VACUUM INTO` 创建一致快照并执行 `quick_check`。现有 systemd 备份 timer 可以继续使用 [Rust 备份单元](deploy/libseat-backup.service)。密钥应另行备份。

## 执行和性能

SQLite 使用 WAL、FULL 同步级别、单写入线程和有界读取队列。账号租约、资源 fence 和持久化提交记录共同保护预约写入；不确定结果只核对，不重发学校写操作。取消在发送前检查，已经进入结果核对的任务不会自动取消学校预约。

活跃任务使用部分索引，暂停任务按截止时间索引。任务列表在保留权限校验、签名分页和查询过滤的前提下直接编码 SQLite 公共 JSON 列，避免重复解析。密码和内部执行数据不进入这个路径。

压测使用 [合成数据脚本](scripts/benchmark.py)，2048 个用户、40960 个暂停任务，16 条持久连接、每项 5 秒、3 轮。原 Go 基线和 Rust 进程各使用同一服务器的一颗 CPU，客户端使用另一颗 CPU。原基线仅在对照测试时运行，正式部署不保留 Go 程序。

当前 API 契约存于 [contract.json](src/contract.json)，接口说明见 [OpenAPI](api/openapi.yaml)。原 Go 代码已从工作目录移除；历史版本仍可在 Git 历史中查阅。
