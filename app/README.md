# 座约 · Flutter App

Flutter Android 客户端，保留便当盒布局、图标和浅深色主题。默认手动预约；“我的 → 自动预约”作为二级菜单放在实况通知上方。首页提供刷新按钮和预约结果卡片。按钮、开关和子页返回使用 Material 交互。

## 手动预约：无需服务器

默认进入“手动预约”。手机直接请求学校的 `http://libseat.lnu.edu.cn`，完成图形验证码登录、日期和房间查询、找座、按序点选 1–3 字验证码、预约、签到、暂离、返座、结束、取消和历史查询。

- 不需要填写座约服务器地址或部署 `backend-go`。
- 学号和密码按学校协议进行 AES-128-CBC 加密，请求带学校 HMAC-SHA256 签名，学校 token 同时放入查询参数和请求头。
- 学校会话保存在独立安全存储条目。首次登录默认“记住密码”：学校确认密码正确后，密码保存在 Android Keystore 加密的安全存储（不随备份迁移），不写入 SharedPreferences。会话过期后登录页只需输入学校验证码；点“找座”会先恢复登录，再按预约偏好找座并弹出预约验证码。
- 学校未接受已保存的密码时（改过密码或连续失败被限制，学校返回同一错误），登录页重新显示密码框，旧密码保留到新密码登录成功。“我的 → 账号 → 记住密码”可删除；退出登录不删除。
- 房间顺序、座位顺序、开始时间、时长、允许缩短/顺延的设置在手机执行；实际时段必须来自学校合法时间项。
- “自己选座”先筛选房间和开始时间。房间默认取已保存的房间偏好，可临时添加、删除和调整优先级；这里查询所选房间的全部可约座位，不受偏好中的指定座位号限制，临时筛选也不覆盖偏好。
- 座位按所选开始时间起的最长连续可预约时长降序排列，同等时长按房间优先级、座位号排序。列表同时校验学校的合法结束时间、房间时长上限和闭馆时间，每次最多 6 小时。结果显示座位、房间和完整时段，可查看对应房间图或加入偏好。
- 兼容学校座位检索省略 `buildingId` 的返回：根据已经验证的房间目录确定楼馆，避免把所有空位误过滤；明确不属于所选房间或楼馆的座位仍排除。
- 点“预约这个座位”会重新核对该座位及相同起止时间，保留例如 3 小时 30 分钟的精确时长；所选时段失效时提示重查，不自行换座、顺延或缩短。
- 手机保存提交日志后才向学校预约或执行动作。响应丢失或重建客户端后，查询学校确认同一次提交；空预约列表不能证明提交失败，未知结果不会自动重发。
- 学校明确确认取消成功后可继续预约。响应丢失时，首页显示“查询结果”按钮；强制停止、重新启动后仍保留这个入口。学校历史的 `stat` / `loc` / 未补零日期统一解析，兼容“房间117号”及数字房间名。当前预约和历史分别核验，任一接口的故障不会抹掉另一个接口已有的成功证据。
- 预约偏好和操作记录保存在手机，与自动服务隔离。

### 实况通知（Android）

今天的预约按阶段显示为一条持续通知：已预约（倒计时到开始）→ 请签到（倒计时到签到截止）→ 自习中（进度条，倒计时到结束）/ 暂离中（倒计时到返座截止）。时间线交给原生层（[`LiveNotifier.kt`](android/app/src/main/kotlin/com/zuoyue/zuoyue/LiveNotifier.kt)），倒计时由系统绘制，阶段切换由闹钟完成，App 进程不在时也会更新，开机后恢复。

- 锁屏：`VISIBILITY_PUBLIC`，频道“预约实况”默认重要性、静音。
- Android 16+：请求 Live Updates（`android.requestPromotedOngoing`、`ProgressStyle`）。HyperOS 3 超级岛、ColorOS 16 流体云、MagicOS 10 灵动胶囊读取同一标准，无需厂商白名单；超级岛和流体云不绘制倒计时，改用每分钟更新的短文本（如“签到12分”）。ColorOS 16 默认关闭“在流体云显示”，可在“我的 → 实况通知 → 系统设置”打开。
- 各厂商私有协议（小米 `miui.focus.param`、OPPO 泛在卡片、荣耀 YOYO 全局触达）都需要企业开发者入驻和场景审核，目前未接入；旧系统显示为普通持续通知。
- 第一次出现今天的预约时请求通知权限；“我的 → 实况通知”可关闭。用户划掉后同一阶段不再出现。

设备验证：`flutter build apk --debug --target=tool/live_demo.dart`（可加 `--dart-define=LIVE_DEMO=reserved` 验证闹钟切换），安装启动后用 `adb shell dumpsys notification --noredact` 查看。

锁屏截图和进程回收检查可使用 `--dart-define=LIVE_DEMO=reserved_persistent`，演示预约在 15 分钟后开始，留出检查时间；这些演示不使用账号或请求学校。

原生 HTTP 请求不受浏览器 CORS 限制。Android 网络策略仅为学校域名开放 HTTP，未关闭证书校验；正式版自动服务仍要求 HTTPS。手机需要能访问学校预约网站。

代码入口：[学校协议](lib/src/api/school_client.dart)、[手机规划器](lib/src/api/direct_planner.dart)、[本地资源和提交日志](lib/src/api/direct_api_client.dart)。

## 自动预约：服务器执行

从“我的 → 自动预约”打开设置，填写自己的 HTTPS 服务根地址（如 `https://api.example.com`），登录并授权服务器保存密码，然后选择重复星期、自习开始和结束时间。每次 1–6 小时，不能跨日；房间、座位和可缩短/顺延授权沿用该服务的预约偏好，规则的时段独立保存。修改房间偏好会保留规则已有的开始、结束时间。

规则使用服务端 `timing_mode=school_opening`：在所选星期预约当日座位，服务器在上海时间 06:30–07:00 内选择一个执行时刻；若自习早于 07:00 开始，则在更早的窗口执行。执行时刻随日期分散，同一规则与日期保持稳定，服务器重启不会重新抽取或重复生成。旧版指定执行时间的规则在编辑保存后使用新策略。

规则保存在服务器 SQLite，同时在手机缓存；App 退出、手机离线也会继续执行。重新进入设置页会读取服务器最新版本，允许修改星期、起止时间和启用状态；已经生成的任务保留原快照。

自动服务使用 `backend-go/api/v1`，拥有独立 App access/refresh、学校会话、偏好、任务和事件。其登录、偏好及任务记录都在“我的 → 自动预约”的二级流程中管理。返回箭头、Android 返回键及底部导航都会退出该流程，恢复手机手动预约的会话和本次安排；从偏好、账号或记录返回时先回到自动预约页。普通启动始终进入手动预约，升级时也不沿用旧版的全局自动模式。

首页查询、签到或取消服务器预约会直接调用该结果对应的服务，不改变整个 App 的模式。未确认的服务器保存命令保留在该服务的本地记录中，返回不丢失命令，重新进入设置页继续核验。手机直接提交的预约或动作仍须先完成核验才能打开另一服务的设置。

服务器地址初始留空，保存后长久保存在本机；修改前探测新地址，连接失败时保留旧地址。Release / Profile 只接受 HTTPS，Debug 可连接本机 HTTP。可通过 `--dart-define=ZUOYUE_API=https://api.example.com` 预填自动服务地址；它不会改变默认手动模式。

服务器部署和接口说明见 [服务端 README](../backend-go/README.md)，阿里云 2 核 2 GB + EdgeOne 直接部署见 [ECS 说明](../backend-go/docs/ecs-edgeone.md)。重新打开 App 或回到前台，会查询服务器确认的预约并在首页显示座位与起止时间；手动服务首页也同步已连接服务器的同一账号结果。两条服务返回同一次学校预约时只显示一张卡片，优先使用手机刚读到的状态。结果同步后会交给 Android 实况通知，锁屏与支持的厂商系统胶囊显示同一预约。

当前后端 `native_push=false`，新任务结果通过前台 SSE、事件记录和恢复前台后的查询展示；App 完全退出期间新产生的结果，需要重新打开后同步到通知。已同步通知的闹钟和倒计时由 Android 维护。

## 构建与安装

需要 Flutter 3.47.8 / Dart 3.13.7、Android SDK、JDK 17。

```bash
cd app
flutter pub get
flutter analyze
flutter test
flutter build apk --release --target=lib/main.dart
# build/app/outputs/flutter-apk/app-release.apk
```

本轮安装包保存为 [releases/zuoyue-1.1.5.apk](releases/zuoyue-1.1.5.apk)，版本 `1.1.5+7`，默认手动服务，无内置自动服务地址。[SHA-256 校验](releases/zuoyue-1.1.5.apk.sha256)已提供。构建产物可清理，`releases/` 的安装包保留。

从集成测试切换到 Release（或反向切换）时，不加 `--no-pub`，让 Flutter 按当前模式重新生成插件注册文件。

未配置发布密钥时使用 Android 开发签名。正式分发在 `android/key.properties` 配置自己的密钥：

```properties
storeFile=/absolute/path/to/zuoyue.jks
storePassword=<keystore-password>
keyAlias=zuoyue
keyPassword=<key-password>
```

签名配置和 keystore 已忽略。

## 本地模拟验收

测试只访问本机模拟学校，不使用真实账号，不读取或修改根目录 `data/`。Go、Python 工具链见 [服务端说明](../backend-go/README.md)。当前 WSL 的 Flutter 在 `~/sdk/flutter/bin/flutter`，Go 在 `~/.local/go/bin/go`。

手动服务验收只启动模拟学校，Go API 可保持关闭。仓库根目录的一个终端执行：

```bash
backend-go/.venv/bin/python -I app/tool/mock_school.py \
  --host 127.0.0.1 --port 7793 --state /tmp/zuoyue-manual-mock.json \
  --hours 00:00-24:00 --school-jpeg --word-count 3
```

另一个终端启动 Android 模拟器，再运行：

```bash
emulator -avd zuoyue -no-window -no-audio -no-snapshot -gpu swangle -feature -Vulkan
cd app
tool/check_android.sh emulator-5554 manual
```

手动验收覆盖主页添加备选房间及返回、独立登录、三字 JPG 点选、预约及全部自习动作、临时添加房间后查到每个房间的空位、连续时长排序、学校合法半小时结束项、精确时段预约、对应房间图、本地偏好控件保存、取消后再次预约、丢失取消响应后的可见查询按钮、记录、安全存储重建和自动预约返回时恢复手动会话。模拟学校的座位检索默认省略冗余的 `buildingId`，避免补齐字段掩盖兼容问题；可通过 `/__mock/config {"search_building_id": true}` 检查带该字段的形式。默认使用整点结束项，只有本套选座用例临时切换为半小时结束项，完成后恢复。Debug 的 `ZUOYUE_SCHOOL` 用于本机模拟地址；Release 固定使用学校域名，不接受这个测试覆盖值。

强制停止 Android 进程后的恢复验收使用正常入口 Debug APK，不依赖 Flutter 测试驱动。独立模拟学校继续运行时，在仓库根目录执行：

```bash
cd app
flutter build apk --debug --target=lib/main.dart \
  --dart-define=ZUOYUE_SCHOOL=http://10.0.2.2:7793
cd ..
python3 app/tool/verify_android_recovery.py --device emulator-5554
```

该脚本只接受 Android 模拟器和本机模拟学校，清除模拟器中 App 的数据后使用合成账号；验证实际系统点击添加房间与返回，模拟响应丢失、历史接口故障、实际 force-stop 与重启，并检查取消请求始终只有一次。结果保存在 `docs/app/android-recovery-validation.json`。

自动服务验收先启动真实 Go API、模拟学校和模拟 OCR：

```bash
make -C backend-go build GO="$HOME/.local/go/bin/go"
app/tool/run_dev_backend.sh start --hours 00:00-24:00 --school-jpeg --word-count 3
cd app
tool/check_android.sh emulator-5554 automatic
```

自动验收使用新模拟账号，覆盖在定时页面登录、实际表单创建与关闭规则、主页添加备选房间、服务器接口、预约及动作、偏好控件、无人值守任务、前台恢复、记录和退出。截图在 [`docs/app/`](../docs/app/)，机器结果在 `build/native-validation.json`，按服务复制到文档后可清理构建目录。

验收脚本会清除测试设备上这个 App 的登录数据。停止自动开发服务：`app/tool/run_dev_backend.sh stop`；独立模拟学校终端用 Ctrl+C 结束。

当前 WSL 无窗口模拟器采用 Skia。默认 Impeller 会令本机软件图形驱动的模拟器进程异常退出；正式 APK 保留 Flutter 默认配置。本机临时检查 Release 界面可用：

```bash
adb -s emulator-5554 shell am start -W \
  -n com.zuoyue.app/com.zuoyue.zuoyue.MainActivity --ez enable-impeller false
```

真机和默认渲染配置的完整流程仍需后续验收；本轮模拟学校验收与历史真实学校记录的范围见 [开发进度](../docs/app-progress.md)。旧 Node/PWA 与历史设计已整理到 [`archive/legacy/`](../archive/README.md)。
