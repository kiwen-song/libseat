// 我的：账号、预约偏好（2×2）、定时预约与记录（1×1）、外观（整行）；以及各编辑页。
// 对应 app.js 的 viewMe / viewPrefs / viewAutomation / viewAccount / viewRecords。
import 'dart:async';

import 'package:flutter/material.dart';

import '../api/models.dart';
import '../scope.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../util/time.dart';
import 'bento.dart';
import 'fields.dart';
import 'flows.dart';
import 'home.dart';
import 'kit.dart';
import 'sheet.dart';
import 'shell.dart';
import 'service_menu.dart';

class MePage extends StatelessWidget {
  const MePage({super.key});

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final t = context.tok;
    final on = app.loggedIn;
    final prefs = app.defaults;
    final last = app.history.isNotEmpty ? app.history.first : null;
    final name = on
        ? (app.user?.displayName.isNotEmpty == true
              ? app.user!.displayName
              : '已登录')
        : '未登录';
    if (on && !app.recordsLoaded && !app.recordsLoading) {
      unawaited(Future.microtask(app.loadRecords));
    }
    return PageBody(
      head: PageHead(title: '我的', actions: const [RefreshReservationsButton()]),
      children: [
        Cell(
          c: 4,
          wc: 2,
          child: ZCard(
            onTap: () => app.go('me', 'account'),
            semantics: '账号',
            padding: const EdgeInsets.all(18),
            minHeight: 92,
            child: Row(
              spacing: 14,
              children: [
                Avatar(name: on ? name : null, large: true),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: T.s(19, 24, FontWeight.w700, t.ink),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          on
                              ? (app.lastUsername.isNotEmpty
                                    ? app.lastUsername
                                    : app.account?.usernameMasked ?? '')
                              : '登录图书馆账号',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: T.s(
                            13,
                            18,
                            FontWeight.w400,
                            t.ink2,
                            num: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (!on)
                  const ZChip('登录', tone: Tone.accent)
                else if (app.schoolExpired)
                  const ZChip('已过期', tone: Tone.warn, dot: true)
                else
                  const ZChip('已连接', tone: Tone.ok, dot: true),
              ],
            ),
          ),
        ),
        Cell(
          c: 2,
          r: 2,
          wc: 2,
          wr: 2,
          child: Tile(
            minHeight: 216,
            onTap: app.openPrefs,
            semantics: '预约偏好',
            top: const Row(children: [TileIcon('slider')]),
            bottom: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const TLabel('预约偏好'),
                TValue(
                  prefs.targets.isNotEmpty
                      ? app.roomName(prefs.targets.first.roomId)
                      : '未设置',
                  size: 21,
                  line: 26,
                ),
                TSub('${prefs.hours} 小时 · ${prefs.targets.length} 个房间'),
              ],
            ),
          ),
        ),
        Cell(
          c: 2,
          r: 2,
          wc: 2,
          wr: 2,
          child: Tile(
            minHeight: 216,
            onTap: () => app.go('me', 'records'),
            semantics: '记录',
            top: const Row(children: [TileIcon('archive', tone: Tone.idle)]),
            bottom: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const TLabel('记录'),
                TValue(last != null ? fmtMD(last.date) : '暂无'),
                if (last != null)
                  TSub('${last.seatName} 号 · ${last.roomName}', maxLines: 1),
              ],
            ),
          ),
        ),
        Cell(
          child: ZCard(
            minHeight: 72,
            padding: const EdgeInsets.fromLTRB(18, 14, 14, 14),
            child: Row(
              children: [
                Text('外观', style: T.s(15, 18, FontWeight.w600, t.ink)),
                const Spacer(),
                SizedBox(
                  width: 236,
                  child: Seg<String>(
                    label: '外观',
                    items: const [
                      ('system', '自动'),
                      ('light', '浅色'),
                      ('dark', '深色'),
                    ],
                    value: app.themeMode,
                    onChanged: app.setTheme,
                  ),
                ),
              ],
            ),
          ),
        ),
        const Cell(child: AutomaticMenu()),
        if (app.liveSupport.available) const Cell(child: LiveCard()),
      ],
    );
  }
}

class AutomaticMenu extends StatelessWidget {
  const AutomaticMenu({super.key});

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final s = app.savedAutomaticSchedule;
    final enabled = s != null && s.enabled && !s.deleted;
    final days = s?.weekdays
        .where((d) => d >= 1 && d <= 7)
        .map((d) => '周${weekNames[d - 1]}')
        .join('、');
    final todayRes = app.homeReservations
        .where((r) => r.date == app.today && !r.ended)
        .firstOrNull;
    String sub;
    if (app.automaticError.isNotEmpty) {
      sub = app.automaticError;
    } else if (todayRes != null && app.serverApi.hasSession) {
      sub = '今日已约 ${todayRes.seatName} 号 · ${hm(todayRes.start)}–${hm(todayRes.end)}';
    } else if (enabled && s.nextRunAt != null) {
      final at = s.nextRunAt!.toLocal();
      final clock =
          '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
      sub = '下次 ${fmtMD(ymd(at))} $clock · $days ${s.startTime}–${s.endTime}';
    } else if (enabled) {
      sub = '$days · ${s.startTime}–${s.endTime}';
    } else {
      sub = '设置重复星期和自习时段';
    }
    return GroupCard(
      children: [
        RowField(
          label: '自动预约',
          sub: sub,
          onTap: app.openAutomation,
          control: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              if (app.automaticError.isNotEmpty)
                const ZChip('待同步', tone: Tone.warn, dot: true)
              else if (enabled)
                const ZChip('开启', tone: Tone.ok, dot: true),
              const Chev(),
            ],
          ),
        ),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════
// 预约偏好
// ════════════════════════════════════════════════════════════

class PrefsPage extends StatefulWidget {
  const PrefsPage({super.key});
  @override
  State<PrefsPage> createState() => _PrefsPageState();
}

class _PrefsPageState extends State<PrefsPage> {
  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final ed = app.editor ??= app.defaults.copy();
    final t = context.tok;
    final fixed = ed.startMode == 'fixed';
    void touch(VoidCallback f) {
      if (mounted && !app.saving) setState(f);
    }

    Widget form(Widget child) =>
        AbsorbPointer(absorbing: app.saving, child: child);
    return PageBody(
      head: SubHead(
        title: '预约偏好',
        backLabel: app.inAutomation ? '自动预约' : '我的',
        onBack: () {
          app.editor = null;
          app.back();
        },
      ),
      children: [
        Cell(
          c: 4,
          wc: 2,
          child: form(
            GroupCard(
              children: [
                RowField(
                  label: '开始',
                  control: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 8,
                    children: [
                      if (fixed)
                        SelectPill(
                          label: ed.fixedStart,
                          icon: 'clock',
                          onTap: () => openTimePicker(
                            context,
                            title: '开始',
                            value: ed.fixedStart,
                            onPick: (v) => touch(() => ed.fixedStart = v),
                          ),
                        ),
                      SelectPill(
                        label: fixed ? '定时' : '现在',
                        onTap: () => openOptions<String>(
                          context,
                          title: '开始',
                          options: const [
                            ('now', '现在', null),
                            ('fixed', '定时', null),
                          ],
                          value: ed.startMode,
                          onPick: (v) => touch(() => ed.startMode = v),
                        ),
                      ),
                    ],
                  ),
                ),
                RowField(
                  label: '时长',
                  control: HourStepper(
                    value: ed.hours,
                    min: 1,
                    max: 6,
                    onChanged: (v) => touch(() => ed.hours = v),
                  ),
                ),
                RowField(
                  label: '日期',
                  control: SelectPill(
                    label:
                        const {
                          'today': '今天',
                          'tomorrow': '明天',
                          'auto': '自动',
                        }[app.editorDate] ??
                        '今天',
                    onTap: () => openOptions<String>(
                      context,
                      title: '日期',
                      options: const [
                        ('today', '今天', null),
                        ('tomorrow', '明天', null),
                        ('auto', '自动', '最近的开放日'),
                      ],
                      value: app.editorDate,
                      onPick: (v) => touch(() => app.editorDate = v),
                    ),
                  ),
                ),
                RowField(
                  label: '可缩短',
                  sub: '没有整段空位时，最短 1 小时',
                  control: ZSwitch(
                    value: ed.fallback.allowShorter,
                    label: '允许缩短时长',
                    onChanged: (v) => touch(() => ed.fallback.allowShorter = v),
                  ),
                ),
                RowField(
                  label: '可顺延',
                  sub: '开始时间不可约时顺延，日期不变',
                  control: ZSwitch(
                    value: ed.fallback.allowLater,
                    label: '允许顺延开始',
                    onChanged: (v) => touch(() => ed.fallback.allowLater = v),
                  ),
                ),
                RowField(
                  label: '验证码',
                  control: Text(
                    app.isManual ? '自己点选' : '服务器自动识别',
                    style: T.s(16, 22, FontWeight.w400, t.ink2),
                  ),
                ),
              ],
            ),
          ),
        ),
        Cell(
          c: 4,
          wc: 2,
          child: form(
            GroupCard(
              head: GroupHead(
                title: '房间顺序',
                action: TextBtn(
                  '添加',
                  icon: 'plus',
                  onTap: () => openAddRoom(
                    context,
                    ed.targets,
                    onDone: () {
                      if (mounted) setState(() {});
                    },
                  ),
                ),
              ),
              children: [
                TargetEditor(
                  targets: ed.targets,
                  onChanged: () => setState(() {}),
                ),
              ],
            ),
          ),
        ),
        Cell(
          child: Cta(
            app.saving ? '保存中…' : '保存',
            enabled: !app.saving,
            onTap: () async {
              FocusScope.of(context).unfocus();
              final ok = await app.savePrefs(
                ed,
                dateMode: app.editorDate,
                verify: app.editorVerify,
              );
              if (ok && mounted) {
                app.go('me', app.inAutomation ? 'automation' : '');
              }
            },
          ),
        ),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════
// 定时预约（服务器周期规则）
// ════════════════════════════════════════════════════════════

class AutomationPage extends StatefulWidget {
  const AutomationPage({super.key});
  @override
  State<AutomationPage> createState() => _AutomationPageState();
}

class _AutomationPageState extends State<AutomationPage> {
  late final AppState app = context.appRead;
  bool _loaded = false;
  bool _enabled = true;
  List<int> _days = [1, 2, 3, 4, 5, 6, 7];
  String _start = '08:00';
  String _end = '11:00';
  String? _accountId;
  int _loadSequence = 0;

  @override
  void initState() {
    super.initState();
    _fill();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final accountId = context.app.account?.id;
    if (accountId == _accountId) return;
    _accountId = accountId;
    final sequence = ++_loadSequence;
    _fill();
    if (accountId == null) return;
    _loaded = false;
    // 此页可以在未登录时打开；登录完成后再读取新账号的规则。
    unawaited(
      Future<void>.microtask(() => app.loadSchedule(force: true)).then((_) {
        if (mounted &&
            sequence == _loadSequence &&
            app.account?.id == accountId) {
          setState(_fill);
        }
      }),
    );
  }

  void _fill() {
    final s = app.schedule;
    _loaded = app.scheduleLoaded;
    if (s != null && !s.deleted) {
      _enabled = s.enabled;
      _days = s.weekdays.isEmpty ? [1, 2, 3, 4, 5, 6, 7] : [...s.weekdays];
      _start = s.startTime;
      _end = s.endTime;
    } else {
      _enabled = true;
      _days = [1, 2, 3, 4, 5, 6, 7];
      _start = app.defaults.fixedStart;
      _end = hmOf(
        ((minutesOf(_start) ?? 480) + app.defaults.hours * 60).clamp(0, 1440),
      );
    }
  }

  Future<void> _save() async {
    FocusScope.of(context).unfocus();
    if (!app.scheduleSubmissionPending && _days.isEmpty) {
      app.toast('至少选择一天', error: true);
      return;
    }
    final ok = await app.saveSchedule(
      enabled: _enabled,
      weekdays: [..._days]..sort(),
      start: _start,
      end: _end,
    );
    if (ok && mounted) app.go('me');
  }

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final t = context.tok;
    final p = app.defaults;
    final acc = app.account;
    final s = app.schedule;
    final timeError = AppState.scheduleTimeError(_start, _end);
    final warn = app.serverBase.isEmpty
        ? '先连接你的自动预约服务器。'
        : !app.loggedIn
        ? '登录后才能设置定时预约。'
        : !app.autoAvailable
        ? '服务器未配置自动识别验证码，暂不能无人值守预约。'
        : acc != null && !acc.credentialsStored
        ? '需要开启“保存密码”，服务器才能在学校登录过期时自动恢复。'
        : null;
    return PageBody(
      head: SubHead(
        title: '自动预约',
        backLabel: '我的',
        onBack: () => app.go('me'),
        action: const RefreshReservationsButton(),
      ),
      children: [
        Cell(
          child: GroupCard(
            children: [
              RowField(
                label: '服务器',
                sub: '地址长期保存，下次直接使用',
                onTap: () => openServerSheet(context),
                control: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8,
                  children: [
                    SizedBox(
                      width: 120,
                      child: Text(
                        Uri.tryParse(app.serverBase)?.host.isNotEmpty == true
                            ? Uri.parse(app.serverBase).host
                            : '未设置',
                        textAlign: TextAlign.right,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: T.s(14, 20, FontWeight.w400, t.ink2),
                      ),
                    ),
                    const Chev(),
                  ],
                ),
              ),
              RowField(
                label: '图书馆账号',
                sub: app.loggedIn
                    ? (app.lastUsername.isNotEmpty
                          ? app.lastUsername
                          : acc?.usernameMasked)
                    : '登录并管理服务器保存的密码',
                onTap: () => app.go('me', 'account'),
                control: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8,
                  children: [
                    if (app.loggedIn)
                      ZChip(
                        app.schoolExpired ? '已过期' : '已连接',
                        tone: app.schoolExpired ? Tone.warn : Tone.ok,
                      ),
                    const Chev(),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (app.scheduleError.isNotEmpty)
          Cell(
            child: ZBanner(
              app.scheduleError,
              action: '重试',
              onAction: () async {
                await app.loadSchedule(force: true);
                if (mounted) setState(_fill);
              },
            ),
          ),
        if (warn != null)
          Cell(
            child: ZBanner(
              warn,
              action: app.serverBase.isEmpty
                  ? '设置'
                  : !app.loggedIn
                  ? '登录'
                  : acc != null && !acc.credentialsStored && app.autoAvailable
                  ? '开启'
                  : null,
              onAction: app.serverBase.isEmpty
                  ? () => openServerSheet(context)
                  : !app.loggedIn
                  ? () => openLogin(context)
                  : () => openLogin(context, mode: 'credentials'),
            ),
          ),
        if (app.loggedIn && !_loaded && app.scheduleError.isEmpty)
          const Cell(child: ZBanner('正在读取定时设置…', info: true)),
        Cell(
          c: 4,
          wc: 2,
          child: AbsorbPointer(
            absorbing: !_loaded || app.saving,
            child: GroupCard(
              children: [
                RowField(
                  label: '启用',
                  control: ZSwitch(
                    value: _enabled,
                    label: '启用自动预约',
                    onChanged: (v) => setState(() => _enabled = v),
                  ),
                ),
                RowField(
                  label: '重复',
                  control: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4,
                    children: [
                      for (var i = 1; i <= 7; i++)
                        Pressable(
                          scale: .9,
                          semantics: '周${weekNames[i - 1]}',
                          onTap: () => setState(
                            () => _days.contains(i)
                                ? _days.remove(i)
                                : _days.add(i),
                          ),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 200),
                            width: 30,
                            height: 30,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: _days.contains(i) ? t.accent : t.block,
                              shape: BoxShape.circle,
                            ),
                            child: Text(
                              weekNames[i - 1],
                              style: T.s(
                                13,
                                13,
                                FontWeight.w600,
                                _days.contains(i) ? Colors.white : t.ink2,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                RowField(
                  label: '开始时间',
                  control: SelectPill(
                    label: _start,
                    icon: 'clock',
                    onTap: () => openTimePicker(
                      context,
                      title: '开始时间',
                      value: _start,
                      onPick: (v) => setState(() => _start = v),
                    ),
                  ),
                ),
                RowField(
                  label: '结束时间',
                  sub: '每次 1–6 小时',
                  control: SelectPill(
                    label: _end,
                    icon: 'clock',
                    onTap: () => openTimePicker(
                      context,
                      title: '结束时间',
                      value: _end,
                      onPick: (v) => setState(() => _end = v),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Cell(
          c: 4,
          wc: 2,
          child: Tile(
            onTap: app.openPrefs,
            semantics: '房间与座位偏好',
            top: const TLabel('房间与座位偏好'),
            bottom: ValueBlock(
              value: TValue(
                p.targets.isNotEmpty
                    ? app.roomName(p.targets.first.roomId)
                    : '未设置',
              ),
              sub: '${p.targets.length} 个房间 · 按偏好顺序尝试',
            ),
          ),
        ),
        Cell(
          child: Foot(
            '所选星期的当日 06:30–07:00，服务器自动选择一个时刻开始预约，手机离线也会执行。自习早于 07:00 开始时，会在开始前执行。'
            '${s != null && s.enabled && s.nextRunAt != null ? '下次：${fmtDate(ymd(s.nextRunAt!.toUtc().add(const Duration(hours: 8))))}。' : ''}'
            '${s != null && !s.schoolOpening ? '请保存一次，更新为所选星期的当日预约。' : ''}',
          ),
        ),
        if (timeError != null) Cell(child: ZBanner(timeError)),
        Cell(
          child: Cta(
            app.saving
                ? '保存中…'
                : app.scheduleSubmissionPending
                ? '查询保存结果'
                : '保存',
            enabled:
                !app.saving &&
                (_loaded || app.scheduleSubmissionPending) &&
                app.loggedIn &&
                (app.scheduleSubmissionPending || timeError == null),
            onTap: _save,
          ),
        ),
        if (app.taskSubmissionPending)
          Cell(
            child: Cta(
              '查询任务结果',
              kind: CtaKind.ghost,
              enabled: !app.saving && app.loggedIn,
              onTap: () => app.runTaskNow(start: _start, end: _end),
            ),
          ),
        if (app.tasks.isNotEmpty)
          Cell(
            c: 4,
            wc: 2,
            child: ZCard(
              padding: const EdgeInsets.fromLTRB(18, 4, 18, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    constraints: const BoxConstraints(minHeight: 48),
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '任务',
                      style: T.s(15, 20, FontWeight.w600, t.ink),
                    ),
                  ),
                  for (final task in app.tasks.take(6)) _TaskRow(task: task),
                ],
              ),
            ),
          ),
        Cell(
          center: true,
          child: TextBtn('任务与预约记录', onTap: () => app.go('me', 'records')),
        ),
      ],
    );
  }
}

const _taskLabels = {
  'scheduled': ('等待', Tone.idle),
  'paused': ('暂停', Tone.idle),
  'waiting_open': ('等待开放', Tone.accent),
  'authenticating': ('登录中', Tone.accent),
  'planning': ('找座中', Tone.accent),
  'verifying': ('验证中', Tone.accent),
  'submitting': ('提交中', Tone.warn),
  'reconciling': ('确认中', Tone.warn),
  'retry_wait': ('稍后重试', Tone.warn),
  'succeeded': ('已预约', Tone.ok),
  'failed': ('未完成', Tone.bad),
  'cancelled': ('已取消', Tone.idle),
  'expired': ('已过期', Tone.idle),
};

class _TaskRow extends StatelessWidget {
  const _TaskRow({required this.task});
  final Task task;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final (label, tone) = _taskLabels[task.status] ?? ('处理中', Tone.accent);
    final run = task.runAt;
    final live =
        !task.terminal && task.status != 'scheduled' && task.status != 'paused';
    final err = task.status == 'failed' ? task.lastError?.message : null;
    final row = Container(
      padding: const EdgeInsets.symmetric(vertical: 11),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: t.sep, width: .5)),
      ),
      child: Row(
        spacing: 12,
        children: [
          SizedBox(
            width: 74,
            child: Text(
              run != null ? fmtStamp(run) : '—',
              style: T.s(12, 20, FontWeight.w500, t.ink2, num: true),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${fmtDate(task.bookingDate)} · ${hm(task.startTime)} 起 · ${fmtMinutes(task.duration)}',
                  style: T.s(14, 20, FontWeight.w400, t.ink),
                ),
                if (err != null)
                  Text(err, style: T.s(12, 16, FontWeight.w400, t.redInk)),
              ],
            ),
          ),
          ZChip(label, tone: tone, dot: live, live: live),
        ],
      ),
    );
    if (task.status != 'scheduled') return row;
    return Pressable(
      scale: 1,
      onTap: () => openOptions<String>(
        context,
        title: '任务',
        options: const [('cancel', '取消这次任务', null)],
        value: '',
        onPick: (_) => context.appRead.cancelTask(task),
      ),
      child: row,
    );
  }
}

// ════════════════════════════════════════════════════════════
// 账号
// ════════════════════════════════════════════════════════════

class AccountPage extends StatelessWidget {
  const AccountPage({super.key});

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final t = context.tok;
    final on = app.loggedIn;
    final acc = app.account;
    final host = Uri.tryParse(app.serverBase)?.host ?? '';
    return PageBody(
      head: SubHead(
        title: '账号',
        backLabel: app.inAutomation ? '自动预约' : '我的',
        onBack: app.back,
        action: const RefreshReservationsButton(),
      ),
      children: [
        if (on && acc != null)
          Cell(
            c: 4,
            wc: 2,
            child: GroupCard(
              children: [
                RowField(
                  label: '姓名',
                  control: Text(
                    app.user?.displayName ?? '—',
                    style: T.s(17, 22, FontWeight.w400, t.ink2),
                  ),
                ),
                RowField(
                  label: '学号',
                  control: Text(
                    app.lastUsername.isNotEmpty
                        ? app.lastUsername
                        : acc.usernameMasked,
                    style: T.s(17, 22, FontWeight.w400, t.ink2, num: true),
                  ),
                ),
                RowField(
                  label: '学校登录',
                  onTap: app.schoolExpired
                      ? () => openLogin(context, mode: 'relogin')
                      : null,
                  control: app.schoolExpired
                      ? const Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 8,
                          children: [
                            ZChip('已过期', tone: Tone.warn, dot: true),
                            Chev(),
                          ],
                        )
                      : const ZChip('有效', tone: Tone.ok, dot: true),
                ),
                RowField(
                  label: app.isManual ? '记住密码' : '保存密码',
                  sub: app.isManual ? '加密保存在本机，登录过期只需输入验证码' : '用于自动恢复登录和定时预约',
                  control: ZSwitch(
                    value: acc.credentialsStored,
                    label: app.isManual ? '在本机记住密码' : '允许服务器保存密码',
                    onChanged: (v) => v
                        ? openLogin(context, mode: 'credentials')
                        : openForget(context),
                  ),
                ),
              ],
            ),
          ),
        if (!app.isManual)
          Cell(
            c: 4,
            wc: 2,
            child: GroupCard(
              children: [
                RowField(
                  label: '服务器',
                  onTap: () => openServerSheet(context),
                  control: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 8,
                    children: [
                      Flexible(
                        child: Text(
                          host.isEmpty ? '未设置' : host,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: T.s(17, 22, FontWeight.w400, t.ink2),
                        ),
                      ),
                      const Chev(),
                    ],
                  ),
                ),
              ],
            ),
          ),
        Cell(
          child: Foot(
            app.isManual
                ? '手机直接登录图书馆，密码仅用于本次登录。'
                : on
                ? '开启“保存密码”后，密码加密保存在服务器，用于自动预约。'
                : '自动服务通过服务器登录图书馆。',
          ),
        ),
        Cell(
          child: on
              ? Cta(
                  '退出登录',
                  kind: CtaKind.ghostDanger,
                  onTap: () => openLogout(context),
                )
              : Cta('登录', onTap: () => openLogin(context)),
        ),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════
// 记录
// ════════════════════════════════════════════════════════════

class RecordsPage extends StatefulWidget {
  const RecordsPage({super.key});
  @override
  State<RecordsPage> createState() => _RecordsPageState();
}

class _RecordsPageState extends State<RecordsPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(context.appRead.loadRecords());
    });
  }

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final t = context.tok;
    Widget list(String title, List<Widget> rows, String empty) => ZCard(
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            constraints: const BoxConstraints(minHeight: 48),
            alignment: Alignment.centerLeft,
            child: Text(title, style: T.s(15, 20, FontWeight.w600, t.ink)),
          ),
          if (rows.isEmpty)
            app.recordsLoading
                ? const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: Spinner()),
                  )
                : EmptyNote(empty)
          else
            ...rows,
        ],
      ),
    );
    final events = app.eventLog
        .where((e) => eventText.containsKey(e.type))
        .take(30)
        .toList();
    return PageBody(
      head: SubHead(
        title: '记录',
        backLabel: app.inAutomation ? '自动预约' : '我的',
        onBack: app.back,
      ),
      children: [
        Cell(
          c: 4,
          wc: 2,
          child: list('预约', [
            for (final r in app.history) RecordRow(r: r),
          ], '还没有预约记录'),
        ),
        Cell(
          c: 4,
          wc: 2,
          child: list('操作', [
            for (final e in events)
              Container(
                padding: const EdgeInsets.symmetric(vertical: 11),
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: t.sep, width: .5)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 12,
                  children: [
                    SizedBox(
                      width: 74,
                      child: Text(
                        e.at != null ? fmtStamp(e.at!) : '',
                        style: T.s(12, 20, FontWeight.w500, t.ink2, num: true),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        _eventLine(e),
                        style: T.s(14, 20, FontWeight.w400, t.ink),
                      ),
                    ),
                  ],
                ),
              ),
          ], '还没有操作记录'),
        ),
      ],
    );
  }

  String _eventLine(AppEvent e) {
    final base = eventText[e.type] ?? e.type;
    if (e.type == 'reservation.operation_succeeded' ||
        e.type == 'reservation.action_succeeded') {
      final a = actionName[e.data['action']?.toString() ?? ''];
      if (a != null) return '$a成功';
    }
    final code = e.data['error_code']?.toString();
    if (code != null && code.isNotEmpty && (e.type.endsWith('failed'))) {
      return '$base（$code）';
    }
    return base;
  }
}

/// 实况通知：锁屏、状态栏胶囊、超级岛 / 流体云显示签到和自习倒计时。
class LiveCard extends StatelessWidget {
  const LiveCard({super.key});
  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final s = app.liveSupport;
    final where = s.surface.isEmpty ? '锁屏和通知栏' : '锁屏、通知栏和${s.surface}';
    final sub = !app.liveEnabled
        ? '已关闭'
        : !s.notificationsAllowed
        ? '系统通知未开启，点按前往设置'
        : '在$where显示签到、自习和暂离倒计时';
    return GroupCard(
      children: [
        RowField(
          label: '实况通知',
          sub: sub,
          onTap: app.liveEnabled && !s.notificationsAllowed
              ? app.live.openSettings
              : null,
          control: ZSwitch(
            value: app.liveEnabled,
            label: '实况通知',
            onChanged: app.setLiveEnabled,
          ),
        ),
        if (app.liveEnabled && s.notificationsAllowed)
          RowField(
            label: '系统设置',
            // 部分系统即使返回未允许也会显示，所以只作提示，不阻止发布。
            sub: s.surface.isNotEmpty && !s.promotedAllowed
                ? '如未在${s.surface}显示，请${s.promotionHint.replaceFirst('在系统设置中', '在设置中')}'
                : '实况 / 置顶通知可在系统设置中单独开关',
            onTap: app.live.openSettings,
            control: const Chev(),
          ),
      ],
    );
  }
}
