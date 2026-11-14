import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zuoyue/main.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/state/app_state.dart';
import 'package:zuoyue/src/ui/fields.dart';
import 'package:zuoyue/src/ui/flows.dart';
import 'package:zuoyue/src/ui/home.dart';
import 'package:zuoyue/src/ui/kit.dart';
import 'package:zuoyue/src/ui/sheet.dart';

import 'support.dart';

Finder inSheet(Finder matching) =>
    find.descendant(of: find.byType(SheetLayer), matching: matching);

Finder cta(String label) => inSheet(
  find.byWidgetPredicate((widget) => widget is Cta && widget.label == label),
);

Future<AppState> home(
  WidgetTester tester, {
  double width = 390,
  ApiClient? api,
  ServiceMode mode = ServiceMode.manual,
}) async {
  tester.view.physicalSize = Size(width, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final state = AppState(api: api ?? ApiClient(MemoryVault()), mode: mode)
    ..ready = true;
  await tester.pumpWidget(ZuoyueApp(state: state));
  await tester.pump(const Duration(milliseconds: 800));
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });
  return state;
}

Future<void> targets(WidgetTester tester) async {
  await tester.tap(find.text('另有 1 个备选'));
  await sheetAnimation(tester);
}

Future<void> sheetAnimation(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pump();
}

Future<void> finish(WidgetTester tester, AppState state) async {
  await tester.pumpWidget(const SizedBox.shrink());
  state.dispose();
}

Future<void> addRoom(WidgetTester tester) async {
  await tester.tap(
    inSheet(
      find.byWidgetPredicate(
        (widget) => widget is TextBtn && widget.label == '添加房间',
      ),
    ),
  );
  await sheetAnimation(tester);
}

Future<void> pickRoom(WidgetTester tester, String name) async {
  final option = inSheet(find.text(name));
  await tester.ensureVisible(option);
  await tester.tap(option);
  await sheetAnimation(tester);
}

void main() {
  for (final width in [360.0, 390.0, 430.0]) {
    testWidgets('home adds and commits fallback rooms at ${width.toInt()}px', (
      tester,
    ) async {
      final state = await home(tester, width: width);
      await targets(tester);
      final seatField = inSheet(find.byType(ZField)).first;
      await tester.enterText(seatField, '64, 65');
      tester.testTextInput.hide();
      await tester.pump();
      await addRoom(tester);
      await pickRoom(tester, '二楼书库南');
      expect(tester.takeException(), isNull);
      expect(inSheet(find.text('房间顺序')), findsOneWidget);
      expect(state.draft.targets.map((target) => target.roomId), ['29', '30']);
      expect(
        tester
            .widget<ZField>(inSheet(find.byType(ZField)).first)
            .controller
            .text,
        '64,65',
      );
      await addRoom(tester);
      await pickRoom(tester, '二楼书库北');
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(cta('完成'));
      await tester.tap(cta('完成'));
      await sheetAnimation(tester);
      expect(state.draft.targets.map((target) => target.roomId), [
        '29',
        '30',
        '11',
        '12',
      ]);
      expect(state.draft.targets.first.seatNames, ['64', '65']);
      expect(state.draftTouched, isTrue);
      expect(inSheet(find.text('房间顺序')), findsNothing);
      expect(tester.takeException(), isNull);
      await finish(tester, state);
    });
  }

  for (final dismissal in ['back', 'close', 'scrim']) {
    testWidgets('room picker $dismissal returns to the unsaved room list', (
      tester,
    ) async {
      final state = await home(tester);
      await targets(tester);
      await addRoom(tester);
      switch (dismissal) {
        case 'back':
          await tester.binding.handlePopRoute();
        case 'close':
          await tester.tap(inSheet(find.byType(CloseX)));
        case 'scrim':
          await tester.tapAt(const Offset(2, 50));
      }
      await sheetAnimation(tester);
      expect(tester.takeException(), isNull);
      expect(inSheet(find.text('房间顺序')), findsOneWidget);
      await addRoom(tester);
      await pickRoom(tester, '二楼书库南');
      expect(tester.takeException(), isNull);
      await tester.binding.handlePopRoute();
      await sheetAnimation(tester);
      expect(state.draft.targets.map((target) => target.roomId), ['29', '30']);
      await targets(tester);
      expect(inSheet(find.text('二楼书库南')), findsNothing);
      expect(tester.takeException(), isNull);
      await finish(tester, state);
    });
  }

  testWidgets('duplicate rooms are not added twice', (tester) async {
    final state = await home(tester);
    await targets(tester);
    await addRoom(tester);
    await pickRoom(tester, '三楼理科书库');
    expect(state.toasts.last.message, '这个房间已在列表中');
    await pickRoom(tester, '二楼书库南');
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(cta('完成'));
    await tester.tap(cta('完成'));
    await sheetAnimation(tester);
    expect(state.draft.targets.map((target) => target.roomId), [
      '29',
      '30',
      '11',
    ]);
    await finish(tester, state);
  });

  testWidgets('an empty room list can be filled from home', (tester) async {
    final state = await home(tester);
    state.touchDraft((draft) => draft.targets = []);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.text('添加房间'));
    await tester.pump(const Duration(milliseconds: 600));
    await addRoom(tester);
    await pickRoom(tester, '二楼书库南');
    expect(tester.takeException(), isNull);
    await tester.tap(cta('完成'));
    await sheetAnimation(tester);
    expect(state.draft.targets.single.roomId, '11');
    expect(find.text('二楼书库南'), findsOneWidget);
    await finish(tester, state);
  });

  testWidgets('an empty seat map shows a usable return path', (tester) async {
    final state = await home(tester);
    state.layoutView = (
      loading: false,
      roomId: '29',
      name: '三楼理科书库',
      floor: 3,
      buildingId: '2',
      date: state.today,
      layout: SeatLayout.from({'rows': 0, 'cols': 0, 'layout': {}}),
    );
    state.go('home', 'seats');
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.takeException(), isNull);
    expect(find.text('暂无座位图数据'), findsOneWidget);
    await tester.tap(find.byTooltip('返回选座'));
    await tester.pump(const Duration(milliseconds: 600));
    expect(state.layoutView, isNull);
    expect(state.page, 'seats');
    expect(tester.takeException(), isNull);
    await finish(tester, state);
  });

  testWidgets('room order and seat names stay attached to the edited room', (
    tester,
  ) async {
    final state = await home(tester);
    await targets(tester);
    await tester.enterText(inSheet(find.byType(ZField)).first, '64、65；64');
    tester.testTextInput.hide();
    await tester.tap(inSheet(find.bySemanticsLabel('下移 三楼理科书库')));
    await sheetAnimation(tester);
    final fields = tester
        .widgetList<ZField>(inSheet(find.byType(ZField)))
        .toList();
    expect(fields[0].controller.text, isEmpty);
    expect(fields[1].controller.text, '64、65；64');
    await tester.enterText(inSheet(find.byType(ZField)).first, '12, 13');
    tester.testTextInput.hide();
    await tester.ensureVisible(cta('完成'));
    await tester.tap(cta('完成'));
    await sheetAnimation(tester);
    expect(state.draft.targets.map((target) => target.roomId), ['30', '29']);
    expect(state.draft.targets[0].seatNames, ['12', '13']);
    expect(state.draft.targets[1].seatNames, ['64', '65']);
    expect(tester.takeException(), isNull);
    await finish(tester, state);
  });

  testWidgets('room picker enforces the server room limit', (tester) async {
    final state = await home(tester);
    state.caps = Capabilities(
      modes: ['manual'],
      minMinutes: 60,
      maxMinutes: 360,
      maxTargets: 2,
      maxWindowSeconds: 600,
    );
    await targets(tester);
    await addRoom(tester);
    await pickRoom(tester, '二楼书库南');
    expect(state.toasts.last.message, '最多添加 2 个房间');
    expect(inSheet(find.text('添加房间')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await sheetAnimation(tester);
    await tester.tap(cta('完成'));
    await sheetAnimation(tester);
    expect(state.draft.targets, hasLength(2));
    expect(tester.takeException(), isNull);
    await finish(tester, state);
  });

  testWidgets('preferences can add, remove, and cancel room edits', (
    tester,
  ) async {
    final state = await home(tester);
    state.openPrefs();
    await sheetAnimation(tester);
    final add = find.byWidgetPredicate(
      (widget) => widget is TextBtn && widget.label == '添加',
    );
    await tester.ensureVisible(add);
    await tester.tap(add);
    await sheetAnimation(tester);
    await pickRoom(tester, '二楼书库南');
    expect(state.editor!.targets.map((target) => target.roomId), [
      '29',
      '30',
      '11',
    ]);
    expect(state.defaults.targets, hasLength(2));
    final remove = find.bySemanticsLabel('删除 二楼书库南');
    await tester.ensureVisible(remove);
    await tester.tap(remove);
    await sheetAnimation(tester);
    expect(state.editor!.targets, hasLength(2));
    await tester.binding.handlePopRoute();
    await sheetAnimation(tester);
    expect(state.editor, isNull);
    expect(state.defaults.targets, hasLength(2));
    expect(tester.takeException(), isNull);
    await finish(tester, state);
  });

  for (final success in [false, true]) {
    testWidgets(
      'dismissing a pending credential change handles ${success ? 'success' : 'failure'}',
      (tester) async {
        final response = Completer<http.Response>();
        final api = ApiClient(
          MemoryVault(),
          client: MockClient((_) => response.future),
        )..base = 'http://127.0.0.1:1';
        final state = await home(tester, api: api, mode: ServiceMode.automatic);
        await api.adoptTokens(testTokens());
        final context = tester.element(find.byType(HomePage));
        openForget(context);
        await sheetAnimation(tester);
        await tester.tap(cta('删除密码'));
        await tester.pump();
        await tester.tap(inSheet(find.byType(CloseX)));
        await sheetAnimation(tester);
        openDateSheet(context);
        await sheetAnimation(tester);
        response.complete(
          http.Response(
            jsonEncode({
              'ok': success,
              if (success) 'data': testTokens()['provider_account'],
              if (!success) 'error': {'code': 'NETWORK', 'message': '模拟断网'},
            }),
            success ? 200 : 503,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        );
        await sheetAnimation(tester);
        expect(inSheet(find.text('日期')), findsOneWidget);
        expect(tester.takeException(), isNull);
        await finish(tester, state);
      },
    );
  }

  testWidgets(
    'automatic scheduling becomes usable when login finishes on that page',
    (tester) async {
      var loads = 0;
      final api = ApiClient(
        MemoryVault(),
        client: MockClient((request) async {
          if (request.url.path.endsWith('/schedules')) loads++;
          return http.Response(
            jsonEncode({
              'ok': true,
              'data': {
                'items': request.url.path.endsWith('/schedules')
                    ? [
                        {
                          'id': 'schedule-1',
                          'enabled': true,
                          'times': ['07:00'],
                          'weekdays': [1, 2, 3, 4, 5],
                          'timing_mode': 'school_opening',
                          'arrangement': {
                            'start_time': '09:00',
                            'duration_minutes': 120,
                          },
                        },
                      ]
                    : [],
              },
            }),
            200,
          );
        }),
      )..base = 'http://127.0.0.1:1';
      final state = await home(tester, api: api, mode: ServiceMode.automatic);
      state.go('me');
      await state.openAutomation();
      await sheetAnimation(tester);
      expect(loads, 0);
      await api.adoptTokens(testTokens());
      state.notifyListeners();
      await sheetAnimation(tester);
      expect(loads, 1);
      final save = tester.widget<Cta>(
        find.byWidgetPredicate(
          (widget) => widget is Cta && widget.label == '保存',
        ),
      );
      expect(save.enabled, isTrue);
      expect(find.byType(ZField), findsNothing);
      expect(find.text('09:00'), findsOneWidget);
      expect(find.text('11:00'), findsOneWidget);
      expect(find.text('开始时间'), findsOneWidget);
      expect(find.text('结束时间'), findsOneWidget);
      expect(find.text('次日'), findsNothing);
      expect(tester.takeException(), isNull);
      await finish(tester, state);
    },
  );

  testWidgets('cached schedules stay locked until a fresh form load finishes', (
    tester,
  ) async {
    final response = Completer<http.Response>();
    final api = ApiClient(
      MemoryVault(),
      client: MockClient((request) async {
        if (request.url.path.endsWith('/schedules')) return response.future;
        return http.Response(
          jsonEncode({
            'ok': true,
            'data': {'items': []},
          }),
          200,
        );
      }),
    )..base = 'http://127.0.0.1:1';
    final state = await home(tester, api: api, mode: ServiceMode.automatic);
    await api.adoptTokens(testTokens());
    final schedule = {
      'id': 'schedule-1',
      'enabled': true,
      'times': ['23:59'],
      'weekdays': [1, 2, 3, 4, 5, 6, 7],
      'booking_date_offset_days': 1,
      'arrangement': {'start_time': '08:00'},
    };
    state.schedule = Schedule(schedule);
    state.scheduleLoaded = true;
    // This form fixture has no SSE server.
    state.setForeground(false);
    state.go('me');
    await state.openAutomation();
    await sheetAnimation(tester);
    final save = find.byWidgetPredicate(
      (widget) => widget is Cta && widget.label == '保存',
    );
    final toggle = find.byWidgetPredicate(
      (widget) => widget is ZSwitch && widget.label == '启用自动预约',
    );
    final savingEnabledDuringLoad = tester.widget<Cta>(save).enabled;
    await tester.tap(toggle, warnIfMissed: false);
    await tester.pump();
    final enabledDuringLoad = tester.widget<ZSwitch>(toggle).value;
    response.complete(
      http.Response(
        jsonEncode({
          'ok': true,
          'data': {
            'items': [schedule],
          },
        }),
        200,
      ),
    );
    await sheetAnimation(tester);
    expect(savingEnabledDuringLoad, isFalse);
    expect(enabledDuringLoad, isTrue);
    expect(tester.widget<Cta>(save).enabled, isTrue);
    await tester.tap(toggle);
    await tester.pump();
    expect(tester.widget<ZSwitch>(toggle).value, isFalse);
    expect(tester.takeException(), isNull);
    await finish(tester, state);
  });

  testWidgets('empty room data offers a login path instead of a blank picker', (
    tester,
  ) async {
    final state = await home(tester);
    state.catalog = Catalog(buildings: [], rooms: []);
    await targets(tester);
    await addRoom(tester);
    expect(inSheet(find.text('暂无房间数据')), findsOneWidget);
    await tester.tap(cta('登录同步房间'));
    await sheetAnimation(tester);
    expect(find.byType(LoginBody), findsOneWidget);
    expect(state.resume, isNotNull);
    expect(tester.takeException(), isNull);
    await finish(tester, state);
  });

  testWidgets(
    'room directory loading and failure can be retried inside the picker',
    (tester) async {
      final first = Completer<http.Response>();
      var loads = 0;
      final api = ApiClient(
        MemoryVault(),
        client: MockClient((request) async {
          expect(request.url.path, endsWith('/library/filters'));
          if (++loads == 1) return first.future;
          return http.Response(
            jsonEncode({'ok': true, 'data': Catalog.fallback.toJson()}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      )..base = 'http://127.0.0.1:1';
      final state = await home(tester, api: api, mode: ServiceMode.automatic);
      await api.adoptTokens(testTokens());
      await targets(tester);
      await addRoom(tester);
      expect(inSheet(find.text('正在同步房间…')), findsOneWidget);
      first.complete(
        http.Response(
          jsonEncode({
            'ok': false,
            'error': {'code': 'NETWORK', 'message': '模拟断网'},
          }),
          503,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      await sheetAnimation(tester);
      expect(inSheet(find.text('房间目录同步失败：模拟断网')), findsOneWidget);
      final retry = inSheet(find.text('重试'));
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await sheetAnimation(tester);
      expect(loads, 2);
      expect(state.catalogError, isEmpty);
      expect(inSheet(find.text('正在同步房间…')), findsNothing);
      await pickRoom(tester, '二楼书库南');
      expect(inSheet(find.text('房间顺序')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await finish(tester, state);
    },
  );
}
