import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zuoyue/main.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/direct_api_client.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/api/school_client.dart';
import 'package:zuoyue/src/live/live_status.dart';
import 'package:zuoyue/src/state/app_state.dart';
import 'package:zuoyue/src/util/time.dart';
import 'package:zuoyue/src/ui/kit.dart';
import 'package:zuoyue/src/ui/me.dart';
import 'package:zuoyue/src/ui/shell.dart';

import 'support.dart';

void main() {
  for (final width in [360.0, 390.0, 430.0]) {
    for (final theme in ['light', 'dark']) {
      testWidgets(
        'automatic entry appears only in My above live settings at ${width.toInt()}px in $theme',
        (tester) async {
          tester.view.physicalSize = Size(width, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final state =
              AppState(api: ApiClient(MemoryVault()), mode: ServiceMode.manual)
                ..ready = true
                ..themeMode = theme
                ..liveSupport = const LiveSupport(available: true);
          for (final page in ['home', 'me', 'account']) {
            state.go(
              page == 'home' ? 'home' : 'me',
              page == 'account' ? page : '',
            );
            await tester.pumpWidget(ZuoyueApp(state: state));
            await tester.pump(const Duration(milliseconds: 800));
            expect(find.text('服务'), findsNothing);
            expect(find.byTooltip('更多选项'), findsNothing);
            expect(find.byTooltip('刷新预约'), findsOneWidget);
            expect(
              find.text('自动预约'),
              page == 'me' ? findsOneWidget : findsNothing,
            );
            if (page == 'me') {
              expect(
                tester.getTopLeft(find.byType(AutomaticMenu)).dy,
                lessThan(tester.getTopLeft(find.byType(LiveCard)).dy),
              );
            }
            expect(tester.takeException(), isNull, reason: page);
          }
          await tester.pumpWidget(const SizedBox.shrink());
          state.dispose();
        },
      );
    }
  }

  for (final exit in ['toolbar', 'system', 'home dock', 'My dock']) {
    testWidgets('automatic secondary page restores manual profile on $exit', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({'serviceMode': 'automatic'});
      final api = ApiClient(
        MemoryVault(),
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'ok': true,
              'data': {'items': []},
            }),
            200,
          ),
        ),
      );
      final state = AppState(
        api: api,
        directApi: DirectApiClient(
          vault: MemoryVault(),
          credentials: MemoryCredentials(),
        ),
        mode: ServiceMode.manual,
      );
      await tester.runAsync(state.init);
      state.draft
        ..startMode = 'fixed'
        ..fixedStart = '10:30'
        ..hours = 2;
      state.draftTouched = true;
      await tester.pumpWidget(ZuoyueApp(state: state));
      await tester.pump(const Duration(milliseconds: 800));
      state.go('me');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.ensureVisible(find.text('自动预约'));
      await tester.tap(find.text('自动预约'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(state.isManual, isFalse);
      expect(state.page, 'automation');
      expect(find.text('自动预约'), findsOneWidget);
      switch (exit) {
        case 'toolbar':
          await tester.tap(find.byTooltip('返回我的'));
        case 'system':
          expect(state.back(), isTrue);
        default:
          await tester.tap(
            find.descendant(
              of: find.byType(Dock),
              matching: find.text(exit == 'home dock' ? '预约' : '我的'),
            ),
          );
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(state.isManual, isTrue);
      expect(state.tab, exit == 'home dock' ? 'home' : 'me');
      expect(state.page, isEmpty);
      expect(state.inAutomation, isFalse);
      expect(state.draft.fixedStart, '10:30');
      expect(state.draft.hours, 2);
      expect(state.draftTouched, isTrue);
      expect(find.text('自动预约服务'), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('serviceMode'), isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    });
  }

  testWidgets(
    'automatic preferences and account return to the secondary page',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState(
        api: ApiClient(MemoryVault()),
        directApi: DirectApiClient(
          vault: MemoryVault(),
          credentials: MemoryCredentials(),
        ),
        mode: ServiceMode.manual,
      );
      await tester.runAsync(state.init);
      await tester.pumpWidget(ZuoyueApp(state: state));
      state.go('me');
      await state.openAutomation();
      await tester.pump(const Duration(milliseconds: 800));
      state.openPrefs();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.tap(find.byTooltip('返回自动预约'));
      await tester.pump(const Duration(milliseconds: 800));
      expect(state.page, 'automation');
      expect(state.inAutomation, isTrue);
      state.go('me', 'account');
      await tester.pump(const Duration(milliseconds: 800));
      await tester.tap(find.byTooltip('返回自动预约'));
      await tester.pump(const Duration(milliseconds: 800));
      expect(state.page, 'automation');
      state.back();
      await tester.pump(const Duration(milliseconds: 800));
      expect(state.isManual, isTrue);
      expect(state.page, isEmpty);
      state.go('me', 'automation');
      expect(
        state.page,
        isEmpty,
        reason: 'generic navigation cannot enter automatic reservations',
      );
      state.go('home');
      expect(
        await state.openAutomation(),
        isFalse,
        reason: 'only My exposes entry',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
  );

  testWidgets('records show saved manual and server operation events', (
    tester,
  ) async {
    final state =
        AppState(api: ApiClient(MemoryVault()), mode: ServiceMode.manual)
          ..ready = true
          ..tab = 'me'
          ..page = 'records'
          ..eventLog = [
            AppEvent({'type': 'booking_attempt.succeeded'}),
            for (final action in [
              'check-in',
              'leave',
              'return',
              'stop',
              'cancel',
            ])
              AppEvent({
                'type': 'reservation.action_succeeded',
                'data': {'action': action},
              }),
            AppEvent({
              'type': 'reservation.operation_succeeded',
              'data': {'action': 'cancel'},
            }),
          ];
    await tester.pumpWidget(ZuoyueApp(state: state));
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.text('预约成功'), findsOneWidget);
    expect(find.text('签到成功'), findsOneWidget);
    expect(find.text('暂离成功'), findsOneWidget);
    expect(find.text('返回座位成功'), findsOneWidget);
    expect(find.text('结束自习成功'), findsOneWidget);
    expect(find.text('取消预约成功'), findsNWidgets(2));
    expect(find.text('还没有操作记录'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  testWidgets(
    'Android back closes sheets before leaving the page and matches the toolbar arrow',
    (tester) async {
      final state =
          AppState(api: ApiClient(MemoryVault()), mode: ServiceMode.manual)
            ..ready = true
            ..tab = 'me'
            ..page = 'account';
      await tester.pumpWidget(ZuoyueApp(state: state));
      await tester.pump(const Duration(milliseconds: 800));
      final login = find.byWidgetPredicate((w) => w is Cta && w.label == '登录');
      await tester.tap(login);
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byType(EditableText), findsNWidgets(3));
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byType(EditableText), findsNothing);
      expect(state.page, 'account');
      await tester.tap(find.byTooltip('返回我的'));
      await tester.pump(const Duration(milliseconds: 800));
      expect(state.page, isEmpty);
      state.go('me', 'account');
      await tester.pump(const Duration(milliseconds: 800));
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 800));
      expect(state.page, isEmpty);
      expect(state.tab, 'me');
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 800));
      expect(state.tab, 'home');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
  );

  for (final width in [360.0, 390.0, 430.0]) {
    for (final theme in ['light', 'dark']) {
      testWidgets(
        'manual login needs no server at ${width.toInt()}px in $theme',
        (tester) async {
          tester.view.physicalSize = Size(width, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final state =
              AppState(api: ApiClient(MemoryVault()), mode: ServiceMode.manual)
                ..ready = true
                ..themeMode = theme
                ..tab = 'me'
                ..page = 'account';
          await tester.pumpWidget(ZuoyueApp(state: state));
          await tester.pump(const Duration(milliseconds: 600));
          final login = find.byWidgetPredicate(
            (w) => w is Cta && w.label == '登录',
          );
          await tester.ensureVisible(login);
          await tester.tap(login);
          await tester.pump(const Duration(seconds: 1));
          await tester.pump(const Duration(milliseconds: 500));
          expect(find.byType(EditableText), findsNWidgets(3));
          expect(find.text('服务器'), findsNothing);
          expect(find.text('保存密码'), findsNothing);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          state.dispose();
        },
      );
    }
  }
  for (final width in [360.0, 390.0, 430.0]) {
    for (final theme in ['light', 'dark']) {
      testWidgets('native pages fit ${width.toInt()}px in $theme mode', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        for (final scenario in [
          'editing',
          'reserved',
          'in_use',
          'away',
          'completed',
          'uncertain',
          'me',
          'prefs',
          'automation',
        ]) {
          final api = ApiClient(
            MemoryVault(),
            client: MockClient(
              (_) async => http.Response(
                jsonEncode({
                  'ok': true,
                  'data': {'items': []},
                }),
                200,
              ),
            ),
          )..base = 'http://127.0.0.1:1';
          final state = AppState(api: api)
            ..ready = true
            ..themeMode = theme
            ..scheduleLoaded = true
            ..recordsLoaded = true;
          await api.adoptTokens(testTokens());
          final r = Reservation.from({
            'id': 'r',
            'booking_date': todayStr(),
            'building_id': '2',
            'building_name': '崇山校区图书馆',
            'room_id': '29',
            'room_name': '三楼理科书库',
            'seat_name': '128',
            'start_time': '08:00',
            'end_time': '20:00',
            'status': scenario,
            'allowed_actions': switch (scenario) {
              'reserved' => ['check-in', 'cancel'],
              'in_use' => ['leave', 'stop'],
              'away' => ['return', 'stop'],
              _ => [],
            },
            'return_deadline': nowUtc()
                .add(const Duration(minutes: 15))
                .toIso8601String(),
          });
          state.overview = Overview(
            date: todayStr(),
            current: r.active ? [r] : [],
            future: [],
            prefs: Preferences(revision: 1, lnu: {}),
            dates: [todayStr()],
            tasks: [],
            events: [],
          );
          if (scenario == 'completed') state.lastTicket = r;
          if (scenario == 'uncertain') {
            state.txn = Txn(
              idem: 'test-key',
              plan: Plan({'id': 'p', 'actual': r.toJson()}),
              request: state.draft.copy(),
              mode: 'manual',
              startedAt: 0,
            )..sent = true;
            state.phase = Phase.uncertain;
          }
          if (const {'me', 'prefs', 'automation'}.contains(scenario)) {
            state.tab = 'me';
            if (scenario != 'me') state.page = scenario;
            if (scenario == 'prefs') state.editor = state.defaults.copy();
          }
          await tester.pumpWidget(
            ZuoyueApp(key: ValueKey(scenario), state: state),
          );
          await tester.pump(const Duration(milliseconds: 600));
          expect(
            tester.takeException(),
            isNull,
            reason: '$scenario / $theme / $width',
          );
          expect(tester.getSize(find.byType(Scaffold)).width, width);
          await tester.pumpWidget(const SizedBox.shrink());
          state.dispose();
        }
      });
    }
  }

  testWidgets('task rows and record navigation handle live updates', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(411, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final reportError = FlutterError.onError!;
    FlutterError.onError = (details) {
      debugPrint(details.toString());
      reportError(details);
    };
    addTearDown(() => FlutterError.onError = reportError);
    final api = ApiClient(
      MemoryVault(),
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'ok': true,
            'data': {'items': []},
          }),
          200,
        ),
      ),
    )..base = 'http://127.0.0.1:1';
    final state = AppState(api: api)
      ..ready = true
      ..scheduleLoaded = true
      ..tab = 'me'
      ..page = 'automation';
    await api.adoptTokens(testTokens());
    await tester.pumpWidget(ZuoyueApp(state: state));
    await tester.pump(const Duration(milliseconds: 800));
    expect(tester.takeException(), isNull);
    for (final status in ['scheduled', 'planning', 'succeeded', 'failed']) {
      state.tasks = [
        Task({
          'id': 'task',
          'status': status,
          'run_at': nowUtc().toIso8601String(),
          'arrangement_snapshot': {
            'booking_date': shiftDate(todayStr(), 1),
            'start_time': '14:00',
            'duration_minutes': 120,
          },
          if (status == 'failed')
            'last_error': {
              'code': 'NO_SEAT',
              'message': '按当前房间与座位偏好，没有找到可以预约的完整时段。',
            },
        }),
      ];
      state.notifyListeners();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(tester.takeException(), isNull, reason: status);
      expect(find.text('任务'), findsOneWidget);
    }
    state.go('me', 'records');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    expect(tester.takeException(), isNull);
    expect(find.text('记录'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  testWidgets('saved manual password leaves only the captcha to type', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final image =
        'data:image/png;base64,${base64Encode(File('test/fixtures/captcha.png').readAsBytesSync())}';
    final school = SchoolClient(
      base: 'http://127.0.0.1:7792',
      interval: Duration.zero,
      client: MockClient(
        (r) async => http.Response(
          jsonEncode({'captchaId': 'cap', 'captchaImage': image}),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      ),
    );
    final credentials = MemoryCredentials()
      ..username = '2026001'
      ..password = 'pw';
    final state = AppState(
      api: ApiClient(MemoryVault()),
      directApi: DirectApiClient(
        school: school,
        vault: MemoryVault(),
        credentials: credentials,
      ),
      mode: ServiceMode.manual,
    );
    await tester.runAsync(state.init);
    state.lastUsername = '2026001';
    await tester.pumpWidget(ZuoyueApp(state: state));
    await tester.pump(const Duration(milliseconds: 800));
    state.requireLogin(null);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('已保存在本机'), findsOneWidget);
    expect(find.text('图书馆密码'), findsNothing);
    expect(find.text('记住密码'), findsNothing);
    expect(find.text('使用本机保存的密码，输入验证码即可登录。'), findsOneWidget);
    await tester.tap(find.text('更换'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('图书馆密码'), findsOneWidget);
    expect(find.text('记住密码'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  for (final width in [360.0, 393.0, 430.0]) {
    for (final scale in [1.0, 1.3]) {
      testWidgets(
        'live notification switch stays inside its card at ${width.toInt()}px x$scale',
        (tester) async {
          tester.view.physicalSize = Size(width, 1000);
          tester.view.devicePixelRatio = 1;
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          final state =
              AppState(api: ApiClient(MemoryVault()), mode: ServiceMode.manual)
                ..ready = true
                ..liveSupport = const LiveSupport(
                  available: true,
                  notificationsAllowed: true,
                  surface: '状态栏胶囊',
                  promotionHint: '在系统设置中允许实况通知',
                );
          state.go('me', '');
          await tester.pumpWidget(ZuoyueApp(state: state));
          await tester.pump(const Duration(milliseconds: 800));
          expect(tester.takeException(), isNull);
          final card = tester.getRect(find.byType(LiveCard));
          final toggle = tester.getRect(
            find.descendant(
              of: find.byType(LiveCard),
              matching: find.byType(ZSwitch),
            ),
          );
          final sub = tester.getRect(find.textContaining('自习和暂离倒计时'));
          // 开关在卡片内右对齐（右侧 18 内边距），说明文字换行而不是伸到开关下面。
          expect(toggle.right, moreOrLessEquals(card.right - 18));
          expect(sub.right, lessThanOrEqualTo(toggle.left));
          expect(toggle.center.dy, inInclusiveRange(card.top, card.bottom));
          await tester.pumpWidget(const SizedBox.shrink());
          state.dispose();
        },
      );
    }
  }
}
