import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/direct_api_client.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/live/live_status.dart';
import 'package:zuoyue/src/state/app_state.dart';
import 'package:zuoyue/src/ui/home.dart';
import 'package:zuoyue/src/util/time.dart';

import 'support.dart';

http.Response reply(Object? data, {int status = 200}) => http.Response(
  jsonEncode({'ok': true, 'data': data}),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

class RecordingLive extends LiveStatus {
  final updates = <List<Reservation>>[];

  @override
  Future<void> sync(List<Reservation> reservations, {DateTime? now}) async {
    updates.add([...reservations]);
  }
}

Future<AppState> stateWith(
  MemoryVault vault,
  Future<http.Response> Function(http.Request) handle, {
  ServiceMode mode = ServiceMode.automatic,
  LiveStatus? live,
}) async {
  final state = AppState(
    api: ApiClient(vault, client: MockClient(handle)),
    directApi: DirectApiClient(
      vault: MemoryVault(),
      credentials: MemoryCredentials(),
    ),
    mode: mode,
    live: live,
  );
  addTearDown(state.dispose);
  await state.init();
  return state;
}

void schoolClock(String date, String time) {
  serverSkew = schoolInstant(date, time)!.difference(DateTime.now().toUtc());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({'base': 'https://server.example'});
    schoolClock('2026-11-12', '20:00');
  });
  tearDown(() => serverSkew = Duration.zero);

  test(
    'legacy global automatic mode never changes the ordinary cold-start mode',
    () async {
      SharedPreferences.setMockInitialValues({
        'serviceMode': 'automatic',
        'base': 'https://server.example',
      });
      final state = AppState(
        directApi: DirectApiClient(
          vault: MemoryVault(),
          credentials: MemoryCredentials(),
        ),
      );
      addTearDown(state.dispose);
      await state.init();
      expect(state.isManual, isTrue);
      expect(state.inAutomation, isFalse);
      expect(state.tab, 'home');
      expect(state.page, isEmpty);
      expect(state.serverBase, 'https://server.example');
    },
  );

  test('returning with an unconfirmed schedule keeps its saved command for the next visit', () async {
    final state = await stateWith(MemoryVault(), (r) async {
      if (r.method == 'POST' && r.url.path.endsWith('/schedules')) {
        throw http.ClientException('lost schedule response');
      }
      return reply({
        'verification_modes': ['auto'],
        'items': [],
      });
    }, mode: ServiceMode.manual);
    await state.serverApi.adoptTokens(testTokens());
    state.go('me');
    await state.openAutomation();
    final ok = await state.saveSchedule(
      enabled: true,
      weekdays: [1, 3],
      start: '08:00',
      end: '11:30',
    );
    expect(ok, isFalse);
    expect(state.scheduleSubmissionPending, isTrue);
    final prefs = await SharedPreferences.getInstance();
    final command = prefs.getString('scheduleCommand');
    expect(command, isNotNull);
    expect(state.back(), isTrue);
    expect(state.isManual, isTrue);
    expect(state.page, isEmpty);
    expect(prefs.getString('scheduleCommand'), command);
  });

  test('server-origin homepage actions and sync never switch the App into automatic mode', () async {
    var cancelled = false, mutations = 0, syncs = 0;
    Json seat() => {
      'id': 'server-reservation',
      'booking_date': '2026-11-13',
      'room_id': '29',
      'room_name': '三楼理科书库',
      'building_id': '2',
      'seat_name': '64',
      'start_time': '08:00',
      'end_time': '11:30',
      'status': cancelled ? 'cancelled' : 'reserved',
      'allowed_actions': cancelled ? [] : ['cancel'],
    };
    final state = await stateWith(MemoryVault(), (r) async {
      if (r.url.path.endsWith('/overview')) {
        return reply({
          'future_reservations': [seat()],
        });
      }
      if (r.url.path.endsWith('/actions/cancel')) {
        mutations++;
        cancelled = true;
        return reply({
          'id': 'server-operation',
          'status': 'succeeded',
          'reservation': seat(),
        });
      }
      if (r.url.path.endsWith('/sync')) syncs++;
      return reply({'items': []});
    }, mode: ServiceMode.manual);
    await state.serverApi.adoptTokens(testTokens());
    await state.refreshAutomaticOverview();
    final selected = state.homeReservations.single;
    await state.syncReservation(selected);
    expect(syncs, 1);
    expect(state.isManual, isTrue);
    await state.doAction(selected, 'cancel');
    expect(mutations, 1);
    expect(state.isManual, isTrue);
    expect(state.inAutomation, isFalse);
    expect(state.page, isEmpty);
    expect(state.actionBusy, isFalse);
    expect(state.homeReservations.single.status, 'cancelled');
  });

  test('pending server action permits secondary-page reauthentication and keeps the original command', () async {
    var committed = false, cancellations = 0;
    final keys = <String?>[];
    Json seat() => {
      'id': 'server-reservation',
      'booking_date': '2026-11-13',
      'room_id': '29',
      'room_name': '三楼理科书库',
      'seat_name': '64',
      'start_time': '08:00',
      'end_time': '11:30',
      'status': committed ? 'cancelled' : 'reserved',
      'allowed_actions': committed ? [] : ['cancel'],
    };
    final state = await stateWith(MemoryVault(), (r) async {
      if (r.url.path.endsWith('/overview')) {
        return reply({
          'future_reservations': [seat()],
        });
      }
      if (r.url.path.endsWith('/actions/cancel')) {
        keys.add(r.headers['Idempotency-Key']);
        if (!committed) {
          committed = true;
          cancellations++;
          throw http.ClientException('committed, response lost');
        }
        return reply({
          'id': 'operation-1',
          'status': 'succeeded',
          'reservation': seat(),
        });
      }
      return reply({'items': []});
    }, mode: ServiceMode.manual);
    await state.serverApi.adoptTokens(testTokens());
    await state.refreshAutomaticOverview();
    await state.doAction(state.homeReservations.single, 'cancel');
    expect(state.actionBusy, isTrue);
    await state.serverApi.clearSession();
    state.go('me');
    expect(await state.openAutomation(), isTrue);
    await state.serverApi.adoptTokens(testTokens());
    state.back();
    await state.queryPendingAction();
    expect(state.isManual, isTrue);
    expect(state.actionBusy, isFalse);
    expect(cancellations, 1);
    expect(keys, hasLength(2));
    expect(keys.first, keys.last);
  });

  test(
    'start/end produce an independent duration and enforce the six-hour limit',
    () async {
      var creates = 0;
      Json? request;
      final state = await stateWith(MemoryVault(), (r) async {
        if (r.method == 'POST' && r.url.path.endsWith('/schedules')) {
          creates++;
          request = jsonDecode(r.body) as Json;
          return reply({
            ...request!,
            'id': 'schedule-1',
            'revision': 1,
          }, status: 201);
        }
        return reply({
          'verification_modes': ['manual', 'auto'],
          'items': [],
        });
      });
      await state.api.adoptTokens(testTokens());
      state.defaults.hours = 1;
      for (final range in [
        ('08:00', '14:01'),
        ('08:00', '08:59'),
        ('12:00', '11:00'),
        ('23:00', '01:00'),
        ('06:00', '08:00'),
        ('08:75', '12:00'),
      ]) {
        expect(
          await state.saveSchedule(
            enabled: true,
            weekdays: [1, 3, 5],
            start: range.$1,
            end: range.$2,
          ),
          isFalse,
          reason: '$range',
        );
      }
      expect(creates, 0);
      expect(
        await state.saveSchedule(
          enabled: true,
          weekdays: [1, 3, 5],
          start: '08:00',
          end: '14:00',
        ),
        isTrue,
      );
      expect(creates, 1);
      expect(request!['timing_mode'], 'school_opening');
      expect(request!.containsKey('times'), isFalse);
      expect(request!.containsKey('booking_date_offset_days'), isFalse);
      expect(request!['arrangement']['duration_minutes'], 360);
      expect(state.schedule!.startTime, '08:00');
      expect(state.schedule!.endTime, '14:00');
    },
  );

  test('changing room preferences keeps the recurring start and end', () async {
    Json? patched;
    final state = await stateWith(MemoryVault(), (r) async {
      if (r.method == 'PUT') {
        return reply({'revision': 2, ...jsonDecode(r.body) as Json});
      }
      if (r.method == 'PATCH') {
        patched = jsonDecode(r.body) as Json;
        return reply({
          'id': 'schedule-1',
          'revision': 2,
          'enabled': true,
          'timing_mode': 'school_opening',
          'weekdays': [1, 3, 5],
          ...patched!,
        });
      }
      return reply({
        'verification_modes': ['auto'],
        'items': [],
      });
    });
    await state.api.adoptTokens(testTokens());
    state.schedule = Schedule({
      'id': 'schedule-1',
      'revision': 1,
      'enabled': true,
      'timing_mode': 'school_opening',
      'weekdays': [1, 3, 5],
      'arrangement': {
        ...state.defaults.toFixedTemplate('08:00'),
        'duration_minutes': 210,
      },
    });
    state.scheduleLoaded = true;
    final edited = state.defaults.copy()
      ..fixedStart = '12:00'
      ..hours = 1;
    edited.targets = [
      Target(buildingId: '2', roomId: '11', seatNames: ['64']),
    ];
    expect(
      await state.savePrefs(edited, dateMode: 'today', verify: 'auto'),
      isTrue,
    );
    expect(patched!['arrangement']['start_time'], '08:00');
    expect(patched!['arrangement']['duration_minutes'], 210);
    expect(state.schedule!.endTime, '11:30');
    expect(patched!['arrangement']['targets'][0]['room_id'], '11');
  });

  test('a saved rule and server address survive restart; next-day results reach manual home and live status', () async {
    final vault = MemoryVault();
    Json? saved;
    var booked = false;
    var overviewReads = 0;
    Future<http.Response> handle(http.Request r) async {
      if (r.method == 'POST' && r.url.path.endsWith('/schedules')) {
        saved = {
          ...jsonDecode(r.body) as Json,
          'id': 'schedule-1',
          'revision': 1,
        };
        return reply(saved, status: 201);
      }
      if (r.url.path.endsWith('/overview')) {
        overviewReads++;
        return reply({
          'date': todayStr(),
          'current_reservations': [
            if (booked)
              {
                'id': 'reservation-1',
                'upstream_reservation_id': 'school-1',
                'booking_date': todayStr(),
                'room_id': '29',
                'room_name': '三楼理科书库',
                'seat_name': '64',
                'start_time': '08:00',
                'end_time': '11:30',
                'status': 'reserved',
                'allowed_actions': ['check-in', 'cancel'],
              },
          ],
          'future_reservations': [],
        });
      }
      if (r.url.path.endsWith('/schedules')) {
        return reply({
          'items': [?saved],
        });
      }
      return reply({
        'verification_modes': ['auto'],
        'items': [],
      });
    }

    var state = await stateWith(vault, handle);
    await state.api.adoptTokens(testTokens());
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('username', '2026001');
    expect(
      await state.saveSchedule(
        enabled: true,
        weekdays: [1, 2, 3, 4, 5, 6, 7],
        start: '08:00',
        end: '11:30',
      ),
      isTrue,
    );
    expect(await state.switchService(ServiceMode.manual), isTrue);
    await state.refreshAutomaticOverview();
    state.dispose();

    booked = true;
    schoolClock('2026-11-13', '07:00');
    final live = RecordingLive();
    state = await stateWith(
      vault,
      handle,
      mode: ServiceMode.manual,
      live: live,
    );
    await state.refreshAutomaticOverview();
    expect(state.isManual, isTrue);
    expect(state.serverBase, 'https://server.example');
    expect(prefs.getString('base'), 'https://server.example');
    expect(state.savedAutomaticSchedule!.id, 'schedule-1');
    expect(state.savedAutomaticSchedule!.endTime, '11:30');
    expect(overviewReads, greaterThanOrEqualTo(2));
    expect(state.reservations, isEmpty);
    final seat = pickTickets(state).main!;
    expect(seat.seatName, '64');
    expect(seat.start, '08:00');
    expect(seat.end, '11:30');
    expect(live.updates.last.single.id, seat.id);
    expect(liveTimeline(seat, nowUtc()).first.text, contains('08:00–11:30'));

    expect(await state.switchService(ServiceMode.automatic), isTrue);
    state.events.stop();
    await state.loadSchedule(force: true);
    expect(state.schedule!.weekdays, [1, 2, 3, 4, 5, 6, 7]);
    expect(state.schedule!.startTime, '08:00');
    expect(state.schedule!.endTime, '11:30');
  });

  test(
    'a late server result cannot replace a newly logged-in account',
    () async {
      final entered = Completer<void>(), result = Completer<http.Response>();
      final vault = MemoryVault();
      final state = await stateWith(vault, (r) async {
        if (r.url.path.endsWith('/overview')) {
          entered.complete();
          return result.future;
        }
        return reply({'items': []});
      }, mode: ServiceMode.manual);
      await state.serverApi.adoptTokens(testTokens());
      final query = state.refreshAutomaticOverview();
      await entered.future;
      await state.serverApi.adoptTokens(testTokens('new'));
      result.complete(
        reply({
          'current_reservations': [
            {
              'id': 'old-user-seat',
              'booking_date': todayStr(),
              'start_time': '08:00',
              'end_time': '11:00',
              'status': 'reserved',
            },
          ],
        }),
      );
      expect(await query, isNull);
      expect(state.homeReservations, isEmpty);
    },
  );
}
