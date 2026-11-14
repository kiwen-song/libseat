import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/api/seat_search.dart';
import 'package:zuoyue/src/state/app_state.dart';
import 'package:zuoyue/src/util/time.dart';

import 'support.dart';

class SeatFixture {
  final date = shiftDate(todayStr(), 1);
  final requests = <Uri>[];
  Json? booking;
  bool paginate = false;
  Completer<void>? entered;
  Completer<http.Response>? blocked;
  final seats = <Json>[
    {
      'id': '1',
      'name': '64',
      'room_id': '29',
      'building_id': '2',
      'until': '18:00',
    },
    {
      'id': '2',
      'name': '65',
      'room_id': '29',
      'building_id': '2',
      'until': '11:30',
    },
    {
      'id': '3',
      'name': '66',
      'room_id': '29',
      'building_id': '2',
      'until': '18:00',
      'starts': ['08:30'],
    },
    {
      'id': '4',
      'name': '67',
      'room_id': '29',
      'building_id': '2',
      'until': '10:30',
      'stale': true,
    },
    {
      'id': '5',
      'name': '68',
      'room_id': '29',
      'building_id': '2',
      'until': '18:00',
      'enabled': false,
    },
    {
      'id': '6',
      'name': '69',
      'room_id': '29',
      'building_id': '2',
      'until': '18:00',
      'gone': true,
    },
    {
      'id': '7',
      'name': '10',
      'room_id': '30',
      'building_id': '2',
      'until': '18:00',
    },
    {
      'id': '8',
      'name': '8',
      'room_id': '12',
      'building_id': '1',
      'until': '18:00',
    },
  ];

  Catalog get catalog => Catalog.from({
    'dates': [date],
    'buildings': [
      {'id': '2', 'name': '崇山校区图书馆'},
      {'id': '1', 'name': '蒲河校区图书馆'},
    ],
    'rooms': [
      {'id': '29', 'name': '三楼理科书库', 'building_id': '2', 'floor': 3},
      {'id': '30', 'name': '三楼文科书库', 'building_id': '2', 'floor': 3},
      {'id': '12', 'name': '二楼书库北', 'building_id': '1', 'floor': 2},
    ],
  });

  http.Response reply(Object? data) => http.Response(
    jsonEncode({'ok': true, 'data': data}),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  Json slots(Json seat, String start) => {
    'start_options': [
      for (final value in seat['starts'] as List? ?? [start]) {'value': value},
    ],
    'end_options': [
      for (
        var end = minutesOf(start)! + 60;
        end <= minutesOf(seat['stale'] == true ? '18:00' : seat['until'])!;
        end += 30
      )
        {'value': hmOf(end)},
    ],
  };

  Future<http.Response> handle(http.Request request) async {
    final uri = request.url,
        path = request.url.path,
        q = request.url.queryParameters;
    requests.add(uri);
    if (path.endsWith('/capabilities')) {
      return reply({
        'verification_modes': ['auto'],
      });
    }
    if (path.endsWith('/overview')) {
      return reply({
        'available_dates': [date],
      });
    }
    if (path.endsWith('/library/filters')) {
      return reply({
        ...catalog.toJson(),
        'dates': [date],
      });
    }
    if (path.endsWith('/library/settings')) {
      return reply({
        'min_duration_minutes': 60,
        'max_duration_minutes': 480,
        'building_open_close': [
          {'building_id': '2', 'open': '08:00', 'close': '20:00'},
          {'building_id': '1', 'open': '08:00', 'close': '13:00'},
        ],
      });
    }
    if (path.endsWith('/library/rooms')) {
      return reply({
        'items': [
          for (final room in catalog.rooms.where(
            (r) => r.buildingId == q['building_id'],
          ))
            {
              ...room.toJson(),
              'max_duration_minutes': room.id == '30' ? 120 : 360,
            },
        ],
      });
    }
    if (path.endsWith('/library/seats')) {
      final end = minutesOf(q['end_time'])!;
      final found = seats
          .where(
            (s) =>
                s['room_id'] == q['room_id'] && end <= minutesOf(s['until'])!,
          )
          .toList();
      final offset = int.parse(q['cursor'] ?? '0');
      final size = paginate ? 2 : 100;
      return reply({
        'items': [
          for (final seat in found.skip(offset).take(size))
            {...seat, 'enabled': seat['enabled'] != false},
        ],
        'next_cursor': offset + size < found.length ? '${offset + size}' : null,
      });
    }
    if (path.endsWith('/time-slots')) {
      if (blocked != null) {
        final pending = blocked!;
        blocked = null;
        entered!.complete();
        return pending.future;
      }
      final id = path.split('/').reversed.elementAt(1);
      final seat = seats.singleWhere((s) => s['id'] == id);
      if (seat['gone'] == true) {
        return http.Response(
          jsonEncode({
            'ok': false,
            'error': {'code': 'SEAT_UNAVAILABLE', 'message': '已被预约'},
          }),
          422,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return reply(slots(seat, q['start_time']!));
    }
    if (path.endsWith('/booking-plans')) {
      booking = jsonDecode(request.body) as Json;
      final start = booking!['start_time'] as String;
      final target = (booking!['targets'] as List).single as Map;
      return reply({
        'id': 'selected-plan',
        'actual': {
          'booking_date': date,
          'start_time': start,
          'end_time': hmOf(
            minutesOf(start)! + (booking!['duration_minutes'] as int),
          ),
          'seat_name': (target['seat_names'] as List).single,
          'room_id': target['room_id'],
          'building_id': target['building_id'],
        },
        'arrangement_snapshot': booking,
      });
    }
    return reply({'items': []});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SeatFixture fixture;
  late ApiClient api;
  late AppState state;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'base': 'https://server.example'});
    fixture = SeatFixture();
    api = ApiClient(MemoryVault(), client: MockClient(fixture.handle));
    state = AppState(api: api);
    await state.init();
    await api.adoptTokens(testTokens());
  });
  tearDown(() => state.dispose());

  Future<List<SeatOption>> search(
    List<Target> targets, {
    String start = '08:00',
    bool Function()? current,
  }) => SeatSearch(
    api: api,
    accountId: 'account-1',
    catalog: fixture.catalog,
    isCurrent: current ?? () => true,
    loadRooms: (building, date) => state.rooms(building, date),
    onProgress: (seats) {
      final sorted = [...seats]..sort(SeatOption.compare);
      expect(seats, sorted);
    },
  ).find(targets: targets, date: fixture.date, start: start);

  test('rank exact continuous windows, cap at six hours, respect room limits and closing', () async {
    final results = await search([
      Target(buildingId: '2', roomId: '29'),
      Target(buildingId: '2', roomId: '30'),
      Target(buildingId: '1', roomId: '12'),
    ]);
    expect(results.map((s) => s.name), ['64', '8', '65', '67', '10']);
    expect(results.map((s) => s.durationMinutes), [360, 300, 210, 150, 120]);
    expect(results.map((s) => s.start).toSet(), {'08:00'});
    expect(
      results[3].end,
      '10:30',
      reason: 'a stale end option must not cross a occupied interval',
    );
    expect(
      results.map((s) => s.name),
      isNot(contains('66')),
      reason: 'do not silently delay the selected start',
    );
  });

  test('equal durations follow room priority then seat number, including every page', () async {
    fixture.paginate = true;
    for (final seat in fixture.seats) {
      seat['until'] = '10:00';
    }
    final results = await search([
      Target(buildingId: '2', roomId: '30'),
      Target(buildingId: '2', roomId: '29'),
    ]);
    expect(results.map((s) => s.name), ['10', '64', '65', '67']);
    expect(
      fixture.requests.any((u) => u.queryParameters.containsKey('cursor')),
      isTrue,
    );
  });

  test('multiple rooms retain seats without redundant building IDs', () async {
    for (final seat in fixture.seats) {
      seat.remove('building_id');
    }
    final results = await search([
      Target(buildingId: '2', roomId: '29'),
      Target(buildingId: '2', roomId: '30'),
      Target(buildingId: '1', roomId: '12'),
    ]);
    expect(results.map((s) => s.name), ['64', '8', '65', '67', '10']);
    expect(results.map((s) => s.durationMinutes), [360, 300, 210, 150, 120]);
    expect(results.map((s) => s.room.buildingId), ['2', '1', '2', '2', '2']);
  });

  test('an explicit building mismatch is still excluded', () async {
    fixture.seats.first['building_id'] = '1';
    final results = await search([Target(buildingId: '2', roomId: '29')]);
    expect(results.map((s) => s.name), ['65', '67']);
  });

  test(
    'start before opening produces no seats and a passed start is rejected',
    () async {
      expect(
        await search([Target(buildingId: '2', roomId: '29')], start: '07:30'),
        isEmpty,
      );
      await expectLater(
        search([Target(buildingId: '2', roomId: '29')], start: '25:00'),
        throwsA(
          isA<ApiError>().having((e) => e.code, 'code', 'VALIDATION_FAILED'),
        ),
      );
      await expectLater(
        SeatSearch(
          api: api,
          accountId: 'account-1',
          catalog: fixture.catalog,
          isCurrent: () => true,
          loadRooms: (b, d) => state.rooms(b, d),
          onProgress: (_) {},
        ).find(
          targets: [Target(buildingId: '2', roomId: '29')],
          date: shiftDate(todayStr(), -1),
          start: '08:00',
        ),
        throwsA(
          isA<ApiError>().having((e) => e.code, 'code', 'START_TIME_PASSED'),
        ),
      );
    },
  );

  test(
    'filters default to saved rooms, ignore seat pins, and remain temporary',
    () async {
      state.defaults.targets = [
        Target(buildingId: '2', roomId: '29', seatNames: ['64']),
      ];
      state.draft = Arrangement.defaults()
        ..dateMode = fixture.date
        ..targets = [Target(buildingId: '1', roomId: '12')];
      final saved = jsonEncode(state.defaults.toJson());
      final draft = jsonEncode(state.draft.toJson());
      await state.openSeats();
      expect(state.seatFilter!.targets.single.roomId, '29');
      expect(state.seatFilter!.targets.single.seatNames, isEmpty);
      state.changeSeatFilter(
        targets: [
          Target(buildingId: '1', roomId: '12'),
          Target(buildingId: '2', roomId: '29'),
        ],
        start: '09:00',
      );
      await state.searchSeats();
      expect(state.seatOptions, isNotEmpty);
      expect(jsonEncode(state.defaults.toJson()), saved);
      expect(jsonEncode(state.draft.toJson()), draft);
      expect(state.seatOptions.map((s) => s.start).toSet(), {'09:00'});
      state.go('home');
      await state.openSeats();
      expect(state.seatFilter!.targets.single.roomId, '29');
    },
  );

  test(
    'selecting a result replans the exact seat and a fractional duration',
    () async {
      state.defaults.targets = [Target(buildingId: '2', roomId: '29')];
      state.draft.dateMode = fixture.date;
      state.draft.startMode = 'fixed';
      state.draft.fixedStart = '08:00';
      await state.openSeats();
      await state.searchSeats();
      final chosen = state.seatOptions.singleWhere((s) => s.name == '65');
      await state.bookSeatOption(chosen);
      expect(fixture.booking!['duration_minutes'], 210);
      expect(fixture.booking!['start_time'], '08:00');
      expect((fixture.booking!['targets'] as List).single, {
        'building_id': '2',
        'room_id': '29',
        'seat_names': ['65'],
      });
      expect(fixture.booking!['fallback'], {
        'allow_shorter': false,
        'min_duration_minutes': 60,
        'allow_later_start': false,
      });
      expect(Txn.fromJson(state.txn!.toJson())!.request.durationMinutes, 210);
      expect(state.draft.durationLabel, '3 小时 30 分');
      state.draft.hours = 2;
      expect(state.draft.durationMinutes, 120);
    },
  );

  test(
    'changing filters cancels old responses and prevents booking stale rows',
    () async {
      state.defaults.targets = [Target(buildingId: '2', roomId: '29')];
      state.draft
        ..dateMode = fixture.date
        ..startMode = 'fixed'
        ..fixedStart = '08:00';
      await state.openSeats();
      final release = fixture.blocked = Completer<http.Response>();
      fixture.entered = Completer<void>();
      final old = state.searchSeats();
      await fixture.entered!.future;
      state.changeSeatFilter(start: '09:00');
      await state.searchSeats();
      final current = [...state.seatOptions];
      release.complete(
        fixture.reply(fixture.slots(fixture.seats.first, '08:00')),
      );
      await old;
      expect(state.seatOptions, current);
      expect(state.seatSearching, isFalse);
      state.changeSeatFilter(start: '10:00');
      await state.bookSeatOption(current.first);
      expect(fixture.booking, isNull);
      expect(state.toasts.last.message, contains('筛选结果已变化'));
    },
  );

  test(
    'leaving the seat page cancels pending reads without restoring its results',
    () async {
      state.defaults.targets = [Target(buildingId: '2', roomId: '29')];
      state.draft
        ..dateMode = fixture.date
        ..startMode = 'fixed'
        ..fixedStart = '08:00';
      await state.openSeats();
      final release = fixture.blocked = Completer<http.Response>();
      fixture.entered = Completer<void>();
      final pending = state.searchSeats();
      await fixture.entered!.future;
      state.back();
      release.complete(
        fixture.reply(fixture.slots(fixture.seats.first, '08:00')),
      );
      await pending;
      expect(state.seatOptions, isEmpty);
      expect(state.seatSearching, isFalse);
      expect(state.page, isEmpty);
    },
  );
}
