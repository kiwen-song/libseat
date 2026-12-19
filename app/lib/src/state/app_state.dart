// 手动服务由手机直连学校；自动服务对接 backend-go /api/v1。
// 两种服务使用独立会话、偏好和提交日志，结果不确定时先核验。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/api_client.dart';
import '../api/direct_api_client.dart';
import '../api/models.dart';
import '../api/seat_search.dart';
import '../live/live_status.dart';
import '../util/time.dart';
import 'saved_command.dart';
import 'service_preferences.dart';

/// 编译期默认服务器（--dart-define=ZUOYUE_API=https://…）。为空时在登录时填写。
const kDefaultApi = String.fromEnvironment('ZUOYUE_API');

enum Phase { editing, searching, captcha, submitting, syncing, uncertain }

enum ServiceMode { manual, automatic }

/// 一次即时预约（计划 + 尝试），持久化以便 App 被杀后恢复查询。
class Txn {
  Txn({
    required this.idem,
    required this.plan,
    required this.request,
    required this.mode,
    required this.startedAt,
    this.attemptId,
    this.source,
  });
  final String idem;
  Plan plan;
  final Arrangement request;
  final String mode;
  final int startedAt;
  String? attemptId;
  String? source;
  bool checked = false;
  bool uncertainNote = false;

  /// 已向服务器发出创建尝试的请求（之后只能用同一幂等键查询，不能放弃）。
  bool sent = false;
  String status = 'queued';

  Json toJson() => {
    'idem': idem,
    'plan': plan.j,
    'request': request.toJson(),
    'mode': mode,
    'startedAt': startedAt,
    'attemptId': attemptId,
    'source': source,
    'status': status,
    'sent': sent,
  };
  static Txn? fromJson(Object? v) {
    if (v is! Map) return null;
    final j = v.cast<String, dynamic>();
    final t = Txn(
      idem: j['idem']?.toString() ?? 'att-${uuid()}',
      plan: Plan((j['plan'] as Map?)?.cast<String, dynamic>() ?? {}),
      request: Arrangement.fromJson(
        (j['request'] as Map?)?.cast<String, dynamic>() ?? {},
      ),
      mode: j['mode']?.toString() ?? 'manual',
      startedAt: (j['startedAt'] as num?)?.toInt() ?? 0,
      attemptId: j['attemptId']?.toString(),
      source: j['source']?.toString(),
    );
    t.status = j['status']?.toString() ?? 'queued';
    t.sent = j['sent'] == true || t.attemptId != null;
    return t;
  }
}

/// 正在进行的人工点选验证码。
class Pending {
  Pending(this.ch, {this.message, this.source}) : expiresAt = _localExpiry(ch);
  final Challenge ch;
  final List<({int x, int y})> clicks = [];
  final DateTime expiresAt;
  String? message;
  String? source;
  bool submitting = false, refreshing = false;

  static DateTime _localExpiry(Challenge ch) {
    final left =
        ch.expiresAt?.difference(nowUtc()) ?? const Duration(seconds: 60);
    return DateTime.now().toUtc().add(left.isNegative ? Duration.zero : left);
  }

  int get secondsLeft {
    final s =
        expiresAt.difference(DateTime.now().toUtc()).inMilliseconds / 1000;
    return s <= 0 ? 0 : s.ceil();
  }
}

class ToastItem {
  ToastItem(this.id, this.message, this.error);
  final int id;
  final String message;
  final bool error;
}

/// 预约动作的结果提示，仅在学校状态到达对应状态时显示。
class ActionHint {
  ActionHint(this.message, this.statuses);
  final String message;
  final List<String> statuses;
}

/// 打开弹层等 UI 指令（状态层不持有 BuildContext）。
enum UiCommand { login, relogin, captcha, confirm, closeCaptcha, closeSheets }

const _actionDone = {
  'check-in': '签到成功',
  'leave': '已暂离，请按时返回座位',
  'return': '已返回座位',
  'stop': '已结束自习',
  'cancel': '已取消预约',
};

const eventText = {
  'task.created': '创建定时任务',
  'task.started': '定时任务开始执行',
  'task.updated': '定时任务已修改',
  'task.paused': '定时任务已暂停',
  'task.resumed': '定时任务已恢复',
  'task.pause_requested': '请求暂停定时任务',
  'task.cancel_requested': '请求取消定时任务',
  'task.retry_scheduled': '定时任务稍后重试',
  'task.succeeded': '定时预约成功',
  'task.failed': '定时预约未完成',
  'task.cancelled': '定时任务已取消',
  'task.expired': '定时任务窗口已结束',
  'booking.created': '开始找座',
  'booking.challenge_required': '等待点选验证码',
  'booking.answer_received': '已提交验证码',
  'booking.confirming': '正在向学校确认预约',
  'booking.result_uncertain': '预约结果待确认',
  'booking.succeeded': '预约成功',
  'booking_attempt.succeeded': '预约成功',
  'booking.failed': '预约未完成',
  'booking.expired': '预约已过期',
  'booking.cancelled': '已取消找座',
  'reservation.updated': '预约状态已更新',
  'reservation.operation_created': '提交预约操作',
  'reservation.operation_confirming': '正在确认预约操作',
  'reservation.operation_uncertain': '预约操作结果待确认',
  'reservation.operation_succeeded': '预约操作成功',
  'reservation.action_succeeded': '预约操作成功',
  'reservation.operation_failed': '预约操作失败',
  'provider.session_refreshed': '学校登录已恢复',
  'provider.session_expired': '学校登录已过期',
  'provider.credentials_removed': '已删除保存的密码',
  'provider.account_removed': '已解绑学校账号',
  'user.updated': '账号信息已更新',
  'preferences.updated': '预约偏好已保存',
  'schedule.created': '创建定时预约',
  'schedule.updated': '定时预约已修改',
  'schedule.deleted': '定时预约已删除',
  'schedule.skipped': '定时预约本次跳过',
  'device.updated': '设备信息已更新',
};

const actionName = {
  'check-in': '签到',
  'leave': '暂离',
  'return': '返回座位',
  'stop': '结束自习',
  'cancel': '取消预约',
};

class AppState extends ChangeNotifier {
  AppState({
    ApiClient? api,
    DirectApiClient? directApi,
    ServiceMode? mode,
    LiveStatus? live,
  }) : serverApi = api ?? ApiClient(TokenVault()),
       directApi = directApi ?? DirectApiClient(),
       live = live ?? LiveStatus(),
       serviceMode =
           mode ?? (api == null ? ServiceMode.manual : ServiceMode.automatic),
       _initialMode = mode,
       _injectedServer = api != null {
    serverApi.onSessionLost = (_) {
      _setAutomaticOverview(null);
      _automaticAccount = null;
      _automaticRefreshing = null;
      if (!isManual) {
        _sessionLost();
      } else {
        automaticError = '自动预约登录已过期，请到“我的 → 自动预约”重新登录';
        notifyListeners();
      }
    };
    serverApi.onTokens = (data) {
      final a = data['provider_account'];
      if (a is Map && (a['id']?.toString() ?? '').isNotEmpty) {
        final loaded = ProviderAccount.from(a.cast<String, dynamic>());
        if (_automaticAccount?.id != loaded.id) {
          _setAutomaticOverview(null);
          _automaticRefreshing = null;
        }
        _automaticAccount = loaded;
        automaticError = '';
        _globalSp?.setString(
          'account',
          jsonEncode(_automaticAccount!.toJson()),
        );
      }
      if (!isManual) _onTokens(data);
    };
    this.directApi.onSessionLost = (_) {
      if (isManual) _sessionLost();
    };
    this.directApi.onTokens = (data) {
      if (isManual) _onTokens(data);
    };
    events = EventStream(
      serverApi,
      onEvent: (type, event) async {
        if (!isManual) {
          await _onEvent(type, event);
        } else {
          await _onBackgroundServerEvent(type, event);
        }
      },
      onLastId: (id) => _globalSp?.setString('lastEvent', id),
    );
  }

  final ApiClient serverApi;
  final DirectApiClient directApi;

  /// 锁屏 / 状态栏胶囊 / 超级岛 / 流体云上的预约实况通知。
  final LiveStatus live;
  bool liveEnabled = true;
  LiveSupport liveSupport = const LiveSupport();
  bool _liveAsked = false;
  final ServiceMode? _initialMode;
  final bool _injectedServer;
  ServiceMode serviceMode;
  bool get isManual => serviceMode == ServiceMode.manual;
  ApiClient get api => isManual ? directApi : serverApi;
  String get serverBase => serverApi.base;
  bool switchingService = false;
  bool _automationFlow = false;
  bool get inAutomation => _automationFlow;
  ({Arrangement draft, bool touched, bool show})? _manualDraft;
  int _profileGeneration = 0;
  late final EventStream events;
  SharedPreferences? _globalSp;
  ServicePreferences? _sp;
  bool _disposed = false;
  final Set<Timer> _toastTimers = {};
  SavedCommand? _actionCommand, _taskCommand, _scheduleCommand;
  bool get taskSubmissionPending => _taskCommand != null;
  bool get scheduleSubmissionPending => _scheduleCommand != null;
  Timer? _actionTimer;
  SavedCommand? _actionPolling;
  Future<void>? _actionRequest;

  // ── 基础 ──────────────────────────────────────
  bool ready = false;
  String themeMode = 'system';
  String installationId = '';
  Capabilities? caps;
  String capsError = '';

  // ── 身份 ──────────────────────────────────────
  User? user;
  ProviderAccount? account;
  String lastUsername = '';
  bool get loggedIn => api.hasSession && account != null;

  /// 手动服务：本机保存了该学号被学校接受过的密码，登录只需输入验证码。
  bool hasSavedPassword(String username) =>
      isManual && directApi.hasSavedPassword(username.trim());
  bool get schoolExpired =>
      account?.sessionStatus == 'expired' || _schoolExpired;
  bool _schoolExpired = false;

  // ── 数据 ──────────────────────────────────────
  Overview? overview;
  Overview? _automaticOverview;
  ProviderAccount? _automaticAccount;
  Future<Overview?>? _automaticRefreshing;
  bool get automaticLoading => _automaticRefreshing != null;
  String automaticError = '';

  void _setAutomaticOverview(Overview? ov) {
    _automaticOverview = ov;
    final sp = _globalSp;
    if (sp == null) return;
    if (ov == null) {
      unawaited(sp.remove('automaticOverview'));
    } else if (ov.j.isNotEmpty) {
      unawaited(sp.setString('automaticOverview', jsonEncode(ov.j)));
    }
  }
  Catalog catalog = Catalog.fallback;
  DateTime? _catalogAt;
  Future<Catalog?>? _catalogLoading;
  int _catalogRequest = 0;
  bool get catalogLoading => _catalogLoading != null;
  String catalogError = '';
  Preferences? remotePrefs;
  Arrangement defaults = Arrangement.defaults();
  String dateModePref = 'today';
  String verifyPref = 'auto';
  final Map<String, ({DateTime at, List<Room> rooms})> _rooms = {};
  final Map<String, Future<List<Room>>> _roomRequests = {};
  int _seatRoomsRequest = 0, _layoutRequest = 0;
  Schedule? schedule;
  bool scheduleLoaded = false;
  String scheduleError = '';
  Future<void>? _scheduleLoading;
  bool get scheduleLoading => _scheduleLoading != null;
  List<Task> tasks = [];
  List<Reservation> history = [];
  List<AppEvent> eventLog = [];
  bool recordsLoading = false;
  bool recordsLoaded = false;
  Future<void>? _recordsRequest;
  int _recordsGeneration = 0;

  // ── 界面 ──────────────────────────────────────
  String tab = 'home';
  String page = '';
  Arrangement draft = Arrangement.defaults();
  bool draftTouched = false;
  Phase phase = Phase.editing;
  Txn? txn;
  Pending? pending;
  bool syncBusy = false;
  bool actionBusy = false;
  String? actionId;
  String notice = '';
  bool noticeLogin = false;
  String error = '';
  String loadError = '';
  bool showDraft = false;
  String? focusId;
  Reservation? lastTicket;
  final Map<String, ActionHint> actionHints = {};
  bool saving = false;

  // 预约偏好编辑页
  Arrangement? editor;
  String editorDate = 'today';
  String editorVerify = 'auto';

  // 自己选座
  Arrangement? seatFilter;
  List<SeatOption> seatOptions = const [];
  bool seatSearching = false, seatSearched = false;
  String seatSearchError = '';
  int _seatSearchRequest = 0;
  String? seatBuilding;
  ({String key, bool loading, String error, List<Room> rooms})? roomsView;
  ({
    bool loading,
    String roomId,
    String name,
    int floor,
    String buildingId,
    String date,
    SeatLayout? layout,
  })?
  layoutView;

  final List<ToastItem> toasts = [];
  int _toastSeq = 0;
  final _commands = StreamController<UiCommand>.broadcast();
  Stream<UiCommand> get commands => _commands.stream;

  Future<void> Function()? resume;
  Future<Overview?>? _refreshing;
  Timer? _pollTimer, _tick, _periodic;
  Txn? _polling;
  DateTime? _autoRestoreAt;

  // ════════════════════════════════════════════
  // 启动与持久化
  // ════════════════════════════════════════════
  Future<void> init() async {
    final raw = _globalSp = await SharedPreferences.getInstance();
    serviceMode =
        _initialMode ??
        (_injectedServer ? ServiceMode.automatic : ServiceMode.manual);
    // 旧版曾持久化全局自动模式；普通启动始终进入手机手动预约。
    await raw.remove('serviceMode');
    final sp = _sp = ServicePreferences(raw, manual: isManual);
    installationId = sp.getString('installation') ?? '';
    if (installationId.isEmpty) {
      installationId = 'ins_${uuid().replaceAll('-', '')}';
      await sp.setString('installation', installationId);
    }
    serverApi.base = sp.getString('base') ?? normalizeBase(kDefaultApi);
    themeMode = sp.getString('theme') ?? 'system';
    liveEnabled = raw.getBool('live.enabled') ?? true;
    _liveAsked = raw.getBool('live.asked') ?? false;
    unawaited(refreshLiveSupport());
    await serverApi.restore();
    await directApi.restore();
    if (serverApi.hasSession) {
      try {
        final cached = raw.getString('account');
        if (cached != null) {
          _automaticAccount = ProviderAccount.from(jsonDecode(cached) as Json);
        }
        final cachedOv = raw.getString('automaticOverview');
        if (cachedOv != null) {
          _automaticOverview = Overview.from(jsonDecode(cachedOv) as Json);
        }
      } catch (_) {}
    }
    _restoreProfile();
    ready = true;
    notifyListeners();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
    _periodic = Timer.periodic(const Duration(seconds: 120), (_) {
      if (_foreground && (loggedIn || serverApi.hasSession)) refresh();
    });
    await _resumeProfile();
  }

  void _restoreProfile() {
    final sp = _sp!;
    lastUsername = sp.getString('username') ?? '';
    dateModePref = sp.getString('dateMode') ?? 'today';
    verifyPref = sp.getString('verify') ?? 'auto';
    events.lastEventId = sp.getString('lastEvent');
    _actionCommand = SavedCommand.decode(sp.getString('actionCommand'));
    _taskCommand = SavedCommand.decode(sp.getString('taskCommand'));
    _scheduleCommand = SavedCommand.decode(sp.getString('scheduleCommand'));
    try {
      final c = sp.getString('catalog');
      if (c != null) {
        final cached = Catalog.from(jsonDecode(c) as Json);
        if (cached.rooms.isNotEmpty) catalog = cached;
      }
    } catch (_) {}
    try {
      final d = sp.getString('defaults');
      if (d != null) defaults = Arrangement.fromJson(jsonDecode(d) as Json);
      final u = sp.getString('user');
      if (u != null) user = User.from(jsonDecode(u) as Json);
      final a = sp.getString('account');
      if (a != null) account = ProviderAccount.from(jsonDecode(a) as Json);
      final savedSchedule = sp.getString('schedule');
      if (!isManual && savedSchedule != null) {
        schedule = Schedule(jsonDecode(savedSchedule) as Json);
      }
      txn = Txn.fromJson(jsonDecode(sp.getString('txn') ?? 'null'));
    } catch (_) {}
    defaults.dateMode = dateModePref;
    draft = defaults.copy();
    final command = _actionCommand;
    if (command != null &&
        command.metadata['source'] == 'automatic' &&
        (command.metadata['server_base'] != null &&
                command.metadata['server_base'] != serverBase ||
            serverApi.hasSession &&
                _automaticAccount != null &&
                command.metadata['account_id'] != null &&
                command.metadata['account_id'] != _automaticAccount!.id)) {
      _actionCommand = null;
      unawaited(sp.remove('actionCommand'));
    }
    if (!api.hasSession) {
      user = null;
      account = null;
      txn = null;
      if (_actionCommand?.metadata['source'] != 'automatic' ||
          !serverApi.hasSession) {
        _actionCommand = null;
      }
      _taskCommand = _scheduleCommand = null;
      for (final key in [
        'user',
        'account',
        'txn',
        if (_actionCommand == null) 'actionCommand',
        'taskCommand',
        'scheduleCommand',
        'schedule',
        'lastEvent',
      ]) {
        unawaited(sp.remove(key));
      }
    }
    if (txn != null && !txn!.sent) txn = null;
    if (txn != null) {
      phase = txn!.attemptId == null ? Phase.uncertain : Phase.syncing;
    }
    // 升级或页面缓存丢失后，仍从学校提交日志恢复查询入口。
    // operationId 已知，因此恢复时只读查询，不重发取消等学校请求。
    if (isManual && api.hasSession && _actionCommand == null) {
      final op = directApi.pendingOperations.firstOrNull;
      if (op != null) {
        _actionCommand = SavedCommand(
          path: '/reservations/${op['reservation_id']}/actions/${op['action']}',
          idem: op['idem'] as String?,
          operationId: op['id'] as String?,
          metadata: {
            'reservation_id': op['reservation_id'],
            'action': op['action'],
            'reservation': op['reservation'] ?? {'id': op['reservation_id']},
          },
        );
      }
    }
    actionBusy = _actionCommand != null;
    actionId = _actionCommand?.metadata['reservation_id'] as String?;
  }

  Future<void> _resumeProfile() async {
    final client = api, generation = _profileGeneration;
    if (isManual && serverApi.hasSession) {
      unawaited(refreshAutomaticOverview());
      startEvents();
    }
    if (isManual || serverBase.isNotEmpty) unawaited(loadCaps());
    if (_actionCommand != null && _actionAuthenticated(_actionCommand!)) {
      unawaited(_pollAction());
    }
    if (api.hasSession) {
      await refresh();
      if (client != api || generation != _profileGeneration || _disposed) {
        return;
      }
      startEvents();
      if (!isManual) unawaited(loadSchedule(force: true));
      if (txn?.attemptId != null) _startPolling();
      if (txn != null && txn!.attemptId == null) unawaited(syncTxn());
      unawaited(_resumeCommands());
    }
  }

  Future<bool> switchService(ServiceMode mode) async {
    if (mode == serviceMode) return true;
    if (!_activateService(mode)) return false;
    await _resumeProfile();
    return true;
  }

  bool _activateService(
    ServiceMode mode, {
    bool scopedExit = false,
    bool scopedEntry = false,
  }) {
    if (mode == serviceMode) return true;
    if (!scopedExit &&
        (switchingService ||
            txn != null ||
            actionBusy &&
                !(scopedEntry &&
                    isManual &&
                    _actionCommand?.metadata['source'] == 'automatic') ||
            saving ||
            _taskCommand != null ||
            _scheduleCommand != null ||
            phase != Phase.editing)) {
      toast('请先完成或核验当前操作再切换服务', error: true);
      return false;
    }
    final raw = _globalSp;
    if (raw == null) return false;
    switchingService = true;
    _profileGeneration++;
    events.stop();
    _sessionLost(clearStorage: false);
    serviceMode = mode;
    _sp = ServicePreferences(raw, manual: isManual);
    caps = null;
    capsError = '';
    catalog = Catalog.fallback;
    _catalogAt = null;
    notice = '';
    noticeLogin = false;
    resume = null;
    serverSkew = Duration.zero;
    _restoreProfile();
    switchingService = false;
    notifyListeners();
    return true;
  }

  /// 从底部 Dock 或首页 Banner 一键直达自动预约一级页。
  Future<bool> openAutomationFromHome() async {
    if (_automationFlow) {
      if (page != 'automation') go('me', 'automation');
      return true;
    }
    tab = 'me';
    page = '';
    return openAutomation();
  }

  /// 自动预约只从“我的”的二级菜单进入，服务器配置使用独立的临时流程。
  Future<bool> openAutomation() async {
    if (tab != 'me' || page.isNotEmpty || _automationFlow) return false;
    final snapshot = (
      draft: draft.copy(),
      touched: draftTouched,
      show: showDraft,
    );
    if (!_activateService(ServiceMode.automatic, scopedEntry: true)) {
      return false;
    }
    _manualDraft = snapshot;
    _automationFlow = true;
    tab = 'me';
    page = 'automation';
    notifyListeners();
    unawaited(_resumeProfile());
    return true;
  }

  void _leaveAutomation(String nextTab) {
    final snapshot = _manualDraft;
    // 未确认的服务器命令已持久化，重新进入二级页时继续核验；返回不重发预约。
    if (!_activateService(ServiceMode.manual, scopedExit: true)) return;
    _automationFlow = false;
    _manualDraft = null;
    if (snapshot != null) {
      draft = snapshot.draft;
      draftTouched = snapshot.touched;
      showDraft = snapshot.show;
    }
    tab = nextTab;
    page = '';
    notifyListeners();
    unawaited(_resumeProfile());
  }

  bool _foreground = true;
  void setForeground(bool v) {
    if (_foreground == v) return;
    _foreground = v;
    if (v) {
      _tick ??= Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
      // 可能刚从系统设置返回：重新读取通知权限，并让原生层按新权限重新显示。
      unawaited(refreshLiveSupport().then((_) => live.reset()));
      if (loggedIn || serverApi.hasSession) unawaited(refresh());
      if (_actionCommand != null && _actionAuthenticated(_actionCommand!)) {
        unawaited(_pollAction());
      }
      if (loggedIn || serverApi.hasSession) startEvents();
      if (loggedIn) {
        if (txn?.attemptId != null) _pollNow();
        if (txn != null && txn!.attemptId == null) unawaited(syncTxn());
        unawaited(loadTasks());
        unawaited(loadSchedule(force: true));
        if (page == 'records') unawaited(loadRecords());
        unawaited(_resumeCommands());
      }
    } else {
      events.stop();
      _tick?.cancel();
      _tick = null;
      _pollTimer?.cancel();
      _actionTimer?.cancel();
    }
  }

  void startEvents() {
    if (_foreground && serverApi.hasSession && (isManual || loggedIn)) {
      events.start();
    }
  }

  Future<void> _saveLocal(String key, String? value) async {
    final sp = _sp;
    if (sp == null) {
      if (value == null) return;
      throw ApiError('LOCAL_STORAGE', '尚未完成初始化，请稍后重试');
    }
    final saved = value == null
        ? await sp.remove(key)
        : await sp.setString(key, value);
    if (!saved) throw ApiError('LOCAL_STORAGE', '无法保存提交记录，请检查手机存储后重试');
  }

  Future<void> _persistTxn() =>
      _saveLocal('txn', txn == null ? null : jsonEncode(txn!.toJson()));

  void _onTokens(Json data) {
    final u = data['user'], a = data['provider_account'];
    if (u is Map) {
      user = User.from(u.cast<String, dynamic>());
      _sp?.setString('user', jsonEncode(user!.toJson()));
    }
    if (a is Map && (a['id']?.toString() ?? '').isNotEmpty) {
      account = ProviderAccount.from(a.cast<String, dynamic>());
      _sp?.setString('account', jsonEncode(account!.toJson()));
    }
  }

  void _setAccount(ProviderAccount a) {
    account = a;
    if (!isManual) _automaticAccount = a;
    _schoolExpired = a.sessionStatus == 'expired';
    _sp?.setString('account', jsonEncode(a.toJson()));
  }

  void _sessionLost({bool clearStorage = true}) {
    if (clearStorage && !isManual) {
      _automaticAccount = null;
      _setAutomaticOverview(null);
      _automaticRefreshing = null;
      automaticError = '';
    }
    _profileGeneration++;
    events.reset();
    _refreshing = null;
    _scheduleLoading = null;
    _catalogLoading = null;
    catalogError = '';
    _recordsRequest = null;
    _recordsGeneration++;
    _pollTimer?.cancel();
    _actionTimer?.cancel();
    _actionRequest = null;
    user = null;
    account = null;
    overview = null;
    schedule = null;
    scheduleLoaded = false;
    scheduleError = '';
    recordsLoading = false;
    recordsLoaded = false;
    tasks = [];
    history = [];
    eventLog = [];
    txn = null;
    pending = null;
    _actionCommand = _taskCommand = _scheduleCommand = null;
    actionBusy = false;
    actionId = null;
    saving = false;
    syncBusy = false;
    lastTicket = null;
    focusId = null;
    actionHints.clear();
    _rooms.clear();
    _roomRequests.clear();
    seatBuilding = null;
    roomsView = null;
    layoutView = null;
    _cancelSeatSearch();
    seatFilter = null;
    seatOptions = const [];
    seatSearched = false;
    seatSearchError = '';
    remotePrefs = null;
    editor = null;
    if (const {'prefs', 'automation', 'records', 'seats'}.contains(page)) {
      page = '';
    }
    if (_automationFlow) {
      tab = 'me';
      page = 'automation';
    }
    defaults = Arrangement.defaults()..dateMode = dateModePref;
    draft = defaults.copy();
    draftTouched = false;
    showDraft = false;
    _schoolExpired = false;
    _autoRestoreAt = null;
    error = loadError = '';
    phase = Phase.editing;
    if (clearStorage) {
      _persistTxn();
      _sp?.remove('user');
      _sp?.remove('account');
      for (final key in [
        'lastEvent',
        'actionCommand',
        'taskCommand',
        'scheduleCommand',
        'schedule',
        'defaults',
        'scheduleStart',
      ]) {
        _sp?.remove(key);
      }
    }
    notice = '登录已过期，请重新登录。';
    noticeLogin = true;
    _commands.add(UiCommand.closeSheets);
    notifyListeners();
  }

  Future<void> loadCaps() async {
    final client = api, base = api.base, generation = _profileGeneration;
    try {
      final loaded = Capabilities.from(
        await api.send(
          'GET',
          '/capabilities',
          auth: false,
          timeout: const Duration(seconds: 12),
        ) as Json,
      );
      if (client != api ||
          base != api.base ||
          generation != _profileGeneration ||
          _disposed) {
        return;
      }
      caps = loaded;
      capsError = '';
    } on ApiError catch (e) {
      if (client != api ||
          base != api.base ||
          generation != _profileGeneration ||
          _disposed) {
        return;
      }
      capsError = e.message;
    }
    notifyListeners();
  }

  bool get autoAvailable => !isManual && (caps?.auto ?? false);
  String get verifyMode => isManual ? 'manual' : 'auto';

  // ════════════════════════════════════════════
  // 提示、主题
  // ════════════════════════════════════════════
  void toast(String message, {bool error = false}) {
    if (_disposed) return;
    final t = ToastItem(++_toastSeq, message, error);
    toasts.add(t);
    while (toasts.length > 2) {
      toasts.removeAt(0);
    }
    notifyListeners();
    late final Timer timer;
    timer = Timer(const Duration(milliseconds: 4200), () {
      _toastTimers.remove(timer);
      toasts.remove(t);
      notifyListeners();
    });
    _toastTimers.add(timer);
  }

  void toastError(Object e) =>
      toast(e is ApiError ? e.message : e.toString(), error: true);

  /// 验证码到达或任务结果：震动提醒。
  void signal() {
    HapticFeedback.heavyImpact();
    Timer(const Duration(milliseconds: 120), HapticFeedback.heavyImpact);
    SystemSound.play(SystemSoundType.alert);
  }

  void setTheme(String v) {
    themeMode = v;
    _sp?.setString('theme', v);
    notifyListeners();
  }

  void command(UiCommand c) => _commands.add(c);

  // ════════════════════════════════════════════
  // 数据刷新
  // ════════════════════════════════════════════
  String get today => todayStr();

  Future<Overview?> refresh() {
    if (isManual && _foreground && serverApi.hasSession) {
      unawaited(refreshAutomaticOverview());
    }
    final current = _refreshing;
    if (current != null) return current;
    late final Future<Overview?> next;
    next = _doRefresh().whenComplete(() {
      if (identical(_refreshing, next)) _refreshing = null;
    });
    return _refreshing = next;
  }

  Future<Overview?> _doRefresh() async {
    final client = api, generation = _profileGeneration;
    bool current() =>
        !_disposed && client == api && generation == _profileGeneration;
    if (!api.hasSession) {
      notifyListeners();
      return null;
    }
    try {
      if (account == null || user == null) await _loadIdentity();
      if (!current()) return null;
      final acc = account;
      if (acc == null) throw ApiError('RESOURCE_NOT_FOUND', '没有绑定的学校账号，请重新登录');
      final ov = Overview.from(
        await client.get(
          '/provider-accounts/${acc.id}/overview',
          timeout: const Duration(seconds: 50),
        ) as Json,
      );
      if (!current() || account?.id != acc.id) return null;
      overview = ov;
      if (!isManual) {
        _automaticAccount = acc;
        _setAutomaticOverview(ov);
        automaticError = '';
      }
      loadError = '';
      if (_schoolExpired || account?.sessionStatus == 'expired') {
        _schoolExpired = false;
        if (account?.sessionStatus == 'expired') unawaited(_reloadAccount());
      }
      if (noticeLogin && notice.isNotEmpty) {
        notice = '';
        noticeLogin = false;
      }
      _applyPrefs(ov.prefs);
      if (_catalogAt == null ||
          DateTime.now().difference(_catalogAt!) >
              const Duration(minutes: 30)) {
        unawaited(loadCatalog());
      }
      if (txn != null) _reconcileWith(ov);
      unawaited(loadDraftRooms());
      notifyListeners();
      return ov;
    } on ApiError catch (e) {
      if (!current()) return null;
      if (e.schoolAuth) {
        await _onSchoolExpired();
      } else if (!e.appAuth) {
        loadError = e.message;
      }
      notifyListeners();
      return null;
    }
  }

  /// 手动首页也读取已连接服务器的结果；不会改动手机学校会话或预约偏好。
  Future<Overview?> refreshAutomaticOverview() {
    if (!isManual) return refresh();
    final running = _automaticRefreshing;
    if (running != null) return running;
    late final Future<Overview?> next;
    next = _doRefreshAutomaticOverview().whenComplete(() {
      if (identical(_automaticRefreshing, next)) _automaticRefreshing = null;
    });
    return _automaticRefreshing = next;
  }

  Future<Overview?> _doRefreshAutomaticOverview() async {
    if (serverBase.isEmpty || !serverApi.hasSession) return null;
    final base = serverBase, generation = serverApi.sessionGeneration;
    bool current() =>
        !_disposed &&
        isManual &&
        base == serverBase &&
        serverApi.hasSession &&
        generation == serverApi.sessionGeneration;
    try {
      var acc = _automaticAccount;
      if (acc == null) {
        final accounts = Page.from(
          await serverApi.get('/provider-accounts') as Json,
          ProviderAccount.from,
        );
        if (!current()) return null;
        acc = accounts.items.firstOrNull;
        if (acc == null) return null;
        _automaticAccount = acc;
        await _globalSp?.setString('account', jsonEncode(acc.toJson()));
      }
      final loaded = Overview.from(
        await serverApi.get(
          '/provider-accounts/${acc.id}/overview',
          timeout: const Duration(seconds: 50),
        ) as Json,
      );
      if (!current() || _automaticAccount?.id != acc.id) return null;
      _setAutomaticOverview(loaded);
      automaticError = '';
      notifyListeners();
      return loaded;
    } on ApiError catch (e) {
      if (current()) {
        if (!e.appAuth) {
          // 学校接口慢或过期时，降级读取服务器本地 SQLite 任务列表，避免首页空白。
          try {
            final page = Page.from(
              await serverApi.get(
                '/tasks',
                query: {'limit': '10'},
                timeout: const Duration(seconds: 8),
              ) as Json,
              Task.new,
            );
            if (current()) {
              final prev = _automaticOverview;
              final mergedJson = <String, dynamic>{
                ...?prev?.j,
                'tasks': page.items.map((t) => t.j).toList(),
              };
              _setAutomaticOverview(
                Overview(
                  date: prev?.date ?? today,
                  current: prev?.current ?? const [],
                  future: prev?.future ?? const [],
                  prefs: prev?.prefs ?? Preferences.from(const {}),
                  dates: prev?.dates ?? const [],
                  tasks: page.items,
                  events: prev?.events ?? const [],
                  j: mergedJson,
                ),
              );
            }
          } catch (_) {}
        }
        automaticError = '自动预约结果暂未同步：${e.message}';
        notifyListeners();
      }
      return null;
    }
  }

  Future<void> _loadIdentity() async {
    final client = api, generation = _profileGeneration;
    final me = await client.get('/me') as Json;
    if (client != api || generation != _profileGeneration || _disposed) return;
    user = User.from(me);
    _sp?.setString('user', jsonEncode(user!.toJson()));
    final page = Page.from(
      await client.get('/provider-accounts') as Json,
      ProviderAccount.from,
    );
    if (client != api || generation != _profileGeneration || _disposed) return;
    if (page.items.isNotEmpty) _setAccount(page.items.first);
  }

  Future<void> _reloadAccount() async {
    final client = api, generation = _profileGeneration;
    final acc = account;
    if (acc == null) return;
    try {
      final loaded = ProviderAccount.from(
        await client.get('/provider-accounts/${acc.id}') as Json,
      );
      if (client != api ||
          generation != _profileGeneration ||
          account?.id != acc.id ||
          _disposed) {
        return;
      }
      _setAccount(loaded);
      notifyListeners();
    } catch (_) {}
  }

  /// 学校会话失效：已授权保存密码时自动恢复一次，否则提示重新登录。
  Future<void> _onSchoolExpired() async {
    final client = api, generation = _profileGeneration;
    bool current() =>
        !_disposed && client == api && generation == _profileGeneration;
    _schoolExpired = true;
    final acc = account;
    final recently =
        _autoRestoreAt != null &&
        DateTime.now().difference(_autoRestoreAt!) < const Duration(minutes: 5);
    if (acc != null && acc.credentialsStored && autoAvailable && !recently) {
      _autoRestoreAt = DateTime.now();
      try {
        final a = ProviderAccount.from(
          await client.post(
            '/provider-accounts/${acc.id}/session/refresh',
            body: {
              'verification': {'mode': 'auto'},
            },
            idem: 'sess-${uuid()}',
            timeout: const Duration(seconds: 60),
          ) as Json,
        );
        if (!current()) return;
        _setAccount(a);
        _schoolExpired = false;
        // 当前 refresh 尚未退出，下一次刷新必须等它完成，避免被合并进失败的请求。
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 50), () async {
            await _refreshing;
            if (current() && loggedIn) await refresh();
          }),
        );
        return;
      } catch (_) {}
    }
    if (!current()) return;
    notice = hasSavedPassword(lastUsername)
        ? '学校登录已过期，输入验证码即可恢复。'
        : '学校登录已过期，请重新登录。';
    noticeLogin = true;
    notifyListeners();
  }

  void _applyPrefs(Preferences p) {
    remotePrefs = p;
    if (p.lnu.isEmpty) return;
    final next = Arrangement.fromTemplate(
      p.lnu,
      dateMode: dateModePref,
      fixedStart: defaults.fixedStart,
    );
    defaults = next;
    _sp?.setString('defaults', jsonEncode(next.toJson()));
    if (!draftTouched && phase == Phase.editing) draft = next.copy();
  }

  Future<Catalog?> loadCatalog({bool force = false}) {
    final client = api, generation = _profileGeneration;
    final acc = account;
    if (acc == null) return Future.value(null);
    if (!force &&
        _catalogAt != null &&
        DateTime.now().difference(_catalogAt!) < const Duration(minutes: 5)) {
      return Future.value(catalog);
    }
    if (!force && _catalogLoading != null) return _catalogLoading!;
    final request = ++_catalogRequest;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == acc.id &&
        request == _catalogRequest;
    catalogError = '';
    late final Future<Catalog?> pending;
    pending =
        (() async {
          try {
            final c = Catalog.from(
              await client.get('/provider-accounts/${acc.id}/library/filters')
                  as Json,
            );
            if (!current()) return null;
            if (c.rooms.isEmpty) {
              catalogError = '学校暂未返回房间目录，请稍后重试';
            } else {
              catalog = c;
              _catalogAt = DateTime.now();
              _sp?.setString('catalog', jsonEncode(c.toJson()));
            }
            return c;
          } on ApiError catch (e) {
            if (!current()) return null;
            catalogError = '房间目录同步失败：${_friendly(e)}';
            if (e.schoolAuth) await _onSchoolExpired();
            return null;
          }
        })().whenComplete(() {
          if (identical(_catalogLoading, pending)) {
            _catalogLoading = null;
            notifyListeners();
          }
        });
    _catalogLoading = pending;
    notifyListeners();
    return pending;
  }

  /// 房间余量（学校当前统计，不是所选时段）。60 秒缓存。
  Future<List<Room>> rooms(
    String buildingId,
    String date, {
    bool force = false,
  }) {
    final client = api, generation = _profileGeneration;
    final key = '$buildingId|$date';
    final hit = _rooms[key];
    if (!force &&
        hit != null &&
        DateTime.now().difference(hit.at) < const Duration(seconds: 60)) {
      return Future.value(hit.rooms);
    }
    final pendingRequest = _roomRequests[key];
    if (!force && pendingRequest != null) return pendingRequest;
    final acc = account;
    if (acc == null) return Future.value(const <Room>[]);
    late final Future<List<Room>> request;
    request =
        (() async {
          final data = await client.get(
            '/provider-accounts/${acc.id}/library/rooms',
            query: {'building_id': buildingId, 'date': date, 'limit': '100'},
          ) as Json;
          if (client != api ||
              generation != _profileGeneration ||
              account?.id != acc.id ||
              _disposed) {
            throw ApiError('SESSION_CHANGED', '预约服务已切换');
          }
          final list = Page.from(data, Room.from).items;
          if (identical(_roomRequests[key], request)) {
            _rooms[key] = (at: DateTime.now(), rooms: list);
          }
          return list;
        })().whenComplete(() {
          if (identical(_roomRequests[key], request)) _roomRequests.remove(key);
        });
    return _roomRequests[key] = request;
  }

  Future<void> loadDraftRooms() async {
    final client = api, generation = _profileGeneration;
    final first = draft.targets.isEmpty ? null : draft.targets.first;
    if (first == null || !loggedIn) return;
    final date = draftDate();
    try {
      await rooms(first.buildingId, date);
      if (client == api && generation == _profileGeneration && !_disposed) {
        notifyListeners();
      }
    } catch (_) {}
  }

  /// 首选房间的实时空位（只用缓存，不阻塞界面）。
  Room? draftRoomStats() {
    final first = draft.targets.isEmpty ? null : draft.targets.first;
    if (first == null) return null;
    final hit = _rooms['${first.buildingId}|${draftDate()}'];
    if (hit == null) return null;
    for (final r in hit.rooms) {
      if (r.id == first.roomId) return r;
    }
    return null;
  }

  // ════════════════════════════════════════════
  // 预约数据
  // ════════════════════════════════════════════
  List<Reservation> get reservations => overview?.all ?? const [];

  bool get _showAutomaticResults {
    if (!isManual || !serverApi.hasSession) return false;
    final manualUser = directApi.school.session?.username ?? '';
    final automaticUser = _globalSp?.getString('username') ?? '';
    return manualUser.isEmpty ||
        automaticUser.isEmpty ||
        manualUser == automaticUser;
  }

  /// 两条服务返回同一次学校预约时，优先使用手机刚读取的状态。
  List<Reservation> get homeReservations {
    if (!_showAutomaticResults) return reservations;
    String key(Reservation r) => r.upstreamId.isNotEmpty
        ? r.upstreamId
        : '${r.date}|${r.roomId}|${r.seatName}|${r.start}|${r.end}';
    final list = [...reservations];
    final seen = list.map(key).toSet();
    for (final r in _automaticOverview?.all ?? const <Reservation>[]) {
      if (r.date.compareTo(today) >= 0 && seen.add(key(r))) list.add(r);
    }
    return list;
  }

  List<Task> get homeTasks => _showAutomaticResults
      ? _automaticOverview?.tasks ?? const []
      : overview?.tasks ?? const [];

  bool isServerReservation(Reservation r) => _serverReservation(r);

  bool _serverReservation(Reservation r) =>
      _showAutomaticResults &&
      !reservations.any((own) => own.id == r.id) &&
      (_automaticOverview?.all.any((remote) => remote.id == r.id) ?? false);

  Reservation? findReservation(String? id) {
    if (id == null) return null;
    for (final r in homeReservations) {
      if (r.id == id) return r;
    }
    return null;
  }

  String roomName(String roomId) => catalog.room(roomId)?.name ?? '房间 $roomId';
  int? roomFloor(String roomId) => catalog.room(roomId)?.floor;
  String buildingName(String id) {
    final n = catalog.buildingName(id);
    return n.isNotEmpty ? n : Catalog.fallback.buildingName(id);
  }

  String draftDate([Arrangement? a]) {
    final mode = (a ?? draft).dateMode;
    final t = today;
    if (mode == 'today') return t;
    if (mode == 'tomorrow') return shiftDate(t, 1);
    if (mode == 'auto') {
      final dates = [...?overview?.dates]..sort();
      return dates.firstWhere((d) => d.compareTo(t) >= 0, orElse: () => t);
    }
    return mode;
  }

  /// 开始方式在非今天时只能为固定时间。
  bool startIsNow([Arrangement? a]) =>
      (a ?? draft).startMode == 'now' && draftDate(a) == today;

  // ════════════════════════════════════════════
  // 登录
  // ════════════════════════════════════════════
  Future<void> setServer(String input) async {
    final base = validateBase(input);
    if (base.isEmpty) throw ApiError('NO_SERVER', '请填写服务器地址');
    if (base == serverApi.base && !isManual) {
      await loadCaps();
      if (capsError.isNotEmpty) throw ApiError.networkError(capsError);
      await _saveLocal('base', base);
      return;
    }
    // 先确认新地址可用，避免一次输入错误就丢失旧服务器的登录。
    final probe = ApiClient(TokenVault())..base = base;
    late final Capabilities available;
    try {
      available = Capabilities.from(
        await probe.send(
          'GET',
          '/capabilities',
          auth: false,
          timeout: const Duration(seconds: 12),
        ) as Json,
      );
    } finally {
      probe.dispose();
    }
    // 地址是全局设置，只有落盘成功才切换会话，重启后继续使用。
    await _saveLocal('base', base);
    if (serverApi.hasSession && base != serverApi.base) {
      _automaticAccount = null;
      _setAutomaticOverview(null);
      _automaticRefreshing = null;
      automaticError = '';
      if (isManual) {
        await serverApi.clearSession();
        for (final key in [
          'user',
          'account',
          'txn',
          'actionCommand',
          'taskCommand',
          'scheduleCommand',
          'schedule',
          'lastEvent',
          'defaults',
          'catalog',
        ]) {
          await _globalSp?.remove(key);
        }
      } else {
        await logout(silent: true);
      }
    }
    serverApi.base = base;
    if (!isManual) {
      caps = available;
      capsError = '';
      catalog = Catalog.fallback;
      _catalogAt = null;
      _rooms.clear();
      _sp?.remove('catalog');
    }
    notifyListeners();
  }

  Future<Challenge> createLoginChallenge(String username) async {
    final data = await api.send(
      'POST',
      '/auth/challenges',
      body: {'provider_id': 'lnu', 'school_username': username},
      auth: false,
      timeout: const Duration(seconds: 25),
    ) as Json;
    return Challenge(data);
  }

  Future<Challenge> refreshLoginChallenge(Challenge c) async {
    final data = await api.send(
      'POST',
      '/auth/challenges/${c.id}/refresh',
      headers: {'X-Challenge-Token': c.ticket},
      auth: false,
    ) as Json;
    return Challenge(data);
  }

  Json _verification(Challenge? ch, String? answer) => ch == null
      ? {'mode': 'auto'}
      : {
          'mode': 'manual',
          'challenge_id': ch.id,
          'challenge_version': ch.version,
          'challenge_ticket': ch.ticket,
          'answer': answer ?? '',
        };

  /// App 登录（同时建立学校会话）。ch 为空时由服务器自动识别登录验证码。
  Future<void> login({
    required String username,
    required String password,
    required bool remember,
    Challenge? ch,
    String? answer,
  }) async {
    final client = api, generation = ++_profileGeneration;
    void current() {
      if (_disposed || client != api || generation != _profileGeneration) {
        throw ApiError('SESSION_CHANGED', '预约服务已切换，请重新登录');
      }
    }

    final data = await client.send(
      'POST',
      '/auth/login',
      body: {
        'provider_id': 'lnu',
        'school_username': username,
        'password': password,
        'remember_credential': remember,
        'device': {
          'installation_id': installationId,
          'platform': defaultTargetPlatform == TargetPlatform.iOS
              ? 'ios'
              : 'android',
          'name': '座约 App',
        },
        'verification': _verification(ch, answer),
      },
      auth: false,
      timeout: const Duration(seconds: 60),
    ) as Json;
    current();
    await client.adoptTokens(data);
    current();
    events.reset();
    _sp?.remove('lastEvent');
    lastUsername = username;
    await _sp?.setString('username', username);
    current();
    final a = data['provider_account'];
    if (a is Map) _setAccount(ProviderAccount.from(a.cast<String, dynamic>()));
    notice = '';
    noticeLogin = false;
    _schoolExpired = false;
    overview = null;
    _rooms.clear();
    _roomRequests.clear();
    scheduleLoaded = false;
    _recordsRequest = null;
    _recordsGeneration++;
    recordsLoading = false;
    recordsLoaded = false;
    await loadCatalog(force: true);
    current();
    await refresh();
    current();
    startEvents();
    final r = resume;
    resume = null;
    if (r != null) await r();
  }

  /// 恢复学校会话（App 会话仍有效）。password 为空时使用服务器保存的密码。
  Future<void> relogin({
    String? password,
    Challenge? ch,
    String? answer,
    bool? remember,
  }) async {
    final client = api, generation = _profileGeneration;
    final acc = account;
    if (acc == null) throw ApiError('UNAUTHENTICATED', '请先登录');
    final a = ProviderAccount.from(
      await client.post(
        '/provider-accounts/${acc.id}/session/refresh',
        body: {
          if (password != null && password.isNotEmpty) 'password': password,
          'remember_credential': ?remember,
          'verification': _verification(ch, answer),
        },
        idem: 'sess-${uuid()}',
        timeout: const Duration(seconds: 60),
      ) as Json,
    );
    if (_disposed || client != api || generation != _profileGeneration) {
      throw ApiError('SESSION_CHANGED', '预约服务已切换');
    }
    _setAccount(a);
    _schoolExpired = false;
    notice = '';
    noticeLogin = false;
    await refresh();
    if (_disposed || client != api || generation != _profileGeneration) return;
    final r = resume;
    resume = null;
    if (r != null) await r();
  }

  Future<void> logout({bool silent = false}) async {
    final client = api, generation = ++_profileGeneration;
    try {
      if (client.hasSession) {
        await client.post('/auth/logout', timeout: const Duration(seconds: 10));
      }
    } catch (_) {}
    await client.clearSession();
    if (_disposed || client != api || generation != _profileGeneration) return;
    _sessionLost();
    notice = '';
    noticeLogin = false;
    draftTouched = false;
    draft = defaults.copy();
    if (!silent) toast('已退出登录');
    notifyListeners();
  }

  /// 需要登录时：App 未登录 → 登录弹层；学校会话过期 → 恢复学校登录。
  void requireLogin(Future<void> Function()? then) {
    resume = then;
    _commands.add(loggedIn ? UiCommand.relogin : UiCommand.login);
  }

  // ════════════════════════════════════════════
  // 找座与预约
  // ════════════════════════════════════════════
  Json _arrangementBody(Arrangement req, String date) {
    final now = req.startMode == 'now' && date == today;
    return {
      'provider_account_id': account!.id,
      'booking_date': date,
      'timezone': 'Asia/Shanghai',
      'start_mode': now ? 'now' : 'fixed',
      if (!now) 'start_time': req.fixedStart,
      'duration_minutes': req.durationMinutes,
      'targets': req.targets.map((t) => t.toJson()).toList(),
      'fallback': req.fallback.toJson(req.durationMinutes),
    };
  }

  Future<void> book({Arrangement? request, String? date, String? mode}) async {
    if (phase != Phase.editing) return;
    if (actionBusy) {
      toast('正在确认上次操作，请稍后再找座');
      return;
    }
    final req = (request ?? draft).copy();
    if (!loggedIn || schoolExpired) {
      requireLogin(() => book(request: req, date: date, mode: mode));
      return;
    }
    if (!isManual && mode != 'manual' && !autoAvailable) {
      toast('服务器未配置自动验证，请先配置或切换手动预约', error: true);
      return;
    }
    if (req.targets.isEmpty) {
      error = '请先添加房间';
      notifyListeners();
      return;
    }
    final client = api, generation = _profileGeneration;
    final accountId = account!.id;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == accountId;
    phase = Phase.searching;
    error = '';
    notice = '';
    tab = 'home';
    page = '';
    layoutView = null;
    _cancelSeatSearch();
    _commands.add(UiCommand.closeSheets);
    notifyListeners();
    try {
      final bookingDate = date ?? draftDate(req);
      final plan = Plan(
        await client.post(
          '/booking-plans',
          body: _arrangementBody(req, bookingDate),
          timeout: const Duration(seconds: 60),
        ) as Json,
      );
      if (!current()) return;
      final t = txn = Txn(
        idem: 'att-${uuid()}',
        plan: plan,
        request: req,
        mode: mode ?? verifyMode,
        startedAt: DateTime.now().millisecondsSinceEpoch,
      );
      if (t.mode == 'auto') {
        // 自动识别：先确认实际安排（座位、时段、调整原因），再交给服务器验证并提交。
        phase = Phase.captcha;
        notifyListeners();
        _commands.add(UiCommand.confirm);
        return;
      }
      notifyListeners();
      await _createAttempt();
    } on ApiError catch (e) {
      if (current()) _bookingFailed(e);
    } finally {
      if (current()) {
        if (phase == Phase.searching && txn == null) phase = Phase.editing;
        notifyListeners();
      }
    }
  }

  Future<void> _createAttempt() async {
    final t = txn;
    if (t == null) return;
    final client = api, generation = _profileGeneration;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        txn == t;
    t.sent = true;
    try {
      await _persistTxn();
      if (!current()) return;
      final a = BookingAttempt(
        await client.post(
          '/booking-attempts',
          body: {
            'plan_id': t.plan.id,
            'plan_revision': t.plan.revision,
            'verification_mode': t.mode,
            'client_reference': 'zuoyue-app',
          },
          idem: t.idem,
        ) as Json,
      );
      if (!current()) return;
      t.attemptId = a.id;
      await _persistTxn();
      if (!current()) return;
      await _applyAttempt(a);
      _startPolling();
    } on ApiError catch (e) {
      if (!current()) return;
      if (_unknownCommand(e)) {
        phase = Phase.uncertain;
        t.checked = false;
        _persistTxn();
        toastError(e);
      } else {
        _bookingFailed(e);
      }
    }
  }

  void _bookingFailed(ApiError e) {
    txn = null;
    _persistTxn();
    pending = null;
    _commands.add(UiCommand.closeCaptcha);
    phase = Phase.editing;
    if (e.schoolAuth) {
      error = '';
      unawaited(_onSchoolExpired());
    } else if (e.appAuth) {
      error = '';
    } else {
      error = _friendly(e);
    }
    notifyListeners();
  }

  String _friendly(ApiError e) {
    switch (e.code) {
      case 'NO_SEATS_AVAILABLE':
        return '按你的偏好没有找到可预约的座位';
      case 'BOOKING_NOT_OPEN':
        return '这一天还未开放预约';
      case 'START_TIME_PASSED':
        return '开始时间已过，请调整开始时间';
      case 'RATE_LIMITED':
        return '操作太频繁，请${e.retryAfter != null ? ' ${e.retryAfter} 秒' : '稍'}后再试';
      case 'ACCOUNT_BUSY':
        return '账号有正在处理的预约或操作，请稍后再试';
      default:
        return e.message;
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    if (!_foreground || _disposed) return;
    final t = txn;
    if (t == null || t.attemptId == null) return;
    final slow = t.status == 'reconciling' || phase == Phase.captcha;
    _pollTimer = Timer(Duration(milliseconds: slow ? 3000 : 1200), _pollNow);
  }

  Future<void> _pollNow() async {
    final t = txn;
    if (t == null || t.attemptId == null || identical(_polling, t)) return;
    _polling = t;
    _pollTimer?.cancel();
    try {
      final a = BookingAttempt(
        await api.get('/booking-attempts/${t.attemptId}') as Json,
      );
      if (txn == t) await _applyAttempt(a);
    } on ApiError catch (e) {
      if (txn == t && e.code == 'RESOURCE_NOT_FOUND') {
        _bookingFailed(ApiError('RESOURCE_NOT_FOUND', '这次预约已不存在，请重新找座'));
      }
    } finally {
      if (identical(_polling, t)) _polling = null;
      if (txn != null && txn == t) _startPolling();
    }
  }

  Future<void> _applyAttempt(BookingAttempt a) async {
    final t = txn;
    if (t == null) return;
    t.status = a.status;
    if (a.j.containsKey('plan_snapshot') && a.plan.id.isNotEmpty) {
      t.plan = a.plan;
    }
    _persistTxn();
    switch (a.status) {
      case 'queued' || 'planning' || 'verifying':
        if (t.mode == 'auto' || pending?.submitting == true) {
          // 自动识别在确认之后才创建尝试；人工点选已提交答案。
          phase = Phase.submitting;
        } else if (pending != null) {
          phase = Phase.captcha;
        } else {
          phase = Phase.searching;
        }
      case 'awaiting_challenge':
        final p = pending;
        if (p == null || p.ch.id != a.challengeId || p.submitting) {
          final retry = p != null && p.submitting;
          await _loadChallenge(a, message: retry ? '验证码未通过，已换一张，请重新点选' : null);
        } else {
          phase = Phase.captcha;
        }
      case 'submitting':
        phase = Phase.submitting;
      case 'reconciling':
        phase = Phase.syncing;
        _commands.add(UiCommand.closeCaptcha);
        pending = null;
      case 'succeeded':
        await _succeeded(a);
        return;
      case 'failed':
        final e = a.lastError;
        if (t.mode == 'auto' &&
            const {
              'CAPTCHA_ABSTAINED',
              'CAPTCHA_BUDGET_EXHAUSTED',
              'OCR_UNAVAILABLE',
            }.contains(e?.code)) {
          // 自动识别没有把握：改为人工点选，同一安排重新找座。
          txn = null;
          _persistTxn();
          phase = Phase.editing;
          toast('自动识别未通过，可以切换手动预约后重试', error: true);
          return;
        }
        _bookingFailed(
          ApiError(e?.code ?? 'FAILED', e?.message ?? '预约失败，请调整安排后再试'),
        );
        return;
      case 'expired':
        final e = a.lastError;
        _bookingFailed(
          ApiError(
            e?.code ?? 'EXPIRED',
            e?.code == 'CHALLENGE_EXPIRED' || e == null
                ? '验证码已过期，安排已保留，请重新找座。'
                : e.message,
          ),
        );
        return;
      case 'cancelled':
        txn = null;
        pending = null;
        _persistTxn();
        _commands.add(UiCommand.closeCaptcha);
        phase = Phase.editing;
    }
    notifyListeners();
  }

  Future<void> _succeeded(BookingAttempt a) async {
    pending = null;
    _commands.add(UiCommand.closeCaptcha);
    txn = null;
    _persistTxn();
    phase = Phase.editing;
    showDraft = false;
    draftTouched = false;
    focusId = a.reservationId;
    error = '';
    toast('预约成功');
    signal();
    notifyListeners();
    await refresh();
  }

  /// 自动识别模式下确认实际安排。
  Future<void> confirmBook() async {
    final t = txn;
    if (t == null || t.sent || phase != Phase.captcha) return;
    phase = Phase.submitting;
    _commands.add(UiCommand.closeCaptcha);
    notifyListeners();
    await _createAttempt();
    notifyListeners();
  }

  /// 放弃尚未提交的方案（计划只是查询结果，不占座）。
  void cancelConfirm() {
    final t = txn;
    if (t == null || t.sent) {
      _commands.add(UiCommand.closeCaptcha);
      return;
    }
    txn = null;
    _persistTxn();
    phase = Phase.editing;
    _commands.add(UiCommand.closeCaptcha);
    notifyListeners();
    unawaited(
      api
          .send('DELETE', '/booking-plans/${t.plan.id}')
          .then((_) {}, onError: (_) {}),
    );
  }

  /// 本地无法确认的提交（创建尝试时断线）：按同一幂等键重发即可得到同一个尝试。
  Future<void> syncTxn() async {
    final t = txn;
    if (t == null || syncBusy) return;
    final client = api, generation = _profileGeneration;
    bool current() =>
        !_disposed && client == api && generation == _profileGeneration;
    syncBusy = true;
    notifyListeners();
    try {
      if (t.attemptId == null) {
        await _createAttempt();
      } else {
        await _pollNow();
      }
      if (!current()) return;
      t.checked = true;
      await refresh();
    } finally {
      if (current()) {
        syncBusy = false;
        notifyListeners();
      }
    }
  }

  void _reconcileWith(Overview ov) {
    final t = txn;
    if (t == null || t.attemptId != null) return;
    final p = t.plan.actual;
    for (final r in ov.all) {
      if (r.active &&
          r.date == p.date &&
          r.seatName == p.seatName &&
          r.roomId == p.roomId &&
          hm(r.end) == hm(p.end)) {
        txn = null;
        _persistTxn();
        phase = Phase.editing;
        focusId = r.id;
        toast('预约已同步');
        return;
      }
    }
  }

  /// 未知结果只能按原来的幂等键核验；空的预约列表不能证明提交失败。
  Future<void> retryUncertain() async {
    await syncTxn();
    if (txn != null) toast('这次预约仍在确认中，请稍后查询');
  }

  // ── 验证码 ─────────────────────────────────
  Future<void> _loadChallenge(BookingAttempt a, {String? message}) async {
    final t = txn;
    try {
      final ch = Challenge(
        await api.get('/booking-attempts/${a.id}/challenge') as Json,
      );
      if (txn != t || t?.attemptId != a.id) return;
      pending = Pending(ch, message: message, source: txn?.source);
      phase = Phase.captcha;
      notifyListeners();
      _commands.add(UiCommand.captcha);
      if (message == null) signal();
    } on ApiError catch (e) {
      if (txn != t || t?.attemptId != a.id) return;
      if (e.code == 'CHALLENGE_EXPIRED' ||
          e.code == 'CHALLENGE_STATE_CONFLICT' ||
          e.code == 'TASK_STATE_CONFLICT') {
        return;
      }
      toastError(e);
    }
  }

  /// 点选：坐标为原图整数像素，按提示顺序。
  Future<void> capClick(int x, int y) async {
    final p = pending;
    if (p == null ||
        phase != Phase.captcha ||
        p.submitting ||
        p.refreshing ||
        p.secondsLeft <= 0) {
      return;
    }
    if (x < 0 ||
        y < 0 ||
        x >= p.ch.width ||
        y >= p.ch.height ||
        p.clicks.length >= p.ch.count) {
      return;
    }
    p.clicks.add((x: x, y: y));
    HapticFeedback.selectionClick();
    notifyListeners();
    if (p.clicks.length == p.ch.count) await _submitAnswer(p);
  }

  Future<void> _submitAnswer(Pending p) async {
    final t = txn;
    if (t?.attemptId == null) return;
    p.submitting = true;
    p.message = null;
    phase = Phase.submitting;
    notifyListeners();
    try {
      final a = BookingAttempt(
        await api.post(
          '/booking-attempts/${t!.attemptId}/challenge/answer',
          body: {
            'challenge_id': p.ch.id,
            'challenge_version': p.ch.version,
            'clicks': p.clicks.map((c) => {'x': c.x, 'y': c.y}).toList(),
          },
          idem: 'ans-${uuid()}',
        ) as Json,
      );
      if (pending == p) await _applyAttempt(a);
      _startPolling();
    } on ApiError catch (e) {
      if (pending != p) return;
      if (_unknownCommand(e)) {
        // 先核验服务器状态，不能把响应丢失直接当成提交失败。
        p.message = '连接中断，正在确认验证码提交结果';
        phase = Phase.submitting;
        notifyListeners();
        unawaited(_pollNow());
      } else if (e.code == 'CHALLENGE_EXPIRED' ||
          e.code == 'CHALLENGE_STATE_CONFLICT') {
        p.submitting = false;
        unawaited(_pollNow());
      } else {
        _bookingFailed(e);
      }
    }
  }

  Future<void> refreshCaptcha() async {
    final p = pending, t = txn;
    if (p == null || t?.attemptId == null || p.refreshing || p.submitting) {
      return;
    }
    p.refreshing = true;
    notifyListeners();
    try {
      final ch = Challenge(
        await api.post(
          '/booking-attempts/${t!.attemptId}/challenge/refresh',
          body: {'challenge_version': p.ch.version},
        ) as Json,
      );
      if (pending != p) return;
      pending = Pending(ch, source: p.source);
      phase = Phase.captcha;
    } on ApiError catch (e) {
      if (pending != p || txn != t) return;
      p.refreshing = false;
      if (e.code == 'CAPTCHA_BUDGET_EXHAUSTED') {
        toast('换图次数已用完，请重新找座', error: true);
        await cancelCaptcha();
        return;
      }
      toastError(e);
      if (e.code == 'CHALLENGE_EXPIRED' || e.code == 'TASK_STATE_CONFLICT') {
        unawaited(_pollNow());
      }
    }
    notifyListeners();
  }

  Future<void> cancelCaptcha({String? reason}) async {
    final p = pending, t = txn;
    if (t == null) return;
    if (p != null && (p.submitting || p.refreshing)) return;
    p?.refreshing = true;
    notifyListeners();
    try {
      if (t.attemptId != null) {
        await api.post(
          '/booking-attempts/${t.attemptId}/cancel',
          idem: 'cancel-${t.attemptId}',
        );
      }
      if (txn != t || pending != p) return;
      txn = null;
      pending = null;
      _persistTxn();
      phase = Phase.editing;
      if (reason != null) error = reason;
      _commands.add(UiCommand.closeCaptcha);
    } on ApiError catch (e) {
      if (txn != t || pending != p) return;
      p?.refreshing = false;
      if (e.uncertain) {
        phase = Phase.syncing;
        pending = null;
        _commands.add(UiCommand.closeCaptcha);
      } else {
        toastError(e);
      }
    }
    notifyListeners();
  }

  void _onTick() {
    final p = pending;
    if (p != null &&
        phase == Phase.captcha &&
        !p.submitting &&
        !p.refreshing &&
        p.secondsLeft <= 0) {
      cancelCaptcha(reason: '验证码已过期，安排已保留，请重新找座。');
    }
    tickListeners.value++;
  }

  // ════════════════════════════════════════════
  // 实况通知
  // ════════════════════════════════════════════

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
    _syncLive();
  }

  /// 状态变化后同步实况通知；内容不变时 LiveStatus 不会重复发给系统。
  void _syncLive() {
    if (_disposed || !ready) return;
    // 已登录但预约列表还没读到时不能当作“没有预约”，否则冷启动会先清掉通知。
    if (loggedIn && overview == null && homeReservations.isEmpty) return;
    if (_showAutomaticResults &&
        _automaticOverview == null &&
        reservations.isEmpty) {
      return;
    }
    live.enabled = liveEnabled;
    final list = loggedIn || _showAutomaticResults
        ? homeReservations
        : const <Reservation>[];
    unawaited(live.sync(list));
    if (!_liveAsked && liveEnabled && liveReservation(list, nowUtc()) != null) {
      // 第一次有需要显示的预约时才请求通知权限，用户能理解它的用途。
      _liveAsked = true;
      unawaited(_globalSp?.setBool('live.asked', true));
      unawaited(_askLivePermission());
    }
  }

  Future<void> _askLivePermission() async {
    await live.requestPermission();
    await refreshLiveSupport();
    live.reset();
    _syncLive();
  }

  Future<void> refreshLiveSupport() async {
    final s = await live.support();
    if (_disposed) return;
    liveSupport = s;
    if (s.available) super.notifyListeners();
  }

  Future<void> setLiveEnabled(bool on) async {
    liveEnabled = on;
    await _globalSp?.setBool('live.enabled', on);
    if (on && !liveSupport.notificationsAllowed) {
      await live.requestPermission();
      await refreshLiveSupport();
    }
    live.reset();
    notifyListeners();
  }

  /// 每秒递增，供倒计时与进度条局部刷新。
  final ValueNotifier<int> tickListeners = ValueNotifier(0);

  // ════════════════════════════════════════════
  // 预约动作：签到 / 暂离 / 返回 / 结束 / 取消
  // ════════════════════════════════════════════
  Future<void> doAction(Reservation r, String action) async {
    if (actionBusy || txn != null || !r.allowed.contains(action)) return;
    final remote = _serverReservation(r);
    if (!remote && (!loggedIn || schoolExpired)) {
      requireLogin(() => doAction(r, action));
      return;
    }
    _actionCommand = SavedCommand(
      path: '/reservations/${r.id}/actions/$action',
      metadata: {
        'reservation_id': r.id,
        'action': action,
        'reservation': r.toJson(),
        'source': remote ? 'automatic' : serviceMode.name,
        'account_id': remote ? _automaticAccount?.id : account?.id,
        if (remote || !isManual) 'server_base': serverBase,
      },
    );
    actionBusy = true;
    actionId = r.id;
    notifyListeners();
    await _pollAction();
  }

  Future<void> _pollAction() {
    final current = _actionRequest;
    if (current != null) return current;
    late final Future<void> next;
    next = _doPollAction().whenComplete(() {
      if (identical(_actionRequest, next)) _actionRequest = null;
    });
    return _actionRequest = next;
  }

  ApiClient _actionClient(SavedCommand command) =>
      command.metadata['source'] == 'automatic' ? serverApi : api;

  bool _actionAuthenticated(SavedCommand command) {
    final client = _actionClient(command);
    if (!client.hasSession) return false;
    if (identical(client, serverApi) &&
        command.metadata['server_base'] != null &&
        command.metadata['server_base'] != serverBase) {
      return false;
    }
    final expected = command.metadata['account_id'];
    final actual = identical(client, serverApi)
        ? _automaticAccount?.id
        : account?.id;
    return expected == null || expected == actual;
  }

  Future<void> _doPollAction() async {
    final c = _actionCommand;
    if (c == null ||
        identical(_actionPolling, c) ||
        !_actionAuthenticated(c) ||
        _disposed) {
      return;
    }
    final client = _actionClient(c);
    bool current() =>
        _actionCommand == c &&
        !_disposed &&
        identical(client, _actionClient(c)) &&
        _actionAuthenticated(c);
    _actionPolling = c;
    _actionTimer?.cancel();
    try {
      await _saveLocal('actionCommand', c.encode());
      if (!current()) return;
      final op = ReservationOperation(
        (c.operationId == null
                ? await client.post(c.path, body: c.body, idem: c.idem)
                : await client.get('/reservation-operations/${c.operationId}'))
            as Json,
      );
      if (!current()) return;
      c.operationId = op.id;
      await _saveLocal('actionCommand', c.encode());
      if (!current()) return;
      _commands.add(UiCommand.closeSheets);
      final r = Reservation.from(
        ((op.j['reservation'] ?? c.metadata['reservation']) as Map)
            .cast<String, dynamic>(),
      );
      final action = c.metadata['action'] as String;
      if (op.status == 'succeeded') {
        final msg = _actionDone[action] ?? '操作成功';
        toast(msg);
        actionHints[r.id] = ActionHint(msg, switch (action) {
          'leave' => ['away'],
          'check-in' || 'return' => ['in_use'],
          'stop' => ['completed'],
          _ => ['cancelled'],
        });
        if (action == 'stop' || action == 'cancel') {
          lastTicket = r.withStatus(
            action == 'stop' ? 'completed' : 'cancelled',
          );
          showDraft = false;
        }
        notice = '';
      } else if (op.status == 'failed') {
        notice = '';
        toast(
          op.lastError?.message ?? '${actionName[action] ?? '操作'}失败',
          error: true,
        );
      } else {
        notice = '操作结果待确认，请稍后查询学校预约。';
      }
      focusId = r.id;
      if (op.terminal) {
        _actionCommand = null;
        await _saveLocal('actionCommand', null);
        actionBusy = false;
        actionId = null;
      }
      await refresh();
      if (isManual && identical(client, serverApi)) {
        await refreshAutomaticOverview();
      }
    } on ApiError catch (e) {
      if (_actionCommand != c) return;
      if (e.schoolAuth) {
        if (isManual && identical(client, serverApi)) {
          automaticError = '自动预约账号登录需要恢复，请到“我的 → 自动预约”重新登录';
        } else {
          await _onSchoolExpired();
        }
      }
      if (e.network ||
          e.uncertain ||
          e.status >= 500 ||
          e.code == 'COMMAND_IN_PROGRESS') {
        notice = '操作结果待确认，请查询学校预约后再操作。';
        _commands.add(UiCommand.closeSheets);
      } else {
        toastError(e);
        _actionCommand = null;
        await _saveLocal('actionCommand', null);
        actionBusy = false;
        actionId = null;
      }
    } finally {
      if (identical(_actionPolling, c)) _actionPolling = null;
      if (_actionCommand != null && _foreground && !_disposed) {
        _actionTimer = Timer(const Duration(seconds: 3), _pollAction);
      }
      notifyListeners();
    }
  }

  Future<void> syncReservation(Reservation r) async {
    final remote = _serverReservation(r);
    final client = remote ? serverApi : api;
    final current = _actionRequest;
    if (current != null) await current;
    if (_actionCommand?.metadata['reservation_id'] == r.id) await _pollAction();
    try {
      await client.post('/reservations/${r.id}/sync');
    } catch (_) {}
    await refresh();
    if (remote && isManual) await refreshAutomaticOverview();
  }

  String get pendingActionName =>
      actionName[_actionCommand?.metadata['action']] ?? '上次操作';
  bool get actionChecking => _actionRequest != null;

  Future<void> queryPendingAction() async {
    if (!actionBusy) {
      await refresh();
      return;
    }
    final current = _actionRequest;
    if (current != null) await current;
    if (actionBusy) await _pollAction();
    await refresh();
  }

  // ════════════════════════════════════════════
  // 页面导航与安排
  // ════════════════════════════════════════════
  void go(String nextTab, [String nextPage = '']) {
    if (nextPage == 'automation' &&
        (nextTab != 'me' || !_automationFlow || isManual)) {
      return;
    }
    if (_automationFlow &&
        (nextTab != 'me' ||
            !const {
              'automation',
              'prefs',
              'account',
              'records',
            }.contains(nextPage))) {
      _leaveAutomation(nextTab);
      return;
    }
    if (page == 'prefs' && nextPage != 'prefs') editor = null;
    if (nextPage != 'seats') _cancelSeatSearch();
    tab = nextTab;
    page = nextPage;
    if (nextPage != 'seats') layoutView = null;
    notifyListeners();
  }

  /// Android 返回键：子页面 → 上一级；我的 → 预约。返回 true 表示已处理。
  bool back() {
    if (_automationFlow) {
      if (page == 'prefs' || page == 'account' || page == 'records') {
        editor = null;
        go('me', 'automation');
      } else {
        _leaveAutomation('me');
      }
      return true;
    }
    if (page == 'seats' && layoutView != null) {
      layoutView = null;
    } else if (page.isNotEmpty) {
      if (page == 'prefs') editor = null;
      if (page == 'seats') _cancelSeatSearch();
      page = '';
    } else if (tab != 'home') {
      tab = 'home';
    } else {
      return false;
    }
    notifyListeners();
    return true;
  }

  void touchDraft(void Function(Arrangement d) edit) {
    edit(draft);
    draftTouched = true;
    error = '';
    notifyListeners();
    unawaited(loadDraftRooms());
  }

  void again() {
    draft = defaults.copy();
    draftTouched = false;
    showDraft = true;
    notice = '';
    error = '';
    notifyListeners();
    unawaited(loadDraftRooms());
  }

  void focusTicket(String? id) {
    focusId = id;
    showDraft = false;
    notifyListeners();
  }

  // ── 自己选座 ───────────────────────────────
  Future<void> openSeats() async {
    if (phase != Phase.editing) return;
    if (!loggedIn || schoolExpired) {
      requireLogin(openSeats);
      return;
    }
    tab = 'home';
    page = 'seats';
    layoutView = null;
    _cancelSeatSearch();
    final date = draftDate();
    final clock = shanghaiNow();
    final start = startIsNow()
        ? hmOf(
            (((clock.hour * 60 + clock.minute) ~/ 60 + 1) * 60).clamp(0, 1380),
          )
        : draft.fixedStart;
    seatFilter = draft.copy()
      ..dateMode = date
      ..startMode = 'fixed'
      ..fixedStart = start
      ..targets = [
        for (final target in defaults.targets)
          Target(buildingId: target.buildingId, roomId: target.roomId),
      ];
    seatOptions = const [];
    seatSearched = false;
    seatSearchError = '';
    seatBuilding ??= draft.targets.isNotEmpty
        ? draft.targets.first.buildingId
        : '2';
    notifyListeners();
    await loadCatalog();
  }

  void _cancelSeatSearch() {
    _seatSearchRequest++;
    seatSearching = false;
  }

  void changeSeatFilter({List<Target>? targets, String? start}) {
    final filter = seatFilter;
    if (filter == null || phase != Phase.editing) return;
    _cancelSeatSearch();
    if (targets != null) {
      filter.targets = [
        for (final target in targets)
          Target(buildingId: target.buildingId, roomId: target.roomId),
      ];
    }
    if (start != null) filter.fixedStart = start;
    seatOptions = const [];
    seatSearched = false;
    seatSearchError = '';
    notifyListeners();
  }

  Future<void> searchSeats() async {
    final filter = seatFilter?.copy();
    if (filter == null || phase != Phase.editing) return;
    if (!loggedIn || schoolExpired) {
      requireLogin(searchSeats);
      return;
    }
    if (filter.targets.isEmpty) {
      seatSearchError = '至少选择一个房间';
      notifyListeners();
      return;
    }
    final client = api, generation = _profileGeneration;
    final accountId = account!.id, request = ++_seatSearchRequest;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == accountId &&
        request == _seatSearchRequest &&
        page == 'seats';
    seatSearching = true;
    seatSearched = true;
    seatSearchError = '';
    seatOptions = const [];
    notifyListeners();
    try {
      await loadCatalog(force: true);
      if (!current()) return;
      if (catalogError.isNotEmpty) {
        throw ApiError('CATALOG_UNAVAILABLE', catalogError);
      }
      final options =
          await SeatSearch(
            api: client,
            accountId: accountId,
            catalog: catalog,
            isCurrent: current,
            loadRooms: (building, date) => rooms(building, date, force: true),
            onProgress: (options) {
              if (!current()) return;
              seatOptions = options;
              notifyListeners();
            },
          ).find(
            targets: filter.targets,
            date: filter.dateMode,
            start: filter.fixedStart,
          );
      if (current()) seatOptions = options;
    } on SeatSearchCancelled {
      return;
    } on ApiError catch (e) {
      if (!current()) return;
      seatSearchError = _friendly(e);
      if (e.schoolAuth) await _onSchoolExpired();
    } finally {
      if (current()) {
        seatSearching = false;
        notifyListeners();
      }
    }
  }

  Future<void> bookSeatOption(SeatOption option) async {
    if (phase != Phase.editing) return;
    if (!seatOptions.contains(option) || page != 'seats') {
      toast('筛选结果已变化，请重新选择座位', error: true);
      return;
    }
    final req = draft.copy()
      ..dateMode = option.date
      ..startMode = 'fixed'
      ..fixedStart = option.start
      ..durationMinutes = option.durationMinutes
      ..fallback = Fallback()
      ..targets = [
        Target(
          buildingId: option.room.buildingId,
          roomId: option.room.id,
          seatNames: [option.name],
        ),
      ];
    draft = req.copy();
    draftTouched = true;
    await book(request: req, date: option.date);
  }

  Future<void> loadSeatRooms({bool force = false}) async {
    final b = seatBuilding ?? '2',
        date = page == 'seats' && seatFilter != null
            ? seatFilter!.dateMode
            : draftDate();
    final key = '$b|$date';
    if (!force &&
        roomsView?.key == key &&
        roomsView!.error.isEmpty &&
        !roomsView!.loading) {
      return;
    }
    final client = api, generation = _profileGeneration;
    final accountId = account?.id;
    final request = ++_seatRoomsRequest;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == accountId &&
        request == _seatRoomsRequest &&
        roomsView?.key == key;
    roomsView = (key: key, loading: true, error: '', rooms: const <Room>[]);
    notifyListeners();
    try {
      final list = await rooms(b, date, force: force);
      if (current()) {
        roomsView = (key: key, loading: false, error: '', rooms: list);
      }
    } on ApiError catch (e) {
      if (!current()) return;
      roomsView = (
        key: key,
        loading: false,
        error: _friendly(e),
        rooms: const <Room>[],
      );
      if (e.schoolAuth) await _onSchoolExpired();
    }
    if (current()) notifyListeners();
  }

  void pickBuilding(String id) {
    seatBuilding = id;
    loadSeatRooms();
  }

  Future<void> openRoom(Room r) async {
    if (!loggedIn || schoolExpired) {
      requireLogin(() => openRoom(r));
      return;
    }
    final client = api, generation = _profileGeneration;
    final acc = account!;
    final request = ++_layoutRequest;
    final date = page == 'seats' && seatFilter != null
        ? seatFilter!.dateMode
        : draftDate();
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == acc.id &&
        request == _layoutRequest &&
        layoutView?.roomId == r.id &&
        layoutView?.date == date;
    layoutView = (
      loading: true,
      roomId: r.id,
      name: r.name,
      floor: r.floor,
      buildingId: r.buildingId,
      date: date,
      layout: null,
    );
    notifyListeners();
    try {
      final data = await client.get(
        '/provider-accounts/${acc.id}/library/rooms/${r.id}/layout',
        query: {'date': date},
      ) as Json;
      final l = SeatLayout.from(
        (data['layout'] as Map?)?.cast<String, dynamic>() ?? {},
      );
      if (current()) {
        layoutView = (
          loading: false,
          roomId: r.id,
          name: r.name,
          floor: r.floor,
          buildingId: r.buildingId,
          date: data['date']?.toString() ?? date,
          layout: l,
        );
      }
    } on ApiError catch (e) {
      if (!current()) return;
      layoutView = null;
      toastError(e);
      if (e.schoolAuth) await _onSchoolExpired();
    }
    notifyListeners();
  }

  Future<void> bookSeat(String seatName) async {
    final L = layoutView;
    if (L == null) return;
    final req = draft.copy()
      ..targets = [
        Target(
          buildingId: L.buildingId,
          roomId: L.roomId,
          seatNames: [seatName],
        ),
      ]
      ..dateMode = L.date;
    draft.targets = req.targets.map((t) => t.copy()).toList();
    draft.dateMode = L.date;
    draftTouched = true;
    await book(request: req, date: L.date);
  }

  // ════════════════════════════════════════════
  // 偏好、定时、账号
  // ════════════════════════════════════════════
  void openPrefs() {
    _cancelSeatSearch();
    editor = defaults.copy();
    editorDate = dateModePref;
    editorVerify = verifyPref;
    tab = 'me';
    page = 'prefs';
    notifyListeners();
  }

  /// 选座页「加入预约偏好」：把座位加到对应房间（没有则放到最前），保存后生效。
  void preferSeat(String buildingId, String roomId, String seat) {
    final max = caps?.maxTargets ?? 20;
    if (!defaults.targets.any((target) => target.roomId == roomId) &&
        defaults.targets.length >= max) {
      toast('最多添加 $max 个房间，请先删除一个', error: true);
      return;
    }
    openPrefs();
    final ed = editor!;
    var target = ed.targets.where((t) => t.roomId == roomId).firstOrNull;
    if (target == null) {
      target = Target(buildingId: buildingId, roomId: roomId);
      ed.targets.insert(0, target);
    }
    if (!target.seatNames.contains(seat)) target.seatNames.add(seat);
    layoutView = null;
    toast('已加入，保存后生效');
    notifyListeners();
  }

  Future<bool> savePrefs(
    Arrangement a, {
    required String dateMode,
    required String verify,
  }) async {
    if (saving) return false;
    if (a.targets.isEmpty) {
      toast('至少添加一个房间', error: true);
      return false;
    }
    final max = caps?.maxTargets ?? 20;
    if (a.targets.length > max) {
      toast('最多添加 $max 个房间', error: true);
      return false;
    }
    final snapshot = a.copy();
    if (!loggedIn) {
      requireLogin(() async {
        if (await savePrefs(snapshot, dateMode: dateMode, verify: verify)) {
          go('me');
        }
      });
      return false;
    }
    final client = api, generation = _profileGeneration;
    final acc = account!;
    final sp = _sp;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == acc.id;
    saving = true;
    notifyListeners();
    try {
      final rev = remotePrefs?.revision ?? 1;
      Json data;
      try {
        data = await client.send(
          'PUT',
          '/me/preferences',
          body: {
            'providers': {'lnu': snapshot.toTemplate()},
          },
          ifMatch: rev,
        ) as Json;
      } on ApiError catch (e) {
        if (!current()) return false;
        if (e.code != 'REVISION_CONFLICT') rethrow;
        final latest = Preferences.from(
          await client.get('/me/preferences') as Json,
        );
        if (!current()) return false;
        data = await client.send(
          'PUT',
          '/me/preferences',
          body: {
            'providers': {'lnu': snapshot.toTemplate()},
          },
          ifMatch: latest.revision,
        ) as Json;
      }
      if (!current()) return false;
      dateModePref = dateMode;
      verifyPref = verify;
      await sp?.setString('dateMode', dateMode);
      await sp?.setString('verify', verify);
      if (!current()) return false;
      defaults.fixedStart = snapshot.fixedStart;
      draftTouched = false;
      _applyPrefs(Preferences.from(data));
      defaults.dateMode = dateMode;
      draft = defaults.copy();
      if (identical(editor, a)) editor = null;
      // 定时预约沿用预约偏好：同步更新周期规则的模板（只影响之后生成的任务）。
      if (!scheduleLoaded) await loadSchedule();
      if (!current()) return false;
      final s = schedule;
      var scheduleSynced = scheduleError.isEmpty;
      if (s != null && !s.deleted) {
        try {
          final saved = Schedule(
            await client.send(
              'PATCH',
              '/schedules/${s.id}',
              body: {
                'arrangement': {
                  ...defaults.toFixedTemplate(s.startTime),
                  'duration_minutes': s.duration,
                  'fallback': defaults.fallback.toJson(s.duration),
                },
              },
              ifMatch: s.revision,
            ) as Json,
          );
          if (!current()) return false;
          schedule = saved;
          await sp?.setString('schedule', jsonEncode(saved.j));
        } catch (_) {
          if (!current()) return false;
          scheduleLoaded = false;
          scheduleSynced = false;
        }
      }
      toast(
        scheduleSynced ? '已保存' : '偏好已保存，定时规则未同步，请在“定时预约”重新保存',
        error: !scheduleSynced,
      );
      return true;
    } on ApiError catch (e) {
      if (current()) toastError(e);
      return false;
    } finally {
      if (current()) {
        saving = false;
        notifyListeners();
      }
    }
  }

  Future<void> loadSchedule({bool force = false}) {
    if (_scheduleLoading != null) return _scheduleLoading!;
    late final Future<void> next;
    next = _doLoadSchedule(force: force).whenComplete(() {
      if (identical(_scheduleLoading, next)) _scheduleLoading = null;
    });
    return _scheduleLoading = next;
  }

  Future<void> _doLoadSchedule({bool force = false}) async {
    if (isManual) {
      scheduleLoaded = true;
      scheduleError = '';
      return;
    }
    final client = api, generation = _profileGeneration;
    final acc = account;
    final sp = _sp;
    if (acc == null || (scheduleLoaded && !force)) return;
    try {
      final page = Page.from(
        await client.get(
          '/schedules',
          query: {'account_id': acc.id, 'limit': '20'},
        ) as Json,
        Schedule.new,
      );
      if (client != api ||
          generation != _profileGeneration ||
          account?.id != acc.id ||
          _disposed) {
        return;
      }
      final live = page.items.where((s) => !s.deleted).toList();
      schedule = live.isEmpty ? null : live.first;
      scheduleError = '';
      scheduleLoaded = true;
      if (schedule == null) {
        await sp?.remove('schedule');
      } else {
        await sp?.setString('schedule', jsonEncode(schedule!.j));
      }
      await loadTasks();
    } on ApiError catch (e) {
      if (client != api || generation != _profileGeneration || _disposed) {
        return;
      }
      if (!e.appAuth) scheduleError = e.message;
    }
    notifyListeners();
  }

  bool _unknownCommand(ApiError e) =>
      e.network || e.status >= 500 || e.code == 'COMMAND_IN_PROGRESS';

  Future<void> _resolveTask(SavedCommand c) async {
    final client = api, generation = _profileGeneration;
    final accountId = account?.id;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == accountId;
    try {
      await _saveLocal('taskCommand', c.encode());
      if (!current() || _taskCommand != c) return;
      await client.post(c.path, body: c.body, idem: c.idem);
      if (!current() || _taskCommand != c) return;
      _taskCommand = null;
      await _saveLocal('taskCommand', null);
      if (!current()) return;
      await loadTasks();
    } on ApiError catch (e) {
      if (!current()) return;
      if (!_unknownCommand(e) && _taskCommand == c) {
        _taskCommand = null;
        await _saveLocal('taskCommand', null);
      }
      rethrow;
    }
  }

  Future<void> _resolveSchedule(SavedCommand c) async {
    final client = api, generation = _profileGeneration;
    final accountId = account?.id;
    final sp = _sp;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == accountId;
    try {
      await _saveLocal('scheduleCommand', c.encode());
      if (!current() || _scheduleCommand != c) return;
      final saved = Schedule(
        await client.post(c.path, body: c.body, idem: c.idem) as Json,
      );
      if (!current() || _scheduleCommand != c) return;
      schedule = saved;
      scheduleLoaded = true;
      scheduleError = '';
      await sp?.setString('scheduleStart', c.metadata['start'] as String);
      await sp?.setString('schedule', jsonEncode(saved.j));
      if (!current() || _scheduleCommand != c) return;
      _scheduleCommand = null;
      await _saveLocal('scheduleCommand', null);
    } on ApiError catch (e) {
      if (!current()) return;
      if (!_unknownCommand(e) && _scheduleCommand == c) {
        _scheduleCommand = null;
        await _saveLocal('scheduleCommand', null);
      }
      rethrow;
    }
  }

  /// 回到前台后核验此前响应丢失的创建请求，参数与幂等键保持不变。
  Future<void> _resumeCommands() async {
    if (saving ||
        !loggedIn ||
        _disposed ||
        (_taskCommand == null && _scheduleCommand == null)) {
      return;
    }
    final client = api, generation = _profileGeneration;
    final accountId = account?.id;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == accountId;
    saving = true;
    notifyListeners();
    try {
      final task = _taskCommand, schedule = _scheduleCommand;
      if (task != null) await _resolveTask(task);
      if (!current()) return;
      if (schedule != null) await _resolveSchedule(schedule);
    } on ApiError catch (e) {
      if (current() && !_unknownCommand(e) && !e.appAuth) toastError(e);
    } finally {
      if (current()) {
        saving = false;
        notifyListeners();
      }
    }
  }

  Future<void> loadTasks() async {
    if (isManual) return;
    final client = api, generation = _profileGeneration;
    final acc = account;
    if (acc == null) return;
    try {
      final from = nowUtc().subtract(const Duration(days: 7)).toIso8601String();
      final page = Page.from(
        await client.get(
          '/tasks',
          query: {'account_id': acc.id, 'limit': '30', 'run_from': from},
        ) as Json,
        Task.new,
      );
      if (client != api ||
          generation != _profileGeneration ||
          account?.id != acc.id ||
          _disposed) {
        return;
      }
      tasks = page.items
        ..sort(
          (a, b) => (b.runAt ?? DateTime(0)).compareTo(a.runAt ?? DateTime(0)),
        );
      notifyListeners();
    } catch (_) {}
  }

  /// 所选星期预约当日座位；执行时刻由服务器在学校开放窗口内选定。
  Future<bool> saveSchedule({
    required bool enabled,
    required List<int> weekdays,
    required String start,
    required String end,
  }) async {
    if (isManual) {
      toast('自动预约需要连接服务器', error: true);
      return false;
    }
    final acc = account;
    if (acc == null || saving) return false;
    if (_scheduleCommand == null) {
      final validation = scheduleTimeError(start, end);
      if (validation != null) {
        toast(validation, error: true);
        return false;
      }
      if (weekdays.isEmpty) {
        toast('至少选择一天', error: true);
        return false;
      }
    }
    final client = api, generation = _profileGeneration;
    final sp = _sp;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == acc.id;
    saving = true;
    notifyListeners();
    try {
      final s = schedule;
      if (_scheduleCommand != null) {
        await _resolveSchedule(_scheduleCommand!);
      } else if (s == null) {
        if (!enabled) {
          toast('已保存');
          return true;
        }
        final command = _scheduleCommand = SavedCommand(
          path: '/schedules',
          body: {
            'provider_account_id': acc.id,
            'timezone': 'Asia/Shanghai',
            'weekdays': weekdays,
            'timing_mode': 'school_opening',
            'arrangement': _scheduleTemplate(start, end),
            'window_seconds': 300,
            'enabled': true,
          },
          metadata: {'start': start},
        );
        await _resolveSchedule(command);
      } else {
        final saved = Schedule(
          await client.send(
            'PATCH',
            '/schedules/${s.id}',
            body: {
              'weekdays': weekdays,
              'timing_mode': 'school_opening',
              'arrangement': _scheduleTemplate(start, end),
              'enabled': enabled,
            },
            ifMatch: s.revision,
          ) as Json,
        );
        if (!current()) return false;
        schedule = saved;
      }
      if (!current()) return false;
      if (schedule == null) return true;
      await sp?.setString(
        'scheduleStart',
        hm(schedule!.arrangement['start_time']),
      );
      await sp?.setString('schedule', jsonEncode(schedule!.j));
      if (!current()) return false;
      toast('已保存');
      unawaited(loadTasks());
      return true;
    } on ApiError catch (e) {
      if (!current()) return false;
      if (e.code == 'REVISION_CONFLICT') await loadSchedule(force: true);
      if (current()) toast(_scheduleError(e), error: true);
      return false;
    } finally {
      if (current()) {
        saving = false;
        notifyListeners();
      }
    }
  }

  String _scheduleError(ApiError e) => switch (e.code) {
    'CREDENTIAL_REQUIRED' => '需要先开启“保存密码”，服务器才能到点自动登录',
    'OCR_UNAVAILABLE' => '服务器未配置自动识别，暂不能无人值守预约',
    _ => _friendly(e),
  };

  String get scheduleStart => (schedule != null
      ? schedule!.startTime
      : _sp?.getString('scheduleStart') ?? defaults.fixedStart);

  /// 在手动服务的“我的”页也能显示此前保存的服务器规则。
  Schedule? get savedAutomaticSchedule {
    if (!isManual) return schedule;
    try {
      final raw = _globalSp?.getString('schedule');
      return raw == null ? null : Schedule(jsonDecode(raw) as Json);
    } catch (_) {
      return null;
    }
  }

  static String? scheduleTimeError(String start, String end) {
    final clock = RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$');
    if (!clock.hasMatch(start) || (!clock.hasMatch(end) && end != '24:00')) {
      return '请选择有效的开始和结束时间';
    }
    final from = minutesOf(start), to = minutesOf(end);
    if (from == null || to == null || from < 0 || from >= 1440 || to > 1440) {
      return '请选择有效的开始和结束时间';
    }
    if (from < 6 * 60 + 30) return '开始时间不能早于 06:30';
    if (to <= from) return '结束时间必须晚于开始时间，且不能跨日';
    if (to - from > 360) return '每次最多预约 6 小时';
    if (to - from < 60) return '每次至少预约 1 小时';
    return null;
  }

  Json _scheduleTemplate(String start, String end) {
    final duration = minutesOf(end)! - minutesOf(start)!;
    return {
      ...defaults.toFixedTemplate(start),
      'duration_minutes': duration,
      'fallback': defaults.fallback.toJson(duration),
    };
  }

  /// 立即执行一次：创建一个马上运行的一次性任务（与定时预约相同的无人值守路径）。
  Future<void> runTaskNow({
    int offset = 0,
    required String start,
    String? end,
  }) async {
    if (isManual) {
      toast('自动预约需要连接服务器', error: true);
      return;
    }
    final acc = account;
    if (acc == null || saving) return;
    if (_taskCommand == null && end != null) {
      final validation = scheduleTimeError(start, end);
      if (validation != null) {
        toast(validation, error: true);
        return;
      }
    }
    final client = api, generation = _profileGeneration;
    bool current() =>
        !_disposed &&
        client == api &&
        generation == _profileGeneration &&
        account?.id == acc.id;
    saving = true;
    notifyListeners();
    try {
      final now = nowUtc();
      final date = shiftDate(today, offset);
      final t = end == null
          ? defaults.toFixedTemplate(start)
          : _scheduleTemplate(start, end);
      final command = _taskCommand ??= SavedCommand(
        path: '/tasks',
        body: {
          'kind': 'reservation',
          'provider_account_id': acc.id,
          'run_at': now.toIso8601String(),
          'deadline_at': now.add(const Duration(minutes: 5)).toIso8601String(),
          'timezone': 'Asia/Shanghai',
          'arrangement': {
            'booking_date': date,
            'start_mode': 'fixed',
            'start_time': start,
            'duration_minutes': t['duration_minutes'],
            'targets': t['targets'],
            'fallback': t['fallback'],
          },
          'retry_policy': <String, dynamic>{},
          'client_reference': 'zuoyue-run-now',
        },
      );
      await _resolveTask(command);
      if (!current()) return;
      toast('已交给服务器执行');
      await loadTasks();
    } on ApiError catch (e) {
      if (current()) toast(_scheduleError(e), error: true);
    } finally {
      if (current()) {
        saving = false;
        notifyListeners();
      }
    }
  }

  Future<void> cancelTask(Task t) async {
    try {
      final saved = Task(
        await api.post('/tasks/${t.id}/cancel', idem: 'tcancel-${t.id}')
            as Json,
      );
      toast(saved.status == 'cancelled' ? '已取消任务' : '已请求取消，等待服务器确认');
    } on ApiError catch (e) {
      toastError(e);
    }
    await loadTasks();
  }

  /// 保存密码授权：开启需重新验证密码；关闭会删除服务器上保存的密码并取消依赖它的任务。
  Future<bool> setRemember(
    bool on, {
    String? password,
    Challenge? ch,
    String? answer,
  }) async {
    final acc = account;
    if (acc == null) return false;
    try {
      final a = ProviderAccount.from(
        await api.send(
          'PATCH',
          '/provider-accounts/${acc.id}/credentials',
          body: on
              ? {
                  'password': password ?? '',
                  'remember_credential': true,
                  'verification': _verification(ch, answer),
                }
              : {'remember_credential': false},
          idem: 'cred-${uuid()}',
          ifMatch: acc.revision,
          timeout: const Duration(seconds: 60),
        ) as Json,
      );
      _setAccount(a);
      toast(on ? '已开启保存密码' : '已删除保存的密码');
      notifyListeners();
      return true;
    } on ApiError catch (e) {
      if (e.code == 'REVISION_CONFLICT') await _reloadAccount();
      rethrow;
    }
  }

  Future<void> loadRecords() {
    if (_recordsRequest != null) return _recordsRequest!;
    late final Future<void> next;
    next = _doLoadRecords().whenComplete(() {
      if (identical(_recordsRequest, next)) _recordsRequest = null;
    });
    return _recordsRequest = next;
  }

  Future<void> _doLoadRecords() async {
    final acc = account;
    if (acc == null) return;
    final generation = _recordsGeneration, base = api.base;
    bool current() =>
        !_disposed &&
        generation == _recordsGeneration &&
        base == api.base &&
        account?.id == acc.id;
    recordsLoading = true;
    notifyListeners();
    try {
      try {
        final h = Page.from(
          await api.get(
            '/reservations/history',
            query: {'account_id': acc.id, 'limit': '30'},
          ) as Json,
          Reservation.from,
        );
        if (!current()) return;
        history = h.items
          ..sort(
            (a, b) => '${b.date} ${b.start}'.compareTo('${a.date} ${a.start}'),
          );
      } on ApiError catch (e) {
        if (!current()) return;
        if (e.schoolAuth) {
          await _onSchoolExpired();
        } else if (!e.appAuth) {
          toastError(e);
        }
      }
      if (!current()) return;
      try {
        final ev = Page.from(
          await api.get(
            '/event-log',
            query: {'account_id': acc.id, 'limit': '40'},
          ) as Json,
          AppEvent.new,
        );
        if (!current()) return;
        eventLog = ev.items
          ..sort(
            (a, b) => (b.at ?? DateTime(0)).compareTo(a.at ?? DateTime(0)),
          );
      } catch (_) {}
    } finally {
      if (current()) {
        recordsLoading = false;
        recordsLoaded = true;
        notifyListeners();
      }
    }
  }

  // ════════════════════════════════════════════
  // 实时事件
  // ════════════════════════════════════════════
  Timer? _debounce;
  void _refreshSoon() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 600), refresh);
  }

  Future<void> _onEvent(String type, AppEvent e) async {
    if (type == 'events.reset_required') {
      unawaited(refresh());
      unawaited(loadTasks());
      unawaited(loadSchedule(force: true));
      if (recordsLoaded) unawaited(loadRecords());
      if (txn?.attemptId != null) unawaited(_pollNow());
      if (_actionCommand != null) unawaited(_pollAction());
      return;
    }
    if (e.id.isNotEmpty) {
      eventLog = [e, ...eventLog.where((x) => x.id != e.id)].take(60).toList();
    }
    final attemptId = e.data['booking_attempt_id']?.toString();
    if (type.startsWith('booking.')) {
      if (txn?.attemptId != null && attemptId == txn!.attemptId) {
        if (type == 'booking.result_uncertain') {
          txn!.uncertainNote = true;
          notifyListeners();
        }
        unawaited(_pollNow());
      }
      return;
    }
    switch (type) {
      case 'task.succeeded':
        toast('定时预约成功');
        signal();
        unawaited(loadTasks());
        _refreshSoon();
      case 'task.failed' || 'task.expired':
        String msg = type == 'task.expired' ? '定时预约窗口已结束' : '定时预约未完成';
        final id = e.data['task_id']?.toString() ?? e.taskId;
        if (id != null) {
          try {
            final t = Task(await api.get('/tasks/$id') as Json);
            if (t.lastError != null) msg = '$msg：${t.lastError!.message}';
          } catch (_) {}
        }
        toast(msg, error: true);
        signal();
        unawaited(loadTasks());
      case 'task.created' ||
          'task.started' ||
          'task.cancelled' ||
          'task.retry_scheduled':
        unawaited(loadTasks());
      case 'provider.session_expired':
        _schoolExpired = true;
        unawaited(_onSchoolExpired());
      case 'provider.session_refreshed':
        _schoolExpired = false;
        unawaited(_reloadAccount());
      case 'preferences.updated':
        if (!saving) _refreshSoon();
      case 'schedule.created' || 'schedule.updated' || 'schedule.deleted':
        unawaited(loadSchedule(force: true));
      default:
        if (type.startsWith('reservation.')) _refreshSoon();
    }
  }

  /// 手动首页处于前台且已连接自动预约服务器时，收到事件后静默刷新自动预约结果。
  Future<void> _onBackgroundServerEvent(String type, AppEvent e) async {
    if (type == 'events.reset_required' ||
        type.startsWith('reservation.') ||
        type.startsWith('schedule.') ||
        type.startsWith('provider.session_')) {
      unawaited(refreshAutomaticOverview());
      return;
    }
    if (type == 'task.succeeded') {
      toast('定时预约成功');
      signal();
      unawaited(refreshAutomaticOverview());
    } else if (type == 'task.failed' || type == 'task.expired') {
      String msg = type == 'task.expired' ? '定时预约窗口已结束' : '定时预约未完成';
      final id = e.data['task_id']?.toString() ?? e.taskId;
      if (id != null) {
        try {
          final t = Task(await serverApi.get('/tasks/$id') as Json);
          if (t.lastError != null) msg = '$msg：${t.lastError!.message}';
        } catch (_) {}
      }
      toast(msg, error: true);
      signal();
      unawaited(refreshAutomaticOverview());
    } else if (type.startsWith('task.')) {
      unawaited(refreshAutomaticOverview());
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pollTimer?.cancel();
    _tick?.cancel();
    _periodic?.cancel();
    _debounce?.cancel();
    _actionTimer?.cancel();
    for (final timer in _toastTimers) {
      timer.cancel();
    }
    tickListeners.dispose();
    events.stop();
    serverApi.dispose();
    directApi.dispose();
    _commands.close();
    super.dispose();
  }
}
