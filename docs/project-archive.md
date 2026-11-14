# 座约项目归档 · 2026-11-14

完整项目保存在私有 GitHub 仓库 [kiwen-song/libseat-server](https://github.com/kiwen-song/libseat-server)，并使用 GitHub Archive 冻结为只读状态。此快照对应 Android 1.1.5 开发完成后的项目文件。

## 归档内容

| 目录 | 内容 |
|---|---|
| `app/` | Flutter Android/iOS 项目、学校直连实现、通知实现、测试与验证工具 |
| `app/releases/` | Android 1.1.0、1.1.1、1.1.2、1.1.3、1.1.4、1.1.5 APK 与 SHA-256 |
| `backend-go/` | Go API、预约执行器、SQLite 迁移、Python OCR、测试、接口契约和部署模板 |
| `backend-go/deploy/nginx.libseat.leafzen.xyz.conf` | 已部署站点的 Nginx 配置，仅含域名与代理设置 |
| `docs/` | 各版本开发记录、截图、模拟验证结果、部署方案与部署验收记录 |
| `docs/archive-manifest.json` | 本次纳入 Git 的文件路径、大小与 SHA-256；清单不包含自身 |

原服务端的提交 `e722f99f063ae8b7848ac0653c60d3c541307b90`（Initial release of Libseat Server）保留为归档提交的祖先。原来位于 `backend-go/.git` 的仓库移至项目根目录，服务端源码统一放在 `backend-go/`，App 和项目文档纳入同一个仓库。

Git 忽略规则保留本机账号与会话数据、运行数据库、环境密钥、Android 签名密钥、工具本机设置、依赖缓存和可重新生成的构建输出。这些文件保存在原开发电脑或部署主机，不能从源码归档恢复。服务器密钥的独立备份位置见 [部署记录](deployment-report.md)。恢复部署需要原有密钥与运行数据，或重新配置一个新实例。

## 文件校验

APK 直接保存在 Git 中，克隆仓库即可取得全部版本。安装包均小于 GitHub 单文件 100 MiB 限制。

在项目根目录运行以下命令，核对归档清单中的所有文件：

```bash
python3 - <<'PY'
import hashlib
import json
from pathlib import Path

manifest = json.loads(Path('docs/archive-manifest.json').read_text())
failures = []
for item in manifest['files']:
    path = Path(item['path'])
    if not path.is_file():
        failures.append(item['path'])
        continue
    content = path.read_bytes()
    if len(content) != item['bytes'] or hashlib.sha256(content).hexdigest() != item['sha256']:
        failures.append(item['path'])
if failures:
    raise SystemExit('校验失败：\n' + '\n'.join(failures))
print(f"全部 {len(manifest['files'])} 个文件校验通过")
PY
```

## 恢复使用

仓库所有者或获授权的协作者可以克隆私有归档：

```bash
gh repo clone kiwen-song/libseat-server
cd libseat-server
```

App 构建见 [`app/README.md`](../app/README.md)，服务端构建与部署见 [`backend-go/README.md`](../backend-go/README.md) 和 [ECS 部署说明](../backend-go/docs/ecs-edgeone.md)。继续开发时，仓库管理员先在 GitHub 设置中取消 Archive，再提交新的修改。
