import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/state/app_state.dart';
import 'package:zuoyue/src/util/time.dart';

import 'support.dart';

http.Response envelope(Object? data, {int status = 200}) => http.Response(
  jsonEncode({
    'ok': true,
    'data': data,
    'server_time': DateTime.now().toUtc().toIso8601String(),
  }),
  status,
  headers: {'content-type': 'application/json'},
);

http.Response failure(String code, int status) => http.Response(
  jsonEncode({
    'ok': false,
    'error': {'code': code, 'message': '测试错误', 'retryable': status >= 500},
  }),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Future<http.Response> defaults(http.Request request) async {
  final path = request.url.path;
  if (path.endsWith('/capabilities')) {
    return envelope({
      'verification_modes': ['manual', 'auto'],
      'limits': {},
    });
  }
  if (path.endsWith('/overview')) {
    return envelope({
      'date': todayStr(),
      'current_reservations': [],
      'future_reservations': [],
      'available_dates': [todayStr(), shiftDate(todayStr(), 1)],
      'default_preferences': {
        'revision': 1,
        'providers': {'lnu': Arrangement.defaults().toTemplate()},
      },
    });
  }
  if (path.endsWith('/library/filters')) {
    return envelope({
      ...Catalog.fallback.toJson(),
      'dates': [todayStr()],
    });
  }
  return envelope({'items': [], 'next_cursor': null});
}

Reservation reservation() => Reservation.from({
  'id': 'reservation-1',
  'booking_date': todayStr(),
  'building_id': '2',
  'building_name': '崇山',
  'room_id': '29',
  'room_name': '三楼理科书库',
  'seat_name': '64',
  'start_time': '10:00',
  'end_time': '12:00',
  'status': 'reserved',
  'allowed_actions': ['check-in', 'cancel'],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppState state;
  late MemoryVault vault;
  late SharedPreferences prefs;
  late Future<http.Response> Function(http.Request) handle;

  ApiClient client() =>
      ApiClient(vault, client: MockClient((request) => handle(request)))
        ..base = 'http://127.0.0.1:1';

  setUp(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({
      'base': 'http://127.0.0.1:1',
      'dateMode': 'today',
      'verify': 'auto',
    });
    prefs = await SharedPreferences.getInstance();
    vault = MemoryVault();
    handle = defaults;
    state = AppState(api: client());
    await state.init();
    await state.api.adoptTokens(testTokens());
  });
  tearDown(() => state.dispose());

  test('booking intent is saved before sending and uncertain retries keep one plan and key', () async {
    var plans = 0;
    final keys = <String>[];
    handle = (request) async {
      if (request.url.path.endsWith('/booking-plans')) {
        plans++;
        return envelope({
          'id': 'plan-1',
          'revision': 1,
          'actual': {
            'booking_date': todayStr(),
            'room_id': '29',
            'seat_name': '64',
            'start_time': '10:00',
            'end_time': '12:00',
          },
        });
      }
      if (request.url.path.endsWith('/booking-attempts') &&
          request.method == 'POST') {
        final saved = jsonDecode(prefs.getString('txn')!) as Map;
        expect(saved['sent'], isTrue);
        expect(saved['idem'], request.headers['Idempotency-Key']);
        keys.add(request.headers['Idempotency-Key']!);
        if (keys.length == 1) throw http.ClientException('response lost');
        return envelope({
          'id': 'attempt-1',
          'status': 'reconciling',
        }, status: 202);
      }
      if (request.url.path.endsWith('/booking-attempts/attempt-1')) {
        return envelope({'id': 'attempt-1', 'status': 'reconciling'});
      }
      return defaults(request);
    };
    await state.book(mode: 'manual');
    expect(state.phase, Phase.uncertain);
    final original = state.txn;
    await state.retryUncertain();
    expect(state.txn, same(original));
    expect(state.txn!.attemptId, 'attempt-1');
    expect(plans, 1);
    expect(keys.length, 2);
    expect(keys.toSet().length, 1);
  });

  test('a gateway error after attempt creation preserves the unknown booking intent', () async {
    handle = (request) async {
      if (request.url.path.endsWith('/booking-plans')) {
        return envelope({'id': 'plan-1', 'revision': 1, 'actual': {}});
      }
      if (request.url.path.endsWith('/booking-attempts')) {
        return failure('INTERNAL_ERROR', 502);
      }
      return defaults(request);
    };
    await state.book(mode: 'manual');
    expect(state.phase, Phase.uncertain);
    expect(state.txn, isNotNull);
    expect(prefs.getString('txn'), isNotNull);
  });

  test('a previous account refresh cannot block or overwrite a new account overview', () async {
    final entered = Completer<void>(), release = Completer<void>();
    handle = (request) async {
      if (request.url.path.endsWith('/account-1/overview')) {
        entered.complete();
        await release.future;
      }
      if (request.url.path.endsWith('/account-new/overview')) {
        return envelope({
          'date': '2030-01-01',
          'current_reservations': [],
          'future_reservations': [],
          'default_preferences': {},
        });
      }
      return defaults(request);
    };
    final oldRefresh = state.refresh();
    await entered.future;
    await state.logout(silent: true);
    await state.api.adoptTokens(testTokens('new'));
    try {
      final current = await state.refresh().timeout(const Duration(seconds: 1));
      expect(current!.date, '2030-01-01');
    } finally {
      release.complete();
    }
    await oldRefresh;
    expect(state.overview!.date, '2030-01-01');
    expect(state.account!.id, 'account-new');
  });

  test(
    'record requests are shared and cannot block or overwrite a new account',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      handle = (request) async {
        if (request.url.path.endsWith('/reservations/history')) {
          if (request.url.queryParameters['account_id'] == 'account-1') {
            entered.complete();
            await release.future;
          }
          return envelope({
            'items': [
              {
                ...reservation().toJson(),
                'id': 'record-new',
                'status': 'completed',
              },
            ],
          });
        }
        return defaults(request);
      };
      final oldRecords = state.loadRecords();
      expect(identical(state.loadRecords(), oldRecords), isTrue);
      await entered.future;
      await state.logout(silent: true);
      expect(state.recordsLoading, isFalse);
      await state.api.adoptTokens(testTokens('new'));
      try {
        await state.loadRecords().timeout(const Duration(seconds: 1));
        expect(state.history.single.id, 'record-new');
      } finally {
        release.complete();
      }
      await oldRecords;
      expect(state.history.single.id, 'record-new');
      expect(state.recordsLoaded, isTrue);
      expect(state.recordsLoading, isFalse);
      expect(state.account!.id, 'account-new');
    },
  );

  test(
    'reservation operation resumes after restart without a new idempotency key',
    () async {
      final keys = <String>[];
      handle = (request) async {
        if (request.url.path.endsWith('/actions/check-in')) {
          final saved = jsonDecode(prefs.getString('actionCommand')!) as Map;
          expect(saved['idem'], request.headers['Idempotency-Key']);
          keys.add(request.headers['Idempotency-Key']!);
          if (keys.length == 1) {
            throw http.ClientException('response lost after acceptance');
          }
          return envelope({
            'id': 'operation-1',
            'action': 'check-in',
            'status': 'succeeded',
          }, status: 202);
        }
        return defaults(request);
      };
      await state.doAction(reservation(), 'check-in');
      expect(state.actionBusy, isTrue);
      expect(prefs.getString('actionCommand'), isNotNull);
      state.dispose();
      state = AppState(api: client());
      await state.init();
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (state.actionBusy && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(state.actionBusy, isFalse);
      expect(keys.length, 2);
      expect(keys.toSet().length, 1);
      expect(prefs.getString('actionCommand'), isNull);
    },
  );

  test(
    'a lost task response is replayed with its original date and time',
    () async {
      final requests = <http.Request>[];
      handle = (request) async {
        if (request.url.path.endsWith('/tasks') && request.method == 'POST') {
          expect(prefs.getString('taskCommand'), isNotNull);
          requests.add(request);
          if (requests.length == 1) throw http.ClientException('response lost');
          return envelope({'id': 'task-1', 'status': 'scheduled'}, status: 201);
        }
        return defaults(request);
      };
      await state.runTaskNow(offset: 1, start: '08:00');
      expect(state.taskSubmissionPending, isTrue);
      await state.runTaskNow(offset: 0, start: '14:00');
      expect(state.taskSubmissionPending, isFalse);
      expect(requests[0].body, requests[1].body);
      expect(
        requests[0].headers['Idempotency-Key'],
        requests[1].headers['Idempotency-Key'],
      );
      expect(
        (jsonDecode(requests[1].body) as Map)['arrangement']['booking_date'],
        shiftDate(todayStr(), 1),
      );
    },
  );

  test('a lost schedule response cannot create a second rule or change the frozen intent', () async {
    final requests = <http.Request>[];
    handle = (request) async {
      if (request.url.path.endsWith('/schedules') && request.method == 'POST') {
        expect(prefs.getString('scheduleCommand'), isNotNull);
        requests.add(request);
        if (requests.length == 1) throw http.ClientException('response lost');
        return envelope({
          ...jsonDecode(request.body) as Map,
          'id': 'schedule-1',
          'revision': 1,
        }, status: 201);
      }
      return defaults(request);
    };
    expect(
      await state.saveSchedule(
        enabled: true,
        weekdays: [1, 2],
        start: '08:00',
        end: '11:30',
      ),
      isFalse,
    );
    expect(state.scheduleSubmissionPending, isTrue);
    expect(
      await state.saveSchedule(
        enabled: true,
        weekdays: [7],
        start: '14:00',
        end: '16:00',
      ),
      isTrue,
    );
    expect(state.scheduleSubmissionPending, isFalse);
    expect(requests[0].body, requests[1].body);
    expect(
      requests[0].headers['Idempotency-Key'],
      requests[1].headers['Idempotency-Key'],
    );
    expect(state.schedule!.schoolOpening, isTrue);
    expect(state.schedule!.weekdays, [1, 2]);
    expect(state.schedule!.endTime, '11:30');
    expect(state.scheduleStart, '08:00');
  });

  test(
    'adding a seat honors the room limit without discarding the seat page',
    () async {
      state.caps = Capabilities(
        modes: ['manual', 'auto'],
        minMinutes: 60,
        maxMinutes: 360,
        maxTargets: 2,
        maxWindowSeconds: 600,
      );
      state.go('home', 'seats');
      state.preferSeat('2', '11', '64');
      expect(state.page, 'seats');
      expect(state.editor, isNull);
      expect(state.toasts.last.message, '最多添加 2 个房间，请先删除一个');
      state.preferSeat('2', '29', '64');
      expect(state.page, 'prefs');
      expect(state.editor!.targets, hasLength(2));
      expect(state.editor!.targets.first.seatNames, ['64']);
    },
  );

  test('preferences above the room limit never reach the backend', () async {
    state.caps = Capabilities(
      modes: ['manual', 'auto'],
      minMinutes: 60,
      maxMinutes: 360,
      maxTargets: 2,
      maxWindowSeconds: 600,
    );
    var writes = 0;
    handle = (request) async {
      if (request.method == 'PUT' &&
          request.url.path.endsWith('/me/preferences')) {
        writes++;
        return envelope({'revision': 2, ...jsonDecode(request.body) as Json});
      }
      return defaults(request);
    };
    final edited = state.defaults.copy()
      ..targets.add(Target(buildingId: '2', roomId: '11'));
    expect(
      await state.savePrefs(edited, dateMode: 'today', verify: 'auto'),
      isFalse,
    );
    expect(writes, 0);
    expect(state.defaults.targets, hasLength(2));
    expect(state.saving, isFalse);
    expect(state.toasts.last.message, '最多添加 2 个房间');
  });

  test('a failed preference save leaves local defaults untouched', () async {
    handle = (request) =>
        request.method == 'PUT' && request.url.path.endsWith('/me/preferences')
        ? Future.value(failure('INVALID_ARGUMENT', 422))
        : defaults(request);
    final edited = state.defaults.copy()..hours = 1;
    expect(
      await state.savePrefs(edited, dateMode: 'tomorrow', verify: 'manual'),
      isFalse,
    );
    expect(state.dateModePref, 'today');
    expect(state.verifyPref, 'auto');
    expect(state.defaults.hours, 3);
    expect(prefs.getString('dateMode'), 'today');
    expect(prefs.getString('verify'), 'auto');
  });

  for (final operation in ['task', 'schedule']) {
    test(
      'a stale $operation response cannot unlock a new account save',
      () async {
        final oldEntered = Completer<void>(), oldRelease = Completer<void>();
        final newEntered = Completer<void>(), newRelease = Completer<void>();
        handle = (request) async {
          if (request.method == 'POST' &&
              request.url.path.endsWith('/${operation}s')) {
            oldEntered.complete();
            await oldRelease.future;
            throw ApiError('NETWORK', '旧请求失败', retryable: true);
          }
          if (request.method == 'PUT' &&
              request.url.path.endsWith('/me/preferences')) {
            newEntered.complete();
            await newRelease.future;
            return envelope({
              'revision': 2,
              ...jsonDecode(request.body) as Json,
            });
          }
          return defaults(request);
        };
        final Future<void> old;
        if (operation == 'task') {
          old = state.runTaskNow(offset: 1, start: '08:00');
        } else {
          old = state
              .saveSchedule(
                enabled: true,
                weekdays: [1],
                start: '08:00',
                end: '11:00',
              )
              .then((_) {});
        }
        await oldEntered.future;
        await state.logout(silent: true);
        await state.api.adoptTokens(testTokens('new'));
        final next = state.savePrefs(
          state.defaults.copy()..hours = 2,
          dateMode: 'today',
          verify: 'auto',
        );
        await newEntered.future;
        oldRelease.complete();
        await old;
        final stillSaving = state.saving;
        final staleToasts = state.toasts
            .where((toast) => toast.message == '旧请求失败')
            .toList();
        newRelease.complete();
        expect(await next, isTrue);
        expect(stillSaving, isTrue);
        expect(staleToasts, isEmpty);
        expect(state.saving, isFalse);
        expect(state.defaults.hours, 2);
      },
    );
  }

  test(
    'a retried preference save keeps the originally submitted settings',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final requests = <Json>[];
      handle = (request) async {
        if (request.url.path.endsWith('/me/preferences')) {
          if (request.method == 'PUT') {
            final body = jsonDecode(request.body) as Json;
            requests.add(body);
            if (requests.length == 1) {
              entered.complete();
              await release.future;
              return failure('REVISION_CONFLICT', 409);
            }
            return envelope({'revision': 3, ...body});
          }
          return envelope({'revision': 2, 'providers': {}});
        }
        return defaults(request);
      };
      final edited = state.defaults.copy()..hours = 1;
      final save = state.savePrefs(
        edited,
        dateMode: 'tomorrow',
        verify: 'manual',
      );
      await entered.future;
      edited.hours = 6;
      edited.targets.clear();
      release.complete();
      expect(await save, isTrue);
      expect(requests, hasLength(2));
      expect(requests.last, requests.first);
      expect(state.defaults.hours, 1);
      expect(state.defaults.targets, hasLength(2));
    },
  );

  test(
    'preferences can be saved after logging in again without losing edits',
    () async {
      final requests = <http.Request>[];
      handle = (request) async {
        if (request.method == 'PUT' &&
            request.url.path.endsWith('/me/preferences')) {
          requests.add(request);
          return envelope({'revision': 2, ...jsonDecode(request.body) as Json});
        }
        return defaults(request);
      };
      await state.logout(silent: true);
      final edited = Arrangement.defaults()..hours = 2;
      expect(
        await state.savePrefs(edited, dateMode: 'tomorrow', verify: 'manual'),
        isFalse,
      );
      expect(state.resume, isNotNull);
      expect(requests, isEmpty);
      await state.api.adoptTokens(testTokens('new'));
      final resume = state.resume!;
      state.resume = null;
      await resume();
      expect(requests, hasLength(1));
      expect(state.defaults.hours, 2);
      expect(state.dateModePref, 'tomorrow');
    },
  );

  test(
    'a forced room refresh wins over an older request for the same date',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      var requests = 0;
      handle = (request) async {
        if (request.url.path.endsWith('/library/rooms')) {
          final current = ++requests;
          if (current == 1) {
            entered.complete();
            await release.future;
          }
          return envelope({
            'items': [
              {
                ...Catalog.fallback.rooms.first.toJson(),
                'statistics': {'free': current, 'totalSeats': 100},
              },
            ],
          });
        }
        return defaults(request);
      };
      state.seatBuilding = '2';
      final old = state.loadSeatRooms();
      await entered.future;
      await state.loadSeatRooms(force: true);
      expect(state.roomsView!.rooms.single.free, 2);
      release.complete();
      await old;
      expect(state.roomsView!.rooms.single.free, 2);
      expect(state.draftRoomStats()!.free, 2);
    },
  );

  test(
    'a reopened seat map keeps the newest result for the same room',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      var requests = 0;
      handle = (request) async {
        if (request.url.path.endsWith('/layout')) {
          final current = ++requests;
          if (current == 1) {
            entered.complete();
            await release.future;
          }
          return envelope({
            'date': state.today,
            'layout': {'rows': 1, 'cols': 1, 'name': 'layout-$current'},
          });
        }
        return defaults(request);
      };
      final room = Catalog.fallback.rooms.first;
      final old = state.openRoom(room);
      await entered.future;
      state.go('home');
      await state.openRoom(room);
      expect(state.layoutView!.layout!.name, 'layout-2');
      release.complete();
      await old;
      expect(state.layoutView!.layout!.name, 'layout-2');
    },
  );

  test('a late room error cannot mark a new account as expired', () async {
    final entered = Completer<void>(), release = Completer<void>();
    handle = (request) async {
      if (request.url.path.endsWith('/layout')) {
        entered.complete();
        await release.future;
        throw ApiError('CREDENTIAL_REQUIRED', '旧账号已失效', status: 422);
      }
      return defaults(request);
    };
    final old = state.openRoom(Catalog.fallback.rooms.first);
    await entered.future;
    await state.logout(silent: true);
    await state.api.adoptTokens(testTokens('new'));
    release.complete();
    await old;
    expect(state.account!.id, 'account-new');
    expect(state.schoolExpired, isFalse);
    expect(state.noticeLogin, isFalse);
    expect(state.toasts.where((item) => item.message == '旧账号已失效'), isEmpty);
  });

  test('schedule loading failures remain retryable', () async {
    var loads = 0;
    handle = (request) async {
      if (request.method == 'GET' &&
          request.url.path.endsWith('/schedules') &&
          ++loads == 1) {
        return failure('PROVIDER_UNAVAILABLE', 503);
      }
      return defaults(request);
    };
    await state.loadSchedule();
    expect(state.scheduleLoaded, isFalse);
    expect(state.scheduleError, isNotEmpty);
    await state.loadSchedule(force: true);
    expect(state.scheduleLoaded, isTrue);
    expect(state.scheduleError, isEmpty);
  });

  test(
    'a failed plan from a previous login cannot erase the new booking',
    () async {
      await state.loadCaps();
      final entered = Completer<void>(), release = Completer<void>();
      var plans = 0;
      handle = (request) async {
        if (request.url.path.endsWith('/booking-plans')) {
          if (++plans == 1) {
            entered.complete();
            await release.future;
            throw ApiError('NO_SEATS_AVAILABLE', '旧账号没有空位', status: 422);
          }
          return envelope({'id': 'new-plan', 'revision': 1, 'actual': {}});
        }
        return defaults(request);
      };
      final old = state.book(mode: 'auto');
      await entered.future;
      await state.logout(silent: true);
      await state.api.adoptTokens(testTokens('new'));
      await state.book(mode: 'auto');
      final current = state.txn;
      expect(current!.plan.id, 'new-plan');
      release.complete();
      await old;
      expect(state.txn, same(current));
      expect(state.phase, Phase.captcha);
      expect(state.error, isEmpty);
    },
  );

  test('an old captcha refresh failure cannot cancel a new booking', () async {
    final entered = Completer<void>(), release = Completer<void>();
    var attempts = 0, cancellations = 0;
    handle = (request) async {
      final path = request.url.path;
      if (path.endsWith('/booking-plans')) {
        return envelope({'id': 'plan', 'revision': 1, 'actual': {}});
      }
      if (path.endsWith('/booking-attempts')) {
        return envelope({
          'id': 'attempt-${++attempts}',
          'status': 'awaiting_challenge',
        });
      }
      if (path.endsWith('/challenge')) {
        return envelope({
          'id': 'challenge-$attempts',
          'version': 1,
          'required_count': 1,
          'expires_at': nowUtc()
              .add(const Duration(minutes: 1))
              .toIso8601String(),
        });
      }
      if (path.endsWith('/challenge/refresh')) {
        entered.complete();
        await release.future;
        throw ApiError('CAPTCHA_BUDGET_EXHAUSTED', '旧验证码无法换图', status: 422);
      }
      if (path.endsWith('/cancel')) {
        cancellations++;
        return envelope({'id': 'attempt-$attempts', 'status': 'cancelled'});
      }
      return defaults(request);
    };
    await state.book(mode: 'manual');
    final refresh = state.refreshCaptcha();
    await entered.future;
    await state.logout(silent: true);
    await state.api.adoptTokens(testTokens('new'));
    await state.book(mode: 'manual');
    final current = state.txn, captcha = state.pending;
    expect(current!.attemptId, 'attempt-2');
    release.complete();
    await refresh;
    expect(cancellations, 0);
    expect(state.txn, same(current));
    expect(state.pending, same(captcha));
    expect(state.phase, Phase.captcha);
  });

  test(
    'room statistics share one pending request across home and seat selection',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      var loads = 0;
      handle = (request) async {
        if (request.url.path.endsWith('/library/rooms')) {
          loads++;
          if (!entered.isCompleted) entered.complete();
          await release.future;
          return envelope({
            'items': [Catalog.fallback.rooms.first.toJson()],
          });
        }
        return defaults(request);
      };
      final home = state.loadDraftRooms();
      await entered.future;
      final seats = state.loadSeatRooms();
      release.complete();
      await Future.wait([home, seats]);
      expect(loads, 1);
      expect(state.roomsView!.rooms.single.id, '29');
    },
  );

  test(
    'room catalog requests are shared and recover from empty responses',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      var loads = 0;
      handle = (request) async {
        if (request.url.path.endsWith('/library/filters') && ++loads == 1) {
          entered.complete();
          await release.future;
          return envelope({'rooms': [], 'buildings': []});
        }
        return defaults(request);
      };
      final first = state.loadCatalog();
      await entered.future;
      final second = state.loadCatalog();
      release.complete();
      await Future.wait([first, second]);
      expect(loads, 1);
      expect(state.catalogError, isNotEmpty);
      expect(state.catalog.rooms, isNotEmpty);
      await state.loadCatalog(force: true);
      expect(loads, 2);
      expect(state.catalogError, isEmpty);
      expect(state.catalogLoading, isFalse);
    },
  );

  test(
    'a corrupt room cache does not hide a saved account or preferences',
    () async {
      await prefs.setString('catalog', '{broken');
      await prefs.setString('user', jsonEncode(testTokens()['user']));
      await prefs.setString(
        'account',
        jsonEncode(testTokens()['provider_account']),
      );
      final saved = Arrangement.defaults()..fixedStart = '09:00';
      await prefs.setString('defaults', jsonEncode(saved.toJson()));
      state.dispose();
      state = AppState(api: client());
      await state.init();
      expect(state.loggedIn, isTrue);
      expect(state.defaults.fixedStart, '09:00');
      expect(state.catalog.rooms, isNotEmpty);
      expect(state.overview, isNotNull);
    },
  );

  test(
    'an unreachable new server preserves the existing session and address',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.statusCode = 503;
        request.response.write(
          jsonEncode({
            'ok': false,
            'error': {'code': 'INTERNAL_ERROR', 'message': 'unavailable'},
          }),
        );
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      await expectLater(
        state.setServer('http://127.0.0.1:${server.port}'),
        throwsA(isA<ApiError>()),
      );
      expect(state.api.base, 'http://127.0.0.1:1');
      expect(state.loggedIn, isTrue);
      expect(state.api.accessToken, 'access-1');
    },
  );

  test(
    'logout clears the previous account ticket, preferences and event cursor',
    () async {
      state.lastTicket = reservation();
      state.remotePrefs = Preferences(
        revision: 1,
        lnu: state.defaults.toTemplate(),
      );
      state.eventLog = [
        AppEvent({'event_id': 'old-event', 'type': 'task.succeeded'}),
      ];
      await prefs.setString('lastEvent', 'old-event');
      await state.logout(silent: true);
      expect(state.loggedIn, isFalse);
      expect(state.lastTicket, isNull);
      expect(state.remotePrefs, isNull);
      expect(state.eventLog, isEmpty);
      expect(state.events.lastEventId, isNull);
      expect(prefs.getString('lastEvent'), isNull);
    },
  );
}
