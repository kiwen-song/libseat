# Android 自动预约调整 · 2026-11-13

当前版本为 **1.1.3+5**，按用户要求只适配 Android。自动预约入口移到 **我的 → 自动预约**，位于实况通知上方；首页只保留刷新与预约卡片。重复规则保存在服务器，手机退出后仍会执行，下次打开可继续查看和修改。

## 本轮行为

- 设置页只保留启用、重复星期、开始时间和结束时间，不再要求用户填写服务器执行时间或“预约：次日”。所选星期预约当日座位，每次 1–6 小时且不能跨日。
- 服务器在上海时间 **06:30–07:00** 内选择一个执行时刻；自习早于 07:00 开始时，执行窗口缩小到开始之前。相同规则与日期的时刻保持稳定，重启后恢复，不会重新抽取或重复生成当天任务。
- 起止时间独立于普通预约的时长偏好。修改房间和座位顺序会保留规则的已有时段；修改周期规则只影响以后生成的任务，已成功的预约在首页管理。
- 服务器地址长期保存在手机，重新启动或退出登录后继续保留；地址更改前先验证连接。规则同时缓存于手机，重新进入设置页会读取服务器最新版本。
- App 重新打开、回到前台或刷新时查询服务器结果，首页显示已经确认的房间、座位及起止时间；处于手动服务时也显示已连接服务器的同一账号结果。同一次学校预约合并为一张卡片，优先使用手机刚读到的状态。
- Android 预约实况包含座位、房间和完整时段，并向锁屏和支持的系统胶囊提供同一数据。已经同步的通知时间线交给 Android 闹钟维护。

代码入口：[自动预约页面](../app/lib/src/ui/me.dart)、[状态及恢复](../app/lib/src/state/app_state.dart)、[Android 实况数据](../app/lib/src/live/live_status.dart)、[Go 周期规则](../backend-go/internal/service/schedules.go)、[执行时间计算](../backend-go/internal/task/schedule.go)。

## 验证

| 检查 | 结果 |
|---|---|
| Flutter 静态分析 | 通过，无问题 |
| Flutter 单元与界面测试 | **132 项通过**，包括起止时间上限、偏好独立、服务器地址与规则恢复、次日首页及通知同步、旧账号响应隔离 |
| Go `make check` | 格式、vet、单元测试、竞态检测、文档同步、OpenAPI 验证与 6 项 Python OCR 测试全部通过 |
| 周期规则服务端恢复 | SQLite 重启后保持执行时刻、当天仅一次、学校确认的座位与时段可查询；修改未来规则保留旧任务快照 |
| Android 自动服务 | **18 / 18** 检查点通过，实际 Go API + 本机模拟学校/OCR；包括保存/停用/恢复规则、后台执行与前台结果同步 |
| Android 手动服务 | **22 / 22** 检查点通过，Go API 关闭；包括登录、验证码、预约、自习管理、房间偏好、取消恢复和“我的”入口 |
| 正常入口强制停止与冷启动 | **14 / 14** 检查点通过；重启后的同一次取消只有一次提交，系统返回和二级菜单位置正确 |
| Android 原生通知 | **5 / 5** 检查点通过；座位、完整时段、公开锁屏、请求实况置顶及 App 进程回收后保留通知，已查看锁屏截图 |
| 模拟学校协议 | **38 / 38** 通过；正常检查签到窗口，只有两套 App 流程的签到动作临时放宽本机模拟窗口，方便在深夜运行 |
| 正常入口 Release APK | 签名、编译后网络策略及 **8 / 8** 安装/界面检查通过；无 App 运行异常标记 |

机器报告：[自动服务](app/native-validation-1.1.3.json)、[手动服务](app/native-direct-validation-1.1.3.json)、[强制停止与恢复](app/android-recovery-validation-1.1.3.json)、[实况通知](app/android-live-validation-1.1.3.json)、[模拟协议](app/mock-protocol-validation-1.1.3.json)、[Release 界面](app/android-release-validation-1.1.3.json)、[安装包信息](app/android-package-1.1.3.json)。

## 安装和部署

安装包：[Android APK · 1.1.3](../app/releases/zuoyue-1.1.3.apk)，版本 `1.1.3+5`；[SHA-256 校验文件](../app/releases/zuoyue-1.1.3.apk.sha256)。支持 Android 7.0 / API 24 及以上，包含 arm64、armv7 和 x86_64，默认手动服务，自动服务地址留空。

安装包约 58.4 MB，使用 Android 开发签名，与 1.1.2 的签名一致，可以覆盖升级。正常入口 Release 的安装、冷启动、菜单、表单及返回均已在模拟器验证；正式分发密钥配置方法见 [App README](../app/README.md)。

服务器需要同步更新本轮 `backend-go`，以支持 `timing_mode=school_opening`。原有数据库无需手动迁移。阿里云 2 核 2 GB + EdgeOne 推荐 **Nginx + systemd + SQLite + 单进程 OCR**，预约任务并发设为 1，不需要 Docker 或管理面板。可在开发电脑编译 Go 后上传 ECS，减少服务器编译时的内存压力。

部署步骤、内存配置、Nginx、HTTP / HTTPS 回源和 EdgeOne 动态接口缓存设置见 [ECS 部署说明](../backend-go/docs/ecs-edgeone.md)。EdgeOne 的边缘证书覆盖 App 到 CDN；HTTP 回源无需 ECS 证书，这段连接不加密；HTTPS 回源需要有效源站证书，可以手动安装和更新。

## 截图

[Release 我的与入口](app/android-release-my-1.1.3.png)、[Release 自动预约表单](app/android-release-automatic-1.1.3.png)、[锁屏座位与时段](app/android-live-lockscreen-1.1.3.png)。

## 验证范围

本轮使用 Android 16 / API 36 模拟器和合成账号，没有访问真实学校账号或提交真实预约、取消。服务端识别使用模拟 OCR；未完成本版真实手机、厂商系统胶囊或 ECS 生产部署验收。

新预约结果在重新打开 App 后同步至首页和通知。当前后端没有原生后台推送，App 完全退出期间新产生的结果需要重新打开才能显示；此前已同步的通知倒计时和阶段切换由 Android 维护。厂商胶囊是否展示仍由系统版本、实况权限和通知设置决定；小胶囊显示空间有限，完整座位和时段位于展开卡片。

历史版本：[1.1.2 进度](app-progress-1.1.2.md)、[1.1.1 进度](app-progress-1.1.1.md)。
