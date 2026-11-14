// 实况通知：把今天的预约整理成按时间切换的几个阶段，交给 Android 原生层显示在
// 通知栏、锁屏、Android 16 Live Updates 状态栏胶囊、小米超级岛 / 焦点通知、
// OPPO 流体云和荣耀胶囊等系统界面。原生层自己按时间切换阶段并倒计时，
// App 退到后台或被系统回收后仍能显示正确的剩余时间。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../api/models.dart';
import '../util/time.dart';

/// 一个显示阶段：在 [from, until) 期间显示，倒计时到 [countdownTo]。
class LivePhase {
  const LivePhase({
    required this.stage,
    required this.from,
    required this.until,
    required this.title,
    required this.text,
    required this.short,
    this.countdownTo,
    this.progressFrom,
    this.progressTo,
    this.urgent = false,
  });

  /// reserved / check_in / in_use / away
  final String stage;
  final DateTime from, until;

  /// 标题（座位）、正文（时段与截止时间）、胶囊上的短文本（≤ 7 字）。
  final String title, text, short;
  final DateTime? countdownTo, progressFrom, progressTo;

  /// 需要用户尽快处理（签到、返座），系统可用更醒目的样式。
  final bool urgent;

  Json toJson() => {
    'stage': stage,
    'from': from.millisecondsSinceEpoch,
    'until': until.millisecondsSinceEpoch,
    'title': title,
    'text': text,
    'short': short,
    'countdown_to': countdownTo?.millisecondsSinceEpoch,
    'progress_from': progressFrom?.millisecondsSinceEpoch,
    'progress_to': progressTo?.millisecondsSinceEpoch,
    'urgent': urgent,
  };
}

/// 学校日期和时刻按 Asia/Shanghai 解释。
DateTime? shanghaiAt(String date, String time) {
  final d = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(date);
  final t = RegExp(r'(\d{1,2}):(\d{2})').firstMatch(time);
  if (d == null || t == null) return null;
  return DateTime.utc(
    int.parse(d[1]!),
    int.parse(d[2]!),
    int.parse(d[3]!),
    int.parse(t[1]!),
    int.parse(t[2]!),
  ).subtract(const Duration(hours: 8));
}

String _seat(Reservation r) {
  final room = r.roomName.isNotEmpty ? r.roomName : r.location;
  final label = [
    if (r.seatName.isNotEmpty) '${r.seatName}号',
    if (room.isNotEmpty) room,
  ].join(' · ');
  return label.isEmpty ? '图书馆座位' : label;
}

/// 今天最需要关注的预约：自习中 / 暂离优先，其次是最早开始的待签到预约。
Reservation? liveReservation(List<Reservation> all, DateTime now) {
  final today = ymd(now.toUtc().add(const Duration(hours: 8)));
  Reservation? pick;
  var rank = 99;
  for (final r in all) {
    if (r.date != today) continue;
    final end = shanghaiAt(r.date, r.end);
    if (end == null || !end.isAfter(now)) continue;
    final k = switch (r.status) {
      'away' => 0,
      'in_use' => 1,
      'reserved' => 2,
      _ => 99,
    };
    if (k < rank || k == rank && k == 2 && r.start.compareTo(pick!.start) < 0) {
      pick = r;
      rank = k;
    }
  }
  return pick;
}

/// 把一条预约展开成显示阶段；没有需要显示的内容时返回空列表。
List<LivePhase> liveTimeline(Reservation r, DateTime now) {
  final start = shanghaiAt(r.date, r.start), end = shanghaiAt(r.date, r.end);
  if (start == null || end == null || !end.isAfter(now)) return const [];
  final seat = _seat(r), span = '${hm(r.start)}–${hm(r.end)}';
  switch (r.status) {
    case 'reserved':
      final due = r.checkInDeadline?.toUtc();
      final out = <LivePhase>[];
      final checkUntil = due != null && due.isAfter(start) ? due : end;
      if (now.isBefore(start)) {
        out.add(
          LivePhase(
            stage: 'reserved',
            from: now,
            until: start,
            title: seat,
            text: due == null
                ? '已预约 $span'
                : '已预约 $span · 签到截止 ${localHm(due)}',
            short: r.seatName.isEmpty
                ? '${hm(r.start)}开始'
                : '${String.fromCharCodes(r.seatName.runes.take(6))}号',
            countdownTo: start,
          ),
        );
      }
      if (checkUntil.isAfter(now)) {
        out.add(
          LivePhase(
            stage: 'check_in',
            from: now.isBefore(start) ? start : now,
            until: checkUntil,
            title: '请签到 · $seat',
            text: due == null ? '自习时段 $span' : '签到截止 ${localHm(due)} · $span',
            short: '待签到',
            countdownTo: checkUntil,
            urgent: true,
          ),
        );
      }
      return out;
    case 'in_use':
      return [
        LivePhase(
          stage: 'in_use',
          from: now,
          until: end,
          title: '自习中 · $seat',
          text: '$span · ${hm(r.end)} 结束',
          short: '自习中',
          countdownTo: end,
          progressFrom: start,
          progressTo: end,
        ),
      ];
    case 'away':
      final due = r.returnDeadline?.toUtc();
      final until = due != null && due.isBefore(end) ? due : end;
      if (!until.isAfter(now)) return const [];
      return [
        LivePhase(
          stage: 'away',
          from: now,
          until: until,
          title: '暂离中 · $seat',
          text: due == null
              ? '请按时返回座位 · $span'
              : '请在 ${localHm(due)} 前返回座位 · $span',
          short: '暂离',
          countdownTo: until,
          urgent: true,
        ),
      ];
  }
  return const [];
}

/// 原生通知能力（只读），用于“我的”页面的说明和开关。
class LiveSupport {
  const LiveSupport({
    this.available = false,
    this.notificationsAllowed = false,
    this.promotedAllowed = false,
    this.vendor = '',
    this.surface = '',
    this.promotionHint = '',
  });

  /// 平台实现了实况通知（目前只适配 Android）。
  final bool available;
  final bool notificationsAllowed;

  /// Android 16+ 允许本 App 发布 Live Updates（系统设置里可单独关闭）。
  final bool promotedAllowed;

  /// xiaomi / oppo / honor / other
  final String vendor;

  /// 显示位置的中文说明，如“超级岛 / 焦点通知”。
  final String surface;

  /// 系统未允许置顶时的设置提示，如“在系统设置中打开‘在流体云显示’”。
  final String promotionHint;

  factory LiveSupport.from(Object? raw) {
    final j = raw is Map
        ? raw.cast<String, dynamic>()
        : const <String, dynamic>{};
    return LiveSupport(
      available: j['available'] == true,
      notificationsAllowed: j['notifications_allowed'] == true,
      promotedAllowed: j['promoted_allowed'] == true,
      vendor: j['vendor']?.toString() ?? '',
      surface: j['surface']?.toString() ?? '',
      promotionHint: j['promotion_hint']?.toString() ?? '',
    );
  }
}

/// 与 Android 原生层通信；iOS 和测试环境下静默忽略。
class LiveStatus {
  LiveStatus({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('zuoyue/live');
  final MethodChannel _channel;
  String _last = '\u0000';
  bool enabled = true;

  bool get _supported =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.android &&
      !Platform.environment.containsKey('FLUTTER_TEST');

  Future<LiveSupport> support() async {
    if (!_supported) return const LiveSupport();
    try {
      return LiveSupport.from(await _channel.invokeMethod('support'));
    } catch (_) {
      return const LiveSupport();
    }
  }

  /// 请求通知权限（Android 13+）；返回是否已允许。
  Future<bool> requestPermission() async {
    if (!_supported) return false;
    try {
      return await _channel.invokeMethod<bool>('requestPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 打开系统设置中本 App 的通知 / Live Updates 设置页。
  Future<void> openSettings() async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod('openSettings');
    } catch (_) {}
  }

  /// 同步当前预约；内容不变时不重复发送，避免通知闪烁。
  Future<void> sync(List<Reservation> reservations, {DateTime? now}) async {
    final at = now ?? nowUtc();
    final r = enabled ? liveReservation(reservations, at) : null;
    final phases = r == null ? const <LivePhase>[] : liveTimeline(r, at);
    final payload = phases.isEmpty
        ? ''
        : jsonEncode({
            'id': r!.id,
            'phases': [for (final p in phases) p.toJson()],
          });
    // 阶段起点含当前时间，只比较不随时间变化的内容。
    final key = phases.isEmpty
        ? ''
        : jsonEncode([
            r!.id,
            for (final p in phases)
              [p.stage, p.until.millisecondsSinceEpoch, p.title, p.text],
          ]);
    if (key == _last) return;
    _last = key;
    if (!_supported) return;
    try {
      if (payload.isEmpty) {
        await _channel.invokeMethod('clear');
      } else {
        await _channel.invokeMethod('update', payload);
      }
    } catch (_) {
      _last = '\u0000'; // 原生层未就绪时下次重试。
    }
  }

  Future<void> clear() => sync(const []);

  /// 权限或开关变化后强制下一次同步重新发送。
  void reset() => _last = '\u0000';
}
