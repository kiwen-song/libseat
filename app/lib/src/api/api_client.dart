// HTTP 客户端：统一信封、错误码、App 会话 refresh 串行化、幂等键、SSE 事件流。
// 契约见 backend-go/docs/app-integration.md 与 api.md。
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import '../util/time.dart';
import 'models.dart';

class ApiError implements Exception {
  ApiError(
    this.code,
    this.message, {
    this.status = 0,
    this.retryable = false,
    this.details = const {},
    this.retryAfter,
  });

  /// 服务端 error.code；网络失败为 NETWORK。
  final String code;
  final String message;
  final int status;
  final bool retryable;
  final Json details;
  final int? retryAfter;

  bool get network => code == 'NETWORK';
  bool get appAuth =>
      code == 'UNAUTHENTICATED' ||
      code == 'APP_SESSION_EXPIRED' ||
      code == 'REFRESH_TOKEN_REUSED' ||
      code == 'SESSION_CHANGED';
  bool get schoolAuth =>
      code == 'SCHOOL_AUTH_FAILED' || code == 'CREDENTIAL_REQUIRED';
  bool get uncertain => code == 'RESULT_UNCERTAIN';

  @override
  String toString() => message;

  static ApiError networkError([String? detail]) =>
      ApiError('NETWORK', detail ?? '连接中断，请检查网络后重试', retryable: true);
}

final _rand = Random.secure();

/// 随机 UUID v4，用作幂等键、安装标识。
String uuid() {
  final b = List<int>.generate(16, (_) => _rand.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// 规范化服务器地址：补协议、去掉结尾斜杠与 /api/v1。
String normalizeBase(String input) {
  var s = input.trim();
  if (s.isEmpty) return '';
  if (!RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false).hasMatch(s)) {
    s = 'https://$s';
  }
  s = s.replaceAll(RegExp(r'/+$'), '');
  s = s.replaceAll(RegExp(r'/api/v1$'), '');
  try {
    final uri = Uri.parse(s);
    if (!const {'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        RegExp(r'\s').hasMatch(s) ||
        uri.port > 65535) {
      throw const FormatException();
    }
    return uri.replace(scheme: uri.scheme.toLowerCase()).toString();
  } on FormatException {
    throw ApiError('INVALID_SERVER', '请输入有效的服务器地址，如 https://api.example.com');
  }
}

String validateBase(String input, {bool allowHttp = kDebugMode}) {
  final base = normalizeBase(input);
  if (!allowHttp && base.startsWith('http://')) {
    throw ApiError('HTTPS_REQUIRED', '正式版请使用 https 服务器地址');
  }
  return base;
}

class TokenVault {
  TokenVault({this.namespace = 'zuoyue'})
    : _secure = const FlutterSecureStorage();
  final FlutterSecureStorage _secure;
  final String namespace;
  String get _kRefresh => '$namespace.refresh';
  String get _kAccess => '$namespace.access';
  String get _kAccessExp => '$namespace.access_exp';
  String get _kTokens => '$namespace.tokens';
  Future<void> _writing = Future<void>.value();

  Future<void> _write(Future<void> Function() action) {
    final next = _writing.then((_) => action());
    _writing = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  Future<(String?, String?, DateTime?)> load() async {
    try {
      await _writing;
      final saved = await _secure.read(key: _kTokens);
      if (saved != null) {
        final j = jsonDecode(saved) as Json;
        return (
          j['refresh'] as String?,
          j['access'] as String?,
          DateTime.tryParse(j['expires_at']?.toString() ?? ''),
        );
      }
      final refresh = await _secure.read(key: _kRefresh);
      final access = await _secure.read(key: _kAccess);
      final exp = DateTime.tryParse(await _secure.read(key: _kAccessExp) ?? '');
      return (refresh, access, exp);
    } catch (_) {
      return (null, null, null);
    }
  }

  // 一次 Keychain / Keystore 写入，避免轮换中被杀后留下不匹配的 access 与 refresh。
  Future<void> save(String refresh, String access, DateTime exp) => _write(
    () => _secure.write(
      key: _kTokens,
      value: jsonEncode({
        'refresh': refresh,
        'access': access,
        'expires_at': exp.toIso8601String(),
      }),
    ),
  );

  Future<void> clear() => _write(() async {
    for (final k in [_kTokens, _kRefresh, _kAccess, _kAccessExp]) {
      try {
        await _secure.delete(key: k);
      } catch (_) {}
    }
  });
}

/// 手动服务的学校账号密码。只放在 Android Keystore 加密的安全存储 / iOS 本机钥匙串，
/// 不写入 SharedPreferences、不随备份迁移，只在直连学校登录时使用。
class CredentialVault {
  CredentialVault({this.key = 'zuoyue.school.credential'})
    : _secure = const FlutterSecureStorage();
  final FlutterSecureStorage _secure;
  final String key;
  Future<void> _writing = Future<void>.value();

  static const _ios = IOSOptions(
    accessibility: KeychainAccessibility.unlocked_this_device,
  );

  Future<void> _write(Future<void> Function() action) {
    final next = _writing.then((_) => action());
    _writing = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  Future<({String username, String password})?> load() async {
    try {
      await _writing;
      final raw = await _secure.read(key: key, iOptions: _ios);
      if (raw == null) return null;
      final j = jsonDecode(raw) as Map;
      final u = j['username']?.toString() ?? '',
          p = j['password']?.toString() ?? '';
      if (u.isEmpty || p.isEmpty) return null;
      return (username: u, password: p);
    } catch (_) {
      return null;
    }
  }

  Future<void> save(String username, String password) => _write(
    () => _secure.write(
      key: key,
      value: jsonEncode({'username': username, 'password': password}),
      iOptions: _ios,
    ),
  );

  Future<void> clear() => _write(() async {
    try {
      await _secure.delete(key: key, iOptions: _ios);
    } catch (_) {}
  });
}

class ApiClient {
  ApiClient(this.vault, {http.Client? client})
    : _http = client ?? http.Client();

  final TokenVault vault;
  final http.Client _http;

  String base = '';
  String? _access, _refresh;
  DateTime? _accessExp;
  Future<void>? _refreshing;
  int _generation = 0;
  bool _closed = false;

  /// App 会话彻底失效（refresh 被拒）时回调。
  void Function(ApiError reason)? onSessionLost;

  /// 登录或 refresh 返回 AuthTokens 时回调（含 user、provider_account）。
  void Function(Json tokens)? onTokens;

  bool get hasSession => _refresh != null;
  int get sessionGeneration => _generation;
  String? get accessToken => _access;

  Future<void> restore() async {
    final generation = ++_generation;
    final (refresh, access, exp) = await vault.load();
    if (generation != _generation || _closed) return;
    _refresh = refresh;
    _access = access;
    _accessExp = exp;
  }

  Future<void> adoptTokens(Json data) async {
    final generation = ++_generation;
    _refreshing = null;
    await _adoptTokens(data, generation);
  }

  Future<void> _adoptTokens(Json data, int generation) async {
    if (generation != _generation || _closed) {
      throw ApiError('SESSION_CHANGED', '登录状态已改变，请重新操作');
    }
    final access = data['access_token']?.toString();
    final refresh = data['refresh_token']?.toString();
    if (access == null || refresh == null) {
      throw ApiError('UPSTREAM_PROTOCOL_ERROR', '服务器返回的登录信息不完整');
    }
    final ttl = (data['expires_in'] is num)
        ? (data['expires_in'] as num).toInt()
        : 900;
    final exp = DateTime.now().toUtc().add(Duration(seconds: ttl));
    // 先落盘再返回：refresh 一次性轮换，丢失新值会导致下次被视为重用。
    await vault.save(refresh, access, exp);
    if (generation != _generation || _closed) {
      throw ApiError('SESSION_CHANGED', '登录状态已改变，请重新操作');
    }
    _access = access;
    _refresh = refresh;
    _accessExp = exp;
    onTokens?.call(data);
  }

  Future<void> clearSession() async {
    _generation++;
    _refreshing = null;
    _access = null;
    _refresh = null;
    _accessExp = null;
    await vault.clear();
  }

  Uri _uri(String path, [Map<String, String>? query]) {
    if (base.isEmpty) throw ApiError('NO_SERVER', '请先设置服务器地址');
    final q = query == null
        ? null
        : (Map.of(query)..removeWhere((k, v) => v.isEmpty));
    return Uri.parse('${validateBase(base)}/api/v1$path')
        .replace(queryParameters: q == null || q.isEmpty ? null : q);
  }

  bool get _accessFresh =>
      _access != null &&
      _accessExp != null &&
      DateTime.now().toUtc().isBefore(
        _accessExp!.subtract(const Duration(seconds: 30)),
      );

  /// 串行化 refresh：同一时刻只允许一个 refresh 在途，其余请求等待它的结果。
  Future<void> refreshSession() {
    final current = _refreshing;
    if (current != null) return current;
    late final Future<void> next;
    next = _doRefresh().whenComplete(() {
      if (identical(_refreshing, next)) _refreshing = null;
    });
    return _refreshing = next;
  }

  Future<void> _doRefresh() async {
    final token = _refresh;
    final generation = _generation;
    if (token == null) throw ApiError('UNAUTHENTICATED', '请先登录');
    try {
      final data = await _raw(
        'POST',
        '/auth/refresh',
        body: {'refresh_token': token},
        auth: false,
      );
      await _adoptTokens(data as Json, generation);
    } on ApiError catch (e) {
      if (generation == _generation && (e.status == 401 || e.appAuth)) {
        await clearSession();
        onSessionLost?.call(e);
      }
      rethrow;
    }
  }

  Future<dynamic> get(
    String path, {
    Map<String, String>? query,
    Duration? timeout,
  }) => send('GET', path, query: query, timeout: timeout);

  Future<dynamic> post(
    String path, {
    Object? body,
    String? idem,
    int? ifMatch,
    Duration? timeout,
  }) => send(
    'POST',
    path,
    body: body,
    idem: idem,
    ifMatch: ifMatch,
    timeout: timeout,
  );

  /// 带鉴权的请求；access 过期或收到 401 时串行 refresh 后重放一次。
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
    if (auth) {
      if (_refresh == null) throw ApiError('UNAUTHENTICATED', '请先登录');
      if (!_accessFresh) await refreshSession();
    }
    final sentAccess = _access;
    try {
      return await _raw(
        method,
        path,
        query: query,
        body: body,
        idem: idem,
        ifMatch: ifMatch,
        auth: auth,
        timeout: timeout,
        headers: headers,
      );
    } on ApiError catch (e) {
      if (auth &&
          e.status == 401 &&
          (e.code == 'UNAUTHENTICATED' || e.code == 'APP_SESSION_EXPIRED') &&
          _refresh != null) {
        // 较慢的旧 access 请求可能在 refresh 完成后才返回 401，直接使用新值重放。
        if (sentAccess == _access || !_accessFresh) await refreshSession();
        return _raw(
          method,
          path,
          query: query,
          body: body,
          idem: idem,
          ifMatch: ifMatch,
          auth: auth,
          timeout: timeout,
          headers: headers,
        );
      }
      if (auth && e.code == 'REFRESH_TOKEN_REUSED') {
        await clearSession();
        onSessionLost?.call(e);
      }
      rethrow;
    }
  }

  Future<dynamic> _raw(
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
    final requestBase = base, generation = _generation;
    final req = http.Request(method, _uri(path, query));
    req.headers['Accept'] = 'application/json';
    if (headers != null) req.headers.addAll(headers);
    if (auth && _access != null) {
      req.headers['Authorization'] = 'Bearer $_access';
    }
    if (idem != null) req.headers['Idempotency-Key'] = idem;
    if (ifMatch != null) req.headers['If-Match'] = '"$ifMatch"';
    if (body != null) {
      req.headers['Content-Type'] = 'application/json';
      req.body = jsonEncode(body);
    } else if (method == 'POST') {
      req.headers['Content-Type'] = 'application/json';
      req.body = '{}';
    }
    final started = DateTime.now().toUtc();
    http.Response res;
    try {
      res = await http.Response.fromStream(
        await _http.send(req).timeout(timeout ?? const Duration(seconds: 35)),
      ).timeout(timeout ?? const Duration(seconds: 35));
    } on TimeoutException {
      throw ApiError.networkError('服务器响应超时，请稍后查询结果');
    } on SocketException {
      throw ApiError.networkError();
    } on HandshakeException {
      throw ApiError.networkError('无法建立安全连接，请检查服务器地址');
    } on http.ClientException {
      throw ApiError.networkError();
    }
    if (_closed ||
        requestBase != base ||
        (auth && generation != _generation) ||
        (path == '/auth/login' && generation != _generation)) {
      throw ApiError('SESSION_CHANGED', '登录状态已改变，请重新操作');
    }
    Object? json;
    try {
      json = jsonDecode(utf8.decode(res.bodyBytes));
    } catch (_) {
      throw ApiError(
        res.statusCode >= 500 ? 'INTERNAL_ERROR' : 'UPSTREAM_PROTOCOL_ERROR',
        res.statusCode == 404
            ? '服务器地址不正确（找不到接口）'
            : '服务器返回了无法识别的内容（HTTP ${res.statusCode}）',
        status: res.statusCode,
      );
    }
    if (json is! Map) {
      throw ApiError(
        'UPSTREAM_PROTOCOL_ERROR',
        '服务器返回了无法识别的内容',
        status: res.statusCode,
      );
    }
    final env = json.cast<String, dynamic>();
    final st = DateTime.tryParse(env['server_time']?.toString() ?? '');
    final rtt = DateTime.now().toUtc().difference(started);
    if (st != null && rtt < const Duration(seconds: 3)) {
      serverSkew = st.difference(DateTime.now().toUtc().subtract(rtt ~/ 2));
      if (serverSkew.abs() < const Duration(seconds: 2)) {
        serverSkew = Duration.zero;
      }
    }
    if (env['ok'] == true && res.statusCode < 400) return env['data'];
    final err = ApiErrorInfo.from(env['error']);
    if (kDebugMode) {
      debugPrint(
        'API $method $path -> ${res.statusCode} ${err?.code} ${err?.message}',
      );
    }
    throw ApiError(
      err?.code ?? 'INTERNAL_ERROR',
      (err?.message.isNotEmpty ?? false)
          ? err!.message
          : '操作失败（HTTP ${res.statusCode}）',
      status: res.statusCode,
      retryable: err?.retryable ?? false,
      details: err?.details ?? const {},
      retryAfter: int.tryParse(res.headers['retry-after'] ?? ''),
    );
  }

  /// SSE：原生 App 直接带 Authorization；返回逐条事件。
  Future<http.StreamedResponse> openEvents(
    http.Client client,
    String? lastEventId,
  ) async {
    if (!_accessFresh) await refreshSession();
    final req = http.Request('GET', _uri('/events'));
    req.headers['Accept'] = 'text/event-stream';
    req.headers['Cache-Control'] = 'no-cache';
    if (_access != null) req.headers['Authorization'] = 'Bearer $_access';
    if (lastEventId != null && lastEventId.isNotEmpty) {
      req.headers['Last-Event-ID'] = lastEventId;
    }
    return client.send(req).timeout(const Duration(seconds: 20));
  }

  void dispose() {
    _closed = true;
    _generation++;
    _http.close();
  }
}

/// SSE 事件流：断线 4 秒后重连，401 时 refresh 后重连。按 event_id 去重。
class EventStream {
  EventStream(this.api, {required this.onEvent, this.onLastId});

  final ApiClient api;
  final void Function(String type, AppEvent event) onEvent;
  final void Function(String id)? onLastId;
  String? lastEventId;

  http.Client? _client;
  bool _running = false;
  int _generation = 0;
  final _seen = LinkedHashSet<String>();

  bool get running => _running;

  void start() {
    if (_running) return;
    _running = true;
    _loop(++_generation);
  }

  void stop() {
    _running = false;
    _generation++;
    _client?.close();
    _client = null;
  }

  void reset() {
    stop();
    _seen.clear();
    lastEventId = null;
  }

  Future<void> _loop(int gen) async {
    var backoff = const Duration(seconds: 4);
    while (_running && gen == _generation) {
      final client = _client = http.Client();
      try {
        final res = await api.openEvents(client, lastEventId);
        if (res.statusCode == 401) {
          await res.stream.drain<void>();
          await api.refreshSession();
          continue;
        }
        if (res.statusCode != 200) {
          await res.stream.drain<void>();
          throw ApiError('STREAM_UNAVAILABLE', 'HTTP ${res.statusCode}');
        }
        backoff = const Duration(seconds: 4);
        String? id, type;
        final data = StringBuffer();
        await for (final line
            in res.stream
                .transform(utf8.decoder)
                .transform(const LineSplitter())) {
          if (!_running || gen != _generation) break;
          if (line.isEmpty) {
            if (data.isNotEmpty || type != null) {
              _dispatch(id, type ?? 'message', data.toString());
            }
            id = null;
            type = null;
            data.clear();
            continue;
          }
          if (line.startsWith(':')) continue;
          final i = line.indexOf(':');
          final field = i < 0 ? line : line.substring(0, i);
          var value = i < 0 ? '' : line.substring(i + 1);
          if (value.startsWith(' ')) value = value.substring(1);
          switch (field) {
            case 'id':
              id = value;
            case 'event':
              type = value;
            case 'data':
              if (data.isNotEmpty) data.write('\n');
              data.write(value);
          }
        }
      } on ApiError catch (e) {
        if (e.appAuth) {
          if (gen == _generation) _running = false;
          break;
        }
      } catch (_) {
        // 网络断开：稍后重连。
      } finally {
        client.close();
      }
      if (!_running || gen != _generation) break;
      await Future<void>.delayed(backoff);
      backoff = Duration(seconds: min(30, backoff.inSeconds * 2));
    }
  }

  void _dispatch(String? id, String type, String data) {
    if (type == 'events.reset_required') {
      _seen.clear();
      lastEventId = null;
      onLastId?.call('');
    }
    if (type != 'events.reset_required' && id != null && id.isNotEmpty) {
      if (!_seen.add(id)) return;
      if (_seen.length > 200) _seen.remove(_seen.first);
      lastEventId = id;
      onLastId?.call(id);
    }
    Json payload = {};
    try {
      final v = jsonDecode(data);
      if (v is Map) payload = v.cast<String, dynamic>();
    } catch (_) {}
    onEvent(type, AppEvent(payload.isEmpty ? {'type': type} : payload));
  }
}
