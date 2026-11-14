// 手机直连学校。这里只实现学校协议，不启动代理，也不调用座约服务器。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as aes;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../util/time.dart';
import 'api_client.dart';
import 'models.dart';

const schoolOrigin = kDebugMode
    ? String.fromEnvironment(
        'ZUOYUE_SCHOOL',
        defaultValue: 'http://libseat.lnu.edu.cn',
      )
    : 'http://libseat.lnu.edu.cn';

Json schoolMap(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : <String, dynamic>{};
String schoolText(Object? v) => v?.toString() ?? '';
int schoolInt(Object? v, [int fallback = 0]) =>
    int.tryParse(schoolText(v)) ?? fallback;
List<Json> schoolList(Object? v) {
  if (v == null) return [];
  if (v is! List || v.any((e) => e is! Map)) throw schoolProtocol();
  return v.map(schoolMap).toList();
}

List<List<dynamic>> schoolRows(Object? value, int length) {
  if (value == null) return [];
  if (value is! List ||
      value.any((row) => row is! List || row.length < length)) {
    throw schoolProtocol();
  }
  return value.cast<List<dynamic>>();
}

ApiError schoolProtocol() =>
    ApiError('UPSTREAM_PROTOCOL_ERROR', '学校返回的内容与已知协议不符', status: 502);
bool _ok(Json j) =>
    j['status'] == true || const {'success', 'OK'}.contains(j['status']);

/// 与学校网页相同的 AES-128-CBC / PKCS7；不把密码写入本地存储。
String encryptSchoolField(String plain) => aes.Encrypter(
  aes.AES(aes.Key.fromUtf8('server_date_time'), mode: aes.AESMode.cbc),
).encrypt(plain, iv: aes.IV.fromUtf8('client_date_time')).base64;

String schoolSignature(String id, int millis, String method) =>
    Hmac(sha256, utf8.encode('leos3cr3t'))
        .convert(utf8.encode('seat::$id::$millis::${method.toUpperCase()}'))
        .toString();

class SchoolSession {
  SchoolSession(this.token, this.user);
  final String token;
  final Json user;
  String get id => schoolText(user['id']);
  String get username => schoolText(user['username']);
}

class SchoolClient {
  SchoolClient({
    String base = schoolOrigin,
    http.Client? client,
    this.interval = const Duration(milliseconds: 250),
    DateTime Function()? now,
  }) : base = _validateOrigin(base),
       _injected = client,
       _read = client ?? http.Client(),
       now = now ?? DateTime.now;

  static String _validateOrigin(String value) {
    final uri = Uri.parse(normalizeBase(value));
    final local =
        kDebugMode &&
        const {'127.0.0.1', 'localhost', '10.0.2.2', '::1'}.contains(uri.host);
    if (uri.host != 'libseat.lnu.edu.cn' && !local ||
        uri.path.isNotEmpty && uri.path != '/') {
      throw ApiError('INVALID_SCHOOL', '学校接口地址不正确');
    }
    return uri.toString().replaceAll(RegExp(r'/+$'), '');
  }

  final String base;
  final http.Client? _injected;
  final http.Client _read;
  final Duration interval;
  final DateTime Function() now;
  SchoolSession? session;
  int _generation = 0;
  bool _closed = false;
  Future<void> _queue = Future.value();
  DateTime? _lastSent;
  Catalog catalog = Catalog.fallback;

  void adopt(SchoolSession? next) {
    _generation++;
    session = next;
  }

  Future<void> _wait() {
    final next = _queue.then((_) async {
      final at = _lastSent;
      if (at != null) {
        final wait = interval - DateTime.now().difference(at);
        if (wait > Duration.zero) await Future<void>.delayed(wait);
      }
      _lastSent = DateTime.now();
    });
    _queue = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  Future<Json> request(
    String path, {
    String method = 'GET',
    Map<String, String>? query,
    Map<String, String>? form,
    bool signed = true,
    bool authenticated = true,
    bool mutation = false,
    bool fresh = false,
    SchoolSession? withSession,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    final generation = _generation;
    final s = withSession ?? (authenticated ? session : null);
    if (authenticated && s == null) {
      throw ApiError('UNAUTHENTICATED', '请先登录图书馆');
    }
    final deadline = DateTime.now().add(timeout);
    void current() {
      if (_closed || generation != _generation) {
        throw ApiError('SESSION_CHANGED', '登录状态已改变，请重新操作');
      }
    }

    try {
      await _wait().timeout(timeout);
    } on TimeoutException {
      throw ApiError.networkError('学校请求等待超时，请稍后重试');
    }
    current();
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      throw ApiError.networkError('学校请求等待超时，请稍后重试');
    }
    final q = <String, String>{...?query};
    if (s != null) q.putIfAbsent('token', () => s.token);
    q.removeWhere((k, v) => v.isEmpty);
    final uri = Uri.parse('$base$path')
        .replace(queryParameters: q.isEmpty ? null : q);
    if (uri.origin != Uri.parse(base).origin) throw schoolProtocol();
    final req = http.Request(method, uri)
      ..followRedirects = false
      ..persistentConnection = !mutation && !fresh;
    req.headers.addAll({
      'loginType': 'PC',
      'Accept': 'application/json, text/plain, */*',
      'Accept-Language': 'zh-CN,zh;q=0.9',
      'Referer': '$base/libseat/',
      'Origin': base,
      'User-Agent': 'Mozilla/5.0 (Linux; Android) AppleWebKit/537.36 Chrome/131.0.0.0 Mobile Safari/537.36',
      if (s != null) 'Authorization': s.token,
    });
    if (path == '/rest/auth') {
      req.headers['username'] = q['username'] ?? '';
      req.headers['password'] = q['password'] ?? '';
    }
    if (form != null) {
      req.bodyFields = form;
      req.headers['Content-Type'] =
          'application/x-www-form-urlencoded; charset=UTF-8';
    }
    if (signed) {
      final id = uuid(), date = now().millisecondsSinceEpoch;
      req.headers.addAll({
        'X-request-id': id,
        'X-request-date': '$date',
        'X-hmac-request-key': schoolSignature(id, date, method),
      });
    }
    // 学校动作虽然有 GET，也会写数据。使用新连接并禁止重定向，不自动重放。
    final own = _injected == null && (mutation || fresh);
    final client = own ? http.Client() : _read;
    try {
      final response = await (() async {
        final res = await client.send(req);
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in res.stream) {
          bytes.add(chunk);
          if (bytes.length > 4 * 1024 * 1024) throw schoolProtocol();
        }
        return (res.statusCode, bytes.takeBytes());
      })().timeout(remaining);
      current();
      final (status, bytes) = response;
      if (status == 401) {
        throw ApiError('SCHOOL_AUTH_FAILED', '学校登录已过期，请重新登录', status: 422);
      }
      if (status == 429) {
        throw ApiError('RATE_LIMITED', '学校请求已限流，请稍后重试', status: 429);
      }
      if (status < 200 || status >= 300) {
        throw ApiError.networkError('学校服务暂时不可用（HTTP $status）');
      }
      final j = schoolMap(jsonDecode(utf8.decode(bytes)));
      if (j.isEmpty) throw schoolProtocol();
      final code = schoolText(j['code']);
      if (code == '12') {
        throw ApiError('SCHOOL_AUTH_FAILED', '学校未接受账号密码或登录已过期', status: 422);
      }
      if (code == '20') {
        throw ApiError(
          'UPSTREAM_SIGNATURE_ERROR',
          '学校请求签名校验失败，请检查手机时间',
          status: 422,
        );
      }
      return j;
    } on ApiError catch (e) {
      if (mutation && (e.network || e.status >= 500)) {
        throw ApiError('RESULT_UNCERTAIN', '请求已发送，正在查询学校确认结果', status: 503);
      }
      rethrow;
    } catch (_) {
      current();
      if (mutation) {
        throw ApiError('RESULT_UNCERTAIN', '请求已发送，正在查询学校确认结果', status: 503);
      }
      throw ApiError.networkError('无法连接学校，请检查校园网连接后重试');
    } finally {
      if (own) client.close();
    }
  }

  Future<dynamic> data(
    String path, {
    String method = 'GET',
    Map<String, String>? query,
    Map<String, String>? form,
    bool signed = true,
    bool authenticated = true,
    bool mutation = false,
    bool fresh = false,
    SchoolSession? withSession,
  }) async {
    final j = await request(
      path,
      method: method,
      query: query,
      form: form,
      signed: signed,
      authenticated: authenticated,
      mutation: mutation,
      fresh: fresh,
      withSession: withSession,
    );
    if (!_ok(j)) throw rejection(j);
    return j['data'];
  }

  ApiError rejection(Json j) {
    final message = '${schoolText(j['message'])}${schoolText(j['msg'])}';
    final code = schoolText(j['code']);
    if (message.contains('验证码') || message.toLowerCase().contains('captcha')) {
      return ApiError('CAPTCHA_REJECTED', '学校未接受验证码', status: 422);
    }
    if (message.contains('未开放') || message.contains('未放开')) {
      return ApiError('BOOKING_NOT_OPEN', '该日期尚未开放预约', status: 422);
    }
    if (code == '1' || message.contains('被预约') || message.contains('已被占')) {
      return ApiError('SEAT_UNAVAILABLE', '该座位或时段已不可用', status: 422);
    }
    return ApiError('UPSTREAM_REJECTED', '学校拒绝了本次请求，请刷新预约状态后再试', status: 422);
  }

  Future<Json> loginCaptcha() => request(
    '/auth/createCaptcha',
    signed: false,
    authenticated: false,
    fresh: true,
  );
  Future<SchoolSession> login(
    String username,
    String password,
    String captcha,
    String answer,
  ) async {
    final j = schoolMap(
      await data(
        '/rest/auth',
        authenticated: false,
        fresh: true,
        query: {
          'username': '${encryptSchoolField(username)}_encrypt',
          'password': '${encryptSchoolField(password)}_encrypt',
          'captchaId': captcha,
          'answer': answer,
        },
      ),
    );
    final token = schoolText(j['token']);
    if (token.isEmpty) throw schoolProtocol();
    final provisional = SchoolSession(token, {});
    final user = schoolMap(
      await data('/rest/v2/user', withSession: provisional),
    );
    if (schoolText(user['id']).isEmpty ||
        schoolText(user['username']) != username) {
      throw schoolProtocol();
    }
    return SchoolSession(token, {
      'id': schoolText(user['id']),
      'username': schoolText(user['username']),
      'name': schoolText(user['name']),
    });
  }

  Future<Json> filters() async {
    final j = schoolMap(await data('/rest/v2/free/filters'));
    final out = <String, dynamic>{
      'dates': j['dates'] ?? [],
      'buildings': [
        for (final b in schoolRows(j['buildings'], 2))
          {'id': schoolText(b[0]), 'name': schoolText(b[1])},
      ],
      'rooms': [
        for (final r in schoolRows(j['rooms'], 4))
          {
            'id': schoolText(r[0]),
            'name': schoolText(r[1]),
            'building_id': schoolText(r[2]),
            'floor': schoolInt(r[3]),
          },
      ],
    };
    catalog = Catalog.from(out);
    return out;
  }

  Future<List<Json>> rooms(String building, String date) async => [
    for (final r in schoolList(
      await data(
        '/rest/v2/room/stats2/${Uri.encodeComponent(building)}/${Uri.encodeComponent(date)}',
      ),
    ))
      {
        'id': schoolText(r['roomId']),
        'name': schoolText(r['room']),
        'building_id': building,
        'floor': schoolInt(r['floor']),
        'max_duration_minutes': schoolInt(r['maxHour'], 6) * 60,
        'statistics': {
          for (final k in [
            'reserved',
            'inUse',
            'away',
            'totalSeats',
            'free',
            'disableSeat',
          ])
            if (r.containsKey(k)) k: schoolInt(r[k]),
        },
      },
  ];

  Future<List<Json>> search(
    String date,
    int begin,
    int end,
    String building,
    String room,
  ) async {
    final out = <String, Json>{};
    final seen = <String>{};
    for (var page = 1; page <= 100; page++) {
      final j = schoolMap(
        await data(
          '/rest/v2/searchSeats/$date/$begin/$end',
          query: {
            'batch': '300',
            'page': '$page',
            'buildingId': building,
            'roomId': room,
          },
        ),
      );
      final raw = j['seats'];
      final values = raw is Map
          ? raw.values.map(schoolMap).toList()
          : schoolList(raw);
      final before = seen.length;
      for (final seat in values) {
        final id = schoolText(seat['id']);
        if (id.isNotEmpty) seen.add(id);
        if (seat['type'] == 'seat' &&
            seat['enabled'] == true &&
            schoolText(seat['id']).isNotEmpty) {
          out[schoolText(seat['id'])] = seat;
        }
      }
      if (values.length < 300 || seen.length == before) {
        return out.values.toList();
      }
    }
    throw schoolProtocol();
  }

  Future<List<Json>> times(String seat, String date, [String? start]) async {
    final endpoint = start == null ? 'startTimesForSeat' : 'endTimesForSeat';
    final j = schoolMap(
      await data(
        '/rest/v2/$endpoint/${Uri.encodeComponent(seat)}/$date${start == null ? '' : '/${Uri.encodeComponent(start)}'}',
      ),
    );
    return schoolList(j[start == null ? 'startTimes' : 'endTimes']);
  }

  Future<Json> bookingCaptcha() async {
    final s = session!;
    final j = await request(
      '/cap/captcha/${Uri.encodeComponent(s.token)}',
      method: 'POST',
      query: {'username': s.username},
      form: {},
      fresh: true,
    );
    if (!_ok(j)) throw rejection(j);
    if (schoolText(j['token']).isEmpty ||
        schoolText(j['image']).isEmpty ||
        schoolText(j['wordImage']).isEmpty ||
        schoolInt(j['wordCheckCount']) < 1 ||
        schoolInt(j['wordCheckCount']) > 3) {
      throw schoolProtocol();
    }
    return j;
  }

  Future<void> checkCaptcha(String token, List<Json> clicks) async {
    final j = await request(
      '/cap/checkCaptcha',
      fresh: true,
      query: {
        'a': base64Encode(utf8.encode(jsonEncode(clicks))),
        'token': token,
        'userId': session!.id,
        'username': session!.username,
      },
    );
    if (!_ok(j)) throw ApiError('CAPTCHA_REJECTED', '学校未接受验证码', status: 422);
  }

  Future<void> book(Json actual, String authid) async {
    await data(
      '/rest/v2/freeBook',
      method: 'POST',
      mutation: true,
      form: {
        'startTime': schoolText(actual['start_value']),
        'endTime': schoolText(actual['end_value']),
        'seat': schoolText(actual['seat_id']),
        'date': schoolText(actual['booking_date']),
        'userId': session!.id,
        'username': session!.username,
        'authid': authid,
      },
    );
  }

  Future<void> action(String id, String action) async {
    final path = const {
      'check-in': 'checkIn',
      'return': 'checkIn',
      'leave': 'leave',
      'stop': 'stop',
      'cancel': 'cancel',
    }[action];
    if (path == null) throw ApiError('INVALID_ACTION', '不支持该预约动作');
    await data('/rest/v2/$path/${Uri.encodeComponent(id)}', mutation: true);
  }

  Future<List<Json>> reservations({bool history = false}) async {
    final raw = await data(
      history ? '/rest/v2/history/1/30' : '/rest/v2/user/reservations',
    );
    Object? values = raw;
    if (raw is Map) {
      values =
          raw['reservations'] ?? raw['records'] ?? raw['items'] ?? raw['list'];
      if (values == null && raw['id'] != null) values = [raw];
      if (values == null) throw schoolProtocol();
    }
    return schoolList(values).map(normalizeReservation).toList();
  }

  Json normalizeReservation(Json j) {
    String first(List<String> keys) => keys
        .map((k) => schoolText(j[k]))
        .firstWhere((s) => s.isNotEmpty, orElse: () => '');
    final id = first(['id', 'reservationId']);
    if (id.isEmpty) throw schoolProtocol();
    final status = switch (first(['status', 'state', 'stat']).toUpperCase()) {
      'RESERVE' || 'RESERVED' => 'reserved',
      'IN_USE' || 'CHECK_IN' || 'CHECKIN' || 'INUSE' => 'in_use',
      'AWAY' => 'away',
      'END' || 'STOP' || 'COMPLETE' || 'COMPLETED' || 'DONE' => 'completed',
      'CANCEL' || 'CANCELLED' || 'CANCELED' || '已取消' || '取消' => 'cancelled',
      'MISS' || 'MISSED' => 'missed',
      _ => 'unknown',
    };
    final location = first(['location', 'loc']);
    final prefix = RegExp(r'^(.*?图书馆)(?:[0-9]+层)?(.*)$').firstMatch(location);
    final buildingName = first(['buildingName', 'building']).isNotEmpty
        ? first(['buildingName', 'building'])
        : prefix?[1] ?? '';
    final detail = (prefix?[2] ?? '').trim();
    final separated = RegExp(r'^(.*?)[，,]\s*座位号\s*(.+)$').firstMatch(detail);
    var locationRoom = (separated?[1] ?? '').trim();
    var locationSeat = (separated?[2] ?? '').trim();
    if (separated == null) {
      // 历史位置为“房间117号”；先匹配目录，避免把“70464号”当作座位 70464。
      final rooms =
          catalog.rooms
              .where(
                (r) =>
                    r.name.isNotEmpty &&
                    detail.startsWith(r.name) &&
                    catalog.buildingName(r.buildingId) == buildingName,
              )
              .toList()
            ..sort((a, b) => b.name.length.compareTo(a.name.length));
      for (final r in rooms) {
        final seat = RegExp(r'^\s*([0-9]+)号$')
            .firstMatch(detail.substring(r.name.length));
        if (seat != null) {
          locationRoom = r.name;
          locationSeat = seat[1]!;
          break;
        }
      }
      if (locationRoom.isEmpty) {
        final compact = RegExp(r'^(.*[^0-9])([0-9]+)号$').firstMatch(detail);
        locationRoom = (compact?[1] ?? '').trim();
        locationSeat = compact?[2] ?? '';
      }
    }
    final roomName = first(['roomName', 'room']).isNotEmpty
        ? first(['roomName', 'room'])
        : locationRoom;
    final room = catalog.rooms
        .where(
          (r) =>
              r.name == roomName &&
              (buildingName.isEmpty ||
                  catalog.buildingName(r.buildingId) == buildingName),
        )
        .firstOrNull;
    final date = first(['onDate', 'date', 'bookingDate']);
    // 历史接口会返回 2026-11-7；统一后才能正确显示“今天”和按日期检索。
    final day = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})(?:$|[T ])')
        .firstMatch(date);
    final bookingDate = day == null
        ? (date.length > 10 ? date.substring(0, 10) : date)
        : '${day[1]}-${day[2]!.padLeft(2, '0')}-${day[3]!.padLeft(2, '0')}';
    String time(String value) {
      final n = int.tryParse(value);
      if (n != null && n >= 0 && n <= 1440) return hmOf(n);
      if (RegExp(r'^\d{2}:\d{2}$').hasMatch(value)) return value;
      final t = DateTime.tryParse(value)?.toUtc().add(const Duration(hours: 8));
      return t == null
          ? ''
          : '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    }

    return {
      'id': 'school_$id',
      'upstream_reservation_id': id,
      'booking_date': bookingDate,
      'building_id': first(['buildingId']).isNotEmpty
          ? first(['buildingId'])
          : room?.buildingId ?? '',
      'building_name': buildingName,
      'room_id': first(['roomId']).isNotEmpty
          ? first(['roomId'])
          : room?.id ?? '',
      'room_name': roomName,
      'seat_id': first(['seatId', 'seat']),
      'seat_name': first(['seatName']).isNotEmpty
          ? first(['seatName'])
          : locationSeat,
      'location': location,
      'start_time': time(first(['begin', 'startTime', 'start'])),
      'end_time': time(first(['end', 'endTime'])),
      'status': status,
      'allowed_actions': switch (status) {
        'reserved' => ['check-in', 'cancel'],
        'in_use' => ['leave', 'stop'],
        'away' => ['return', 'stop'],
        _ => <String>[],
      },
      'check_in_deadline': j['checkInDeadline'],
      'return_deadline': j['returnDeadline'],
      'sync_state': 'synced',
    };
  }

  void dispose() {
    _closed = true;
    _generation++;
    _read.close();
  }
}

/// PNG/JPEG（含学校的 image/jpg）真实尺寸，点选使用原图坐标。
(int, int) schoolImageSize(String dataUrl) {
  try {
    final b = base64Decode(dataUrl.substring(dataUrl.indexOf(',') + 1));
    if (b.length >= 24 && b[0] == 137 && b[1] == 80) {
      final d = ByteData.sublistView(b);
      return (d.getUint32(16), d.getUint32(20));
    }
    if (b.length >= 4 && b[0] == 255 && b[1] == 216) {
      var i = 2;
      while (i + 8 < b.length) {
        if (b[i++] != 255) continue;
        final marker = b[i++];
        if (marker == 255 || marker == 216 || marker == 217) continue;
        final n = b[i] * 256 + b[i + 1];
        if (const {
          192,
          193,
          194,
          195,
          197,
          198,
          199,
          201,
          202,
          203,
          205,
          206,
          207,
        }.contains(marker)) {
          return (b[i + 5] * 256 + b[i + 6], b[i + 3] * 256 + b[i + 4]);
        }
        if (n < 2) break;
        i += n;
      }
    }
  } catch (_) {}
  throw schoolProtocol();
}
