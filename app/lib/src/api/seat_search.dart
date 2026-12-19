// 自己选座只做只读查询；预约时交给现有计划流程再次校验并提交。
import 'dart:math' as math;

import '../util/time.dart';
import 'api_client.dart';
import 'models.dart';

class SeatSearchCancelled implements Exception {}

class SeatSearch {
  SeatSearch({
    required this.api,
    required this.accountId,
    required this.catalog,
    required this.isCurrent,
    required this.loadRooms,
    required this.onProgress,
  });

  final ApiClient api;
  final String accountId;
  final Catalog catalog;
  final bool Function() isCurrent;
  final Future<List<Room>> Function(String building, String date) loadRooms;
  final void Function(List<SeatOption> seats) onProgress;

  String get _library => '/provider-accounts/$accountId/library';

  void _check() {
    if (!isCurrent()) throw SeatSearchCancelled();
  }

  Future<Json> _get(String path, Map<String, String> query) async {
    _check();
    final data = await api.get(path, query: query) as Json;
    _check();
    return data;
  }

  Future<List<Json>> _seats(Map<String, String> query) async {
    final seats = <String, Json>{}, cursors = <String>{};
    String? cursor;
    do {
      final data = await _get('$_library/seats', {
        ...query,
        'limit': '100',
        'cursor': ?cursor,
      });
      for (final seat
          in (data['items'] as List? ?? const []).whereType<Map>()) {
        final id = seat['id']?.toString() ?? '';
        if (id.isNotEmpty) seats[id] = seat.cast<String, dynamic>();
      }
      cursor = data['next_cursor'] as String?;
      if (cursor != null && !cursors.add(cursor)) {
        throw ApiError('UPSTREAM_PROTOCOL_ERROR', '座位列表分页异常，请刷新后重试');
      }
    } while (cursor != null && cursor.isNotEmpty);
    return seats.values.toList();
  }

  bool _seatInRoom(Json seat, Room room) {
    final building = seat['building_id']?.toString() ?? '';
    // 学校检索可省略楼馆 ID；房间已通过目录验证，不能因此丢弃空位。
    return seat['enabled'] == true &&
        seat['room_id']?.toString() == room.id &&
        (building.isEmpty || building == room.buildingId) &&
        (seat['name']?.toString().trim() ?? '').isNotEmpty;
  }

  Future<List<SeatOption>> find({
    required List<Target> targets,
    required String date,
    required String start,
  }) async {
    if (!RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$').hasMatch(start)) {
      throw ApiError('VALIDATION_FAILED', '请选择有效的开始时间');
    }
    final begin = minutesOf(start)!;
    final clock = shanghaiNow();
    if (date.compareTo(ymd(clock)) < 0 ||
        date == ymd(clock) && begin < clock.hour * 60 + clock.minute) {
      throw ApiError('START_TIME_PASSED', '开始时间已过去，请重新选择');
    }
    if (!catalog.dates.contains(date)) {
      throw ApiError('BOOKING_NOT_OPEN', '该日期尚未开放预约，请返回修改预约日期');
    }
    final settings = await _get('$_library/settings', const {});
    final minimum = math.max(60, _int(settings['min_duration_minutes'], 60));
    final maximum = math.min(360, _int(settings['max_duration_minutes'], 360));
    if (minimum > maximum) {
      throw ApiError('VALIDATION_FAILED', '学校当前时长规则不支持预约');
    }
    final roomCache = <String, List<Room>>{};
    final results = <SeatOption>[];
    for (var priority = 0; priority < targets.length; priority++) {
      _check();
      final target = targets[priority];
      final room = catalog.room(target.roomId);
      if (room == null || room.buildingId != target.buildingId) {
        throw ApiError('VALIDATION_FAILED', '房间信息已变化，请重新选择房间');
      }
      final stats = roomCache[target.buildingId] ??= await loadRooms(
        target.buildingId,
        date,
      );
      _check();
      final stat = stats.where((r) => r.id == room.id).firstOrNull;
      var endLimit = math.min(
        1440,
        begin + math.min(maximum, stat?.maxMinutes ?? maximum),
      );
      for (final window
          in (settings['building_open_close'] as List? ?? const [])
              .whereType<Map>()) {
        if (window['building_id']?.toString() != room.buildingId) continue;
        final open = minutesOf(window['open']),
            close = minutesOf(window['close']);
        if (open == null || close == null || close > 1440 || close <= open) {
          throw ApiError('UPSTREAM_PROTOCOL_ERROR', '学校开闭馆时间无法读取');
        }
        if (begin < open) endLimit = begin;
        endLimit = math.min(endLimit, close);
      }
      if (endLimit - begin < minimum) {
        continue;
      }
      final query = {
        'date': date,
        'start_time': start,
        'building_id': target.buildingId,
        'room_id': target.roomId,
      };
      final candidates = (await _seats({
        ...query,
        'end_time': hmOf(begin + minimum),
      })).where((seat) => _seatInRoom(seat, room)).toList();
      candidates.sort(
        (a, b) =>
            (a['id']?.toString() ?? '').compareTo(b['id']?.toString() ?? ''),
      );
      // 相同结束时间只查一次整房间的连续空闲窗口，避免为每个座位重复检索。
      final windows = <int, Set<String>>{
        begin + minimum: candidates.map((s) => s['id'].toString()).toSet(),
      };
      var dirty = false;
      var pendingCount = 0;
      var lastEmit = DateTime.now();
      void flushProgress({bool force = false}) {
        if (!dirty) return;
        final elapsed = DateTime.now().difference(lastEmit);
        if (!force &&
            pendingCount < 10 &&
            elapsed < const Duration(milliseconds: 150)) {
          return;
        }
        results.sort(SeatOption.compare);
        onProgress(List.unmodifiable(results));
        dirty = false;
        pendingCount = 0;
        lastEmit = DateTime.now();
      }

      for (final seat in candidates) {
        _check();
        final id = seat['id'].toString();
        Json slots;
        try {
          slots = await _get('$_library/seats/$id/time-slots', {
            'date': date,
            'start_time': start,
          });
        } on ApiError catch (e) {
          if (e.code == 'SEAT_UNAVAILABLE') continue;
          rethrow;
        }
        if (!(slots['start_options'] as List? ?? const []).whereType<Map>().any(
          (o) => o['value'] == start,
        )) {
          continue;
        }
        final ends =
            (slots['end_options'] as List? ?? const [])
                .whereType<Map>()
                .map((o) => minutesOf(o['value']))
                .whereType<int>()
                .where((end) => end <= endLimit && end - begin >= minimum)
                .toSet()
                .toList()
              ..sort((a, b) => b.compareTo(a));
        for (final end in ends) {
          final available = windows[end] ??=
              (await _seats({...query, 'end_time': hmOf(end)}))
                  .where((seat) => _seatInRoom(seat, room))
                  .map((s) => s['id'].toString())
                  .toSet();
          if (!available.contains(id)) continue;
          results.add(
            SeatOption(
              id: id,
              name: seat['name'].toString().trim(),
              room: room,
              date: date,
              startMinutes: begin,
              endMinutes: end,
              priority: priority,
            ),
          );
          dirty = true;
          pendingCount++;
          flushProgress();
          break;
        }
      }
      flushProgress(force: true);
    }
    _check();
    return List.unmodifiable(results);
  }

  int _int(Object? value, int fallback) =>
      int.tryParse(value?.toString() ?? '') ?? fallback;
}
