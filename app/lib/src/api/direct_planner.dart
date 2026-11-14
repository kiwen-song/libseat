// 手动预约的检索与学校时间项校验，全部在手机上完成。
import 'dart:math' as math;

import '../util/time.dart';
import 'api_client.dart';
import 'models.dart';
import 'school_client.dart';

class DirectPlanner {
  DirectPlanner(this.school);
  final SchoolClient school;

  int _seatNumber(String name) =>
      int.tryParse(name.replaceAll(RegExp(r'\D'), '')) ?? 1 << 30;

  List<Json> rank(List<Json> seats, Target target) {
    final names = target.seatNames.map((n) => n.trim()).toList();
    final out = seats
        .where(
          (s) =>
              schoolText(s['roomId']) == target.roomId &&
              s['enabled'] == true &&
              (schoolText(s['buildingId']).isEmpty ||
                  schoolText(s['buildingId']) == target.buildingId) &&
              (names.isEmpty || names.contains(schoolText(s['name']).trim())),
        )
        .toList();
    out.sort((a, b) {
      final x = names.isEmpty
          ? _seatNumber(schoolText(a['name']))
          : names.indexOf(schoolText(a['name']).trim());
      final y = names.isEmpty
          ? _seatNumber(schoolText(b['name']))
          : names.indexOf(schoolText(b['name']).trim());
      return x == y
          ? schoolText(a['id']).compareTo(schoolText(b['id']))
          : x.compareTo(y);
    });
    return out;
  }

  Future<Json> plan(Json request) async {
    final a = Arrangement.fromTemplate(request);
    final date = schoolText(request['booking_date']);
    final duration = schoolInt(request['duration_minutes']);
    final rawMin = schoolInt(
      schoolMap(request['fallback'])['min_duration_minutes'],
      60,
    );
    final parsed = DateTime.tryParse(date);
    if (parsed == null ||
        ymd(parsed) != date ||
        duration < 60 ||
        duration > 360 ||
        rawMin < 60 ||
        rawMin > duration ||
        a.targets.isEmpty ||
        a.targets.length > 20 ||
        !const {'now', 'fixed'}.contains(request['start_mode']) ||
        request['timezone'] != 'Asia/Shanghai') {
      throw ApiError('VALIDATION_FAILED', '预约日期、时长或房间设置不正确', status: 422);
    }
    final clock = school.now().toUtc().add(const Duration(hours: 8));
    final today = ymd(clock), nowMinutes = clock.hour * 60 + clock.minute;
    if (a.startMode == 'now' && date != today) {
      throw ApiError('VALIDATION_FAILED', '未来日期请选择固定开始时间', status: 422);
    }
    final wanted = a.startMode == 'now' ? nowMinutes : minutesOf(a.fixedStart);
    if (wanted == null || wanted < 0 || wanted >= 1440) {
      throw ApiError('VALIDATION_FAILED', '开始时间不正确', status: 422);
    }
    var begin = wanted;
    if (date == today && begin < nowMinutes) {
      if (!a.fallback.allowLater) {
        throw ApiError('START_TIME_PASSED', '开始时间已过去且未授权顺延', status: 422);
      }
      begin = nowMinutes;
    }
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    void budget() {
      if (DateTime.now().isAfter(deadline)) {
        throw ApiError.networkError('找座耗时较长，请减少房间或座位后重试');
      }
    }

    final filters = Catalog.from(await school.filters());
    if (!filters.dates.contains(date)) {
      throw ApiError('BOOKING_NOT_OPEN', '该日期尚未开放预约', status: 422);
    }
    final settings = schoolMap(
      await school.data(
        '/rest/v2/settings',
        signed: false,
        authenticated: false,
      ),
    );
    final minDuration = math.max(
      60,
      math.max(rawMin, schoolInt(settings['minHour'], 1) * 60),
    );
    final maxDuration = math.min(360, schoolInt(settings['maxHour'], 6) * 60);
    if (duration < minDuration ||
        minDuration > maxDuration ||
        duration > maxDuration && !a.fallback.allowShorter) {
      throw ApiError(
        'VALIDATION_FAILED',
        '预约时长不符合学校规则，请调整时长或允许缩短',
        status: 422,
      );
    }
    final statsCache = <String, List<Json>>{};
    final seatCache = <String, List<Json>>{};
    for (final target in a.targets) {
      budget();
      final room = filters.room(target.roomId);
      if (room == null || room.buildingId != target.buildingId) {
        throw ApiError('VALIDATION_FAILED', '房间不属于所选楼馆', status: 422);
      }
      final stats = statsCache[target.buildingId] ??= await school.rooms(
        target.buildingId,
        date,
      );
      final stat = stats.where((s) => s['id'] == room.id).firstOrNull;
      final roomMax = math.min(
        maxDuration,
        schoolInt(stat?['max_duration_minutes'], maxDuration),
      );
      var open = 0, close = 1440;
      for (final window in schoolRows(settings['buildingOpenClose'], 3)) {
        if (schoolText(window[0]) == target.buildingId) {
          open = minutesOf(window[1]) ?? -1;
          close = minutesOf(window[2]) ?? -1;
          if (open < 0 || close <= open || close > 1440) throw schoolProtocol();
        }
      }
      var first = begin;
      if (first < open) {
        if (!a.fallback.allowLater) continue;
        first = open;
      }
      final durations = <int>{duration};
      if (a.fallback.allowShorter) {
        for (var d = duration - 60; d > minDuration; d -= 60) {
          durations.add(d);
        }
        durations.add(minDuration);
      }
      for (var d in durations) {
        if (d > roomMax) {
          if (!a.fallback.allowShorter) continue;
          d = roomMax;
        }
        if (d < minDuration) continue;
        final windows = [first], tried = <int>{};
        while (windows.isNotEmpty) {
          budget();
          final windowBegin = windows.removeAt(0);
          if (!tried.add(windowBegin)) continue;
          var end = windowBegin + d;
          if (end > close) {
            if (!a.fallback.allowShorter) continue;
            end = close;
          }
          if (end - windowBegin < minDuration || end > 1440) continue;
          final key = '${target.buildingId}|${room.id}|$windowBegin|$end';
          final seats = seatCache[key] ??= await school.search(
            date,
            windowBegin,
            end,
            target.buildingId,
            room.id,
          );
          for (final seat in rank(seats, target)) {
            budget();
            List<Json> starts;
            try {
              starts = await school.times(schoolText(seat['id']), date);
            } on ApiError catch (e) {
              if (e.code == 'SEAT_UNAVAILABLE') continue;
              rethrow;
            }
            final slot = await _exact(
              a,
              date,
              schoolText(seat['id']),
              windowBegin,
              end,
              minDuration,
              starts,
            );
            if (slot != null) {
              slot.addAll({
                'booking_date': date,
                'timezone': 'Asia/Shanghai',
                'building_id': target.buildingId,
                'building_name': filters.buildingName(target.buildingId),
                'room_id': room.id,
                'room_name': room.name,
                'floor': room.floor,
                'seat_id': schoolText(seat['id']),
                'seat_name': schoolText(seat['name']).trim(),
              });
              final checked = school.now().toUtc();
              return {
                'id': 'direct_plan_${uuid()}',
                'revision': 1,
                'actual': slot,
                'arrangement_snapshot': request,
                'booking_captcha_required': settings['isCaptchaOpen'] != false,
                'availability_checked_at': checked.toIso8601String(),
                'expires_at': checked
                    .add(const Duration(minutes: 2))
                    .toIso8601String(),
                'adjustments': [
                  if (slot['start_minutes'] != wanted)
                    {
                      'reason': '学校合法时间项或开馆时间要求顺延',
                      'from': hmOf(wanted),
                      'to': slot['start_time'],
                    },
                  if (schoolInt(slot['end_minutes']) -
                          schoolInt(slot['start_minutes']) !=
                      duration)
                    {
                      'reason': '学校时长、闭馆或空闲窗口限制，按授权缩短',
                      'from': '$duration',
                      'to':
                          '${schoolInt(slot['end_minutes']) - schoolInt(slot['start_minutes'])}',
                    },
                ],
              };
            }
            if (a.fallback.allowLater) {
              for (final start in starts) {
                final m = int.tryParse(schoolText(start['id']));
                if (m != null &&
                    m > windowBegin &&
                    m + minDuration <= close &&
                    !tried.contains(m)) {
                  windows.add(m);
                }
              }
              windows.sort();
            }
          }
        }
      }
    }
    throw ApiError('NO_SEATS_AVAILABLE', '授权的房间、座位及时间范围内没有合法预约方案', status: 422);
  }

  Future<Json?> _exact(
    Arrangement a,
    String date,
    String seat,
    int begin,
    int end,
    int minDuration,
    List<Json> starts,
  ) async {
    final clock = school.now().toUtc().add(const Duration(hours: 8));
    final nowMinutes = clock.hour * 60 + clock.minute;
    final options = <({int minutes, String value})>[];
    for (final start in starts) {
      final id = schoolText(start['id']);
      int? m = int.tryParse(id);
      var value = id;
      if (id == 'now') {
        if (a.startMode != 'now' || date != ymd(clock)) continue;
        m = nowMinutes;
        value = '-1';
      }
      if (m == null || m < begin || m > 1439 || m + minDuration > end) continue;
      if (m != begin && !a.fallback.allowLater && value != '-1') continue;
      options.add((minutes: m, value: value));
    }
    options.sort(
      (a, b) => a.minutes == b.minutes
          ? (a.value == '-1'
                ? -1
                : b.value == '-1'
                ? 1
                : 0)
          : a.minutes.compareTo(b.minutes),
    );
    for (final start in options) {
      List<Json> ends;
      try {
        ends = await school.times(
          seat,
          date,
          start.value == '-1' ? 'now' : start.value,
        );
      } on ApiError catch (e) {
        if (e.code == 'SEAT_UNAVAILABLE') continue;
        rethrow;
      }
      ends.sort((a, b) => schoolInt(b['id']).compareTo(schoolInt(a['id'])));
      for (final finish in ends) {
        final m = int.tryParse(schoolText(finish['id']));
        if (m == null ||
            m > end ||
            m != end && !a.fallback.allowShorter ||
            m - start.minutes < minDuration ||
            m - start.minutes > 360) {
          continue;
        }
        // now 的分钟变化仍在已查过的空闲窗口内；其他顺延必须重新检索。
        if (start.minutes != begin && start.value != '-1') continue;
        return {
          'start_time': hmOf(start.minutes),
          'end_time': hmOf(m),
          'start_minutes': start.minutes,
          'end_minutes': m,
          'start_value': start.value,
          'end_value': schoolText(finish['id']),
        };
      }
    }
    return null;
  }
}
