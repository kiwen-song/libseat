# libseat-ocr (Rust + ONNX Runtime)

使用 `ort`（静态链接 ONNX Runtime 1.31）重写的本地验证码识别服务，零 Python 运行时依赖，完整兼容原 `/internal/healthz`、`/internal/v1/solve/login` 与 `/internal/v1/solve/booking` HTTP 接口。

## 模型准备

由于模型体积较大（约 84 MB），`.onnx` 权重文件不纳入 Git 管理。可从 `ddddocr==1.6.1` wheel 中提取到 `models/` 目录：

- `common_old.onnx`
- `common.onnx`
- `common_det.onnx`
- `charset_old.json`（已随仓库提交）
- `charset_beta.json`（已随仓库提交）

## 构建与运行

```bash
cargo test
cargo build --release --locked
```

环境变量：

| 变量 | 默认值 | 说明 |
|---|---|---|
| `OCR_INTERNAL_TOKEN` | 必填（≥32 字符） | 内部 Bearer 鉴权密钥 |
| `OCR_LISTEN_HOST` | `127.0.0.1` | 监听地址 |
| `OCR_LISTEN_PORT` | `7791` | 监听端口 |
| `OCR_MODEL_DIR` | `models` | 模型与字符集目录 |
| `OCR_MODEL_THREADS` | `2` | ONNX Runtime 线程数（1–4） |
