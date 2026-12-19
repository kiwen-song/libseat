// 服务端资源模型（backend-go /api/v1）。解析宽松：缺失字段取默认值，未知字段忽略。
import '../util/time.dart';

typedef Json = Map<String, dynamic>;

String _s(Object? v) => v == null ? '' : v.toString();
int _i(Object? v, [int d = 0]) =>
    v is num ? v.toInt() : int.tryParse(_s(v)) ?? d;
bool _b(Object? v) => v == true || v == 'true';
DateTime? _t(Object? v) =>
    v == null ? null : DateTime.tryParse(v.toString())?.toUtc();
List<String> _ls(Object? v) => v is List ? v.map(_s).toList() : <String>[];
Json _m(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : <String, dynamic>{};
List<Json> _lm(Object? v) => v is List
    ? v.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList()
    : <Json>[];

class ApiErrorInfo {
  ApiErrorInfo(
    this.code,
    this.message, {
    this.retryable = false,
    this.details = const {},
  });
  final String code, message;
  final bool retryable;
  final Json details;
  static ApiErrorInfo? from(Object? v) {
    if (v is! Map) return null;
    final m = v.cast<String, dynamic>();
    return ApiErrorInfo(
      _s(m['code']),
      _s(m['message']),
      retryable: _b(m['retryable']),
      details: _m(m['details']),
    );
  }
}

class User {
  User({required this.id, required this.displayName, required this.revision});
  final String id, displayName;
  final int revision;
  factory User.from(Json j) => User(
    id: _s(j['id']),
    displayName: _s(j['display_name']),
    revision: _i(j['revision'], 1),
  );
  Json toJson() => {
    'id': id,
    'display_name': displayName,
    'revision': revision,
  };
}

class ProviderAccount {
  ProviderAccount({
    required this.id,
    required this.usernameMasked,
    required this.sessionStatus,
    required this.credentialsStored,
    required this.autoLoginAvailable,
    required this.revision,
  });
  final String id, usernameMasked, sessionStatus;
  final bool credentialsStored, autoLoginAvailable;
  final int revision;
  factory ProviderAccount.from(Json j) => ProviderAccount(
    id: _s(j['id']),
    usernameMasked: _s(j['school_username_masked']),
    sessionStatus: _s(j['session_status']),
    credentialsStored: _b(j['credentials_stored']),
    autoLoginAvailable: _b(j['auto_login_available']),
    revision: _i(j['revision'], 1),
  );
  Json toJson() => {
    'id': id,
    'school_username_masked': usernameMasked,
    'session_status': sessionStatus,
    'credentials_stored': credentialsStored,
    'auto_login_available': autoLoginAvailable,
    'revision': revision,
  };
}

class Capabilities {
  Capabilities({
    required this.modes,
    required this.minMinutes,
    required this.maxMinutes,
    required this.maxTargets,
    required this.maxWindowSeconds,
  });
  final List<String> modes;
  final int minMinutes, maxMinutes, maxTargets, maxWindowSeconds;
  bool get auto => modes.contains('auto');
  factory Capabilities.from(Json j) {
    final l = _m(j['limits']);
    return Capabilities(
      modes: _ls(j['verification_modes']),
      minMinutes: _i(l['min_duration_minutes'], 60),
      maxMinutes: _i(l['max_duration_minutes'], 360),
      maxTargets: _i(l['max_targets'], 20),
      maxWindowSeconds: _i(l['max_task_window_seconds'], 600),
    );
  }
}

class Target {
  Target({
    required this.buildingId,
    required this.roomId,
    List<String>? seatNames,
  }) : seatNames = seatNames ?? [];
  final String buildingId, roomId;
  List<String> seatNames;
  factory Target.from(Json j) => Target(
    buildingId: _s(j['building_id']),
    roomId: _s(j['room_id']),
    seatNames: _ls(j['seat_names']),
  );
  Json toJson() => {
    'building_id': buildingId,
    'room_id': roomId,
    'seat_names': seatNames,
  };
  Target copy() =>
      Target(buildingId: buildingId, roomId: roomId, seatNames: [...seatNames]);
}

class Fallback {
  Fallback({
    this.allowShorter = false,
    this.minMinutes = 60,
    this.allowLater = false,
  });
  bool allowShorter, allowLater;
  int minMinutes;
  factory Fallback.from(Json j) => Fallback(
    allowShorter: _b(j['allow_shorter']),
    minMinutes: _i(j['min_duration_minutes'], 60) == 0
        ? 60
        : _i(j['min_duration_minutes'], 60),
    allowLater: _b(j['allow_later_start']),
  );
  Json toJson(int duration) => {
    'allow_shorter': allowShorter,
    'min_duration_minutes': minMinutes.clamp(60, duration),
    'allow_later_start': allowLater,
  };
  Fallback copy() => Fallback(
    allowShorter: allowShorter,
    minMinutes: minMinutes,
    allowLater: allowLater,
  );
}

/// 预约安排（模板）：开始方式、时长、房间顺序、缩短/顺延授权。
/// 日期方式（今天 / 明天 / 自动）只存在于 App 本地。
class Arrangement {
  Arrangement({
    required this.startMode,
    required this.fixedStart,
    required int hours,
    int? durationMinutes,
    required this.targets,
    required this.fallback,
    this.dateMode = 'today',
  }) : _hours = durationMinutes == null
           ? hours
           : (durationMinutes / 60).ceil().clamp(1, 6),
       _durationMinutes = durationMinutes?.clamp(60, 360);
  String startMode; // now | fixed
  String fixedStart; // HH:MM
  int _hours;
  int? _durationMinutes;
  int get hours => _hours;
  set hours(int value) {
    _hours = value;
    _durationMinutes = null;
  }

  /// 自己选座保留学校给出的分钟时长；普通时长控件仍按整小时调整。
  int get durationMinutes => _durationMinutes ?? hours * 60;
  set durationMinutes(int value) {
    _durationMinutes = value;
    _hours = (value / 60).ceil().clamp(1, 6);
  }

  String get durationLabel => fmtMinutes(durationMinutes);
  List<Target> targets;
  Fallback fallback;
  String dateMode; // today | tomorrow | auto | YYYY-MM-DD

  factory Arrangement.defaults() => Arrangement(
    startMode: 'now',
    fixedStart: '08:00',
    hours: 3,
    targets: [
      Target(buildingId: '2', roomId: '29'),
      Target(buildingId: '2', roomId: '30'),
    ],
    fallback: Fallback(allowShorter: true),
  );

  /// 从服务端 Preferences.providers.lnu 读取。
  factory Arrangement.fromTemplate(
    Json j, {
    String dateMode = 'today',
    String? fixedStart,
  }) {
    final start = _s(j['start_time']);
    return Arrangement(
      startMode: _s(j['start_mode']) == 'fixed' ? 'fixed' : 'now',
      fixedStart: start.isNotEmpty ? hm(start) : (fixedStart ?? '08:00'),
      hours: (_i(j['duration_minutes'], 180) / 60).ceil().clamp(1, 6),
      durationMinutes: _i(j['duration_minutes'], 180).clamp(60, 360),
      targets: _lm(j['targets']).map(Target.from).toList(),
      fallback: Fallback.from(_m(j['fallback'])),
      dateMode: dateMode,
    );
  }

  Json toTemplate() => {
    'start_mode': startMode,
    if (startMode == 'fixed') 'start_time': fixedStart,
    'duration_minutes': durationMinutes,
    'targets': targets.map((t) => t.toJson()).toList(),
    'fallback': fallback.toJson(durationMinutes),
  };

  /// 定时任务模板必须为固定开始时间。
  Json toFixedTemplate(String start) => {
    ...toTemplate(),
    'start_mode': 'fixed',
    'start_time': start,
  };

  Arrangement copy() => Arrangement(
    startMode: startMode,
    fixedStart: fixedStart,
    hours: hours,
    durationMinutes: durationMinutes,
    targets: targets.map((t) => t.copy()).toList(),
    fallback: fallback.copy(),
    dateMode: dateMode,
  );

  Json toJson() => {
    ...toTemplate(),
    'start_time': fixedStart,
    'date_mode': dateMode,
  };
  factory Arrangement.fromJson(Json j) => Arrangement.fromTemplate(
    j,
    dateMode: _s(j['date_mode']).isEmpty ? 'today' : _s(j['date_mode']),
    fixedStart: hm(j['start_time']),
  );
}

class Preferences {
  Preferences({required this.revision, required this.lnu});
  final int revision;
  final Json lnu;
  factory Preferences.from(Json j) => Preferences(
    revision: _i(j['revision'], 1),
    lnu: _m(_m(j['providers'])['lnu']),
  );
}

class Building {
  Building(this.id, this.name);
  final String id, name;
  factory Building.from(Json j) => Building(_s(j['id']), _s(j['name']));
  Json toJson() => {'id': id, 'name': name};
}

class Room {
  Room({
    required this.id,
    required this.name,
    required this.buildingId,
    required this.floor,
    this.stats = const {},
    this.maxMinutes = 360,
  });
  final String id, name, buildingId;
  final int floor;
  final int maxMinutes;
  final Map<String, int> stats;
  int? get free => stats['free'];
  int? get total => stats['totalSeats'];
  factory Room.from(Json j) => Room(
    id: _s(j['id']),
    name: _s(j['name']),
    buildingId: _s(j['building_id']),
    floor: _i(j['floor']),
    maxMinutes: _i(j['max_duration_minutes'], 360),
    stats: _m(j['statistics']).map((k, v) => MapEntry(k, _i(v))),
  );
  Json toJson() => {
    'id': id,
    'name': name,
    'building_id': buildingId,
    'floor': floor,
    'max_duration_minutes': maxMinutes,
  };
}

/// 楼馆与房间目录（来自 library/filters，离线时用本地缓存）。
class Catalog {
  Catalog({
    required this.buildings,
    required this.rooms,
    this.dates = const [],
  });
  final List<Building> buildings;
  final List<Room> rooms;
  final List<String> dates;

  Room? room(String id) {
    for (final r in rooms) {
      if (r.id == id) return r;
    }
    return null;
  }

  String buildingName(String id) {
    for (final b in buildings) {
      if (b.id == id) return b.name;
    }
    return '';
  }

  factory Catalog.from(Json j) => Catalog(
    buildings: _lm(j['buildings']).map(Building.from).toList(),
    rooms: _lm(j['rooms']).map(Room.from).toList(),
    dates: _ls(j['dates']),
  );
  Json toJson() => {
    'buildings': buildings.map((b) => b.toJson()).toList(),
    'rooms': rooms.map((r) => r.toJson()).toList(),
  };

  /// 辽宁大学图书馆已知楼馆与房间（首次安装、尚未登录时用于显示名称）。
  static final fallback = Catalog(
    buildings: [Building('2', '崇山校区图书馆'), Building('1', '蒲河校区图书馆')],
    rooms: [
      for (final r in const [
        ['29', '三楼理科书库', '2', 3],
        ['30', '三楼智慧研修空间', '2', 3],
        ['11', '二楼书库南', '2', 2],
        ['12', '二楼书库北', '2', 2],
        ['24', '四楼南自习室', '2', 4],
        ['25', '四楼北自习室', '2', 4],
        ['32', '二楼背诵长廊', '2', 2],
        ['34', '智慧空间', '1', 3],
        ['17', '三楼走廊', '1', 3],
        ['18', '四楼走廊', '1', 4],
        ['26', '4楼阅览室', '1', 4],
        ['19', '五楼走廊', '1', 5],
        ['27', '5楼阅览室', '1', 5],
        ['20', '六楼走廊', '1', 6],
        ['28', '6楼阅览室', '1', 6],
        ['21', '七楼走廊', '1', 7],
        ['3', '704', '1', 7],
        ['4', '706', '1', 7],
        ['2', '708', '1', 7],
      ])
        Room(
          id: r[0] as String,
          name: r[1] as String,
          buildingId: r[2] as String,
          floor: r[3] as int,
        ),
    ],
  );
}

class Reservation {
  Reservation({
    required this.id,
    required this.date,
    required this.buildingId,
    required this.buildingName,
    required this.roomId,
    required this.roomName,
    required this.seatName,
    required this.location,
    required this.start,
    required this.end,
    required this.status,
    required this.allowed,
    this.checkInDeadline,
    this.returnDeadline,
    this.syncState = 'synced',
    this.upstreamId = '',
  });
  final String id,
      date,
      buildingId,
      buildingName,
      roomId,
      roomName,
      seatName,
      location,
      start,
      end,
      status;
  final List<String> allowed;
  final DateTime? checkInDeadline, returnDeadline;
  final String syncState, upstreamId;

  bool get active =>
      const {'reserved', 'in_use', 'away', 'unknown'}.contains(status);
  bool get ended => const {'completed', 'cancelled', 'missed'}.contains(status);

  factory Reservation.from(Json j) => Reservation(
    id: _s(j['id']),
    date: _s(j['booking_date']),
    buildingId: _s(j['building_id']),
    buildingName: _s(j['building_name']),
    roomId: _s(j['room_id']),
    roomName: _s(j['room_name']),
    seatName: _s(j['seat_name']),
    location: _s(j['location']),
    start: _s(j['start_time']),
    end: _s(j['end_time']),
    status: _s(j['status']).isEmpty ? 'unknown' : _s(j['status']),
    allowed: _ls(j['allowed_actions']),
    checkInDeadline: _t(j['check_in_deadline']),
    returnDeadline: _t(j['return_deadline']),
    syncState: _s(j['sync_state']),
    upstreamId: _s(j['upstream_reservation_id']),
  );

  Json toJson() => {
    'id': id,
    'booking_date': date,
    'building_id': buildingId,
    'building_name': buildingName,
    'room_id': roomId,
    'room_name': roomName,
    'seat_name': seatName,
    'location': location,
    'start_time': start,
    'end_time': end,
    'status': status,
    'allowed_actions': allowed,
    'check_in_deadline': checkInDeadline?.toIso8601String(),
    'return_deadline': returnDeadline?.toIso8601String(),
    'sync_state': syncState,
    'upstream_reservation_id': upstreamId,
  };

  Reservation withStatus(String s) => Reservation(
    id: id,
    date: date,
    buildingId: buildingId,
    buildingName: buildingName,
    roomId: roomId,
    roomName: roomName,
    seatName: seatName,
    location: location,
    start: start,
    end: end,
    status: s,
    allowed: const [],
  );
}

/// 检索到的实际座位与时段。
class Actual {
  Actual(this.j);
  final Json j;
  String get date => _s(j['booking_date']);
  String get buildingId => _s(j['building_id']);
  String get buildingName => _s(j['building_name']);
  String get roomId => _s(j['room_id']);
  String get roomName => _s(j['room_name']);
  int get floor => _i(j['floor']);
  String get seatName => _s(j['seat_name']);
  String get start => _s(j['start_time']);
  String get end => _s(j['end_time']);
  int get startMinutes => _i(j['start_minutes']);
  int get endMinutes => _i(j['end_minutes']);
}

class Adjustment {
  Adjustment(this.reason, this.from, this.to);
  final String reason, from, to;
}

class Plan {
  Plan(this.j);
  final Json j;
  String get id => _s(j['id']);
  int get revision => _i(j['revision'], 1);
  Actual get actual => Actual(_m(j['actual']));
  Json get arrangement => _m(j['arrangement_snapshot']);
  List<Adjustment> get adjustments =>
      _lm(j['adjustments'])
          .map((a) => Adjustment(_s(a['reason']), _s(a['from']), _s(a['to'])))
          .toList();
  DateTime? get expiresAt => _t(j['expires_at']);
}

class BookingAttempt {
  BookingAttempt(this.j);
  final Json j;
  String get id => _s(j['id']);
  String get status => _s(j['status']);
  String get mode => _s(j['verification_mode']);
  String? get reservationId =>
      j['reservation_id'] == null ? null : _s(j['reservation_id']);
  String? get challengeId =>
      j['challenge_id'] == null ? null : _s(j['challenge_id']);
  ApiErrorInfo? get lastError => ApiErrorInfo.from(j['last_error']);
  Plan get plan => Plan(_m(j['plan_snapshot']));
  int get refreshes => _i(j['captcha_refreshes']);
  bool get terminal =>
      const {'succeeded', 'failed', 'cancelled', 'expired'}.contains(status);
}

class Challenge {
  Challenge(this.j);
  final Json j;
  String get id => _s(j['id']);
  int get version => _i(j['version'], 1);
  String get image => _s(j['image']);
  String get hint => _s(j['hint_image']);
  int get width => _i(j['image_width'], 330);
  int get height => _i(j['image_height'], 160);
  int get count => _i(j['required_count'], 1);
  DateTime? get expiresAt => _t(j['expires_at']);
  DateTime? get serverTime => _t(j['server_time']);
  String get ticket => _s(j['challenge_ticket']);
}

class ReservationOperation {
  ReservationOperation(this.j);
  final Json j;
  String get id => _s(j['id']);
  String get action => _s(j['action']);
  String get status => _s(j['status']);
  String get result => _s(j['result']);
  ApiErrorInfo? get lastError => ApiErrorInfo.from(j['last_error']);
  bool get terminal => status == 'succeeded' || status == 'failed';
}

class Task {
  Task(this.j);
  final Json j;
  String get id => _s(j['id']);
  String get status => _s(j['status']);
  DateTime? get runAt => _t(j['run_at']);
  DateTime? get deadlineAt => _t(j['deadline_at']);
  Json get arrangement => _m(j['arrangement_snapshot']);
  String get bookingDate => _s(arrangement['booking_date']);
  String get startTime => _s(arrangement['start_time']);
  int get duration => _i(arrangement['duration_minutes'], 60);
  ApiErrorInfo? get lastError => ApiErrorInfo.from(j['last_error']);
  String? get reservationId =>
      j['reservation_id'] == null ? null : _s(j['reservation_id']);
  String? get scheduleId =>
      j['schedule_id'] == null ? null : _s(j['schedule_id']);
  bool get cancelRequested => _b(j['cancel_requested']);
  String get resultMessage => _s(j['result_message']);
  bool get terminal =>
      const {'succeeded', 'failed', 'cancelled', 'expired'}.contains(status);
}

class Schedule {
  Schedule(this.j);
  final Json j;
  String get id => _s(j['id']);
  int get revision => _i(j['revision'], 1);
  bool get enabled => _b(j['enabled']);
  bool get deleted => _b(j['deleted']);
  List<int> get weekdays => (j['weekdays'] is List)
      ? (j['weekdays'] as List).map((e) => _i(e)).toList()
      : <int>[];
  List<String> get times => _ls(j['times']);
  String get timingMode => _s(j['timing_mode']);
  bool get schoolOpening => timingMode == 'school_opening';
  int get offset => _i(j['booking_date_offset_days']);
  Json get arrangement => _m(j['arrangement']);
  String get startTime => hm(arrangement['start_time']);
  int get duration => _i(arrangement['duration_minutes'], 180);
  String get endTime {
    final start = minutesOf(startTime);
    if (start == null) return '—';
    final end = start + duration;
    return '${(end ~/ 60).toString().padLeft(2, '0')}:${(end % 60).toString().padLeft(2, '0')}';
  }

  DateTime? get nextRunAt => _t(j['next_run_at']);
  int get windowSeconds => _i(j['window_seconds'], 300);
}

class AppEvent {
  AppEvent(this.j);
  final Json j;
  String get id => _s(j['event_id']);
  String get type => _s(j['type']);
  DateTime? get at => _t(j['occurred_at']);
  Json get data => _m(j['data']);
  String? get taskId => j['task_id'] == null ? null : _s(j['task_id']);
}

class Overview {
  Overview({
    required this.date,
    required this.current,
    required this.future,
    required this.prefs,
    required this.dates,
    required this.tasks,
    required this.events,
    this.j = const {},
  });
  final String date;
  final List<Reservation> current, future;
  final Preferences prefs;
  final List<String> dates;
  final List<Task> tasks;
  final List<AppEvent> events;
  final Json j;

  List<Reservation> get all => [...current, ...future];

  factory Overview.from(Json j) => Overview(
    date: _s(j['date']).isEmpty ? todayStr() : _s(j['date']),
    current: _lm(j['current_reservations']).map(Reservation.from).toList(),
    future: _lm(j['future_reservations']).map(Reservation.from).toList(),
    prefs: Preferences.from(_m(j['default_preferences'])),
    dates: _ls(j['available_dates']),
    tasks: _lm(j['tasks']).map(Task.new).toList(),
    events: _lm(j['recent_events']).map(AppEvent.new).toList(),
    j: j,
  );
}

class Page<T> {
  Page(this.items, this.next);
  final List<T> items;
  final String? next;
  static Page<T> from<T>(Json j, T Function(Json) f) => Page(
    _lm(j['items']).map(f).toList(),
    j['next_cursor'] == null ? null : _s(j['next_cursor']),
  );
}

/// 座位图格子。
/// 从指定开始时间起，已核对学校合法时间项的连续可预约座位。
class SeatOption {
  const SeatOption({
    required this.id,
    required this.name,
    required this.room,
    required this.date,
    required this.startMinutes,
    required this.endMinutes,
    required this.priority,
  });

  final String id, name, date;
  final Room room;
  final int startMinutes, endMinutes, priority;
  String get start => hmOf(startMinutes);
  String get end => hmOf(endMinutes);
  int get durationMinutes => endMinutes - startMinutes;
  String get durationLabel => fmtMinutes(durationMinutes);

  static int compare(SeatOption a, SeatOption b) {
    var order = b.durationMinutes.compareTo(a.durationMinutes);
    if (order != 0) return order;
    order = a.priority.compareTo(b.priority);
    if (order != 0) return order;
    final x = int.tryParse(a.name.replaceAll(RegExp(r'\D'), ''));
    final y = int.tryParse(b.name.replaceAll(RegExp(r'\D'), ''));
    order = x != null && y != null ? x.compareTo(y) : a.name.compareTo(b.name);
    return order != 0 ? order : a.id.compareTo(b.id);
  }
}

class SeatCell {
  SeatCell({required this.type, required this.name, required this.free});
  final String type, name;
  final bool free;
}

class SeatLayout {
  SeatLayout({
    required this.rows,
    required this.cols,
    required this.cells,
    required this.name,
  });
  final int rows, cols;
  final Map<int, SeatCell> cells;
  final String name;

  factory SeatLayout.from(Json j) {
    final cells = <int, SeatCell>{};
    _m(j['layout']).forEach((k, v) {
      final c = _m(v);
      final type = _s(c['type']);
      final status = _s(c['status']);
      final enabled = c['enabled'];
      cells[int.tryParse(k) ?? -1] = SeatCell(
        type: type,
        name: _s(c['name']),
        free:
            type == 'seat' &&
            enabled != false &&
            (status.isEmpty || status == 'FREE'),
      );
    });
    return SeatLayout(
      rows: _i(j['rows'], 10).clamp(1, 100),
      cols: _i(j['cols'], 10).clamp(1, 100),
      cells: cells,
      name: _s(j['name']),
    );
  }
}
