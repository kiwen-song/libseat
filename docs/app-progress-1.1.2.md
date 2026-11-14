# App 开发复核 · 2026-11-07

本页保留 1.1.2 的历史说明。最新版本见 [当前进度](app-progress.md)。当时版本为 **1.1.2+4**。已修复用户报告的主页“备选方案 → 添加房间”无法添加问题，并排查房间编辑、座位图、偏好保存、登录、定时规则、后台任务、账号切换和进程恢复。

本轮新增 **34 个回归用例**，完整 Flutter 测试 **111 项通过**。详细原因、修复及验证对应关系见 [Bug 排查报告](app-bug-audit-1.1.2.md)。

## 本轮修复

- 主页添加备选房间可正确返回编辑列表并提交；选择器关闭、Android 返回、偏好页添加及取消都保持正确状态。
- 房间排序后输入框仍绑定原房间；座位号支持常用中文分隔符并去重；选择器、座位图加入偏好和保存统一检查房间上限。
- 直连学校的布局数据包装为 App 所需资源结构，修复座位图空白；实际验证 10 × 20 个单元、140 个座位和可点选的 64 号。
- 目录同步显示加载、失败重试、空数据与登录入口；损坏的目录缓存不会连带阻止账号和偏好恢复。
- 偏好保存使用同一提交快照处理冲突重试，保存期间锁定表单，登录后继续保存，旧页面回调不会影响新编辑页。
- 在定时页面登录后自动读取规则；已有规则重新加载完成前锁定表单，避免新响应覆盖刚修改的开关。
- 预约、验证码、余量、座位图、一次性任务和定时规则隔离账号及服务状态；旧请求不能覆盖新结果或解除新账号的保存锁。
- 会话失效清理保存与同步状态、房间选择和弹层；修复关闭页面后的异步聚焦、刷新及弹层关闭问题。

## 验证结果

| 检查 | 结果 |
|---|---|
| Flutter 静态分析 | 通过，无问题 |
| Flutter 单元与界面测试 | 111 项通过，较原有 77 项新增 34 项 |
| 布局与交互 | 360 / 390 / 430 px、浅深色页面布局；三种宽度实际添加房间 |
| 手动服务 Android 原生 | 22 个检查点通过，Go API 关闭；覆盖房间添加/返回、三字 JPG 点选、全部自习动作、座位图与偏好、取消恢复、记录和菜单 |
| 自动服务 Android 原生 | 18 个检查点通过，实际 Go API + 模拟学校/OCR；通过表单创建/关闭规则、保存座位偏好，后台任务与前台恢复正常 |
| 正常入口 Android 系统点击与重启 | 13 个检查点通过；系统点击添加/返回房间、实际 force-stop 与冷启动，同一次取消始终只有一次提交 |
| 模拟学校协议 | 38 项通过 |
| Go | 全部测试、vet 和构建通过 |
| 正常入口 Release APK | 构建、APK v2 签名和编译后网络策略核验通过；7 项安装/界面检查通过，包括主页添加房间、两个登录表单、菜单与返回；无 App 异常标记 |

机器报告：[手动 22 项](app/native-direct-validation-1.1.2.json)、[自动 18 项](app/native-validation-1.1.2.json)、[系统点击与重启 13 项](app/android-recovery-validation-1.1.2.json)、[APK 信息及 Release 7 项](app/android-package-1.1.2.json)。

测试入口：[交互回归](../app/test/interaction_test.dart)、[状态回归](../app/test/state_recovery_test.dart)、[直连回归](../app/test/direct_service_test.dart)、[手动原生](../app/integration_test/direct_flow_test.dart)、[自动原生](../app/integration_test/app_flow_test.dart)、[正常启动与重启](../app/tool/verify_android_recovery.py)。

## 安装

下载 [Android APK · 1.1.2](../app/releases/zuoyue-1.1.2.apk)，版本 `1.1.2+4`，约 58.4 MB，支持 Android 7.0 / API 24 及以上，包含 arm64、armv7 和 x86_64。[SHA-256 校验文件](../app/releases/zuoyue-1.1.2.apk.sha256)与 [包信息](app/android-package-1.1.2.json)已提供。

当前使用 Android 开发签名，与 1.1.1 的签名一致，可覆盖升级。旧安装包和 [1.1.1 包信息](app/android-package-1.1.1.json)继续保留。

默认手动预约直接请求学校；自动预约从三点菜单进入，需要自己的 Go HTTPS 服务。两种服务分别保留账号、偏好和提交记录。构建、签名和本地模拟验收命令见 [App README](../app/README.md)，部署见 [Go README](../backend-go/README.md)。

## 截图

| 内容 | 文件 |
|---|---|
| 最终 Release | [默认首页](app/android-release-home.png)、[添加备选房间后](app/android-release-fallback-added.png)、[手动登录](app/android-release-manual-login.png)、[自动服务登录](app/android-release-server.png) |
| 房间与座位 | [房间顺序](app/direct-room-order.png)、[直连座位图](app/direct-seat-map.png)、[座位/房间偏好](app/direct-preferences.png)、[自动服务房间顺序](app/automatic-room-order.png) |
| 正常入口恢复 | [系统点击添加房间](app/android-fallback-added.png)、[取消待核验](app/android-cancel-pending.png)、[冷启动恢复](app/android-cancel-restart.png)、[核验成功](app/android-cancel-recovered.png) |
| 后台任务 | [周期规则](app/automation.png)、[服务器任务成功](app/task-succeeded.png) |

## 验收环境与范围

本轮使用 Android 16 / API 36 模拟器、合成账号和本机模拟学校，没有提交真实学校预约或取消，根目录 `data/` 保持原样。业务流程在模拟学校的 Debug APK 中验证；最终正常入口 Release APK 验证安装、主页编辑、表单、返回和启动日志，未输入真实账号。

WSL 无窗口模拟器采用 Skia，正式 APK 保留 Flutter 默认渲染配置。1.1.2 未完成物理手机或真实学校业务验收；[1.1.1 真实学校报告](app/real-school-validation.json)和 [1.1.0 USB 手机记录](app/usb-device-validation.json)为历史验收，不计入新版结果。

iOS 打包仍需 macOS / Xcode 与签名，自动服务生产部署需实际服务器；本轮后台任务使用模拟 OCR。历史 1.1.1 开发记录见 [原复核文档](app-progress-1.1.1.md)。
