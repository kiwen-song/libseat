# 座约 (Zuoyue)

辽宁大学图书馆座位预约应用与全栈 Rust 自动预约服务。

- **Flutter Android 客户端** (`app/` · `1.1.6+8`)：原生便当盒界面，支持手动直连学校与自动预约服务，冷启动秒开缓存 + SSE 实时同步 + Android 实况通知。
- **Rust 服务端** (`backend-rust/`)：基于 Axum + Tokio + SQLite WAL 的自动预约 API、任务规划器、持久化执行器、租约 fencing 与周期调度。
- **Rust OCR 服务** (`backend-rust/ocr-rust/`)：基于 `ort`（静态链接 ONNX Runtime 1.31）的独立验证码识别服务，零 Python 运行时依赖。

## 性能亮点

在 2048 用户 / 40960 暂停任务、单核 16 并发的同机基准测试中，相比原 Go 实现（完整数据见 [docs/rust-performance/summary.json](docs/rust-performance/summary.json)）：

| 工作负载 | Go RPS | Rust RPS | 提升倍数 | P95 延迟 | CPU/请求 |
|---|---:|---:|---:|---:|---:|
| 健康检查 `/health/live` | 4,606 | **7,497** | **1.63×** | 7.31 → **4.96 ms** | **-64.1%** |
| 用户查询 `/api/v1/me` | 860 | **3,282** | **3.82×** | 33.92 → **9.96 ms** | **-76.7%** |
| 任务分页 `/api/v1/tasks?limit=20` | 323 | **1,311** | **4.06×** | 65.06 → **21.46 ms** | **-78.3%** |

OCR 服务迁移至 Rust `ort` 后：
- 服务器彻底移除 Python 3 与 373 MB `.venv`，`/opt/libseat` 占用从 **385 MB 降至 120 MB**；
- `libseat-ocr.service` 线上常驻内存从 **179.4 MiB 降至 128.9 MiB**；
- 消除循环内 PNG 编解码，双模型共享一次预处理，增加候选框剪枝与早退。

## 目录结构

```text
app/                  Flutter Android 客户端 (手动直连 + 自动预约 + 实况通知)
backend-rust/         Rust API 服务端、SQLite 迁移、部署配置与压测脚本
backend-rust/ocr-rust/ Rust ONNX Runtime OCR 服务 (替代原 Python OCR)
docs/                 迁移报告、复查记录与性能测试数据
```

## 快速开始

### Android 客户端
前往 [GitHub Releases](https://github.com/kiwen-song/libseat-server/releases) 下载最新 APK（当前版本 `v1.1.6`），本地构建：

```bash
cd app
flutter test
flutter build apk --release
```

### Rust 服务端
```bash
cd backend-rust
cargo test --locked
cargo build --release --locked
```

### Rust OCR 服务
见 [backend-rust/ocr-rust/README.md](backend-rust/ocr-rust/README.md)。

## 开源说明

本项目仅供学习与个人便利使用，不包含任何真实账号、密钥或学校数据。
