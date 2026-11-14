# App 开发复核 · 2026-11-07

本页保留 1.1.1 的历史说明和当时的验证统计。当前版本及更新后的原生报告见 [最新进度](app-progress.md)，历史 APK 元数据见 [1.1.1 包信息](app/android-package-1.1.1.json)。

已对照 [Claude 开发对话](../archive/legacy/2026-11-07-095737-local-command-caveatthe-command-below-was-run-d.txt) 复核工程，完成手机手动预约与服务器自动预约两种独立服务。本轮修复取消预约后无法继续操作、确认入口缺失及记录页显示问题，调整菜单、按钮和返回交互，保留原有卡片布局、配色和浅深色主题。新版为 `1.1.1+3`。

## 本轮修复

- 学校明确确认取消成功后立即解除操作锁，可以继续找座；历史查询故障不会把已成功的取消重新锁住。
- 取消或其他操作的响应丢失时，首页提供可点选的“查询结果”。查询只核验同一次操作，不重复提交。强制停止、重启 App 后从持久化日志恢复这个入口；页面缓存丢失也能恢复。
- 自动预约移入首页和“我的”右上角三点菜单，点击后进入定时预约。默认手动服务的常用页面不再显示大服务选择框；同一菜单可返回手动预约，各自登录和偏好保留。
- 普通按钮、关闭按钮、子页返回箭头和开关采用 Material 交互与点击反馈；Android 系统返回先关闭弹层或菜单，再返回上级页面。
- 学校历史兼容 `stat`、`loc` 和 `2026-11-7` 格式的日期。实际位置如“崇山校区图书馆3层三楼理科书库117号”可正确拆出房间与座位，保留原有逗号格式，并兼容 `704`、`706`、`708` 数字房间名。
- 记录页显示已有的手动预约与操作日志，包括预约成功、签到、暂离、返座、结束和取消；旧日志无需迁移。

主要源码：[学校协议](../app/lib/src/api/school_client.dart)、[手机提交日志](../app/lib/src/api/direct_api_client.dart)、[状态与恢复](../app/lib/src/state/app_state.dart)、[菜单入口](../app/lib/src/ui/service_menu.dart)、[记录页](../app/lib/src/ui/me.dart)、[Go 历史解析](../backend-go/internal/provider/lnu/reservations.go)。

## 两种独立服务

| 能力 | 手动预约 | 自动预约 |
|---|---|---|
| 执行位置 | 手机原生 HTTP 直接请求学校，无需座约服务器 | 已部署的 Go HTTPS 服务 |
| 入口 | 默认首页 | 右上角三点菜单 → 自动预约 |
| 登录 | 学号、密码、图形验证码 | 服务器地址、学号、密码、图形验证码 |
| 密码 | 只用于本次登录，手机保存学校 token | 单独授权服务器加密保存，用于恢复学校登录 |
| 预约 | 日期、时间、时长、房间和座位顺序；人工点选验证码 | 一次性任务、周期规则及服务器自动识别验证码 |
| 自习管理 | 签到、暂离、返座、结束、取消 | 同样支持，通过 Go API 执行 |
| 数据 | 学校历史、手机偏好和操作日志 | 服务端偏好、任务、历史和事件 |
| 手机离线后 | 发起操作需要手机联网 | 服务器继续执行已保存的任务 |

学校 AES 加密、HMAC 签名和验证码协议在手机直接实现，不依赖浏览器 CORS 或代理。Android 默认禁止明文流量，仅为 `libseat.lnu.edu.cn` 开放 HTTP，不包含其子域；iOS 配置同一学校的 ATS 例外。自动服务正式版要求 HTTPS，地址默认留空。

## 验证结果

| 检查 | 结果 |
|---|---|
| Flutter 静态分析 | 通过，无问题 |
| Flutter 单元与界面测试 | 77 项通过，包括取消恢复、真实历史格式、旧操作日志、菜单与 Android 返回 |
| 布局 | 360 / 390 / 430 px × 浅深色；原有 9 种页面状态、手动登录和菜单检查通过 |
| 手动服务 Android 原生 | 19 个检查点通过，Go API 关闭；覆盖登录、验证码、预约、全部自习动作、取消后再约、查询恢复、房间座位记录和菜单 |
| 自动服务 Android 原生 | 15 个检查点通过，真实 Go API + 模拟学校；包含手机退到后台后服务器继续执行任务 |
| Android 进程恢复 | 正常入口 Debug APK 的 11 个检查点通过，真实 force-stop 与冷启动；丢失响应的同一次取消始终只发送一次 |
| 模拟学校协议 | 38 项通过，包含紧凑位置与 `stat` / `loc` / 未补零日期 |
| Go | 全部测试、vet 和构建通过；历史回归覆盖 9 种位置 × 2 种取消状态 |
| 正常入口 Release APK | 构建、APK v2 签名、编译后 HTTP 策略、模拟器安装与 Skia 启动验证通过 |
| 真实学校 | Release App 直接登录、查询、点选验证码、预约、取消和取消后再次找座通过；第二次仅打开验证码，没有再提交预约 |

本轮真实验收额外取消 **1 次**，加上用户此前取消的 **1 次**，2026-11-07 累计 **2 次**，当天剩余 **1 次**。发现历史格式问题后，后续回归使用模拟学校，没有再提交真实取消。根目录 `data/` 保持原样。

测试代码：[直连服务回归](../app/test/direct_service_test.dart)、[界面回归](../app/test/ui_test.dart)、[手动原生流程](../app/integration_test/direct_flow_test.dart)、[自动原生流程](../app/integration_test/app_flow_test.dart)、[Android 重启恢复](../app/tool/verify_android_recovery.py)。

机器报告：[手动 19 项](app/native-direct-validation.json)、[自动 15 项](app/native-validation.json)、[进程恢复 11 项](app/android-recovery-validation.json)、[脱敏真实学校验收](app/real-school-validation.json)、[APK 信息](app/android-package-1.1.1.json)。

| 截图 | 文件 |
|---|---|
| 默认首页和菜单 | [首页](app/android-release-home.png)、[手动菜单](app/android-manual-menu.png)、[自动入口](app/android-automatic-menu.png) |
| 登录 | [手机直连登录](app/android-release-manual-login.png)、[自动服务表单](app/android-release-server.png) |
| 预约与自习 | [三字验证码](app/direct-captcha.png)、[已预约](app/direct-reserved.png)、[使用中](app/direct-in-use.png)、[暂离](app/direct-away.png)、[已结束](app/direct-completed.png) |
| 取消恢复 | [可见查询按钮](app/android-cancel-pending.png)、[强制停止后重启](app/android-cancel-restart.png)、[恢复成功](app/android-cancel-recovered.png) |
| 座位和记录 | [座位图](app/direct-seat-map.png)、[房间座位与操作日志](app/direct-records.png) |
| 自动任务 | [安排确认](app/auto-confirmation.png)、[服务器任务成功](app/task-succeeded.png)、[周期规则](app/automation.png) |

## 安装与项目整理

下载 [Android APK · 1.1.1](../app/releases/zuoyue-1.1.1.apk)，版本 `1.1.1+3`，支持 Android 7.0 / API 24 及以上，包含 arm64、armv7 和 x86_64。安装包大小、SHA-256、签名及安装结果见 [android-package.json](app/android-package-1.1.1.json)。当前 APK 使用 Android 开发签名。

开发入口保留 `app/` 和 `backend-go/`。进度、验收报告和截图放在 `docs/`；旧 Node/PWA、设计参考、逆向资料、Claude TXT 和历史文档归入 [archive/legacy/](../archive/README.md)。`app/releases/` 的安装包独立保留，可清理构建缓存。

默认手动预约直接登录学校。自动预约连接自己的 HTTPS 服务，部署方法见 [Go README](../backend-go/README.md)。构建与模拟验收方法见 [App README](../app/README.md)。

## 验收环境与范围

按用户要求使用 Android 16 / API 36 模拟器。WSL 无窗口环境采用 Skia；默认 Impeller 在本机软件图形驱动上曾使模拟器异常退出，正式 APK 保留默认渲染配置。

旧版 1.1.0 的 USB 手机安装和系统启动记录保存在 [usb-device-validation.json](app/usb-device-validation.json)。本轮 1.1.1 在模拟器安装和验证，未完成新版真机业务流程。

iOS 工程、图标和 ATS 已配置；iOS 打包仍需 macOS / Xcode 与签名。自动服务生产部署需实际服务器。本轮自动流程使用模拟 OCR，真实识别效果见 [服务端验证](../backend-go/docs/validation.md)；当前 `native_push=false`，结果通过前台 SSE、操作记录及恢复前台查询展示。
