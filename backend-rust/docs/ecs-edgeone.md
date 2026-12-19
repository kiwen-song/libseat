# ECS / EdgeOne 部署

生产目标为 `aliyun-bjs`，Debian 13、x86_64、2 核。App 根地址保持 `https://libseat.leafzen.xyz`，当前公网边缘服务经 Caddy 转发到 `127.0.0.1:7790`。OCR 独立监听 `127.0.0.1:7791`。

Rust 发布构建在开发机完成，服务器只安装 `/opt/libseat/bin/libseat-server`，不安装编译器或源码依赖。`libseat-api.service` 同时运行 API 与任务执行器。配置继续使用 `/etc/libseat/libseat.env`，SQLite 位于 `/var/lib/libseat/libseat.db`。

部署使用 [API 单元](../deploy/libseat-api.service) 和 [备份单元](../deploy/libseat-backup.service)。切换前运行 `audit` 验证现有加密凭据，运行 `backup` 创建一致快照。Caddy、OCR、域名和 App 地址保持兼容；目录内的 Nginx 配置仅供使用 Nginx 的其他环境参考。

```sh
systemctl status libseat-api libseat-ocr libseat-backup.timer
sudo systemctl start libseat-backup.service
```

服务以 `libseat` 用户运行，目录权限和 systemd 的文件系统保护限制写入范围。主密钥与数据库备份需要分别保存。

具体上线时间、验证结果与压测数据见仓库的 Rust 迁移报告。
