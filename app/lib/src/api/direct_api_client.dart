// 将手机本地操作适配为 App 现有资源模型。路径仅用于分发方法，不发 HTTP 到本地/座约服务。
import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../util/time.dart';
import 'api_client.dart';
import 'direct_planner.dart';
import 'models.dart';
import 'school_client.dart';

class DirectApiClient extends ApiClient {
  DirectApiClient({
    SchoolClient? school,
    TokenVault? vault,
    CredentialVault? credentials,
  }) : school = school ?? SchoolClient(),
       credentials = credentials ?? CredentialVault(),
       super(vault ?? TokenVault(namespace: 'zuoyue.school'));

  final SchoolClient school;

  /// 学校接受过的学号和密码，只在本机安全存储。登录过期后只需输入验证码。
  final CredentialVault credentials;
  String? _savedUser, _savedPassword;
  SharedPreferences? _sp;
  Json _plans = {}, _attempts = {}, _operations = {};
  Json _prefs = {'revision': 1, 'providers': <String, dynamic>{}};
  List<Json> _log = [];
  final Map<String, Json> _challenges = {};
  final Map<String, Json> _loginChallenges = {};
  Future<void> _writing = Future.value(), _mutating = Future.value();
  int _generation = 0;
  bool _closed = false;
  ApiError? _journalError;

  @override
  bool get hasSession => school.session != null;

  /// 本机保存了这个学号被学校接受过的密码。
  bool hasSavedPassword(String username) =>
      username.isNotEmpty && _savedPassword != null && _savedUser == username;
  String get savedUsername => _savedPassword == null ? '' : _savedUser ?? '';
  String get accountId => 'direct_lnu_${school.session?.id ?? ''}';
  List<Json> get pendingOperations => _operations.values
      .map(schoolMap)
      .where((op) => !const {'succeeded', 'failed'}.contains(op['status']))
      .map((op) => Map<String, dynamic>.from(op))
      .toList();
  Json get _account => {
    'id': accountId,
    'school_username_masked': school.session?.username ?? '',
    'session_status': 'active',
    'credentials_stored': hasSavedPassword(school.session?.username ?? ''),
    // 学校登录仍需人工识别验证码，手机上没有无验证码的自动恢复。
    'auto_login_available': false,
    'revision': 1,
  };
  Json get _user => {
    'id': 'direct_user_${school.session?.id ?? ''}',
    'display_name': school.session?.user['name'] ?? '',
    'revision': 1,
  };

  @override
  Future<void> restore() async {
    _sp = await SharedPreferences.getInstance();
    final generation = ++_generation;
    final (token, user, _) = await vault.load();
    final saved = await credentials.load();
    if (_closed || generation != _generation) return;
    _savedUser = saved?.username;
    _savedPassword = saved?.password;
    if (token != null && user != null) {
      try {
        final j = schoolMap(jsonDecode(user));
        if (schoolText(j['id']).isNotEmpty &&
            schoolText(j['username']).isNotEmpty) {
          school.adopt(SchoolSession(token, j));
        }
      } catch (_) {}
    }
    _loadJournal();
  }

  void _loadJournal() {
    _journalError = null;
    _plans = {};
    _attempts = {};
    _operations = {};
    _challenges.clear();
    _log = [];
    _prefs = {'revision': 1, 'providers': <String, dynamic>{}};
    if (!hasSession) return;
    try {
      final decoded = jsonDecode(
        _sp?.getString('direct.journal.$accountId') ?? '{}',
      );
      if (decoded is! Map) throw const FormatException();
      final j = schoolMap(decoded);
      _plans = schoolMap(j['plans']);
      _attempts = schoolMap(j['attempts']);
      _operations = schoolMap(j['operations']);
      if (j['prefs'] is Map) _prefs = schoolMap(j['prefs']);
      _log = schoolList(j['events']);
      for (final raw in [..._attempts.values, ..._operations.values]) {
        final v = schoolMap(raw);
        if (v['status'] == 'submitting') v['status'] = 'reconciling';
      }
    } catch (_) {
      // 损坏的提交日志不能被当作“从未发送”；停止预约直到重新恢复该账号数据。
      _journalError = ApiError('LOCAL_STORAGE', '本地预约记录无法读取，请保留数据并检查手机存储');
    }
  }

  Future<void> _save() {
    final key = 'direct.journal.$accountId';
    final json = jsonEncode({
      'plans': _plans,
      'attempts': _attempts,
      'operations': _operations,
      'prefs': _prefs,
      'events': _log,
    });
    final next = _writing.then((_) async {
      final sp = _sp ??= await SharedPreferences.getInstance();
      if (!await sp.setString(key, json)) {
        throw ApiError('LOCAL_STORAGE', '无法保存预约记录，请检查手机存储');
      }
    });
    _writing = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  @override
  Future<void> adoptTokens(Json data) async {
    final generation = ++_generation;
    final token = schoolText(data['school_token']),
        user = schoolMap(data['school_user']);
    if (token.isEmpty || schoolText(user['id']).isEmpty) throw schoolProtocol();
    await vault.save(
      token,
      jsonEncode(user),
      DateTime.now().toUtc().add(const Duration(days: 30)),
    );
    if (_closed || generation != _generation) {
      throw ApiError('SESSION_CHANGED', '登录状态已改变');
    }
    school.adopt(SchoolSession(token, user));
    _sp ??= await SharedPreferences.getInstance();
    _loadJournal();
    onTokens?.call({'user': _user, 'provider_account': _account});
  }

  @override
  Future<void> clearSession() async {
    _generation++;
    school.adopt(null);
    _challenges.clear();
    _loginChallenges.clear();
    await vault.clear();
  }

  @override
  Future<dynamic> send(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    String? idem,
    int? ifMatch,
    bool auth = true,
    Duration? timeout,
    Map<String, String>? headers,
  }) async {
    if (_closed) throw ApiError('SESSION_CHANGED', '客户端已关闭');
    if (path == '/capabilities') {
      return {
        'verification_modes': ['manual'],
        'limits': {
          'min_duration_minutes': 60,
          'max_duration_minutes': 360,
          'max_targets': 20,
        },
      };
    }
    final generation = _generation;
    final payload = schoolMap(body);
    Future<dynamic> dispatch() async {
      if (_closed || generation != _generation) {
        throw ApiError('SESSION_CHANGED', '登录状态已改变，请重新操作');
      }
      if (auth && !hasSession) throw ApiError('UNAUTHENTICATED', '请先登录图书馆');
      if (auth && _journalError != null) throw _journalError!;
      final result = await _dispatch(
        method,
        path,
        payload,
        query ?? {},
        idem,
        ifMatch,
      );
      if (_closed || generation != _generation) {
        throw ApiError('SESSION_CHANGED', '登录状态已改变，请重新操作');
      }
      return result;
    }

    // 点选、换图和写操作串行执行，防止学校验证码和提交状态互相覆盖。
    if (method != 'GET' || path.endsWith('/challenge')) {
      final next = _mutating.then((_) => dispatch());
      _mutating = next.then((_) {}, onError: (Object _) {});
      return next;
    }
    return dispatch();
  }

  Future<dynamic> _dispatch(
    String method,
    String path,
    Json body,
    Map<String, String> query,
    String? idem,
    int? revision,
  ) async {
    final parts = path.split('/').where((s) => s.isNotEmpty).toList();
    if (path == '/auth/challenges' || path.startsWith('/auth/challenges/')) {
      return _loginChallenge();
    }
    if (path == '/auth/login') {
      final verification = schoolMap(body['verification']);
      final challenge =
          _loginChallenges[schoolText(verification['challenge_id'])];
      if (challenge == null ||
          schoolInt(verification['challenge_version']) !=
              challenge['version'] ||
          DateTime.now().isAfter(DateTime.parse(challenge['expires_at']))) {
        throw ApiError('CHALLENGE_EXPIRED', '请重新获取登录验证码', status: 422);
      }
      final username = schoolText(body['school_username']),
          typed = schoolText(body['password']);
      final saved = typed.isEmpty && hasSavedPassword(username)
          ? _savedPassword!
          : null;
      final password = typed.isNotEmpty ? typed : saved ?? '';
      if (username.isEmpty || password.isEmpty) {
        throw ApiError('VALIDATION_FAILED', '请填写学号与密码', status: 422);
      }
      final SchoolSession s;
      try {
        s = await school.login(
          username,
          password,
          challenge['school_captcha_id'],
          schoolText(verification['answer']),
        );
      } on ApiError catch (e) {
        // 学校对密码错误和连续失败限制都返回 code 12；保留旧密码，让用户决定是否重新输入。
        if (saved != null && e.code == 'SCHOOL_AUTH_FAILED') {
          throw ApiError(
            'SAVED_PASSWORD_REJECTED',
            '学校未接受已保存的密码，如已修改密码请重新输入',
            status: 422,
          );
        }
        rethrow;
      }
      _loginChallenges.remove(challenge['id']);
      if (typed.isNotEmpty) {
        if (body['remember_credential'] == false) {
          if (_savedUser == username) await _forgetPassword();
        } else {
          await _rememberPassword(username, typed);
        }
      }
      return {'school_token': s.token, 'school_user': s.user};
    }
    if (path == '/auth/logout') return <String, dynamic>{};
    if (path == '/me') return _user;
    if (path == '/me/preferences') {
      if (method == 'PUT') {
        if (revision != null && revision != _prefs['revision']) {
          throw ApiError('REVISION_CONFLICT', '预约偏好已改变，请重试', status: 409);
        }
        final previous = _prefs;
        _prefs = {
          'revision': schoolInt(_prefs['revision'], 1) + 1,
          'providers': schoolMap(body['providers']),
        };
        try {
          await _save();
        } catch (_) {
          _prefs = previous;
          rethrow;
        }
      }
      return _prefs;
    }
    if (path == '/provider-accounts') {
      return {
        'items': [_account],
      };
    }
    if (parts.first == 'provider-accounts') {
      if (parts.length < 2 || parts[1] != accountId) {
        throw ApiError('RESOURCE_NOT_FOUND', '学校账号已改变', status: 404);
      }
      if (parts.length == 2) return _account;
      if (parts.last == 'credentials') {
        if (body['remember_credential'] == false) {
          await _forgetPassword();
          return _account;
        }
        // 开启时先用学校验证新密码，成功才保存，并换用新的学校会话。
        await _dispatch(
          'POST',
          '/provider-accounts/$accountId/session/refresh',
          {...body, 'remember_credential': true},
          {},
          null,
          null,
        );
        return _account;
      }
      if (parts.last == 'overview') {
        final filters = await school.filters();
        final reservations = await school.reservations();
        final today = ymd(school.now().toUtc().add(const Duration(hours: 8)));
        return {
          'date': today,
          'available_dates': filters['dates'],
          'default_preferences': _prefs,
          'current_reservations': reservations
              .where((r) => schoolText(r['booking_date']).compareTo(today) <= 0)
              .toList(),
          'future_reservations': reservations
              .where((r) => schoolText(r['booking_date']).compareTo(today) > 0)
              .toList(),
          'tasks': [],
          'recent_events': _log,
        };
      }
      if (path.endsWith('/session/refresh')) {
        final username = school.session!.username;
        final data = await _dispatch(
          'POST',
          '/auth/login',
          {...body, 'school_username': username},
          {},
          null,
          null,
        ) as Json;
        // 更新的是同一个学校账号，保留已发出的操作日志和 App 的待核验事务。
        final s = SchoolSession(
          data['school_token'],
          schoolMap(data['school_user']),
        );
        await vault.save(
          s.token,
          jsonEncode(s.user),
          DateTime.now().toUtc().add(const Duration(days: 30)),
        );
        school.adopt(s);
        return _account;
      }
      if (parts.contains('library')) {
        if (parts.last == 'settings') {
          final settings = schoolMap(
            await school.data(
              '/rest/v2/settings',
              signed: false,
              authenticated: false,
            ),
          );
          return {
            'min_duration_minutes': schoolInt(settings['minHour'], 1) * 60,
            'max_duration_minutes': schoolInt(settings['maxHour'], 6) * 60,
            'building_open_close': [
              for (final window in schoolRows(settings['buildingOpenClose'], 3))
                {
                  'building_id': schoolText(window[0]),
                  'open': schoolText(window[1]),
                  'close': schoolText(window[2]),
                },
            ],
          };
        }
        if (parts.last == 'filters') return school.filters();
        if (parts.last == 'rooms') {
          return {
            'items': await school.rooms(
              query['building_id'] ?? '',
              query['date'] ?? '',
            ),
          };
        }
        if (parts.last == 'layout') {
          final layout = await school.data(
            '/rest/v2/room/layoutByDate/${Uri.encodeComponent(parts[4])}/${query['date']}',
          );
          return {
            'layout': layout,
            'date': query['date'],
            'checked_at': school.now().toUtc().toIso8601String(),
            'stale': false,
          };
        }
        if (parts.last == 'seats') {
          final begin = minutesOf(query['start_time']);
          final end = minutesOf(query['end_time']);
          if (begin == null ||
              end == null ||
              begin < 0 ||
              begin >= 1440 ||
              end > 1440 ||
              end - begin < 60 ||
              end - begin > 360) {
            throw ApiError('VALIDATION_FAILED', '查询时段须为当天 1–6 小时', status: 422);
          }
          return {
            'items': [
              for (final seat in await school.search(
                query['date'] ?? '',
                begin,
                end,
                query['building_id'] ?? '',
                query['room_id'] ?? '',
              ))
                {
                  'id': schoolText(seat['id']),
                  'name': schoolText(seat['name']).trim(),
                  'room_id': schoolText(seat['roomId']),
                  'building_id': schoolText(seat['buildingId']).isNotEmpty
                      ? schoolText(seat['buildingId'])
                      : school.catalog
                                .room(schoolText(seat['roomId']))
                                ?.buildingId ??
                            '',
                  'enabled': seat['enabled'] == true,
                },
            ],
          };
        }
        if (parts.last == 'time-slots') {
          final seat = parts[4], date = query['date'] ?? '';
          final starts = await school.times(seat, date);
          final selected = query['start_time'];
          final startId = selected == null || selected == 'now'
              ? selected
              : minutesOf(selected)?.toString();
          if (selected != null &&
              !starts.any((option) => schoolText(option['id']) == startId)) {
            throw ApiError('SEAT_UNAVAILABLE', '该开始时间已不可用', status: 422);
          }
          return {
            'start_options': [
              for (final option in starts)
                {
                  'value': option['id'] == 'now' ? 'now' : hm(option['id']),
                  'label': schoolText(option['value']),
                },
            ],
            'end_options': [
              if (startId != null)
                for (final option in await school.times(seat, date, startId))
                  {
                    'value': hm(option['id']),
                    'label': schoolText(option['value']),
                  },
            ],
          };
        }
      }
    }
    if (parts.first == 'booking-plans') {
      if (method == 'DELETE') {
        _plans.remove(parts.last);
        await _save();
        return <String, dynamic>{};
      }
      final plan = await DirectPlanner(school).plan(body);
      _plans[plan['id']] = plan;
      await _save();
      return plan;
    }
    if (parts.first == 'booking-attempts') {
      if (parts.length == 1) return _createAttempt(body, idem);
      final attempt = schoolMap(_attempts[parts[1]]);
      if (attempt.isEmpty) {
        throw ApiError('RESOURCE_NOT_FOUND', '本地预约记录不存在', status: 404);
      }
      if (parts.last == 'answer') return _answer(attempt, body);
      if (parts.last == 'cancel') {
        if (const {
          'submitting',
          'reconciling',
          'succeeded',
        }.contains(attempt['status'])) {
          throw ApiError('RESULT_UNCERTAIN', '预约已发送，请先查询学校确认结果');
        }
        attempt['status'] = 'cancelled';
        _challenges.remove(attempt['id']);
        await _save();
        return attempt;
      }
      if (parts.last == 'refresh') return _newChallenge(attempt, refresh: true);
      if (parts.last == 'challenge') {
        return _challenges[attempt['id']] ?? await _newChallenge(attempt);
      }
      if (const {'submitting', 'reconciling'}.contains(attempt['status'])) {
        await _reconcileAttempt(attempt);
      }
      return attempt;
    }
    if (path == '/reservations/history') {
      return {'items': await school.reservations(history: true)};
    }
    if (parts.first == 'reservations') {
      if (parts.last == 'sync') return <String, dynamic>{};
      if (parts.length == 4 && parts[2] == 'actions') {
        return _action(parts[1], parts[3], idem);
      }
    }
    if (parts.first == 'reservation-operations') {
      final op = schoolMap(_operations[parts.last]);
      if (op.isEmpty) {
        throw ApiError('RESOURCE_NOT_FOUND', '本地操作记录不存在', status: 404);
      }
      if (!const {'succeeded', 'failed'}.contains(op['status'])) {
        await _reconcileOperation(op);
      }
      return op;
    }
    if (path == '/event-log') return {'items': _log.reversed.toList()};
    if (path == '/tasks' || path == '/schedules') {
      if (method == 'GET') return {'items': []};
      throw ApiError('SERVER_REQUIRED', '自动预约需要切换到服务器服务', status: 422);
    }
    throw ApiError(
      'PROVIDER_CAPABILITY_UNSUPPORTED',
      '手动服务不支持这项操作',
      status: 422,
    );
  }

  Future<void> _rememberPassword(String username, String password) async {
    try {
      await credentials.save(username, password);
      _savedUser = username;
      _savedPassword = password;
    } catch (_) {
      // 安全存储不可用时只影响下次免输密码，不影响本次已经成功的学校登录。
    }
  }

  Future<void> _forgetPassword() async {
    _savedUser = _savedPassword = null;
    await credentials.clear();
  }

  Future<Json> _loginChallenge() async {
    final raw = await school.loginCaptcha();
    final id = schoolText(raw['captchaId']),
        image = schoolText(raw['captchaImage']);
    if (id.isEmpty || image.isEmpty) throw schoolProtocol();
    final ch = {
      'id': 'direct_login_${uuid()}',
      'version': 1,
      'image': image,
      'school_captcha_id': id,
      'expires_at': DateTime.now()
          .toUtc()
          .add(const Duration(seconds: 60))
          .toIso8601String(),
    };
    _loginChallenges.clear();
    _loginChallenges[ch['id'] as String] = ch;
    return ch;
  }

  bool get _busy =>
      _attempts.values.any(
        (a) => !const {
          'succeeded',
          'failed',
          'cancelled',
          'expired',
        }.contains(schoolMap(a)['status']),
      ) ||
      _operations.values.any(
        (o) => !const {'succeeded', 'failed'}.contains(schoolMap(o)['status']),
      );

  Future<Json> _createAttempt(Json body, String? idem) async {
    if (idem == null) throw ApiError('IDEMPOTENCY_KEY_REQUIRED', '缺少预约标识');
    for (final raw in _attempts.values) {
      final a = schoolMap(raw);
      if (a['idem'] == idem) {
        if (a['plan_id'] != body['plan_id']) {
          throw ApiError('IDEMPOTENCY_CONFLICT', '预约标识已用于其他安排', status: 409);
        }
        return a;
      }
    }
    if (_busy) throw ApiError('ACCOUNT_BUSY', '账号有待确认的预约或操作，请先查询', status: 409);
    final plan = schoolMap(_plans[body['plan_id']]);
    if (plan.isEmpty ||
        school.now().toUtc().isAfter(DateTime.parse(plan['expires_at']))) {
      throw ApiError('PLAN_EXPIRED', '找座结果已过期，请重新找座', status: 422);
    }
    if (body['verification_mode'] != 'manual') {
      throw ApiError('SERVER_REQUIRED', '自动验证需要服务器', status: 422);
    }
    final a = {
      'id': 'direct_attempt_${uuid()}',
      'idem': idem,
      'plan_id': plan['id'],
      'plan_snapshot': plan,
      'verification_mode': 'manual',
      'status': 'awaiting_challenge',
      'captcha_refreshes': 0,
    };
    _attempts[a['id'] as String] = a;
    await _save();
    if (plan['booking_captcha_required'] == false) await _submit(a, '');
    return a;
  }

  Future<Json> _newChallenge(Json a, {bool refresh = false}) async {
    if (a['status'] != 'awaiting_challenge') {
      throw ApiError('CHALLENGE_STATE_CONFLICT', '验证码状态已改变', status: 409);
    }
    final count = schoolInt(a['captcha_refreshes']);
    if (refresh && count >= 4) {
      throw ApiError('CAPTCHA_BUDGET_EXHAUSTED', '换图次数已用完', status: 422);
    }
    final raw = await school.bookingCaptcha();
    final (width, height) = schoolImageSize(raw['image']);
    if (width < 1 || height < 1 || width > 4096 || height > 4096) {
      throw schoolProtocol();
    }
    final ch = {
      'id': 'direct_challenge_${uuid()}',
      'version': schoolInt(a['challenge_version']) + 1,
      'image': raw['image'],
      'hint_image': raw['wordImage'],
      'image_width': width,
      'image_height': height,
      'required_count': schoolInt(raw['wordCheckCount']),
      'school_token': raw['token'],
      'expires_at': DateTime.now()
          .toUtc()
          .add(const Duration(seconds: 60))
          .toIso8601String(),
      'server_time': DateTime.now().toUtc().toIso8601String(),
    };
    a['challenge_id'] = ch['id'];
    a['challenge_version'] = ch['version'];
    if (refresh) a['captcha_refreshes'] = count + 1;
    _challenges[a['id']] = ch;
    await _save();
    return ch;
  }

  Future<Json> _answer(Json a, Json body) async {
    if (a['status'] != 'awaiting_challenge') return a; // 已发出的预约永远不重放。
    final ch = _challenges[a['id']];
    if (ch == null ||
        body['challenge_id'] != ch['id'] ||
        body['challenge_version'] != ch['version']) {
      throw ApiError('CHALLENGE_STATE_CONFLICT', '验证码已更换', status: 409);
    }
    if (DateTime.now().isAfter(DateTime.parse(ch['expires_at']))) {
      throw ApiError('CHALLENGE_EXPIRED', '验证码已过期', status: 422);
    }
    final clicks = schoolList(body['clicks']);
    if (clicks.length != ch['required_count'] ||
        clicks.any(
          (c) =>
              c['x'] is! int ||
              c['y'] is! int ||
              schoolInt(c['x']) < 0 ||
              schoolInt(c['x']) >= ch['image_width'] ||
              schoolInt(c['y']) < 0 ||
              schoolInt(c['y']) >= ch['image_height'],
        )) {
      throw ApiError('VALIDATION_FAILED', '请按顺序点击验证码', status: 422);
    }
    try {
      await school.checkCaptcha(ch['school_token'], clicks);
    } on ApiError catch (e) {
      if (e.code != 'CAPTCHA_REJECTED' && !e.network) rethrow;
      await _newChallenge(a, refresh: true);
      return a;
    }
    await _submit(a, ch['school_token']);
    return a;
  }

  Future<void> _submit(Json a, String authid) async {
    final baseline = await school.reservations();
    a['baseline_ids'] = baseline.map((r) => r['id']).toList();
    a['status'] = 'submitting';
    await _save(); // 必须在 freeBook 之前落盘；杀进程后只读核验。
    try {
      await school.book(
        schoolMap(schoolMap(a['plan_snapshot'])['actual']),
        authid,
      );
      a['status'] = 'reconciling';
    } on ApiError catch (e) {
      if (e.uncertain || e.network || e.status >= 500) {
        a['status'] = 'reconciling';
      } else {
        a['status'] = 'failed';
        a['last_error'] = {'code': e.code, 'message': e.message};
      }
    }
    _challenges.remove(a['id']);
    await _save();
    if (a['status'] == 'reconciling') await _reconcileAttempt(a);
  }

  Future<void> _reconcileAttempt(Json a) async {
    try {
      final actual = schoolMap(schoolMap(a['plan_snapshot'])['actual']);
      final baseline = a['baseline_ids'] as List? ?? [];
      final values = await school.reservations();
      for (final r in values) {
        final sameRoom =
            r['room_id'] == actual['room_id'] ||
            r['room_name'] == actual['room_name'];
        final sameSeat =
            r['seat_id'] == actual['seat_id'] ||
            r['seat_name'] == actual['seat_name'];
        final start = minutesOf(r['start_time']),
            wanted = schoolInt(actual['start_minutes']);
        final sameStart =
            start == wanted ||
            actual['start_value'] == '-1' &&
                start != null &&
                start >= wanted &&
                start <= wanted + 2;
        if (!baseline.contains(r['id']) &&
            r['booking_date'] == actual['booking_date'] &&
            sameRoom &&
            sameSeat &&
            sameStart &&
            r['end_time'] == actual['end_time']) {
          a['status'] = 'succeeded';
          a['reservation_id'] = r['id'];
          _event('booking_attempt.succeeded', {'reservation_id': r['id']});
          await _save();
          return;
        }
      }
    } on ApiError catch (_) {
      /* 读取失败不能证明学校拒绝了提交。 */
    }
    a['status'] = 'reconciling';
    await _save();
  }

  Future<Json> _action(String id, String action, String? idem) async {
    if (idem == null) throw ApiError('IDEMPOTENCY_KEY_REQUIRED', '缺少操作标识');
    for (final raw in _operations.values) {
      final op = schoolMap(raw);
      if (op['idem'] == idem) {
        if (op['reservation_id'] != id || op['action'] != action) {
          throw ApiError('IDEMPOTENCY_CONFLICT', '操作标识已用于其他动作', status: 409);
        }
        if (!const {'succeeded', 'failed'}.contains(op['status'])) {
          await _reconcileOperation(op);
        }
        return op;
      }
    }
    if (_busy) throw ApiError('ACCOUNT_BUSY', '有待确认的预约或操作，请先查询', status: 409);
    final values = await school.reservations();
    final reservation = values.where((r) => r['id'] == id).firstOrNull;
    if (reservation == null ||
        !(reservation['allowed_actions'] as List).contains(action)) {
      throw ApiError('ACTION_NOT_ALLOWED', '预约状态已改变，请刷新后再操作', status: 409);
    }
    final Json op = {
      'id': 'direct_operation_${uuid()}',
      'idem': idem,
      'reservation_id': id,
      'reservation': reservation,
      'action': action,
      'status': 'submitting',
    };
    _operations[op['id'] as String] = op;
    await _save();
    try {
      await school.action(reservation['upstream_reservation_id'], action);
      // 学校已明确确认成功，不再让历史索引的延迟或故障锁住账号。
      // 只有丢失响应的写操作才需要继续只读核验。
      _completeOperation(op, 'acknowledged');
    } on ApiError catch (e) {
      if (e.uncertain || e.network || e.status >= 500) {
        op['status'] = 'reconciling';
      } else {
        op['status'] = 'failed';
        op['last_error'] = {'code': e.code, 'message': e.message};
      }
    }
    await _save();
    if (op['status'] == 'reconciling') await _reconcileOperation(op);
    return op;
  }

  Future<void> _reconcileOperation(Json op) async {
    final expected = const {
      'check-in': 'in_use',
      'return': 'in_use',
      'leave': 'away',
      'stop': 'completed',
      'cancel': 'cancelled',
    }[op['action']];
    // 当前预约已证明成功时，历史接口故障不能抹掉这个证据；反之也一样。
    for (final history in [false, true]) {
      try {
        final values = await school.reservations(history: history);
        final match = values
            .where(
              (r) => r['id'] == op['reservation_id'] && r['status'] == expected,
            )
            .firstOrNull;
        if (match != null) {
          op['reservation'] = match;
          _completeOperation(op, 'verified');
          break;
        }
      } on ApiError catch (_) {
        // 空列表或读取失败不能证明写操作失败，也不能据此重复发送。
      }
    }
    await _save();
  }

  void _completeOperation(Json op, String result) {
    if (op['status'] == 'succeeded') return;
    op['status'] = 'succeeded';
    op['result'] = result;
    _event('reservation.action_succeeded', {
      'reservation_id': op['reservation_id'],
      'action': op['action'],
    });
  }

  void _event(String type, Json data) {
    _log.add({
      'event_id': uuid(),
      'type': type,
      'occurred_at': DateTime.now().toUtc().toIso8601String(),
      'data': data,
    });
    if (_log.length > 120) _log.removeAt(0);
  }

  @override
  void dispose() {
    _closed = true;
    _generation++;
    school.dispose();
    super.dispose();
  }
}
