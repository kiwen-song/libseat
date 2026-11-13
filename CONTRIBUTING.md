# 参与开发

需要 Go 1.27.3，以及 Python 3.12 或 3.13。以下命令在仓库根目录执行：

```bash
make py-venv
make check
make build
```

测试使用本地模拟学校、临时数据库和合成账号，不需要 `.env` 或真实学校账号，也不会执行真实预约、取消或签到。OCR 单元测试使用合成输入，不依赖历史验证码样本。

## 提交修改

1. 修改代码后运行 `make fmt`、`make check` 和 `make build`。
2. 修改 `internal/httpapi/routes.go` 或 DTO 后，运行 `make docs`，一并提交 `api/openapi.yaml` 和 `docs/api.md`。
3. 在 PR 中说明具体问题、修改后的行为和验证结果。

运行配置只提供空白示例：`.env.example` 与 `deploy/ocr.env.example`。提交前检查 `git diff --cached`；数据库、备份、密钥、真实账号、token 和实例专属配置保留在本地。Issue 与 PR 的日志请使用占位符替换个人数据和凭据。

项目代码采用 [MIT 许可](LICENSE)，新增依赖遵循其上游许可。
