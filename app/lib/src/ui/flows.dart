// 弹层流程：对应 app.js 的 openArrangement / renderTargetSheet / openLogin / renderCaptcha /
// resvMore / confirmAction 等。弹层内容随状态实时刷新。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/api_client.dart';
import '../api/models.dart';
import '../icons.dart';
import '../scope.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../util/time.dart';
import 'fields.dart';
import 'kit.dart';
import 'sheet.dart';

// ════════════════════════════════════════════════════════════
// 公共
// ════════════════════════════════════════════════════════════

/// 计划 → 票面用的预约结构（状态视为已预约）。
Reservation planTicket(Plan p) {
  final a = p.actual;
  return Reservation(
    id: '',
    date: a.date,
    buildingId: a.buildingId,
    buildingName: a.buildingName,
    roomId: a.roomId,
    roomName: a.roomName,
    seatName: a.seatName,
    location: '',
    start: a.start,
    end: a.end,
    status: 'reserved',
    allowed: const [],
  );
}

String ticketLine(Reservation r) =>
    '${fmtDate(r.date)} · ${hm(r.start)}–${hm(r.end)}';

/// 顺延、缩短、换房间的原因（.banner.changes 中的小签）。
List<String> explainChanges(Plan plan, Arrangement? request) {
  final out = <String>[];
  for (final a in plan.adjustments) {
    if (a.reason.contains('顺延')) {
      out.add('开始顺延至 ${hm(a.to)}');
    } else if (a.reason.contains('缩短')) {
      out.add('时长调整为 ${a.to} 分钟');
    }
  }
  final first = request?.targets.isNotEmpty == true
      ? request!.targets.first
      : null;
  if (first != null &&
      plan.actual.roomId.isNotEmpty &&
      plan.actual.roomId != first.roomId) {
    out.add('首选已满，换到备选房间「${plan.actual.roomName}」');
  }
  return out;
}

class ChangeChips extends StatelessWidget {
  const ChangeChips(this.changes, {super.key});
  final List<String> changes;
  @override
  Widget build(BuildContext context) => changes.isEmpty
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final c in changes) ZChip(c, tone: Tone.warn, wrap: true),
            ],
          ),
        );
}

final Map<String, Uint8List> _imageCache = {};

Uint8List? dataImage(String src) {
  if (src.isEmpty) return null;
  final hit = _imageCache[src];
  if (hit != null) return hit;
  try {
    final i = src.indexOf(',');
    final bytes = base64Decode(i >= 0 ? src.substring(i + 1) : src);
    if (_imageCache.length > 12) _imageCache.remove(_imageCache.keys.first);
    return _imageCache[src] = bytes;
  } catch (_) {
    return null;
  }
}

void openOptions<V>(
  BuildContext context, {
  required String title,
  required List<(V, String, String?)> options,
  required V value,
  required ValueChanged<V> onPick,
  String? id,
}) {
  final sheets = context.sheets;
  sheets.show(
    SheetSpec(
      id: id ?? 'options:$title',
      title: title,
      body: (ctx) => OptionList([
        for (final (v, l, sub) in options)
          OptionItem(
            l,
            sub: sub,
            selected: v == value,
            onTap: () {
              sheets.close();
              onPick(v);
            },
          ),
      ]),
    ),
  );
}

void openTimePicker(
  BuildContext context, {
  required String title,
  required String value,
  required ValueChanged<String> onPick,
}) {
  final sheets = context.sheets;
  var v = value;
  sheets.show(
    SheetSpec(
      id: 'time:$title',
      title: title,
      body: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TimeWheel(value: value, onChanged: (s) => v = s),
          const SizedBox(height: 12),
          Cta(
            '确定',
            onTap: () {
              sheets.close();
              onPick(v);
            },
          ),
        ],
      ),
    ),
  );
}

// ════════════════════════════════════════════════════════════
// 本次安排：日期 / 开始 / 时长 / 房间顺序
// ════════════════════════════════════════════════════════════

void openDateSheet(BuildContext context) {
  final app = context.appRead;
  if (app.phase != Phase.editing) return;
  final sheets = context.sheets;
  final today = app.today;
  sheets.show(
    SheetSpec(
      id: 'date',
      title: '日期',
      body: (ctx) {
        final mode = ctx.app.draft.dateMode;
        return OptionList([
          for (final (v, l, sub) in [
            ('today', '今天', fmtDate(today)),
            ('tomorrow', '明天', fmtDate(shiftDate(today, 1))),
            ('auto', '自动', '最近的开放日'),
          ])
            OptionItem(
              l,
              sub: sub,
              selected: mode == v,
              onTap: () {
                app.touchDraft((d) => d.dateMode = v);
                sheets.close();
              },
            ),
        ]);
      },
    ),
  );
}

void openStartSheet(BuildContext context) {
  final app = context.appRead;
  if (app.phase != Phase.editing) return;
  final sheets = context.sheets;
  var picked = app.draft.fixedStart;
  sheets.show(
    SheetSpec(
      id: 'start',
      title: '开始',
      body: (ctx) {
        final now = ctx.app.startIsNow();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (ctx.app.draftDate() == ctx.app.today)
              OptionList([
                OptionItem(
                  '现在',
                  selected: now,
                  onTap: () {
                    app.touchDraft((d) => d.startMode = 'now');
                    sheets.close();
                  },
                ),
              ]),
            const SizedBox(height: 12),
            TimeWheel(value: picked, onChanged: (s) => picked = s, height: 150),
            const SizedBox(height: 12),
            Cta(
              '确定',
              onTap: () {
                app.touchDraft((d) {
                  d.startMode = 'fixed';
                  d.fixedStart = picked;
                });
                sheets.close();
              },
            ),
          ],
        );
      },
    ),
  );
}

void openHoursSheet(BuildContext context) {
  final app = context.appRead;
  if (app.phase != Phase.editing) return;
  final sheets = context.sheets;
  sheets.show(
    SheetSpec(
      id: 'hours',
      title: '时长',
      body: (ctx) {
        final t = ctx.tok;
        final cur = ctx.app.draft.hours;
        return GridView.count(
          crossAxisCount: 3,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 1.45,
          children: [
            for (var h = 1; h <= 6; h++)
              Pressable(
                scale: .95,
                semantics: '$h 小时',
                onTap: () {
                  app.touchDraft((d) => d.hours = h);
                  sheets.close();
                },
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  decoration: BoxDecoration(
                    color: h == cur ? t.accent : t.block,
                    borderRadius: BorderRadius.circular(Dims.rBlock),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    spacing: 5,
                    children: [
                      Text(
                        '$h',
                        style: T.s(
                          26,
                          26,
                          FontWeight.w700,
                          h == cur ? Colors.white : t.ink,
                          ls: -.5,
                          num: true,
                        ),
                      ),
                      Text(
                        '小时',
                        style: T.s(
                          12,
                          12,
                          FontWeight.w600,
                          h == cur
                              ? Colors.white.withValues(alpha: .8)
                              : t.ink2,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );
}

/// 房间顺序（本次）：编辑草稿的副本，「完成」后生效。
void openTargetsSheet(
  BuildContext context, {
  List<Target>? editing,
  ValueChanged<List<Target>>? onApply,
  bool showSeatNames = true,
}) {
  final app = context.appRead;
  if (app.phase != Phase.editing) return;
  final sheets = context.sheets;
  final list = editing ?? app.draft.targets.map((t) => t.copy()).toList();
  // 子弹层会销毁当前 body；返回时用控制器恢复弹层，不再读取旧 context。
  late final SheetSpec spec;
  spec = SheetSpec(
    id: 'targets',
    title: '房间顺序',
    body: (ctx) => _TargetsSheetBody(
      list: list,
      onReturn: () => sheets.show(spec),
      onApply: onApply,
      showSeatNames: showSeatNames,
    ),
  );
  sheets.show(spec);
}

class _TargetsSheetBody extends StatefulWidget {
  const _TargetsSheetBody({
    required this.list,
    required this.onReturn,
    this.onApply,
    required this.showSeatNames,
  });
  final List<Target> list;
  final VoidCallback onReturn;
  final ValueChanged<List<Target>>? onApply;
  final bool showSeatNames;
  @override
  State<_TargetsSheetBody> createState() => _TargetsSheetBodyState();
}

class _TargetsSheetBodyState extends State<_TargetsSheetBody> {
  @override
  Widget build(BuildContext context) {
    final app = context.appRead;
    final sheets = context.sheets;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TargetEditor(
          targets: widget.list,
          onChanged: () => setState(() {}),
          firstBorder: false,
          showSeatNames: widget.showSeatNames,
        ),
        Center(
          child: Padding(
            padding: const EdgeInsets.only(top: 6),
            child: TextBtn(
              '添加房间',
              icon: 'plus',
              onTap: () {
                openAddRoom(context, widget.list, onDone: widget.onReturn);
              },
            ),
          ),
        ),
        const SizedBox(height: 16),
        Cta(
          '完成',
          onTap: () {
            if (widget.list.isEmpty) {
              app.toast('至少添加一个房间', error: true);
              return;
            }
            final targets = widget.list.map((t) => t.copy()).toList();
            if (widget.onApply != null) {
              widget.onApply!(targets);
            } else {
              app.touchDraft((d) => d.targets = targets);
            }
            sheets.close();
          },
        ),
      ],
    );
  }
}

/// 添加房间：列出全部房间。onDone 在选择或关闭后调用（用于回到房间顺序弹层）。
void openAddRoom(
  BuildContext context,
  List<Target> list, {
  VoidCallback? onDone,
}) {
  final app = context.appRead;
  final sheets = context.sheets;
  if (app.loggedIn) unawaited(app.loadCatalog());
  void back() {
    sheets.close('add-room');
    onDone?.call();
  }

  late final SheetSpec spec;
  spec = SheetSpec(
    id: 'add-room',
    title: '添加房间',
    onClose: back,
    body: (ctx) {
      final a = ctx.app;
      final rooms = [...a.catalog.rooms]
        ..sort((x, y) {
          final b = x.buildingId.compareTo(y.buildingId);
          return b != 0
              ? -b
              : x.floor != y.floor
              ? x.floor - y.floor
              : x.name.compareTo(y.name);
        });
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (a.catalogLoading)
            const Padding(
              padding: EdgeInsets.only(bottom: 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 10,
                children: [Spinner(), Text('正在同步房间…')],
              ),
            ),
          if (a.catalogError.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: ZBanner(
                a.catalogError,
                action: a.catalogLoading
                    ? null
                    : a.schoolExpired
                    ? '登录'
                    : '重试',
                onAction: a.schoolExpired
                    ? () => a.requireLogin(() async {
                        sheets.show(spec);
                        await a.loadCatalog(force: true);
                      })
                    : () => a.loadCatalog(force: true),
              ),
            ),
          if (rooms.isEmpty)
            const EmptyNote('暂无房间数据')
          else
            OptionList([
              for (final r in rooms)
                OptionItem(
                  r.name,
                  sub: placeOf(a.buildingName(r.buildingId), r.floor),
                  selected: list.any((t) => t.roomId == r.id),
                  icon: 'plus',
                  onTap: () {
                    if (list.any((t) => t.roomId == r.id)) {
                      a.toast('这个房间已在列表中', error: true);
                      return;
                    }
                    final max = a.caps?.maxTargets ?? 20;
                    if (list.length >= max) {
                      a.toast('最多添加 $max 个房间', error: true);
                      return;
                    }
                    list.add(Target(buildingId: r.buildingId, roomId: r.id));
                    back();
                  },
                ),
            ]),
          if (rooms.isEmpty && !a.loggedIn)
            Cta(
              '登录同步房间',
              onTap: () => a.requireLogin(() async => sheets.show(spec)),
            ),
        ],
      );
    },
  );
  sheets.show(spec);
}

/// 房间顺序编辑：序号、名称、上移 / 下移 / 删除、指定座位号。
class TargetEditor extends StatefulWidget {
  const TargetEditor({
    super.key,
    required this.targets,
    required this.onChanged,
    this.firstBorder = true,
    this.showSeatNames = true,
  });
  final List<Target> targets;
  final VoidCallback onChanged;
  final bool firstBorder;
  final bool showSeatNames;
  @override
  State<TargetEditor> createState() => _TargetEditorState();
}

class _TargetEditorState extends State<TargetEditor> {
  final Map<Target, TextEditingController> _ctl = {};

  TextEditingController _c(Target t) => _ctl.putIfAbsent(
    t,
    () => TextEditingController(text: t.seatNames.join(',')),
  );

  @override
  void dispose() {
    for (final c in _ctl.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _move(int i, int d) {
    final j = i + d;
    if (j < 0 || j >= widget.targets.length) return;
    final x = widget.targets[i];
    widget.targets[i] = widget.targets[j];
    widget.targets[j] = x;
    HapticFeedback.selectionClick();
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final app = context.app;
    final list = widget.targets;
    if (list.isEmpty) return const EmptyNote('还没有房间');
    Widget mini(String icon, String label, bool on, VoidCallback f) =>
        Pressable(
          onTap: on ? f : null,
          enabled: on,
          scale: .9,
          semantics: label,
          child: Opacity(
            opacity: on ? 1 : .3,
            child: SizedBox(
              width: 32,
              height: 32,
              child: Center(
                child: ZIcon(icon, size: 17, color: t.ink2, stroke: 2),
              ),
            ),
          ),
        );
    return Column(
      children: [
        for (var i = 0; i < list.length; i++)
          Container(
            key: ObjectKey(list[i]),
            padding: EdgeInsets.fromLTRB(
              0,
              i == 0 && !widget.firstBorder ? 4 : 14,
              0,
              14,
            ),
            decoration: BoxDecoration(
              border: i == 0 && !widget.firstBorder
                  ? null
                  : Border(top: BorderSide(color: t.sep, width: .5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [
                Row(
                  spacing: 12,
                  children: [
                    Container(
                      width: 26,
                      height: 26,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: t.accentSoft,
                        shape: BoxShape.circle,
                      ),
                      child: Text(
                        '${i + 1}',
                        style: T.s(
                          13,
                          13,
                          FontWeight.w700,
                          t.accentInk,
                          num: true,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            app.roomName(list[i].roomId),
                            style: T.s(15, 20, FontWeight.w600, t.ink),
                          ),
                          Text(
                            placeOf(
                              app.buildingName(list[i].buildingId),
                              app.roomFloor(list[i].roomId),
                            ),
                            style: T.s(12, 16, FontWeight.w400, t.ink2),
                          ),
                        ],
                      ),
                    ),
                    Row(
                      spacing: 4,
                      children: [
                        mini(
                          'up',
                          '上移 ${app.roomName(list[i].roomId)}',
                          i > 0,
                          () => _move(i, -1),
                        ),
                        mini(
                          'down',
                          '下移 ${app.roomName(list[i].roomId)}',
                          i < list.length - 1,
                          () => _move(i, 1),
                        ),
                        mini(
                          'x',
                          '删除 ${app.roomName(list[i].roomId)}',
                          true,
                          () {
                            list.removeAt(i);
                            widget.onChanged();
                          },
                        ),
                      ],
                    ),
                  ],
                ),
                if (widget.showSeatNames)
                  Padding(
                    padding: const EdgeInsets.only(left: 38),
                    child: ZField(
                      controller: _c(list[i]),
                      height: 34,
                      radius: 10,
                      fontSize: 14,
                      placeholder: '指定座位号，可留空',
                      semantics: '${app.roomName(list[i].roomId)} 指定座位号',
                      onChanged: (v) => list[i].seatNames = v
                          .split(RegExp(r'[,，、;；\s]+'))
                          .where((s) => s.isNotEmpty)
                          .toSet()
                          .toList(),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════
// 登录
// ════════════════════════════════════════════════════════════

/// mode：login（App 登录）、relogin（恢复学校登录）、credentials（开启保存密码）。
void openLogin(BuildContext context, {String mode = 'login'}) {
  final app = context.appRead;
  if (app.pending != null &&
      (app.phase == Phase.captcha || app.phase == Phase.submitting)) {
    return;
  }
  final sheets = context.sheets;
  sheets.show(
    SheetSpec(
      id: 'login',
      title: switch (mode) {
        'relogin' => '恢复学校登录',
        'credentials' => '保存密码',
        _ => '登录图书馆',
      },
      onClose: () {
        app.resume = null;
        sheets.close();
      },
      body: (ctx) => LoginBody(key: ValueKey(mode), mode: mode),
    ),
  );
}

class LoginBody extends StatefulWidget {
  const LoginBody({super.key, required this.mode});
  final String mode;
  @override
  State<LoginBody> createState() => _LoginBodyState();
}

class _LoginBodyState extends State<LoginBody> {
  late final AppState app = context.appRead;
  late final TextEditingController _server = TextEditingController(
    text: app.serverBase,
  );
  late final TextEditingController _user = TextEditingController(
    text: app.lastUsername,
  );
  final _pass = TextEditingController(), _answer = TextEditingController();
  final _fServer = FocusNode(),
      _fUser = FocusNode(),
      _fPass = FocusNode(),
      _fAnswer = FocusNode();
  Challenge? _ch;
  String _chUser = '';
  bool _chLoading = false, _busy = false, _hint = false;
  bool _remember = false;

  /// 用户选择重新输入密码，或学校未接受已保存的密码。
  bool _typePassword = false;
  late bool _quick =
      widget.mode == 'relogin' && (app.account?.autoLoginAvailable ?? false);
  late final bool _needServer = !app.isManual && app.serverBase.isEmpty;
  int _seq = 0;
  Timer? _expiry;

  /// 验证码只有一两分钟有效：到期前自动换一张，避免对着失效的图输入。
  void _watchExpiry(Challenge ch) {
    _expiry?.cancel();
    final exp = ch.expiresAt;
    if (exp == null) return;
    final left = exp.difference(nowUtc()) - const Duration(seconds: 3);
    if (left <= Duration.zero) return;
    _expiry = Timer(left, () {
      if (!mounted || _busy) return;
      _answer.clear();
      _loadCaptcha();
    });
  }

  bool get _fixedUser => widget.mode != 'login' && app.lastUsername.isNotEmpty;

  String get _username => _fixedUser ? app.lastUsername : _user.text.trim();

  /// 手动服务已保存这个学号的密码：只需输入学校验证码。
  bool get _useSaved =>
      widget.mode != 'credentials' &&
      !_typePassword &&
      app.hasSavedPassword(_username);
  bool _savedShown = false;

  void _onUserChanged() {
    if (_useSaved != _savedShown && mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    // 手动服务默认记住密码，只保存在本机安全存储。
    _remember = widget.mode == 'credentials' || app.isManual;
    _user.addListener(_onUserChanged);
    _fUser.addListener(() {
      if (!_fUser.hasFocus &&
          _user.text.trim().isNotEmpty &&
          _user.text.trim() != _chUser) {
        _loadCaptcha();
      }
    });
    _fServer.addListener(() {
      if (!_fServer.hasFocus) _applyServer();
    });
    if (!_quick &&
        (app.isManual || app.serverBase.isNotEmpty) &&
        _user.text.trim().isNotEmpty) {
      _loadCaptcha();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _quick) return;
      Future.delayed(const Duration(milliseconds: 350), () {
        if (!mounted) return;
        (_needServer
                ? _fServer
                : _user.text.isEmpty
                ? _fUser
                : _useSaved
                ? _fAnswer
                : _fPass)
            .requestFocus();
      });
    });
  }

  @override
  void dispose() {
    _expiry?.cancel();
    _user.removeListener(_onUserChanged);
    for (final c in [_server, _user, _pass, _answer]) {
      c.dispose();
    }
    for (final f in [_fServer, _fUser, _fPass, _fAnswer]) {
      f.dispose();
    }
    super.dispose();
  }

  Future<bool> _applyServer() async {
    if (!_needServer) return true;
    try {
      final s = validateBase(_server.text);
      if (s.isEmpty) return false;
      if (s != app.serverBase) {
        await app.setServer(s);
        if (!mounted) return false;
        _server.text = s;
        if (_user.text.trim().isNotEmpty) unawaited(_loadCaptcha());
      }
      return true;
    } on ApiError catch (e) {
      app.toastError(e);
      return false;
    }
  }

  Future<void> _loadCaptcha() async {
    final username = _user.text.trim();
    if (username.isEmpty || !app.isManual && app.serverBase.isEmpty) return;
    final seq = ++_seq;
    _expiry?.cancel();
    setState(() {
      _chLoading = true;
      _ch = null;
      _answer.clear();
    });
    try {
      final ch = await app.createLoginChallenge(username);
      if (!mounted || seq != _seq) return;
      setState(() {
        _ch = ch;
        _chUser = username;
      });
      _watchExpiry(ch);
    } on ApiError catch (e) {
      if (mounted && seq == _seq) app.toastError(e);
    } finally {
      if (mounted && seq == _seq) setState(() => _chLoading = false);
    }
  }

  Future<void> _refreshCaptcha() async {
    final ch = _ch;
    if (ch == null || ch.ticket.isEmpty) return _loadCaptcha();
    final seq = ++_seq;
    setState(() => _chLoading = true);
    try {
      final next = await app.refreshLoginChallenge(ch);
      if (!mounted || seq != _seq) return;
      setState(() {
        _ch = next;
        _answer.clear();
      });
      _watchExpiry(next);
    } catch (_) {
      if (mounted && seq == _seq) {
        _chLoading = false;
        await _loadCaptcha();
      }
    } finally {
      if (mounted && seq == _seq) setState(() => _chLoading = false);
    }
  }

  Future<void> _quickRestore() async {
    setState(() => _busy = true);
    try {
      await app.relogin();
      if (!mounted) return;
      context.sheets.close('login');
      app.toast('已恢复学校登录');
    } on ApiError catch (e) {
      app.toastError(e);
      if (mounted) {
        setState(() => _quick = false);
        unawaited(_loadCaptcha());
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      if (!await _applyServer()) {
        if (app.serverBase.isEmpty) app.toast('请填写服务器地址', error: true);
        return;
      }
      final saved = _useSaved;
      final username = _user.text.trim(),
          password = saved ? '' : _pass.text,
          answer = _answer.text.trim();
      if (username.isEmpty || password.isEmpty && !saved) {
        return app.toast('请填写学号与密码', error: true);
      }
      if (_ch == null || _chUser != username) {
        unawaited(_loadCaptcha());
        return app.toast('请等待验证码加载完成', error: true);
      }
      if (answer.isEmpty) return app.toast('请输入验证码', error: true);
      switch (widget.mode) {
        case 'relogin':
          await app.relogin(
            password: password,
            ch: _ch,
            answer: answer,
            remember: app.isManual && !saved ? _remember : null,
          );
          app.toast('已恢复学校登录');
        case 'credentials':
          await app.setRemember(
            true,
            password: password,
            ch: _ch,
            answer: answer,
          );
        default:
          await app.login(
            username: username,
            password: password,
            remember: _remember,
            ch: _ch,
            answer: answer,
          );
          app.toast('登录成功');
      }
      if (mounted) context.sheets.close('login');
    } on ApiError catch (e) {
      app.toastError(e);
      if (!mounted) return;
      final savedRejected = e.code == 'SAVED_PASSWORD_REJECTED';
      setState(() {
        _hint =
            savedRejected ||
            e.code == 'SCHOOL_AUTH_FAILED' ||
            e.code == 'RATE_LIMITED';
        if (savedRejected) _typePassword = true;
      });
      _answer.clear();
      await _loadCaptcha();
      if (mounted) (savedRejected ? _fPass : _fAnswer).requestFocus();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final useSaved = _savedShown = _useSaved;
    if (_quick) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetNote('使用已保存的密码恢复学校登录。'),
          Cta(_busy ? '恢复中…' : '恢复登录', enabled: !_busy, onTap: _quickRestore),
          const SizedBox(height: 10),
          Cta(
            '输入密码',
            kind: CtaKind.ghost,
            enabled: !_busy,
            onTap: () {
              setState(() => _quick = false);
              unawaited(_loadCaptcha());
            },
          ),
        ],
      );
    }
    final capBox = Container(
      constraints: const BoxConstraints(minWidth: 88),
      height: 42,
      margin: const EdgeInsets.only(right: 4),
      alignment: Alignment.center,
      child: _chLoading
          ? const Spinner()
          : _ch != null && dataImage(_ch!.image) != null
          ? Semantics(
              button: true,
              label: '验证码，点击更换',
              child: GestureDetector(
                onTap: _refreshCaptcha,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(9),
                  child: Container(
                    color: Colors.white,
                    constraints: const BoxConstraints(
                      maxWidth: 120,
                      maxHeight: 40,
                    ),
                    child: Image.memory(
                      dataImage(_ch!.image)!,
                      height: 40,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                    ),
                  ),
                ),
              ),
            )
          : TextBtn(
              _user.text.trim().isEmpty ? '获取' : '重试',
              onTap: _loadCaptcha,
            ),
    );
    return AutofillGroup(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FormBlock(
            children: [
              if (_needServer)
                FlRow(
                  label: '服务器',
                  focus: _fServer,
                  field: BareField(
                    controller: _server,
                    focusNode: _fServer,
                    placeholder: 'https://',
                    keyboard: TextInputType.url,
                    action: TextInputAction.next,
                    onSubmit: (_) => _fUser.requestFocus(),
                  ),
                ),
              FlRow(
                label: '学号',
                focus: _fUser,
                field: _fixedUser
                    ? Text(
                        app.lastUsername,
                        style: T.s(16, 20, FontWeight.w400, t.ink2, num: true),
                      )
                    : BareField(
                        controller: _user,
                        focusNode: _fUser,
                        placeholder: '校园卡号',
                        keyboard: TextInputType.number,
                        autofill: const [AutofillHints.username],
                        action: TextInputAction.next,
                        onSubmit: (_) => _fPass.requestFocus(),
                      ),
              ),
              if (useSaved)
                FlRow(
                  label: '密码',
                  focus: _fAnswer,
                  field: Text(
                    '已保存在本机',
                    style: T.s(16, 20, FontWeight.w400, t.ink2),
                  ),
                  trailing: TextBtn(
                    '更换',
                    onTap: () {
                      setState(() => _typePassword = true);
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) _fPass.requestFocus();
                      });
                    },
                  ),
                )
              else
                FlRow(
                  label: '密码',
                  focus: _fPass,
                  field: BareField(
                    controller: _pass,
                    focusNode: _fPass,
                    placeholder: '图书馆密码',
                    obscure: true,
                    keyboard: TextInputType.visiblePassword,
                    autofill: const [AutofillHints.password],
                    action: TextInputAction.next,
                    onSubmit: (_) => _fAnswer.requestFocus(),
                  ),
                ),
              FlRow(
                label: '验证码',
                focus: _fAnswer,
                field: BareField(
                  controller: _answer,
                  focusNode: _fAnswer,
                  placeholder: '4 个字符',
                  keyboard: TextInputType.visiblePassword,
                  action: TextInputAction.done,
                  onSubmit: (_) => _submit(),
                  formatters: [LengthLimitingTextInputFormatter(8)],
                ),
                trailing: capBox,
              ),
            ],
          ),
          if (widget.mode == 'login' && !app.isManual) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 4, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '保存密码',
                      style: T.s(16, 21, FontWeight.w400, t.ink),
                    ),
                  ),
                  ZSwitch(
                    value: _remember,
                    label: '允许服务器保存密码',
                    onChanged: (v) => setState(() => _remember = v),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
              child: Text('密码加密保存在服务器，用于登录过期后自动恢复和定时预约。', style: T.foot(t)),
            ),
          ],
          if (app.isManual && !useSaved && widget.mode != 'credentials')
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 4, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '记住密码',
                      style: T.s(16, 21, FontWeight.w400, t.ink),
                    ),
                  ),
                  ZSwitch(
                    value: _remember,
                    label: '在本机记住密码',
                    onChanged: (v) => setState(() => _remember = v),
                  ),
                ],
              ),
            ),
          if (app.isManual)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Text(
                useSaved
                    ? '使用本机保存的密码，输入验证码即可登录。'
                    : widget.mode == 'credentials' || _remember
                    ? '手机直接登录图书馆。学校确认密码正确后，密码加密保存在本机，之后登录过期只需输入验证码。'
                    : '手机直接登录图书馆，密码仅用于本次登录。',
                style: T.foot(t),
              ),
            ),
          if (widget.mode == 'credentials' && !app.isManual)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Text('密码加密保存在服务器，用于登录过期后自动恢复和定时预约。', style: T.foot(t)),
            ),
          if (_hint)
            const Padding(
              padding: EdgeInsets.only(top: 12),
              child: ZBanner(
                '请确认密码（初始为 000000，可在 opac.lnu.edu.cn 修改）。连续失败会被临时限制，请约 10 分钟后再试。',
              ),
            ),
          const SizedBox(height: 16),
          Cta(
            _busy
                ? (widget.mode == 'login' ? '登录中…' : '验证中…')
                : (widget.mode == 'credentials'
                      ? '保存'
                      : widget.mode == 'relogin'
                      ? '恢复登录'
                      : '登录'),
            enabled: !_busy,
            onTap: _submit,
          ),
        ],
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════
// 验证：人工点选 / 自动识别确认
// ════════════════════════════════════════════════════════════

void openCaptcha(BuildContext context) {
  final app = context.appRead;
  final sheets = context.sheets;
  if (app.pending == null) return;
  if (sheets.isOpen('captcha')) return;
  sheets.show(
    SheetSpec(
      id: 'captcha',
      title: '完成验证',
      onClose: () => app.cancelCaptcha(),
      extra: app.txn?.source != null
          ? ZChip(app.txn!.source!, tone: Tone.accent)
          : null,
      body: (ctx) => const CaptchaBody(),
    ),
  );
}

class CaptchaBody extends StatelessWidget {
  const CaptchaBody({super.key});

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final t = context.tok;
    final p = app.pending, tx = app.txn;
    if (p == null || tx == null) return const SizedBox(height: 120);
    final busy = p.submitting || p.refreshing;
    final img = dataImage(p.ch.image), hint = dataImage(p.ch.hint);
    final changes = explainChanges(tx.plan, tx.request);
    final r = planTicket(tx.plan);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Summary(seat: r.seatName, title: r.roomName, line: ticketLine(r)),
        ChangeChips(changes),
        if (p.message != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: ZBanner(p.message!),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(0, 18, 0, 10),
          child: Row(
            spacing: 12,
            children: [
              Text('依次点击', style: T.s(15, 20, FontWeight.w600, t.ink)),
              if (hint != null)
                Flexible(
                  child: LayoutBuilder(
                    builder: (context, c) => ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: c.maxWidth.clamp(0, 200),
                      ),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: const Color(0x1A000000),
                            width: .5,
                          ),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: Image.memory(
                            hint,
                            height: 36,
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                            semanticLabel: '需要依次点选的目标文字',
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        LayoutBuilder(
          builder: (context, c) {
            final w = c.maxWidth;
            final h = w * p.ch.height / (p.ch.width == 0 ? 1 : p.ch.width);
            return ClipRRect(
              borderRadius: BorderRadius.circular(Dims.rBlock),
              child: Container(
                width: w,
                height: h,
                decoration: BoxDecoration(
                  color: t.block,
                  borderRadius: BorderRadius.circular(Dims.rBlock),
                ),
                foregroundDecoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(Dims.rBlock),
                  border: Border.all(color: t.sep, width: .5),
                ),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapUp: busy
                      ? null
                      : (d) => app.capClick(
                          (d.localPosition.dx / w * p.ch.width).round().clamp(
                            0,
                            p.ch.width - 1,
                          ),
                          (d.localPosition.dy / h * p.ch.height).round().clamp(
                            0,
                            p.ch.height - 1,
                          ),
                        ),
                  child: Stack(
                    children: [
                      if (img != null)
                        Positioned.fill(
                          child: Image.memory(
                            img,
                            key: const ValueKey('booking-captcha-image'),
                            fit: BoxFit.fill,
                            gaplessPlayback: true,
                            semanticLabel: '点选验证码',
                          ),
                        )
                      else
                        const Center(child: Spinner()),
                      for (var i = 0; i < p.clicks.length; i++)
                        Positioned(
                          left: p.clicks[i].x / p.ch.width * w - 15,
                          top: p.clicks[i].y / p.ch.height * h - 15,
                          child: _CapMark(index: i + 1),
                        ),
                      if (p.refreshing)
                        Positioned.fill(
                          child: ColoredBox(
                            color: t.card.withValues(alpha: .5),
                            child: const Center(child: Spinner()),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  p.submitting
                      ? '已点选 ${p.ch.count} / ${p.ch.count} · 正在提交…'
                      : p.refreshing
                      ? '正在更换验证码…'
                      : '已点选 ${p.clicks.length} / ${p.ch.count}',
                  style: T.s(14, 20, FontWeight.w600, t.ink),
                ),
              ),
              ValueListenableBuilder<int>(
                valueListenable: app.tickListeners,
                builder: (context, _, _) => Text(
                  '${p.secondsLeft} 秒',
                  style: T.s(14, 20, FontWeight.w600, t.ink2, num: true),
                ),
              ),
            ],
          ),
        ),
        SheetActions(
          children: [
            Cta(
              '取消',
              kind: CtaKind.ghost,
              height: 48,
              fontSize: 16,
              enabled: !busy,
              onTap: () => app.cancelCaptcha(),
            ),
            Cta(
              '换一张',
              kind: CtaKind.ghost,
              height: 48,
              fontSize: 16,
              icon: 'refresh',
              enabled: !busy,
              onTap: () => app.refreshCaptcha(),
            ),
          ],
        ),
      ],
    );
  }
}

class _CapMark extends StatefulWidget {
  const _CapMark({required this.index});
  final int index;
  @override
  State<_CapMark> createState() => _CapMarkState();
}

class _CapMarkState extends State<_CapMark>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
  )..forward();
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final a = CurvedAnimation(parent: _c, curve: Curves2.spring);
    return AnimatedBuilder(
      animation: a,
      builder: (context, child) => Opacity(
        opacity: a.value.clamp(0, 1),
        child: Transform.scale(scale: .4 + .6 * a.value, child: child),
      ),
      child: Container(
        width: 30,
        height: 30,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: t.accent,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 2.5),
          boxShadow: const [
            BoxShadow(
              offset: Offset(0, 6),
              blurRadius: 14,
              color: Color(0x40000000),
            ),
          ],
        ),
        child: Text(
          '${widget.index}',
          style: T.s(13, 13, FontWeight.w700, Colors.white, num: true),
        ),
      ),
    );
  }
}

/// 自动识别模式：确认实际安排后由服务器识别验证码并提交。
void openConfirmBooking(BuildContext context) {
  final app = context.appRead;
  final sheets = context.sheets;
  if (app.txn == null) return;
  sheets.show(
    SheetSpec(
      id: 'confirm',
      title: '确认预约',
      onClose: () => app.cancelConfirm(),
      extra: app.txn?.source != null
          ? ZChip(app.txn!.source!, tone: Tone.accent)
          : null,
      body: (ctx) {
        final a = ctx.app;
        final tx = a.txn;
        if (tx == null) return const SizedBox(height: 120);
        final r = planTicket(tx.plan);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Summary(seat: r.seatName, title: r.roomName, line: ticketLine(r)),
            ChangeChips(explainChanges(tx.plan, tx.request)),
            const SizedBox(height: 16),
            Cta('确认预约', onTap: a.confirmBook),
            const SizedBox(height: 10),
            Cta('取消', kind: CtaKind.ghost, onTap: a.cancelConfirm),
          ],
        );
      },
    ),
  );
}

// ════════════════════════════════════════════════════════════
// 预约管理
// ════════════════════════════════════════════════════════════

void openResvMore(BuildContext context, Reservation r) {
  final app = context.appRead;
  if (r.id.isEmpty || app.actionBusy) return;
  final sheets = context.sheets;
  final op = r.allowed.contains('cancel')
      ? 'cancel'
      : r.allowed.contains('stop')
      ? 'stop'
      : null;
  sheets.show(
    SheetSpec(
      id: 'resv-more',
      title: '管理预约',
      extra: r.upstreamId.isNotEmpty ? ZChip('No.${r.upstreamId}') : null,
      body: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Summary(
            seat: r.seatName,
            title: r.roomName.isEmpty ? '房间待同步' : r.roomName,
            line: ticketLine(r),
          ),
          const SizedBox(height: 12),
          OptionList([
            if (op != null)
              OptionItem(
                op == 'cancel' ? '取消预约' : '结束自习',
                danger: true,
                icon: 'chevR',
                onTap: () => openConfirmAction(ctx, r, op),
              ),
            OptionItem(
              '查询学校预约',
              icon: 'refresh',
              onTap: () {
                sheets.close();
                app.syncReservation(r);
              },
            ),
          ]),
        ],
      ),
    ),
  );
}

void openConfirmAction(BuildContext context, Reservation r, String op) {
  final app = context.appRead;
  final sheets = context.sheets;
  final label = op == 'cancel' ? '取消预约' : '结束自习';
  sheets.show(
    SheetSpec(
      id: 'confirm-action',
      title: '$label？',
      body: (ctx) {
        final busy = ctx.app.actionBusy;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Summary(seat: r.seatName, title: r.roomName, line: ticketLine(r)),
            const SizedBox(height: 16),
            Cta(
              busy ? '处理中…' : label,
              kind: CtaKind.danger,
              busy: busy,
              enabled: !busy,
              onTap: () => app.doAction(r, op),
            ),
            const SizedBox(height: 10),
            Cta('保留', kind: CtaKind.ghost, enabled: !busy, onTap: sheets.close),
          ],
        );
      },
    ),
  );
}

void openLogout(BuildContext context) {
  final app = context.appRead;
  final sheets = context.sheets;
  sheets.show(
    SheetSpec(
      id: 'logout',
      title: '退出登录？',
      body: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetNote('下次预约时需要重新登录。'),
          Cta(
            '退出登录',
            kind: CtaKind.danger,
            onTap: () async {
              sheets.close();
              await app.logout();
            },
          ),
          const SizedBox(height: 10),
          Cta('取消', kind: CtaKind.ghost, onTap: sheets.close),
        ],
      ),
    ),
  );
}

/// 关闭保存密码：会删除服务器上的密码，并取消依赖它的未执行任务。
void openForget(BuildContext context) {
  final app = context.appRead;
  final sheets = context.sheets;
  var busy = false;
  sheets.show(
    SheetSpec(
      id: 'forget',
      title: '删除保存的密码？',
      body: (ctx) => StatefulBuilder(
        builder: (ctx, set) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetNote(
              app.isManual
                  ? '将从本机删除保存的密码，登录过期后需要重新输入密码。'
                  : '登录过期后需要重新输入密码，未执行的定时任务会被取消。',
            ),
            Cta(
              busy ? '删除中…' : '删除密码',
              kind: CtaKind.danger,
              enabled: !busy,
              onTap: () async {
                set(() => busy = true);
                try {
                  await app.setRemember(false);
                  sheets.close('forget');
                  if (!app.isManual) unawaited(app.loadSchedule(force: true));
                } on ApiError catch (e) {
                  app.toastError(e);
                  if (ctx.mounted) set(() => busy = false);
                }
              },
            ),
            const SizedBox(height: 10),
            Cta('保留', kind: CtaKind.ghost, enabled: !busy, onTap: sheets.close),
          ],
        ),
      ),
    ),
  );
}

/// 自己选座：点一个空位。
void openSeatOptionSheet(BuildContext context, SeatOption option) {
  final app = context.appRead;
  final sheets = context.sheets;
  sheets.show(
    SheetSpec(
      id: 'seat-option',
      title: '${option.name} 号座位',
      body: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Summary(
            title: option.room.name,
            line: '${fmtDate(option.date)} · ${option.start}–${option.end}',
          ),
          const SizedBox(height: 12),
          ZChip('连续可约 ${option.durationLabel}', tone: Tone.ok),
          const SizedBox(height: 16),
          Cta('预约这个座位', onTap: () => app.bookSeatOption(option)),
          const SizedBox(height: 10),
          Cta(
            '查看房间座位图',
            kind: CtaKind.ghost,
            onTap: () {
              sheets.close();
              app.openRoom(option.room);
            },
          ),
          const SizedBox(height: 10),
          Cta(
            '加入预约偏好',
            kind: CtaKind.ghost,
            onTap: () {
              sheets.close();
              app.preferSeat(
                option.room.buildingId,
                option.room.id,
                option.name,
              );
            },
          ),
        ],
      ),
    ),
  );
}

/// 座位图中点选座位（保留房间图的查看流程）。
void openSeatSheet(BuildContext context, String seatName) {
  final app = context.appRead;
  final L = app.layoutView;
  if (L == null) return;
  if (app.seatSearched) {
    final option = app.seatOptions
        .where((seat) => seat.room.id == L.roomId && seat.name == seatName)
        .firstOrNull;
    if (option != null) openSeatOptionSheet(context, option);
    return;
  }
  final sheets = context.sheets;
  final d = app.draft;
  final start = app.startIsNow() ? '现在' : d.fixedStart;
  sheets.show(
    SheetSpec(
      id: 'seat',
      title: '$seatName 号座位',
      body: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Summary(
            title: L.name,
            line: '${fmtDate(L.date)} · $start 起 · ${d.durationLabel}',
          ),
          const SizedBox(height: 16),
          Cta('预约这个座位', onTap: () => app.bookSeat(seatName)),
          const SizedBox(height: 10),
          Cta(
            '加入预约偏好',
            kind: CtaKind.ghost,
            onTap: () {
              sheets.close();
              app.preferSeat(L.buildingId, L.roomId, seatName);
            },
          ),
        ],
      ),
    ),
  );
}

/// 修改服务器地址。
void openServerSheet(BuildContext context) {
  final sheets = context.sheets;
  sheets.show(
    SheetSpec(id: 'server', title: '服务器', body: (ctx) => const _ServerBody()),
  );
}

class _ServerBody extends StatefulWidget {
  const _ServerBody();
  @override
  State<_ServerBody> createState() => _ServerBodyState();
}

class _ServerBodyState extends State<_ServerBody> {
  late final AppState app = context.appRead;
  late final _c = TextEditingController(text: app.serverBase);
  final _f = FocusNode();
  bool _busy = false;

  @override
  void dispose() {
    _c.dispose();
    _f.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final s = validateBase(_c.text);
      if (s.isEmpty) return app.toast('请填写服务器地址', error: true);
      final changed = s != app.serverBase;
      await app.setServer(s);
      if (!mounted) return;
      context.sheets.close();
      app.toast(changed ? '已切换服务器' : '服务器连接正常');
    } on ApiError catch (e) {
      app.toastError(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (app.serverApi.hasSession) const SheetNote('更换服务器会退出自动服务的登录。'),
        FormBlock(
          children: [
            FlRow(
              label: '地址',
              focus: _f,
              field: BareField(
                controller: _c,
                focusNode: _f,
                placeholder: 'https://',
                keyboard: TextInputType.url,
                onSubmit: (_) => _save(),
              ),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
          child: Text('正式版只支持 https。', style: T.foot(t)),
        ),
        const SizedBox(height: 16),
        Cta(_busy ? '连接中…' : '保存', enabled: !_busy, onTap: _save),
      ],
    );
  }
}
