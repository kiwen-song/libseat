import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/theme.dart';
import 'package:zuoyue/src/ui/bento.dart';
import 'package:zuoyue/src/util/time.dart';

/// 内存中的令牌存储（测试不访问 Keystore）。
class MemVault extends TokenVault {
  String? refresh, access;
  DateTime? exp;
  @override
  Future<(String?, String?, DateTime?)> load() async => (refresh, access, exp);
  @override
  Future<void> save(String r, String a, DateTime e) async {
    refresh = r;
    access = a;
    exp = e;
  }

  @override
  Future<void> clear() async => refresh = access = exp = null;
}

Widget _scope(double width, Widget child) => MediaQuery(
  data: MediaQueryData(size: Size(width, 900)),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Z(
      tok: Tok.light,
      dims: Dims(width: width),
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(width: width, child: child),
      ),
    ),
  ),
);

void main() {
  group('time', () {
    test('hm normalises minutes and strings', () {
      expect(hm(480), '08:00');
      expect(hm('8:05'), '08:05');
      expect(hm('2026-11-07T21:00:00+08:00'), '21:00');
      expect(hm(null), '—');
      expect(minutesOf('13:30'), 810);
    });
    test('relative day labels', () {
      expect(relDay('2026-11-07', today: '2026-11-07'), '今天');
      expect(relDay('2026-11-08', today: '2026-11-07'), '明天');
      expect(relDay('2026-11-06', today: '2026-11-07'), '昨天');
      expect(relDay('2026-11-20', today: '2026-11-07'), '');
      expect(fmtDate('2026-11-06'), '11月6日 周五');
    });
    test('school instants are UTC+8', () {
      expect(schoolInstant('2026-11-07', '08:00'), DateTime.utc(2026, 11, 7));
      expect(localHm(DateTime.utc(2026, 11, 6, 23, 4)), '07:04');
      expect(fmtRemain(const Duration(minutes: 24, seconds: 12)), '24:12');
      expect(
        fmtRemain(const Duration(hours: 1, minutes: 2, seconds: 3)),
        '1:02:03',
      );
      expect(fmtMinutes(60), '1 小时');
      expect(fmtMinutes(80), '1 小时 20 分');
      expect(placeOf('崇山校区图书馆', 3), '崇山 · 3F');
    });
  });

  group('bento grid', () {
    testWidgets('zero-width first frame does not create negative constraints', (
      tester,
    ) async {
      await tester.pumpWidget(
        _scope(
          0,
          const Bento(children: [Cell(c: 2, child: SizedBox(height: 80))]),
        ),
      );
      expect(tester.takeException(), isNull);
    });
    Widget box(double h, Key k) => SizedBox(key: k, height: h);

    testWidgets('dense packing matches the 我的 page (phone)', (tester) async {
      final keys = List.generate(5, (i) => GlobalKey());
      await tester.pumpWidget(
        _scope(
          390,
          Bento(
            children: [
              Cell(c: 4, wc: 2, child: box(92, keys[0])),
              Cell(c: 2, r: 2, wc: 2, wr: 2, child: box(216, keys[1])),
              Cell(c: 2, wc: 1, child: box(117, keys[2])),
              Cell(c: 2, wc: 1, child: box(136, keys[3])),
              Cell(child: box(72, keys[4])),
            ],
          ),
        ),
      );
      Rect r(int i) => tester.getRect(find.byKey(keys[i]));
      const gap = 12.0, col = (390 - 3 * gap) / 4;
      expect(r(0), const Rect.fromLTWH(0, 0, 390, 92));
      // 偏好卡占左侧两行，高度 = 两行 + 间距，被拉伸。
      expect(r(1).left, 0);
      expect(r(1).width, closeTo(col * 2 + gap, .01));
      expect(r(1).height, closeTo(117 + gap + 136, .01));
      expect(r(2).left, closeTo(col * 2 + gap * 2, .01));
      expect(r(2).top, 92 + gap);
      expect(r(3).top, 92 + gap + 117 + gap);
      expect(r(4).top, closeTo(92 + gap + 117 + gap + 136 + gap, .01));
    });

    testWidgets('wide layout uses C/R overrides and 16px gaps', (tester) async {
      final keys = List.generate(5, (i) => GlobalKey());
      await tester.pumpWidget(
        _scope(
          800,
          Bento(
            children: [
              Cell(c: 4, wc: 2, child: box(92, keys[0])),
              Cell(c: 2, r: 2, wc: 2, wr: 2, child: box(216, keys[1])),
              Cell(c: 2, wc: 1, child: box(117, keys[2])),
              Cell(c: 2, wc: 1, child: box(136, keys[3])),
              Cell(child: box(72, keys[4])),
            ],
          ),
        ),
      );
      Rect r(int i) => tester.getRect(find.byKey(keys[i]));
      const gap = 16.0, col = (800 - 3 * gap) / 4;
      expect(r(0).width, closeTo(col * 2 + gap, .01));
      expect(r(1).left, closeTo(col * 2 + gap * 2, .01));
      expect(r(1).top, 0);
      // 定时与记录并排在账号下方。
      expect(r(2).top, closeTo(r(3).top, .01));
      expect(r(2).left, 0);
      expect(r(3).left, closeTo(col + gap, .01));
      expect(r(4).width, 800);
    });

    testWidgets('a single-row tile stretches to the tallest neighbour', (
      tester,
    ) async {
      final a = GlobalKey(), b = GlobalKey();
      await tester.pumpWidget(
        _scope(
          390,
          Bento(
            children: [
              Cell(c: 2, child: box(96, a)),
              Cell(c: 2, child: box(130, b)),
            ],
          ),
        ),
      );
      expect(tester.getSize(find.byKey(a)).height, 130);
    });

    testWidgets('centered cells keep their natural width', (tester) async {
      final a = GlobalKey();
      await tester.pumpWidget(
        _scope(
          390,
          Bento(
            children: [
              Cell(
                center: true,
                child: SizedBox(key: a, width: 100, height: 44),
              ),
            ],
          ),
        ),
      );
      expect(tester.getRect(find.byKey(a)).left, 145);
    });
  });

  group('api client', () {
    // flutter_test 默认把所有 HTTP 请求替换为 400；这里需要真实的本地回环服务器。
    setUpAll(() => HttpOverrides.global = null);
    late HttpServer server;
    late ApiClient api;
    late MemVault vault;
    var refreshCalls = 0;
    var accessSeq = 0;
    final seenKeys = <String>[];

    setUp(() async {
      refreshCalls = 0;
      accessSeq = 0;
      seenKeys.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decodeStream(req);
        void reply(int status, Map<String, dynamic> env) {
          req.response.statusCode = status;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              ...env,
              'request_id': 'req_t',
              'server_time': DateTime.now().toUtc().toIso8601String(),
            }),
          );
          req.response.close();
        }

        final auth = req.headers.value('authorization') ?? '';
        if (req.uri.path == '/api/v1/auth/refresh') {
          refreshCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          final token = (jsonDecode(body) as Map)['refresh_token'];
          if (token != 'r$accessSeq') {
            return reply(401, {
              'ok': false,
              'error': {
                'code': 'REFRESH_TOKEN_REUSED',
                'message': '重复使用',
                'retryable': false,
              },
            });
          }
          accessSeq++;
          return reply(200, {
            'ok': true,
            'data': {
              'access_token': 'a$accessSeq',
              'refresh_token': 'r$accessSeq',
              'expires_in': 900,
              'refresh_expires_in': 1000,
              'user': {'id': 'u'},
              'provider_account': {'id': 'acc'},
            },
          });
        }
        if (auth != 'Bearer a$accessSeq') {
          return reply(401, {
            'ok': false,
            'error': {
              'code': 'APP_SESSION_EXPIRED',
              'message': '过期',
              'retryable': false,
            },
          });
        }
        final key = req.headers.value('idempotency-key');
        if (key != null) seenKeys.add(key);
        if (req.uri.path == '/api/v1/fail') {
          return reply(409, {
            'ok': false,
            'error': {
              'code': 'ACCOUNT_BUSY',
              'message': '此账号有正在执行或等待核验的操作',
              'retryable': true,
            },
          });
        }
        reply(200, {
          'ok': true,
          'data': {'path': req.uri.path, 'query': req.uri.query},
        });
      });
      vault = MemVault()
        ..refresh = 'r0'
        ..access = 'stale'
        ..exp = DateTime.now().toUtc().add(const Duration(minutes: 10));
      api = ApiClient(vault)..base = 'http://127.0.0.1:${server.port}';
      await api.restore();
    });

    tearDown(() => server.close(force: true));

    test('concurrent 401s trigger exactly one refresh and replay', () async {
      final results = await Future.wait([
        for (var i = 0; i < 5; i++) api.get('/me'),
      ]);
      expect(results.length, 5);
      expect(refreshCalls, 1);
      expect(vault.refresh, 'r1');
      expect(api.accessToken, 'a1');
    });

    test('errors keep the server code and message', () async {
      await api.refreshSession();
      await expectLater(
        api.post('/fail', idem: 'k-1'),
        throwsA(
          isA<ApiError>()
              .having((e) => e.code, 'code', 'ACCOUNT_BUSY')
              .having((e) => e.status, 'status', 409),
        ),
      );
      expect(seenKeys, ['k-1']);
    });

    test('reused refresh clears the session', () async {
      vault.refresh = 'bogus';
      await api.restore();
      var lost = false;
      api.onSessionLost = (_) => lost = true;
      await expectLater(api.refreshSession(), throwsA(isA<ApiError>()));
      expect(lost, isTrue);
      expect(api.hasSession, isFalse);
    });

    test('normalizeBase', () {
      expect(normalizeBase('api.example.com/'), 'https://api.example.com');
      expect(
        normalizeBase('http://10.0.2.2:7790/api/v1'),
        'http://10.0.2.2:7790',
      );
    });
  });

  group('models', () {
    test('seat layout uses row*1000+col keys and FREE status', () {
      final l = SeatLayout.from({
        'rows': 2,
        'cols': 3,
        'layout': {
          '0': {'type': 'seat', 'name': '1', 'status': 'FREE', 'enabled': true},
          '1001': {
            'type': 'seat',
            'name': '2',
            'status': 'IN_USE',
            'enabled': true,
          },
          '2': {'type': 'window'},
        },
      });
      expect(l.cells[0]!.free, isTrue);
      expect(l.cells[1001]!.free, isFalse);
      expect(l.cells[2]!.type, 'window');
    });

    test('arrangement template round trip keeps fallback within duration', () {
      final a = Arrangement.fromTemplate({
        'start_mode': 'fixed',
        'start_time': '08:00',
        'duration_minutes': 120,
        'targets': [
          {
            'building_id': '2',
            'room_id': '29',
            'seat_names': ['64'],
          },
        ],
        'fallback': {
          'allow_shorter': true,
          'min_duration_minutes': 60,
          'allow_later_start': false,
        },
      });
      expect(a.hours, 2);
      final t = a.toTemplate();
      expect(t['start_time'], '08:00');
      expect((t['fallback'] as Map)['min_duration_minutes'], 60);
      expect(a.toFixedTemplate('07:00')['start_mode'], 'fixed');
      a.startMode = 'now';
      expect(a.toTemplate().containsKey('start_time'), isFalse);
    });
  });

  test('uuid v4 format', () {
    expect(
      RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      ).hasMatch(uuid()),
      isTrue,
    );
  });

  // 保证 Completer 等异步工具在测试环境可用。
  test('async sanity', () async {
    final c = Completer<int>();
    scheduleMicrotask(() => c.complete(1));
    expect(await c.future, 1);
  });
}
