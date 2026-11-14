import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:encrypt/encrypt.dart' as aes;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zuoyue/main.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/direct_api_client.dart';
import 'package:zuoyue/src/api/direct_planner.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/api/school_client.dart';
import 'package:zuoyue/src/state/app_state.dart';
import 'package:zuoyue/src/util/time.dart';

import 'support.dart';

class SchoolFixture {
  String date = todayStr();
  final image =
      'data:image/png;base64,${base64Encode(File('test/fixtures/captcha.png').readAsBytesSync())}';
  static const username = '202699999', token = 'school-token-test-only';
  Json? reservation;
  int bookCalls = 0, actionCalls = 0, capCalls = 0;
  bool loseBookResponse = false,
      loseActionResponse = false,
      suppressResult = false,
      blockReads = false,
      blockHistory = false,
      historyAliasesOnly = true,
      skipActionUpdate = false,
      captchaRequired = true,
      includeSeatBuildingId = false,
      expired = false;
  String password = 'pw';
  int loginCalls = 0;
  String? rejectBook, rejectAction;
  final paths = <String>[];
  final actions = <String>[];

  http.Response reply(Object? data) =>
      raw({'status': 'success', 'code': '0', 'data': data});
  http.Response raw(Json j) => http.Response(
    jsonEncode(j),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  Future<http.Response> handle(http.Request r) async {
    final path = r.url.path;
    paths.add(path);
    expect(r.url.host, '127.0.0.1');
    expect(r.followRedirects, isFalse);
    if (path == '/auth/createCaptcha') {
      return raw({'captchaId': 'school-login-cap', 'captchaImage': image});
    }
    if (path != '/rest/v2/settings') {
      final id = r.headers['X-request-id']!,
          date = int.parse(r.headers['X-request-date']!);
      expect(
        r.headers['X-hmac-request-key'],
        schoolSignature(id, date, r.method),
      );
    }
    if (path == '/rest/auth') {
      String decode(String key) =>
          aes.Encrypter(
            aes.AES(
              aes.Key.fromUtf8('server_date_time'),
              mode: aes.AESMode.cbc,
            ),
          ).decrypt(
            aes.Encrypted.fromBase64(
              r.url.queryParameters[key]!.replaceFirst('_encrypt', ''),
            ),
            iv: aes.IV.fromUtf8('client_date_time'),
          );
      loginCalls++;
      expect(decode('username'), username);
      expect(r.headers['username'], r.url.queryParameters['username']);
      expect(r.headers['password'], r.url.queryParameters['password']);
      expect(r.url.queryParameters['answer'], 'abcd');
      if (decode('password') != password) {
        return raw({
          'status': 'fail',
          'code': '12',
          'message': '登录失败: 用户名或密码不正确',
        });
      }
      expired = false;
      return reply({'token': token});
    }
    if (expired && path != '/rest/v2/settings') {
      return raw({
        'status': 'fail',
        'code': '12',
        'message': '登录失败: 用户名或密码不正确',
      });
    }
    if (path != '/rest/v2/settings') {
      expect(
        r.url.queryParameters['token'],
        path == '/cap/checkCaptcha' ? 'booking-token' : token,
      );
      expect(r.headers['Authorization'], token);
    }
    if (path == '/rest/v2/user') {
      return reply({'id': '17', 'username': username, 'name': '测试读者'});
    }
    if (path == '/rest/v2/settings') {
      return reply({
        'minHour': 1,
        'maxHour': 6,
        'isCaptchaOpen': captchaRequired,
        'buildingOpenClose': [
          ['2', '00:00', '24:00'],
        ],
      });
    }
    if (path == '/rest/v2/free/filters') {
      return reply({
        'dates': [date],
        'buildings': [
          [2, '崇山校区图书馆'],
        ],
        'rooms': [
          [29, '三楼理科书库', 2, 3],
        ],
      });
    }
    if (path.startsWith('/rest/v2/room/stats2/')) {
      return reply([
        {
          'roomId': 29,
          'room': '三楼理科书库',
          'floor': 3,
          'maxHour': 6,
          'free': 20,
          'totalSeats': 100,
        },
      ]);
    }
    if (path.startsWith('/rest/v2/room/layoutByDate/')) {
      return reply({
        'id': 29,
        'name': '三楼理科书库',
        'rows': 2,
        'cols': 3,
        'layout': {
          '0': {'type': 'window'},
          '1001': {
            'type': 'seat',
            'name': '64',
            'status': 'FREE',
            'enabled': true,
          },
          '1002': {
            'type': 'seat',
            'name': '65',
            'status': 'BOOKED',
            'enabled': true,
          },
        },
      });
    }
    if (path.startsWith('/rest/v2/searchSeats/')) {
      return reply({
        'seats': {
          'a': {
            'id': 17206,
            'name': '65',
            'type': 'seat',
            'enabled': true,
            'roomId': 29,
            if (includeSeatBuildingId) 'buildingId': 2,
          },
          'b': {
            'id': 17205,
            'name': '64',
            'type': 'seat',
            'enabled': true,
            'roomId': 29,
            if (includeSeatBuildingId) 'buildingId': 2,
          },
        },
      });
    }
    if (path.startsWith('/rest/v2/startTimesForSeat/')) {
      return reply({
        'startTimes': [
          {'id': 630, 'value': '10:30'},
          {'id': 'now', 'value': '现在'},
        ],
      });
    }
    if (path.startsWith('/rest/v2/endTimesForSeat/')) {
      return reply({
        'endTimes': [
          {'id': 720, 'value': '12:00'},
          {'id': 780, 'value': '13:00'},
          {'id': 840, 'value': '14:00'},
        ],
      });
    }
    if (path.startsWith('/cap/captcha/')) {
      capCalls++;
      return raw({
        'status': 'OK',
        'token': 'booking-token',
        'image': image,
        'wordImage': image,
        'wordCheckCount': 3,
      });
    }
    if (path == '/cap/checkCaptcha') {
      expect(
        jsonDecode(utf8.decode(base64Decode(r.url.queryParameters['a']!))),
        [
          {'x': 20, 'y': 30},
          {'x': 100, 'y': 70},
          {'x': 200, 'y': 100},
        ],
      );
      return raw({'status': 'OK'});
    }
    if (path == '/rest/v2/freeBook') {
      bookCalls++;
      expect(r.method, 'POST');
      expect(r.persistentConnection, isFalse);
      final form = Uri.splitQueryString(r.body);
      expect(form['startTime'], '630');
      expect(form['endTime'], '780');
      expect(form['seat'], '17205');
      expect(form['userId'], '17');
      expect(form['username'], username);
      if (rejectBook != null) {
        return raw({'status': 'fail', 'code': '1', 'message': rejectBook});
      }
      if (!suppressResult) {
        reservation = {
          'id': '9001',
          'onDate': date,
          'begin': '10:30',
          'end': '13:00',
          'status': 'RESERVE',
          'location': '崇山校区图书馆3层三楼理科书库，座位号 64',
          'roomId': 29,
          'buildingId': 2,
          'seatId': 17205,
        };
      }
      if (loseBookResponse) {
        blockReads = true;
        throw http.ClientException('lost response');
      }
      return reply(null);
    }
    if (path == '/rest/v2/user/reservations' ||
        path.startsWith('/rest/v2/history/')) {
      if (blockReads) throw http.ClientException('read offline');
      if (path.contains('/history/') && blockHistory) {
        throw http.ClientException('history unavailable');
      }
      if (reservation == null) return reply([]);
      if (path.contains('/history/') && historyAliasesOnly) {
        final day = DateTime.parse(reservation!['onDate'] as String);
        final location = (reservation!['location'] as String).replaceFirst(
          RegExp(r'[，,]\s*座位号\s*'),
          '',
        );
        return reply([
          {
            'id': reservation!['id'],
            'date': '${day.year}-${day.month}-${day.day}',
            'begin': reservation!['begin'],
            'end': reservation!['end'],
            'stat': reservation!['status'],
            'loc': '$location号',
          },
        ]);
      }
      final active = [
        'RESERVE',
        'CHECK_IN',
        'AWAY',
      ].contains(reservation!['status']);
      return reply(path.contains('/history/') || active ? [reservation] : []);
    }
    final action = RegExp(r'^/rest/v2/(checkIn|leave|stop|cancel)/9001$')
        .firstMatch(path);
    if (action != null) {
      actionCalls++;
      actions.add(action[1]!);
      expect(r.persistentConnection, isFalse);
      if (rejectAction != null) {
        return raw({'status': 'fail', 'code': '1', 'message': rejectAction});
      }
      if (!skipActionUpdate) {
        reservation!['status'] = {
          'checkIn': 'CHECK_IN',
          'leave': 'AWAY',
          'stop': 'STOP',
          'cancel': 'CANCEL',
        }[action[1]];
      }
      if (action[1] == 'leave') {
        reservation!['returnDeadline'] = nowUtc()
            .add(const Duration(minutes: 30))
            .toIso8601String();
      }
      if (loseActionResponse) {
        blockReads = true;
        throw http.ClientException('lost response');
      }
      return reply(null);
    }
    throw StateError('Unexpected school endpoint $path');
  }

  SchoolClient client() => SchoolClient(
    base: 'http://127.0.0.1:7792',
    client: MockClient(handle),
    interval: Duration.zero,
    now: () => DateTime.parse('${date}T02:30:00Z'),
  );
  Arrangement get request => Arrangement.defaults()
    ..dateMode = date
    ..startMode = 'fixed'
    ..fixedStart = '10:30'
    ..targets = [Target(buildingId: '2', roomId: '29')];
  Json get body => {
    ...request.toTemplate(),
    'booking_date': date,
    'timezone': 'Asia/Shanghai',
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SchoolFixture fixture;
  late MemoryVault schoolVault, serverVault;
  late MemoryCredentials credentials;
  late AppState state;
  var serverRequests = 0;
  Completer<http.Response>? delayedLogin;
  ApiClient server() => ApiClient(
    serverVault,
    client: MockClient((r) async {
      serverRequests++;
      final path = r.url.path.replaceFirst('/api/v1', '');
      if (path == '/auth/login' && delayedLogin != null) {
        return delayedLogin!.future;
      }
      final data = switch (path) {
        '/capabilities' => {
          'verification_modes': ['manual', 'auto'],
        },
        '/me' => testTokens('server')['user'],
        '/provider-accounts' => {
          'items': [testTokens('server')['provider_account']],
        },
        '/provider-accounts/account-server/overview' => {
          'date': fixture.date,
          'default_preferences': {
            'revision': 1,
            'providers': <String, dynamic>{},
          },
          'current_reservations': [],
          'future_reservations': [],
        },
        _ => {'items': []},
      };
      return http.Response(
        jsonEncode({'ok': true, 'data': data}),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }),
  );
  AppState create() => AppState(
    api: server(),
    directApi: DirectApiClient(
      school: fixture.client(),
      vault: schoolVault,
      credentials: credentials,
    ),
    mode: ServiceMode.manual,
  );
  Future<void> login({String password = 'pw', bool remember = false}) async {
    final ch = await state.createLoginChallenge(SchoolFixture.username);
    await state.login(
      username: SchoolFixture.username,
      password: password,
      remember: remember,
      ch: ch,
      answer: 'abcd',
    );
  }

  Future<void> book() async {
    await state.book(request: fixture.request);
    expect(state.phase, Phase.captcha, reason: state.error);
    await state.capClick(20, 30);
    await state.capClick(100, 70);
    await state.capClick(200, 100);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    fixture = SchoolFixture();
    schoolVault = MemoryVault();
    serverVault = MemoryVault();
    credentials = MemoryCredentials();
    serverRequests = 0;
    delayedLogin = null;
    state = create();
    await state.init();
  });
  tearDown(() => state.dispose());

  test('AES matches the independently captured Node/Go vector', () {
    expect(
      encryptSchoolField('测试 student & pwd'),
      'yDiWJV3CaxKXrzEk4rj9eV4oeNVxgliwufPSimAlKrA=',
    );
    expect(
      schoolSignature(
        '123e4567-e89b-42d3-a456-426614174000',
        1794009600123,
        'post',
      ),
      'b5aa66022d3fbcf0234c95c90ea4a3baa102228760f386a2ffa69eb6e76694ad',
    );
    expect(schoolImageSize(fixture.image), (330, 160));
  });

  test(
    'manual login, booking and every study action use no app server',
    () async {
      expect(state.serverBase, isEmpty);
      expect(state.verifyMode, 'manual');
      await login();
      expect(state.loggedIn, isTrue);
      expect(state.account!.credentialsStored, isFalse);
      await book();
      expect(fixture.bookCalls, 1);
      expect(state.txn, isNull);
      expect(state.reservations.single.end, '13:00');
      await state.doAction(state.reservations.single, 'check-in');
      await state.doAction(state.reservations.single, 'leave');
      expect(state.reservations.single.returnDeadline, isNotNull);
      await state.doAction(state.reservations.single, 'return');
      await state.doAction(state.reservations.single, 'stop');
      expect(fixture.actions, ['checkIn', 'leave', 'checkIn', 'stop']);
      await state.loadRecords();
      expect(state.history.single.status, 'completed');
      expect(state.eventLog, isNotEmpty);
      expect(serverRequests, 0);
      final sp = await SharedPreferences.getInstance();
      expect(
        sp.getKeys().map(sp.get).join(),
        isNot(contains('school-token-test-only')),
      );
      expect(sp.getKeys().map(sp.get).join(), isNot(contains('"password"')));
      await state.logout(silent: true);
      expect(schoolVault.refresh, isNull);
      expect(serverRequests, 0);
    },
  );

  test(
    'longest legal whole-hour end requires explicit shortening consent',
    () async {
      await login();
      final plan = await DirectPlanner(state.directApi.school)
          .plan(fixture.body);
      expect(schoolMap(plan['actual'])['end_minutes'], 780);
      expect(schoolMap(plan['actual'])['start_minutes'], 630);
      final exact = fixture.body;
      exact['fallback'] = {
        ...schoolMap(exact['fallback']),
        'allow_shorter': false,
      };
      await expectLater(
        DirectPlanner(state.directApi.school).plan(exact),
        throwsA(
          isA<ApiError>().having((e) => e.code, 'code', 'NO_SEATS_AVAILABLE'),
        ),
      );
      expect(fixture.bookCalls, 0);
    },
  );

  test(
    'manual seat maps preserve school dimensions and seat availability',
    () async {
      await login();
      await state.openSeats();
      await state.loadSeatRooms();
      await state.openRoom(state.roomsView!.rooms.single);
      final layout = state.layoutView!.layout!;
      expect(layout.rows, 2);
      expect(layout.cols, 3);
      expect(layout.cells[1001]!.name, '64');
      expect(layout.cells[1001]!.free, isTrue);
      expect(layout.cells[1002]!.free, isFalse);
      expect(layout.cells[0]!.type, 'window');
      expect(state.layoutView!.date, fixture.date);
      expect(serverRequests, 0);
    },
  );

  test('manual seat filtering reads school rules, availability and legal time items without the server', () async {
    await login();
    final root = '/provider-accounts/${state.account!.id}/library';
    final settings = await state.api.get('$root/settings') as Json;
    expect(settings['min_duration_minutes'], 60);
    expect(settings['max_duration_minutes'], 360);
    final list = await state.api.get(
      '$root/seats',
      query: {
        'date': fixture.date,
        'start_time': '10:30',
        'end_time': '11:30',
        'building_id': '2',
        'room_id': '29',
      },
    ) as Json;
    expect(
      (list['items'] as List).map((s) => s['id']),
      containsAll(['17205', '17206']),
    );
    final slots = await state.api.get(
      '$root/seats/17205/time-slots',
      query: {'date': fixture.date, 'start_time': '10:30'},
    ) as Json;
    expect(
      slots['start_options'],
      contains(equals({'value': '10:30', 'label': '10:30'})),
    );
    expect(
      slots['end_options'],
      contains(equals({'value': '14:00', 'label': '14:00'})),
    );
    await expectLater(
      state.api.get(
        '$root/seats/17205/time-slots',
        query: {'date': fixture.date, 'start_time': '10:35'},
      ),
      throwsA(
        isA<ApiError>().having((e) => e.code, 'code', 'SEAT_UNAVAILABLE'),
      ),
    );
    expect(serverRequests, 0);
    expect(fixture.bookCalls, 0);
  });

  testWidgets(
    'manual seat maps support adding a visible free seat to preferences',
    (tester) async {
      final semantics = tester.ensureSemantics();
      var disposed = false;
      addTearDown(() {
        if (!disposed) semantics.dispose();
      });
      await tester.runAsync(() async {
        await login();
        await state.openSeats();
        await state.loadSeatRooms();
        await state.openRoom(state.roomsView!.rooms.single);
      });
      await tester.pumpWidget(ZuoyueApp(state: state));
      await tester.pump(const Duration(milliseconds: 800));
      final seat = find.bySemanticsLabel(RegExp(r'^64 号可预约(?:\n|$)'));
      expect(seat, findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(r'^65 号可预约(?:\n|$)')), findsNothing);
      await tester.tap(seat);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      final add = find.text('加入预约偏好');
      await tester.ensureVisible(add);
      await tester.tap(add);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(state.page, 'prefs');
      expect(state.editor!.targets.first.seatNames, ['64']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
      semantics.dispose();
      disposed = true;
    },
  );

  test(
    'lost booking response recovers after client recreation without resending',
    () async {
      await login();
      fixture.loseBookResponse = true;
      await book();
      expect(state.txn, isNotNull);
      expect(state.phase, Phase.syncing);
      state.dispose();
      state = create();
      await state.init();
      expect(state.txn, isNotNull);
      expect(fixture.bookCalls, 1);
      fixture.blockReads = false;
      await state.syncTxn();
      expect(state.txn, isNull);
      expect(state.reservations.single.status, 'reserved');
      expect(fixture.bookCalls, 1);
    },
  );

  test('empty reservation response preserves unknown booking and prevents another write', () async {
    await login();
    fixture.loseBookResponse = true;
    fixture.suppressResult = true;
    await book();
    fixture.blockReads = false;
    await state.syncTxn();
    await state.retryUncertain();
    expect(state.txn, isNotNull);
    expect(fixture.bookCalls, 1);
    expect(await state.switchService(ServiceMode.automatic), isFalse);
    await state.book(request: fixture.request);
    expect(fixture.bookCalls, 1);
  });

  test(
    'lost GET action response recovers from school status without resending',
    () async {
      await login();
      await book();
      fixture.loseActionResponse = true;
      await state.doAction(state.reservations.single, 'check-in');
      expect(state.actionBusy, isTrue);
      expect(fixture.actionCalls, 1);
      state.dispose();
      state = create();
      await state.init();
      fixture.blockReads = false;
      await state.syncReservation(Reservation.from({'id': 'school_9001'}));
      expect(state.actionBusy, isFalse);
      expect(state.reservations.single.status, 'in_use');
      expect(fixture.actionCalls, 1);
    },
  );

  test('cancellation with history aliases permits the next booking', () async {
    await login();
    await book();
    await state.doAction(state.reservations.single, 'cancel');
    expect(state.actionBusy, isFalse);
    await state.loadRecords();
    expect(state.history.single.status, 'cancelled');
    expect(state.history.single.date, fixture.date);
    expect(state.history.single.roomName, '三楼理科书库');
    expect(state.history.single.seatName, '64');
    await book();
    expect(state.reservations.single.status, 'reserved');
    expect(fixture.bookCalls, 2);
    expect(fixture.actions, ['cancel']);
  });

  test('school history locations preserve rooms and seat numbers', () {
    final school = fixture.client();
    addTearDown(school.dispose);
    for (final row in [
      ('崇山校区图书馆3层三楼理科书库117号', '三楼理科书库', '117', '2', '29'),
      ('崇山校区图书馆2层二楼书库北9号', '二楼书库北', '9', '2', '12'),
      ('崇山校区图书馆3层三楼理科书库，座位号 64', '三楼理科书库', '64', '2', '29'),
      ('蒲河校区图书馆5层5楼阅览室, 座位号 9', '5楼阅览室', '9', '1', '27'),
      ('蒲河校区图书馆7层70464号', '704', '64', '1', '3'),
      ('蒲河校区图书馆7层706117号', '706', '117', '1', '4'),
      ('蒲河校区图书馆7层7089号', '708', '9', '1', '2'),
      ('崇山校区图书馆三楼理科书库117号', '三楼理科书库', '117', '2', '29'),
      ('崇山校区图书馆3层新增阅览室117号', '新增阅览室', '117', '', ''),
    ]) {
      final value = school.normalizeReservation({
        'id': 75,
        'date': '2026-11-7',
        'begin': 540,
        'end': 660,
        'stat': 'CANCEL',
        'loc': row.$1,
      });
      expect(value['room_name'], row.$2, reason: row.$1);
      expect(value['seat_name'], row.$3, reason: row.$1);
      expect(value['building_id'], row.$4, reason: row.$1);
      expect(value['room_id'], row.$5, reason: row.$1);
      expect(value['booking_date'], '2026-11-07');
      expect(value['status'], 'cancelled');
      expect(value['start_time'], '09:00');
      expect(value['end_time'], '11:00');
    }
    final explicit = school.normalizeReservation({
      'id': 76,
      'loc': '崇山校区图书馆3层三楼理科书库117号',
      'roomName': '三楼智慧研修空间',
      'seatName': '9',
    });
    expect(explicit['room_name'], '三楼智慧研修空间');
    expect(explicit['seat_name'], '9');
  });

  test(
    'acknowledged cancellation does not wait for unavailable history',
    () async {
      await login();
      await book();
      fixture.blockHistory = true;
      await state.doAction(state.reservations.single, 'cancel');
      expect(state.actionBusy, isFalse);
      expect(state.lastTicket?.status, 'cancelled');
      await book();
      expect(state.reservations.single.status, 'reserved');
      expect(fixture.bookCalls, 2);
      expect(fixture.actionCalls, 1);
    },
  );

  test(
    'lost cancellation recovers from alias-only history without repeating it',
    () async {
      await login();
      await book();
      fixture.loseActionResponse = true;
      await state.doAction(state.reservations.single, 'cancel');
      expect(state.actionBusy, isTrue);
      state.dispose();
      state = create();
      await state.init();
      fixture.blockReads = false;
      await state.syncReservation(Reservation.from({'id': 'school_9001'}));
      expect(state.actionBusy, isFalse);
      expect(state.lastTicket?.status, 'cancelled');
      expect(fixture.actions, ['cancel']);
      fixture.loseActionResponse = false;
      await book();
      expect(fixture.bookCalls, 2);
    },
  );

  test(
    'pending cancellation survives loss of the page command cache',
    () async {
      await login();
      await book();
      fixture.loseActionResponse = true;
      await state.doAction(state.reservations.single, 'cancel');
      final preferences = await SharedPreferences.getInstance();
      await preferences.remove('manual.actionCommand');
      state.dispose();
      state = create();
      await state.init();
      expect(state.actionBusy, isTrue);
      expect(state.pendingActionName, '取消预约');
      fixture.blockReads = false;
      await state.queryPendingAction();
      expect(state.actionBusy, isFalse);
      expect(state.lastTicket?.status, 'cancelled');
      expect(fixture.actions, ['cancel']);
    },
  );

  test(
    'current reservation proof works when history cannot be loaded',
    () async {
      await login();
      await book();
      fixture.loseActionResponse = true;
      await state.doAction(state.reservations.single, 'check-in');
      fixture.blockReads = false;
      fixture.blockHistory = true;
      await state.queryPendingAction();
      expect(state.actionBusy, isFalse);
      expect(state.reservations.single.status, 'in_use');
      expect(fixture.actions, ['checkIn']);
    },
  );

  test(
    'school rejection releases the action without changing the seat',
    () async {
      await login();
      await book();
      fixture.rejectAction = '退座次数已用完';
      await state.doAction(state.reservations.single, 'cancel');
      expect(state.actionBusy, isFalse);
      expect(state.reservations.single.status, 'reserved');
      expect(state.lastTicket?.status, isNot('cancelled'));
      expect(fixture.actions, ['cancel']);
    },
  );

  test('two quick cancellation taps submit only one school write', () async {
    await login();
    await book();
    final reservation = state.reservations.single;
    await Future.wait([
      state.doAction(reservation, 'cancel'),
      state.doAction(reservation, 'cancel'),
    ]);
    expect(state.actionBusy, isFalse);
    expect(fixture.actions, ['cancel']);
  });

  testWidgets(
    'unknown cancellation exposes a working query button on the empty home',
    (tester) async {
      tester.view.physicalSize = const Size(360, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        await login();
        await book();
        fixture.loseActionResponse = true;
        await state.doAction(state.reservations.single, 'cancel');
      });
      await tester.pumpWidget(ZuoyueApp(state: state));
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.text('查询结果'), findsOneWidget);
      final button = find.widgetWithText(TextButton, '查询结果');
      expect(tester.widget<TextButton>(button).onPressed, isNotNull);
      expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
      fixture.blockReads = false;
      await tester.runAsync(() async {
        await tester.tap(button);
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (state.actionBusy && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(state.actionBusy, isFalse);
      expect(find.text('查询结果'), findsNothing);
      expect(fixture.actions, ['cancel']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'unconfirmed action remains queryable without repeating cancellation',
    () async {
      await login();
      await book();
      fixture.skipActionUpdate = true;
      fixture.loseActionResponse = true;
      await state.doAction(state.reservations.single, 'cancel');
      fixture.blockReads = false;
      await state.queryPendingAction();
      await state.queryPendingAction();
      expect(state.actionBusy, isTrue);
      expect(await state.switchService(ServiceMode.automatic), isFalse);
      expect(fixture.actions, ['cancel']);
    },
  );

  test(
    'definite school rejection releases booking for another manual attempt',
    () async {
      await login();
      fixture.rejectBook = '座位已被预约';
      await book();
      expect(state.txn, isNull);
      expect(state.phase, Phase.editing);
      expect(state.error, isNotEmpty);
      fixture.rejectBook = null;
      await book();
      expect(state.reservations.single.status, 'reserved');
      expect(fixture.bookCalls, 2);
    },
  );

  test(
    'school without booking captcha still uses durable direct submission',
    () async {
      await login();
      fixture.captchaRequired = false;
      await state.book(request: fixture.request);
      expect(fixture.capCalls, 0);
      expect(fixture.bookCalls, 1);
      expect(state.reservations.single.status, 'reserved');
      expect(serverRequests, 0);
    },
  );

  test(
    'manual and automatic sessions and preferences remain independent',
    () async {
      await login();
      final manual = fixture.request..hours = 2;
      expect(
        await state.savePrefs(manual, dateMode: 'today', verify: 'manual'),
        isTrue,
      );
      await state.serverApi.adoptTokens(testTokens('server'));
      state.serverApi.base = 'https://server.example';
      expect(await state.switchService(ServiceMode.automatic), isTrue);
      state.events.stop();
      expect(state.account!.id, 'account-server');
      expect(state.defaults.hours, 3);
      expect(state.serverApi.hasSession, isTrue);
      expect(await state.switchService(ServiceMode.manual), isTrue);
      expect(state.account!.id, 'direct_lnu_17');
      expect(state.defaults.hours, 2);
      expect(state.loggedIn, isTrue);
      await state.logout(silent: true);
      expect(state.serverApi.hasSession, isTrue);
    },
  );

  test('seat ranking respects room and user seat order', () {
    final target = Target(
      buildingId: '2',
      roomId: '29',
      seatNames: ['65', '64'],
    );
    final seats = [
      {
        'id': '1',
        'name': '64',
        'roomId': '29',
        'buildingId': '2',
        'enabled': true,
      },
      {
        'id': '2',
        'name': '65',
        'roomId': '29',
        'buildingId': '2',
        'enabled': true,
      },
      {
        'id': '3',
        'name': '65',
        'roomId': '30',
        'buildingId': '2',
        'enabled': true,
      },
    ];
    expect(
      DirectPlanner(state.directApi.school)
          .rank(seats, target)
          .map((s) => s['id']),
      ['2', '1'],
    );
  });

  test(
    'direct seat filters keep school seats that omit the building ID',
    () async {
      fixture.date = shiftDate(todayStr(), 1);
      await login();
      state.defaults.targets = [Target(buildingId: '2', roomId: '29')];
      state.draft = fixture.request;
      final saved = jsonEncode(state.defaults.toJson());
      await state.openSeats();
      await state.searchSeats();
      expect(state.seatSearchError, isEmpty);
      expect(state.seatOptions.map((s) => s.name), ['64', '65']);
      expect(state.seatOptions.map((s) => s.room.buildingId).toSet(), {'2'});
      expect(state.seatOptions.map((s) => s.end).toSet(), {'14:00'});
      expect(jsonEncode(state.defaults.toJson()), saved);
      final data = await state.directApi.get(
        '/provider-accounts/${state.account!.id}/library/seats',
        query: {
          'date': fixture.date,
          'building_id': '2',
          'room_id': '29',
          'start_time': '10:30',
          'end_time': '11:30',
        },
      ) as Json;
      expect((data['items'] as List).map((s) => s['building_id']).toSet(), {
        '2',
      });
      await state.bookSeatOption(state.seatOptions.first);
      expect(state.phase, Phase.captcha, reason: state.error);
      expect(state.txn!.plan.actual.seatName, '64');
      expect(state.txn!.plan.actual.end, '14:00');
      expect(fixture.bookCalls, 0);
      expect(serverRequests, 0);
    },
  );

  test('late server login cannot replace the active manual session', () async {
    await login();
    state.serverApi.base = 'https://server.example';
    expect(await state.switchService(ServiceMode.automatic), isTrue);
    delayedLogin = Completer<http.Response>();
    final pending = state.login(
      username: 'server-user',
      password: 'pw',
      remember: false,
    );
    final check = expectLater(
      pending,
      throwsA(isA<ApiError>().having((e) => e.code, 'code', 'SESSION_CHANGED')),
    );
    await Future<void>.delayed(Duration.zero);
    expect(await state.switchService(ServiceMode.manual), isTrue);
    delayedLogin!.complete(
      http.Response(
        jsonEncode({'ok': true, 'data': testTokens('late')}),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
    await check;
    expect(state.account!.id, 'direct_lnu_17');
    expect(state.loggedIn, isTrue);
    expect(state.serverApi.hasSession, isFalse);
  });

  test('corrupt journal stays intact and blocks writing while the app remains usable', () async {
    await login();
    final sp = await SharedPreferences.getInstance();
    await sp.setString('direct.journal.direct_lnu_17', '{broken');
    state.dispose();
    state = create();
    await state.init();
    expect(state.ready, isTrue);
    expect(state.loadError, isNotEmpty);
    await state.book(request: fixture.request);
    expect(fixture.bookCalls, 0);
    expect(sp.getString('direct.journal.direct_lnu_17'), '{broken');
  });

  group('saved school password', () {
    test('accepted password is kept only in secure storage', () async {
      await login(remember: true);
      expect(credentials.username, SchoolFixture.username);
      expect(credentials.password, 'pw');
      expect(state.account!.credentialsStored, isTrue);
      expect(state.hasSavedPassword(SchoolFixture.username), isTrue);
      expect(state.hasSavedPassword('someone-else'), isFalse);
      final sp = await SharedPreferences.getInstance();
      expect(sp.getKeys().map(sp.get).join(), isNot(contains('"password"')));

      // 冷启动后仍记得密码；退出登录也保留，方便下次只输验证码。
      state.dispose();
      state = create();
      await state.init();
      expect(state.hasSavedPassword(SchoolFixture.username), isTrue);
      await state.logout(silent: true);
      expect(credentials.password, 'pw');
      expect(state.hasSavedPassword(SchoolFixture.username), isTrue);
    });

    test('opting out does not store and forgets an older password', () async {
      credentials
        ..username = SchoolFixture.username
        ..password = 'old';
      state.dispose();
      state = create();
      await state.init();
      await login(remember: false);
      expect(credentials.password, isNull);
      expect(state.account!.credentialsStored, isFalse);
    });

    test('wrong password is never saved', () async {
      await expectLater(
        login(password: 'wrong', remember: true),
        throwsA(isA<ApiError>()),
      );
      expect(credentials.saves, 0);
      expect(state.loggedIn, isFalse);
    });

    test(
      'expired session restores with only the captcha, then books',
      () async {
        await login(remember: true);
        fixture.expired = true;
        await state.refresh();
        expect(state.schoolExpired, isTrue);
        expect(state.notice, contains('输入验证码'));

        // 点击找座：先恢复登录（不再输入密码），随后自动继续找座和预约验证码。
        await state.book(request: fixture.request);
        expect(state.resume, isNotNull);
        final ch = await state.createLoginChallenge(SchoolFixture.username);
        await state.relogin(ch: ch, answer: 'abcd');
        expect(state.schoolExpired, isFalse);
        expect(fixture.loginCalls, 2);
        expect(state.phase, Phase.captcha, reason: state.error);
        await state.capClick(20, 30);
        await state.capClick(100, 70);
        await state.capClick(200, 100);
        expect(fixture.bookCalls, 1);
        expect(state.reservations, hasLength(1));
      },
    );

    test('a saved password the school rejects is reported but kept', () async {
      await login(remember: true);
      fixture
        ..expired = true
        ..password = 'changed';
      await state.refresh();
      final ch = await state.createLoginChallenge(SchoolFixture.username);
      await expectLater(
        state.relogin(ch: ch, answer: 'abcd'),
        throwsA(
          isA<ApiError>().having(
            (e) => e.code,
            'code',
            'SAVED_PASSWORD_REJECTED',
          ),
        ),
      );
      // 学校对连续失败限制也返回同样的错误，所以不自动删除旧密码。
      expect(credentials.password, 'pw');
      final next = await state.createLoginChallenge(SchoolFixture.username);
      await state.relogin(
        password: 'changed',
        ch: next,
        answer: 'abcd',
        remember: true,
      );
      expect(credentials.password, 'changed');
      expect(state.schoolExpired, isFalse);
    });

    test('turning the switch off deletes the local password', () async {
      await login(remember: true);
      expect(await state.setRemember(false), isTrue);
      expect(credentials.password, isNull);
      expect(state.account!.credentialsStored, isFalse);
      final ch = await state.createLoginChallenge(SchoolFixture.username);
      expect(
        await state.setRemember(true, password: 'pw', ch: ch, answer: 'abcd'),
        isTrue,
      );
      expect(credentials.password, 'pw');
      expect(state.account!.credentialsStored, isTrue);
    });
  });
}
