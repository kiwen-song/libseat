// 预约页：主卡片 + 周围小组件（对应 app.js 的 viewHome / ticketHero / ticketBlocks / arrangementBlocks）。
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../api/models.dart';
import '../scope.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../util/time.dart';
import 'bento.dart';
import 'flows.dart';
import 'kit.dart';
import 'orb.dart';
import 'shell.dart';
import 'service_menu.dart';

const _labels = {
  'reserved': ('已预约', Tone.accent),
  'in_use': ('自习中', Tone.ok),
  'away': ('暂离中', Tone.warn),
  'completed': ('已结束', Tone.idle),
  'cancelled': ('已取消', Tone.idle),
  'missed': ('失约', Tone.bad),
};

(String, Tone) statusLabel(String s) => _labels[s] ?? ('状态待确认', Tone.warn);

String _kind(Reservation r) => switch (r.status) {
  'completed' || 'cancelled' => 'ended',
  'missed' => 'bad',
  'away' => 'away',
  'in_use' => 'inuse',
  'reserved' => 'reserved',
  _ => 'unknown',
};

/// 首页显示哪张票：自习中 / 暂离优先，其次今天，再按日期时间。
({Reservation? main, List<Reservation> others}) pickTickets(AppState app) {
  final list = app.homeReservations;
  final today = app.today;
  final active = list.where((r) => !r.ended).toList()
    ..sort((a, b) {
      int pr(Reservation r) => r.status == 'in_use' || r.status == 'away'
          ? 0
          : r.date == today
          ? 1
          : 2;
      final p = pr(a) - pr(b);
      return p != 0
          ? p
          : '${a.date} ${hm(a.start)}'.compareTo('${b.date} ${hm(b.start)}');
    });
  Reservation? main = active.isNotEmpty ? active.first : null;
  if (main == null && !app.showDraft) {
    main =
        list.where((r) => r.id == app.focusId).firstOrNull ??
        app.lastTicket ??
        list.where((r) => r.ended).firstOrNull;
  }
  return (main: main, others: active.length > 1 ? active.sublist(1) : const []);
}

String homeStateKey(AppState app) {
  if ((app.loggedIn &&
          app.overview == null &&
          app.loadError.isEmpty &&
          !app.schoolExpired) &&
      pickTickets(app).main == null) {
    return 'loading';
  }
  if (app.isManual &&
      !app.loggedIn &&
      app.serverApi.hasSession &&
      app.automaticLoading &&
      app.automaticError.isEmpty &&
      pickTickets(app).main == null) {
    return 'loading';
  }
  if (app.pending != null &&
      (app.phase == Phase.captcha || app.phase == Phase.submitting)) {
    return 'pending';
  }
  if (app.txn != null &&
      app.phase != Phase.searching &&
      app.phase != Phase.editing) {
    return 'transaction';
  }
  final m = pickTickets(app).main;
  return m != null ? 'ticket:${m.id}:${m.status}' : 'arrangement';
}

class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final head = PageHead(
      title: '预约',
      caption: fmtDate(app.today),
      actions: [const WhoButton(), const RefreshReservationsButton()],
    );
    final blocks = <Cell>[..._banners(context, app)];
    final loading = homeStateKey(app) == 'loading';
    if (loading) {
      if (app.loadError.isNotEmpty) {
        blocks.add(
          Cell(
            child: ZBanner(app.loadError, action: '重试', onAction: app.refresh),
          ),
        );
      } else {
        blocks.addAll(const [
          Cell(c: 4, wc: 2, wr: 2, child: SkeletonCard(minHeight: 196)),
          Cell(c: 2, child: SkeletonCard()),
          Cell(c: 1, child: SkeletonCard(lines: 1)),
          Cell(c: 1, child: SkeletonCard(lines: 1)),
        ]);
      }
    } else {
      final tx = app.txn;
      final pendingView =
          app.pending != null &&
          (app.phase == Phase.captcha || app.phase == Phase.submitting);
      if (pendingView) {
        final r = planTicket(tx!.plan);
        blocks.addAll(
          ticketBlocks(
            context,
            r,
            chip: (app.phase == Phase.submitting ? '提交中' : '待验证', Tone.warn),
            orb: const OrbSpec.none(),
            more: false,
            floor: tx.plan.actual.floor,
          ),
        );
      } else if (tx != null &&
          app.phase != Phase.searching &&
          app.phase != Phase.editing) {
        final r = planTicket(tx.plan);
        final uncertain = app.phase == Phase.uncertain;
        final confirming = app.phase == Phase.captcha;
        final submitting = app.phase == Phase.submitting;
        final hint = uncertain
            ? (tx.checked ? '这次预约仍在确认中，请稍后查询。' : '连接中断，请先查询学校预约。')
            : tx.uncertainNote
            ? '学校暂未返回这次预约。'
            : '';
        blocks.addAll(
          ticketBlocks(
            context,
            r,
            chip: confirming
                ? ('待确认', Tone.warn)
                : submitting
                ? ('提交中', Tone.warn)
                : uncertain
                ? ('结果待确认', Tone.warn)
                : ('同步中', Tone.accent),
            live: !uncertain && !confirming && !submitting,
            orb: confirming
                ? OrbSpec(label: '确认', onTap: () => openConfirmBooking(context))
                : submitting
                ? const OrbSpec(label: '处理中', busy: true)
                : OrbSpec(
                    label: '查询',
                    semantics: '查询学校预约',
                    busy: app.syncBusy,
                    busyLabel: '查询中',
                    onTap: app.syncTxn,
                  ),
            hint: hint,
            more: false,
            floor: tx.plan.actual.floor,
          ),
        );
      } else {
        final picked = pickTickets(app);
        if (picked.main != null) {
          blocks.addAll(ticketBlocks(context, picked.main!));
        } else {
          blocks.addAll(arrangementBlocks(context));
        }
        if (picked.others.isNotEmpty) {
          blocks.add(Cell(child: OthersCard(list: picked.others)));
        }
      }
    }
    return PageBody(head: head, children: blocks);
  }

  List<Cell> _banners(BuildContext context, AppState app) => [
    if (app.actionBusy)
      Cell(
        child: ZBanner(
          '${app.pendingActionName}结果尚未返回。查询只核对学校结果，不会重复提交。',
          info: true,
          action: app.actionChecking ? '查询中…' : '查询结果',
          onAction: app.actionChecking ? null : app.queryPendingAction,
        ),
      )
    else if (app.notice.isNotEmpty)
      Cell(
        child: ZBanner(
          app.notice,
          info: true,
          action: app.noticeLogin ? '登录' : null,
          onAction: app.noticeLogin ? () => app.requireLogin(null) : null,
        ),
      ),
    if (app.loadError.isNotEmpty)
      Cell(
        child: ZBanner(app.loadError, action: '重试', onAction: app.refresh),
      ),
    if (app.isManual && app.automaticError.isNotEmpty)
      Cell(
        child: ZBanner(
          app.automaticError,
          action: '重试',
          onAction: app.refreshAutomaticOverview,
        ),
      ),
    if (_runningTask(app) != null)
      Cell(
        child: ZBanner(
          _runningTask(app)!,
          info: true,
          action: app.isManual ? '查看' : null,
          onAction: app.isManual ? app.openAutomationFromHome : null,
        ),
      )
    else if (_scheduledTask(app) != null)
      Cell(
        child: ZBanner(
          _scheduledTask(app)!,
          info: true,
          action: '查看',
          onAction: app.openAutomationFromHome,
        ),
      )
    else if (_failedTodayTask(app) != null)
      Cell(
        child: ZBanner(
          _failedTodayTask(app)!,
          action: '查看',
          onAction: app.openAutomationFromHome,
        ),
      ),
  ];

  String? _runningTask(AppState app) {
    for (final t in app.homeTasks) {
      if (const {
        'waiting_open',
        'authenticating',
        'planning',
        'verifying',
        'submitting',
        'reconciling',
        'retry_wait',
      }.contains(t.status)) {
        return t.status == 'reconciling' || t.status == 'submitting'
            ? '定时预约正在向学校确认结果。'
            : '定时预约正在进行。';
      }
    }
    return null;
  }

  String? _scheduledTask(AppState app) {
    if (pickTickets(app).main != null && !pickTickets(app).main!.ended) {
      return null;
    }
    final sched = app.savedAutomaticSchedule;
    if (app.isManual &&
        app.serverApi.hasSession &&
        sched != null &&
        sched.enabled &&
        !sched.deleted &&
        sched.nextRunAt != null) {
      final at = sched.nextRunAt!.toLocal();
      final clock =
          '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
      return '已排期：${fmtMD(ymd(at))} $clock 自动预约 · ${sched.startTime}–${sched.endTime}';
    }
    for (final t in app.homeTasks) {
      if (t.status == 'scheduled' && t.runAt != null) {
        final at = t.runAt!.toLocal();
        final clock =
            '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
        return '已排期：${fmtMD(ymd(at))} $clock 自动预约 · ${hm(t.startTime)}';
      }
    }
    return null;
  }

  String? _failedTodayTask(AppState app) {
    final activeToday = app.homeReservations.any(
      (r) => r.date == app.today && !r.ended,
    );
    if (activeToday) return null;
    for (final t in app.homeTasks) {
      if ((t.status == 'failed' || t.status == 'expired') &&
          t.bookingDate == app.today) {
        final reason = t.lastError?.message;
        final label = t.status == 'expired' ? '今日自动预约窗口已结束' : '今日自动预约未完成';
        return reason != null && reason.isNotEmpty ? '$label：$reason' : label;
      }
    }
    return null;
  }
}

/// 页面滚动容器：顶部安全区 + 12，底部给 Dock 留 120。
class PageBody extends StatelessWidget {
  const PageBody({
    super.key,
    required this.head,
    required this.children,
    this.controller,
  });
  final Widget head;
  final List<Cell> children;
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final d = context.dims;
    return SingleChildScrollView(
      controller: controller,
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.only(
        top: mq.padding.top + (d.wide ? 28 : 12),
        bottom: mq.padding.bottom + 120,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: d.shell),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: d.side),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Rise(index: -1, child: head),
                Bento(children: cells(children)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 顶栏头像：在线圆点表示学校会话有效。
class WhoButton extends StatelessWidget {
  const WhoButton({super.key});
  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final t = context.tok;
    final on = app.loggedIn && !app.schoolExpired;
    final name = app.loggedIn ? (app.user?.displayName ?? '') : '';
    return Pressable(
      scale: .92,
      semantics: app.loggedIn ? '账号：${name.isEmpty ? '已登录' : name}' : '登录图书馆账号',
      onTap: () => app.loggedIn ? app.go('me', 'account') : openLogin(context),
      child: SizedBox(
        width: 40,
        height: 40,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(left: 1, top: 1, child: Avatar(name: name)),
            Positioned(
              right: 0,
              bottom: 0,
              child: Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: on ? t.green : t.ink3,
                  shape: BoxShape.circle,
                  border: Border.all(color: t.page, width: 2.5),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class OrbSpec {
  const OrbSpec({
    required this.label,
    this.onTap,
    this.busy = false,
    this.enabled = true,
    this.on = false,
    this.semantics,
    this.busyLabel,
  });
  const OrbSpec.none()
    : label = '',
      onTap = null,
      busy = false,
      enabled = false,
      on = false,
      semantics = null,
      busyLabel = null;
  final String label;
  final VoidCallback? onTap;
  final bool busy, enabled, on;
  final String? semantics, busyLabel;
  bool get none => label.isEmpty;
}

/// 主卡片右上角的状态光：radial-gradient(120% 92% at 100% 0%, tone glow%, transparent 62%)。
class _Glow extends CustomPainter {
  _Glow(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    if (color.a == 0) return;
    final rx = size.width * 1.2, ry = size.height * .92;
    final center = Offset(size.width, 0);
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.scale(1, ry / rx);
    final paint = Paint()
      ..shader = RadialGradient(
        colors: [color, color.withValues(alpha: 0)],
        stops: const [0, .62],
      ).createShader(Rect.fromCircle(center: Offset.zero, radius: rx));
    canvas.drawCircle(Offset.zero, rx, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Glow old) => old.color != color;
}

/// 主卡片：座位号是第一眼信息；右侧圆形按钮是当前唯一的主操作。
class TicketHero extends StatelessWidget {
  const TicketHero({
    super.key,
    required this.r,
    this.chip,
    this.orb,
    this.hint = '',
    this.more = true,
    this.floor,
    this.live = false,
  });
  final Reservation r;
  final (String, Tone)? chip;
  final OrbSpec? orb;
  final String hint;
  final bool more, live;
  final int? floor;

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final t = context.tok;
    final d = context.dims;
    final kind = _kind(r);
    final ended = kind == 'ended';
    final (label, tone) = chip ?? statusLabel(r.status);
    final tone2 = switch (kind) {
      'inuse' => t.green,
      'away' => t.orange,
      'bad' => t.red,
      _ => t.accent,
    };
    final glow = ended ? 0.0 : t.glow;

    OrbSpec spec;
    if (orb != null) {
      spec = orb!;
    } else {
      final primary = switch (r.status) {
        'reserved' => ('签到', 'check-in'),
        'in_use' => ('暂离', 'leave'),
        'away' => ('返回座位', 'return'),
        _ => null,
      };
      final busy = app.actionBusy && app.actionId == r.id;
      if (primary != null) {
        spec = OrbSpec(
          label: primary.$1,
          busy: busy,
          on: r.status == 'in_use',
          enabled:
              r.allowed.contains(primary.$2) &&
              !app.actionBusy &&
              app.txn == null,
          onTap: () => app.doAction(r, primary.$2),
        );
      } else if (ended) {
        spec = OrbSpec(label: '再约一次', onTap: app.again);
      } else {
        spec = OrbSpec(label: '刷新', semantics: '查询预约状态', onTap: app.refresh);
      }
    }

    final tail = !more
        ? null
        : ended
        ? PillBtn('记录', onTap: () => app.go('me', 'records'))
        : r.id.isNotEmpty
        ? IconBtn(
            'more',
            small: true,
            semantics: '更多操作',
            onTap: () => openResvMore(context, r),
          )
        : null;
    final place = placeOf(r.buildingName, floor ?? app.roomFloor(r.roomId));
    final actionHint = app.actionHints[r.id];
    final text =
        (actionHint != null && actionHint.statuses.contains(r.status)
                ? actionHint.message
                : '')
            .isNotEmpty
        ? actionHint!.message
        : hint;
    final seatSize = math.min(
      66.0,
      math.max(52.0, MediaQuery.sizeOf(context).width * .17),
    );
    final span = _rangeTimes(app, r);

    return ZCard(
      semantics: '自习预约',
      child: CustomPaint(
        painter: _Glow(Tok.mix(tone2, glow)),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: d.wide ? 232 : 196),
          child: Padding(
            padding: d.wide
                ? const EdgeInsets.fromLTRB(24, 22, 20, 24)
                : EdgeInsets.fromLTRB(d.narrow ? 16 : 20, 18, 14, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              // CSS grid 的 align-content: normal 会把多余高度平均分给各行，行内居中，等价于 spaceAround。
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 32),
                  child: Row(
                    children: [
                      Opacity(
                        opacity: ended ? .6 : 1,
                        child: ZChip(label, tone: tone, dot: true, live: live),
                      ),
                      const Spacer(),
                      ?tail,
                    ],
                  ),
                ),
                Row(
                  spacing: 6,
                  children: [
                    Expanded(
                      child: Opacity(
                        opacity: ended ? .6 : 1,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 6, bottom: 2),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                r.seatName.isEmpty ? '—' : r.seatName,
                                style: T.s(
                                  seatSize,
                                  seatSize * .96,
                                  FontWeight.w700,
                                  ended ? t.ink2 : t.ink,
                                  ls: -.035 * seatSize,
                                  num: true,
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.only(top: 10),
                                child: Text(
                                  r.roomName.isNotEmpty
                                      ? r.roomName
                                      : (r.location.isNotEmpty
                                            ? r.location
                                            : '房间待同步'),
                                  style: T.s(17, 22, FontWeight.w600, t.ink),
                                ),
                              ),
                              if (place.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Text(place, style: T.sub(t)),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (!spec.none)
                      Orb(
                        label: spec.busy
                            ? (spec.busyLabel ?? '处理中')
                            : spec.label,
                        semantics: spec.semantics,
                        busy: spec.busy,
                        on: spec.on,
                        enabled: spec.enabled && !spec.busy,
                        onTap: spec.onTap,
                      ),
                  ],
                ),
                if (span != null) _RangeBar(start: span.$1, stop: span.$2),
                if (text.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      text,
                      style: T.s(13, 19, FontWeight.w400, t.ink2),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 自习进行中（当天）：返回起止时刻。
(DateTime, DateTime)? _rangeTimes(AppState app, Reservation r) {
  if (r.status != 'in_use' || r.date != app.today) return null;
  final a = schoolInstant(r.date, hm(r.start)),
      b = schoolInstant(r.date, hm(r.end));
  if (a == null || b == null || !b.isAfter(a)) return null;
  return (a, b);
}

/// 进度：只表达已过时长；超出时段转灰。
class _RangeBar extends StatelessWidget {
  const _RangeBar({required this.start, required this.stop});
  final DateTime start, stop;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return ValueListenableBuilder<int>(
      valueListenable: context.app.tickListeners,
      builder: (context, _, _) {
        final now = nowUtc();
        final pct =
            (now.difference(start).inMilliseconds /
                    stop.difference(start).inMilliseconds *
                    100)
                .clamp(0, 100)
                .toDouble();
        final over = now.isAfter(stop);
        return Padding(
          padding: const EdgeInsets.only(top: 14),
          child: Row(
            spacing: 12,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: Container(
                    height: 6,
                    color: t.block,
                    alignment: Alignment.centerLeft,
                    child: AnimatedFractionallySizedBox(
                      duration: const Duration(milliseconds: 600),
                      widthFactor: pct / 100,
                      child: Container(
                        decoration: BoxDecoration(
                          color: over ? t.ink3 : t.green,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 36,
                child: Text(
                  '${pct.floor()}%',
                  textAlign: TextAlign.right,
                  style: T.s(13, 13, FontWeight.w600, t.ink2, num: true),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 主卡片 + 下方两个小组件（时段 / 日期 / 剩余 / 截止倒计时）。
List<Cell> ticketBlocks(
  BuildContext context,
  Reservation r, {
  (String, Tone)? chip,
  OrbSpec? orb,
  String hint = '',
  bool more = true,
  int? floor,
  bool live = false,
}) {
  final app = context.appRead;
  final span = _rangeTimes(app, r);
  final ended = r.ended;
  final due = _deadline(r);
  return [
    Cell(
      c: 4,
      wc: 2,
      wr: 2,
      child: TicketHero(
        r: r,
        chip: chip,
        orb: orb,
        hint: hint.isNotEmpty
            ? hint
            : (app.isServerReservation(r) ? '来自自动预约' : ''),
        more: more,
        floor: floor,
        live: live,
      ),
    ),
    if (span != null) ...[
      Cell(
        c: 2,
        child: _RemainTile(start: span.$1, stop: span.$2),
      ),
      Cell(c: 2, child: _TimeTile(r: r)),
    ] else if (due != null) ...[
      Cell(
        c: 2,
        child: _DeadlineTile(at: due.$1, label: due.$2),
      ),
      Cell(c: 2, child: _TimeTile(r: r)),
    ] else ...[
      Cell(
        c: 2,
        child: _TimeTile(r: r, dim: ended),
      ),
      Cell(
        c: 2,
        child: _DateTile(r: r, dim: ended),
      ),
    ],
  ];
}

(DateTime, String)? _deadline(Reservation r) {
  final at = r.status == 'away'
      ? r.returnDeadline
      : r.status == 'reserved'
      ? r.checkInDeadline
      : null;
  if (at == null) return null;
  return (at, '${r.status == 'away' ? '返座截止' : '签到截止'} ${localHm(at)}');
}

class _TimeTile extends StatelessWidget {
  const _TimeTile({required this.r, this.dim = false});
  final Reservation r;
  final bool dim;
  @override
  Widget build(BuildContext context) {
    final a = minutesOf(r.start), b = minutesOf(r.end);
    final span = a != null && b != null ? b - a : 0;
    return Tile(
      dim: dim,
      top: const TLabel('时段'),
      bottom: ValueBlock(
        value: TValue('${hm(r.start)}–${hm(r.end)}', noWrap: true),
        sub: span > 0 ? '共 ${fmtMinutes(span)}' : null,
      ),
    );
  }
}

class _DateTile extends StatelessWidget {
  const _DateTile({required this.r, this.dim = false});
  final Reservation r;
  final bool dim;
  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final rel = relDay(r.date, today: app.today), p = dayParts(r.date);
    // 今天的完整日期已在页面标题上方，不再重复。
    return Tile(
      dim: dim,
      top: const TLabel('日期'),
      bottom: ValueBlock(
        value: TValue(rel.isNotEmpty ? rel : fmtMD(r.date)),
        sub: p != null && rel != '今天'
            ? (rel.isNotEmpty ? fmtDate(r.date) : p.week)
            : null,
      ),
    );
  }
}

class _RemainTile extends StatelessWidget {
  const _RemainTile({required this.start, required this.stop});
  final DateTime start, stop;
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: context.app.tickListeners,
      builder: (context, _, _) {
        final now = nowUtc();
        final left = now.isAfter(stop) ? '已结束' : fmtDur(stop.difference(now));
        final passed = (now.isAfter(stop) ? stop : now).difference(start);
        return Tile(
          top: const TLabel('剩余'),
          bottom: ValueBlock(
            value: TValue(left),
            sub: '已过 ${fmtDur(passed.isNegative ? Duration.zero : passed)}',
          ),
        );
      },
    );
  }
}

class _DeadlineTile extends StatelessWidget {
  const _DeadlineTile({required this.at, required this.label});
  final DateTime at;
  final String label;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return ValueListenableBuilder<int>(
      valueListenable: context.app.tickListeners,
      builder: (context, _, _) {
        final left = at.difference(nowUtc());
        final over = left <= Duration.zero,
            soon = !over && left <= const Duration(minutes: 10);
        final fg = over
            ? t.ink3
            : soon
            ? t.redInk
            : t.orangeInk;
        final tint = over ? null : (soon ? t.redSoft : t.orangeSoft);
        return Tile(
          gradient: tint == null ? null : LinearGradient(colors: [tint, tint]),
          top: TLabel(label, icon: 'timer', color: fg),
          bottom: TValue(
            over ? '已到截止' : fmtRemain(left),
            size: 26,
            line: 30,
            color: over ? t.ink3 : null,
          ),
        );
      },
    );
  }
}

/// 安排卡：房间、日期、开始、时长四块可点，主卡片右侧圆形按钮开始找座。
List<Cell> arrangementBlocks(BuildContext context) {
  final app = context.appRead;
  final d = app.draft;
  final searching = app.phase == Phase.searching;
  final date = app.draftDate();
  final rel = relDay(date, today: app.today);
  return [
    Cell(c: 4, wc: 2, wr: 2, child: _ArrangementHero(searching: searching)),
    Cell(
      c: 2,
      child: Tile(
        enabled: !searching,
        onTap: () => openDateSheet(context),
        semantics: '日期',
        top: const TLabel('日期'),
        bottom: ValueBlock(
          value: TValue(
            d.dateMode == 'auto' ? '自动' : (rel.isNotEmpty ? rel : fmtMD(date)),
          ),
          sub: d.dateMode == 'auto' || rel != '今天' ? fmtDate(date) : null,
        ),
      ),
    ),
    Cell(
      c: 1,
      child: Tile(
        square: true,
        enabled: !searching,
        onTap: () => openStartSheet(context),
        semantics: '开始',
        top: const TLabel('开始'),
        bottom: _SqValue(app.startIsNow() ? '现在' : d.fixedStart),
      ),
    ),
    Cell(
      c: 1,
      child: Tile(
        square: true,
        enabled: !searching,
        onTap: () => openHoursSheet(context),
        semantics: '时长',
        top: const TLabel('时长'),
        bottom: d.durationMinutes % 60 == 0
            ? _SqValue('${d.hours}', small: '小时')
            : _SqValue('${d.durationMinutes}', small: '分钟'),
      ),
    ),
    if (app.error.isNotEmpty) Cell(child: ZBanner(app.error)),
    Cell(
      center: true,
      child: TextBtn(
        '自己选座',
        icon: 'grid',
        enabled: !searching,
        onTap: app.openSeats,
      ),
    ),
  ];
}

/// .tile.sq .t-value：clamp(16px, 4.8vw, 19px)/24px，不换行。
class _SqValue extends StatelessWidget {
  const _SqValue(this.text, {this.small});
  final String text;
  final String? small;
  @override
  Widget build(BuildContext context) {
    final w = MediaQuery.sizeOf(context).width;
    final size = context.dims.wide ? 19.0 : (w * .048).clamp(16.0, 19.0);
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: TValue(text, small: small, size: size, line: 24, noWrap: true),
    );
  }
}

class _ArrangementHero extends StatefulWidget {
  const _ArrangementHero({required this.searching});
  final bool searching;
  @override
  State<_ArrangementHero> createState() => _ArrangementHeroState();
}

class _ArrangementHeroState extends State<_ArrangementHero> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final t = context.tok;
    final dm = context.dims;
    final d = app.draft;
    final first = d.targets.isNotEmpty ? d.targets.first : null;
    final extra = d.targets.length - 1;
    final note = first != null && first.seatNames.isNotEmpty
        ? '指定 ${first.seatNames.join('、')} 号'
        : extra > 0
        ? '另有 $extra 个备选'
        : '调整房间';
    final stats = app.draftRoomStats();
    final free = stats?.free;
    final roomName = first == null ? '添加房间' : app.roomName(first.roomId);
    final busy = widget.searching;
    final hit = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: busy ? null : (_) => setState(() => _down = true),
      onTapUp: busy ? null : (_) => setState(() => _down = false),
      onTapCancel: busy ? null : () => setState(() => _down = false),
      onTap: busy ? null : () => openTargetsSheet(context),
      child: Semantics(
        button: true,
        label: '房间偏好：$roomName，$note',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          spacing: 18,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 32),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (first != null)
                    ZChip(
                      placeOf(
                        app.buildingName(first.buildingId),
                        app.roomFloor(first.roomId),
                      ),
                      icon: 'pin',
                    ),
                  if (free != null)
                    free > 0
                        ? ZChip('$free 空位', tone: Tone.ok)
                        : const ZChip('已满', tone: Tone.warn),
                ],
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  roomName,
                  style: T.s(26, 32, FontWeight.w700, t.ink, ls: -.26),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    spacing: 2,
                    children: [
                      Flexible(
                        child: Text(
                          note,
                          style: T.sub(t),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Chev(),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    return AnimatedScale(
      scale: _down ? .985 : 1,
      duration: Duration(milliseconds: _down ? 120 : 280),
      curve: Curves2.ease,
      child: ZCard(
        child: CustomPaint(
          painter: _Glow(Tok.mix(t.accent, t.glow)),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: dm.wide ? 232 : 196),
            child: Padding(
              padding: dm.wide
                  ? const EdgeInsets.fromLTRB(24, 22, 20, 24)
                  : EdgeInsets.fromLTRB(dm.narrow ? 16 : 20, 18, 14, 20),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6,
                  children: [
                    Expanded(child: hit),
                    Center(
                      child: Orb(
                        label: busy ? '找座中' : '找座',
                        semantics: busy ? '找座中' : '按偏好找座',
                        busy: busy,
                        enabled: !busy,
                        onTap: () => app.book(),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 其他预约：可展开的列表卡片。
class OthersCard extends StatefulWidget {
  const OthersCard({super.key, required this.list});
  final List<Reservation> list;
  @override
  State<OthersCard> createState() => _OthersCardState();
}

class _OthersCardState extends State<OthersCard> {
  bool _open = false;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return ZCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _open = !_open),
            child: Semantics(
              button: true,
              expanded: _open,
              child: Container(
                constraints: const BoxConstraints(minHeight: 56),
                padding: const EdgeInsets.symmetric(horizontal: 18),
                child: Row(
                  spacing: 10,
                  children: [
                    Text('其他预约', style: T.s(15, 20, FontWeight.w600, t.ink)),
                    ZChip('${widget.list.length}'),
                    const Spacer(),
                    AnimatedRotation(
                      turns: _open ? .25 : 0,
                      duration: const Duration(milliseconds: 300),
                      curve: Curves2.spring,
                      child: const Chev(),
                    ),
                  ],
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 300),
            curve: Curves2.spring,
            alignment: Alignment.topCenter,
            child: _open
                ? Column(
                    children: [for (final r in widget.list) _MiniRow(r: r)],
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
  }
}

class _MiniRow extends StatelessWidget {
  const _MiniRow({required this.r});
  final Reservation r;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final (label, tone) = statusLabel(r.status);
    return Pressable(
      scale: 1,
      onTap: () => openResvMore(context, r),
      child: Container(
        constraints: const BoxConstraints(minHeight: 64),
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 10),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: t.sep, width: .5)),
        ),
        child: Row(
          spacing: 14,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 44),
              child: Text(
                r.seatName.isEmpty ? '—' : r.seatName,
                style: T.s(24, 24, FontWeight.w700, t.ink, ls: -.7, num: true),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    r.roomName.isEmpty ? '房间待同步' : r.roomName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: T.s(15, 20, FontWeight.w600, t.ink),
                  ),
                  Text(ticketLine(r), style: T.sub(t)),
                ],
              ),
            ),
            ZChip(label, tone: tone),
          ],
        ),
      ),
    );
  }
}

/// 记录页、我的页共用：一行预约。
class RecordRow extends StatelessWidget {
  const RecordRow({super.key, required this.r});
  final Reservation r;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final (label, tone) = statusLabel(r.status);
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: t.sep, width: .5)),
      ),
      child: Row(
        spacing: 12,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 40),
            child: Text(
              r.seatName.isEmpty ? '—' : r.seatName,
              style: T.s(20, 20, FontWeight.w700, t.ink, ls: -.6, num: true),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  r.roomName.isEmpty ? '房间待同步' : r.roomName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: T.s(15, 20, FontWeight.w600, t.ink),
                ),
                Text(ticketLine(r), style: T.sub(t)),
              ],
            ),
          ),
          ZChip(label, tone: tone),
        ],
      ),
    );
  }
}
