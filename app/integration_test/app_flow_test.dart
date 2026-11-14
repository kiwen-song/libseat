import 'dart:convert';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zuoyue/main.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/state/app_state.dart';
import 'package:zuoyue/src/ui/flows.dart';
import 'package:zuoyue/src/ui/kit.dart';
import 'package:zuoyue/src/util/time.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'native login, booking, study actions, preferences and server tasks',
    (tester) async {
      final reportError = FlutterError.onError!;
      FlutterError.onError = (details) {
        debugPrint(details.toString());
        reportError(details);
      };
      addTearDown(() => FlutterError.onError = reportError);
      final semantics = tester.ensureSemantics();
      var semanticsDisposed = false;
      addTearDown(() {
        if (!semanticsDisposed) semantics.dispose();
      });
      final base = Uri.parse(kDefaultApi);
      expect(
        ['10.0.2.2', '127.0.0.1', 'localhost'],
        contains(base.host),
        reason: 'This suite only runs against the local mock school.',
      );
      final mock = base.replace(port: 7792, path: '', query: '', fragment: '');
      final control = http.Client();
      Future<Json> mockState() async {
        final response = await control.get(mock.replace(path: '/__mock/state'));
        expect(
          response.statusCode,
          200,
          reason: 'Start app/tool/run_dev_backend.sh first.',
        );
        return jsonDecode(response.body) as Json;
      }

      Future<void> configure(Json data) async {
        final response = await control.post(
          mock.replace(path: '/__mock/config'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode(data),
        );
        expect(response.statusCode, 200);
      }

      await mockState();
      await configure({'allow_early_checkin': false});
      await TokenVault().clear();
      await TokenVault(namespace: 'zuoyue.school').clear();
      await CredentialVault().clear();
      await (await SharedPreferences.getInstance()).clear();
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      var state = AppState(mode: ServiceMode.automatic);
      final checks = <String>[];
      void checked(String name) {
        checks.add(name);
        debugPrint('APP_CHECK $name');
      }

      Future<void> until(bool Function() predicate, {int seconds = 60}) async {
        final deadline = DateTime.now().add(Duration(seconds: seconds));
        while (!predicate() && DateTime.now().isBefore(deadline)) {
          await tester.pump(const Duration(milliseconds: 150));
        }
        expect(
          predicate(),
          isTrue,
          reason:
              'Timed out: phase=${state.phase} error=${state.error} notice=${state.notice}',
        );
        expect(tester.takeException(), isNull);
      }

      Future<void> press(String label) async {
        // Flush a page change before looking up text shared with the old page.
        await tester.pump(const Duration(milliseconds: 600));
        final cta = find.byWidgetPredicate(
          (widget) => widget is Cta && widget.label == label,
        );
        final target = cta.evaluate().isNotEmpty
            ? cta.last
            : find.text(label).last;
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pump(const Duration(milliseconds: 600));
      }

      Future<void> automaticSettings() async {
        state.go('me');
        await tester.pump(const Duration(milliseconds: 600));
        await press('自动预约');
        await until(() => state.inAutomation && state.page == 'automation');
      }

      Future<void> manage(String label) async {
        await tester.pump(const Duration(milliseconds: 600));
        final button = find
            .byWidgetPredicate((w) => w is IconBtn && w.semantics == '更多操作')
            .last;
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pump(const Duration(milliseconds: 600));
        await press(label);
        await press(label);
      }

      final capture = GlobalKey();
      Widget appWidget() => RepaintBoundary(
        key: capture,
        child: ZuoyueApp(state: state),
      );
      Future<void> screen(String name) async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 800));
        expect(tester.takeException(), isNull);
        // Capture the actual Flutter layer without changing Android's SurfaceView.
        // ImageView conversion can crash a headless emulator's software graphics backend.
        final boundary =
            capture.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final image = await boundary.toImage();
        try {
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          expect(png, isNotNull);
          binding.reportData ??= {};
          binding.reportData!['screenshots'] ??= <dynamic>[];
          (binding.reportData!['screenshots'] as List).add({
            'screenshotName': name,
            'bytes': png!.buffer.asUint8List(),
          });
        } finally {
          image.dispose();
        }
      }

      addTearDown(() async {
        await configure({'allow_early_checkin': false});
        state.dispose();
        control.close();
      });
      await state.init();
      await tester.pumpWidget(appWidget());
      await until(() => state.caps != null);
      await screen('home-light');
      checked('native first frame');

      await automaticSettings();
      await tester.pump(const Duration(milliseconds: 600));
      final saveButton = find.byWidgetPredicate(
        (widget) => widget is Cta && widget.label == '保存',
      );
      expect(tester.widget<Cta>(saveButton).enabled, isFalse);
      await press('登录');
      await until(() => find.byType(LoginBody).evaluate().isNotEmpty);
      final fields = find.descendant(
        of: find.byType(LoginBody),
        matching: find.byType(EditableText),
      );
      expect(fields, findsNWidgets(3));
      final username =
          '2026${(DateTime.now().microsecondsSinceEpoch % 100000000).toString().padLeft(8, '0')}';
      await tester.enterText(fields.at(0), username);
      await tester.enterText(fields.at(1), '000000');
      await until(() => find.byType(Image).evaluate().isNotEmpty);
      await tester.enterText(fields.at(2), 'abcd');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byType(ZSwitch).last);
      await screen('login');
      await press('登录');
      await until(
        () =>
            state.loggedIn &&
            state.overview != null &&
            find.byType(LoginBody).evaluate().isEmpty,
      );
      expect(state.account!.credentialsStored, isTrue);
      checked('manual login and credential consent');
      await until(
        () => state.scheduleLoaded && tester.widget<Cta>(saveButton).enabled,
      );
      checked(
        'logging in on the scheduling page loads settings and enables saving',
      );
      final scheduleToggle = find.byWidgetPredicate(
        (widget) => widget is ZSwitch && widget.label == '启用自动预约',
      );
      await tester.ensureVisible(scheduleToggle);
      expect(tester.widget<ZSwitch>(scheduleToggle).value, isTrue);
      expect(find.text('开始时间'), findsOneWidget);
      expect(find.text('结束时间'), findsOneWidget);
      expect(find.byType(EditableText), findsNothing);
      await press('保存');
      await until(() => !state.saving && state.page.isEmpty);
      expect(state.isManual, isTrue);
      expect(state.savedAutomaticSchedule!.enabled, isTrue);
      expect(state.savedAutomaticSchedule!.schoolOpening, isTrue);
      expect(state.savedAutomaticSchedule!.offset, 0);
      expect(state.savedAutomaticSchedule!.times, isEmpty);
      expect(state.savedAutomaticSchedule!.endTime, '11:00');
      await automaticSettings();
      await tester.pump(const Duration(milliseconds: 600));
      await until(() => tester.widget<Cta>(saveButton).enabled);
      expect(tester.widget<ZSwitch>(scheduleToggle).value, isTrue);
      await tester.ensureVisible(scheduleToggle);
      await tester.tap(scheduleToggle);
      await tester.pump();
      expect(tester.widget<ZSwitch>(scheduleToggle).value, isFalse);
      await press('保存');
      await until(() => !state.saving && state.page.isEmpty);
      expect(state.savedAutomaticSchedule!.enabled, isFalse);
      checked('weekly schedule is created and disabled using the native form');

      state.go('home');
      // 以下段落覆盖服务器 API 的原有即时预约协议；生产入口始终使用手动服务。
      expect(await state.switchService(ServiceMode.automatic), isTrue);
      await press('另有 1 个备选');
      await press('添加房间');
      await until(() => !state.catalogLoading);
      await press('二楼书库南');
      expect(find.text('房间顺序'), findsOneWidget);
      expect(state.draft.targets.map((target) => target.roomId), ['29', '30']);
      await screen('automatic-room-order');
      await press('完成');
      await until(() => state.draft.targets.length == 3);
      expect(state.draft.targets.map((target) => target.roomId), [
        '29',
        '30',
        '11',
      ]);
      checked('automatic home adds and saves a fallback room');
      state.touchDraft((draft) {
        // A fixed mock slot also works when the suite runs late at night.
        draft.dateMode = 'tomorrow';
        draft.startMode = 'fixed';
        draft.fixedStart = '08:00';
        draft.hours = 2;
        draft.fallback.allowShorter = true;
      });
      await tester.pump(const Duration(milliseconds: 600));
      await state.book(mode: 'manual');
      await until(() => state.pending != null && state.phase == Phase.captcha);
      await screen('captcha');
      final pending = state.pending!;
      final digest = sha256
          .convert(base64Decode(pending.ch.image.split(',').last))
          .toString();
      final captchas = (await mockState())['booking_captchas'] as List;
      final answer = captchas.cast<Map>().singleWhere(
        (item) => item['image_sha256'] == digest,
      );
      final targets = answer['targets'] as List;
      expect(targets.length, pending.ch.count);
      final rect = tester.getRect(
        find.byKey(const ValueKey('booking-captcha-image')),
      );
      for (final target in targets.cast<Map>()) {
        await tester.tapAt(
          Offset(
            rect.left + (target['x'] as num) / pending.ch.width * rect.width,
            rect.top + (target['y'] as num) / pending.ch.height * rect.height,
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
      }
      await until(
        () =>
            state.txn == null &&
            state.reservations.any(
              (r) =>
                  r.status == 'reserved' && r.date == shiftDate(state.today, 1),
            ),
      );
      checked('manual ordered click captcha and booking');
      await screen('reserved');
      // Only the local school's action window is relaxed; the App and API
      // still send the real check-in request and reconcile its response.
      await configure({'allow_early_checkin': true});
      await press('签到');
      await until(
        () =>
            !state.actionBusy &&
            state.reservations.any((r) => r.status == 'in_use'),
      );
      await configure({'allow_early_checkin': false});
      checked('check in');
      await screen('in-use');
      await press('暂离');
      await until(
        () =>
            !state.actionBusy &&
            state.reservations.any((r) => r.status == 'away'),
      );
      expect(
        state.reservations.firstWhere((r) => r.status == 'away').returnDeadline,
        isNotNull,
      );
      checked('leave and return deadline');
      await screen('away');
      await press('返回座位');
      await until(
        () =>
            !state.actionBusy &&
            state.reservations.any((r) => r.status == 'in_use'),
      );
      checked('return to seat');
      await manage('结束自习');
      await until(
        () => !state.actionBusy && state.lastTicket?.status == 'completed',
      );
      checked('end study');
      await screen('completed');

      await state.openSeats();
      await state.loadSeatRooms();
      await state.openRoom(
        state.roomsView!.rooms.singleWhere((r) => r.id == '29'),
      );
      await until(() => state.layoutView?.layout != null);
      expect(state.layoutView!.layout!.rows, 10);
      expect(state.layoutView!.layout!.cols, 20);
      expect(state.layoutView!.layout!.cells, hasLength(200));
      await screen('seat-map');
      final seat = find.bySemanticsLabel(RegExp(r'^64 号可预约(?:\n|$)'));
      await tester.ensureVisible(seat);
      await tester.tap(seat);
      await tester.pump(const Duration(milliseconds: 600));
      await press('加入预约偏好');
      await until(() => state.page == 'prefs');
      await press(state.editor!.startMode == 'fixed' ? '定时' : '现在');
      await press('定时');
      await press('今天');
      await press('明天');
      final decrease = find.bySemanticsLabel('减少时长');
      await tester.ensureVisible(decrease);
      await tester.tap(decrease);
      await tester.pump(const Duration(milliseconds: 600));
      await screen('preferences');
      await press('保存');
      await until(() => !state.saving && state.page.isEmpty);
      expect(state.defaults.targets.first.seatNames, contains('64'));
      expect(state.defaults.hours, 2);
      expect(state.defaults.startMode, 'fixed');
      expect(state.dateModePref, 'tomorrow');
      checked('seat map and saved preferences');
      await screen('me-light');
      state.setTheme('dark');
      await screen('me-dark');
      state.setTheme('light');
      state.go('home');
      state.again();
      await tester.pump(const Duration(milliseconds: 600));
      await press('找座');
      await until(
        () =>
            state.txn != null &&
            state.phase == Phase.captcha &&
            state.pending == null,
      );
      await screen('auto-confirmation');
      await press('确认预约');
      await until(
        () =>
            state.txn == null &&
            state.reservations.any(
              (r) =>
                  r.date == shiftDate(state.today, 1) && r.status == 'reserved',
            ),
      );
      checked('automatic captcha with explicit arrangement confirmation');
      await screen('auto-reserved');
      await manage('取消预约');
      await until(
        () => !state.actionBusy && state.lastTicket?.status == 'cancelled',
      );
      checked('cancel reservation');

      final accountId = state.account!.id;
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
      state = AppState(mode: ServiceMode.automatic);
      await state.init();
      await tester.pumpWidget(appWidget());
      expect(state.loggedIn, isTrue);
      expect(state.account!.id, accountId);
      checked('secure token storage and app restart');
      await state.loadSchedule(force: true);
      expect(state.schedule!.enabled, isFalse);
      expect(state.schedule!.schoolOpening, isTrue);
      expect(state.schedule!.endTime, '11:00');
      checked('disabled weekly schedule survives client recreation');
      await automaticSettings();
      await screen('automation');
      await state.runTaskNow(offset: 1, start: '14:00');
      await until(() => state.tasks.isNotEmpty);
      final taskId = state.tasks.first.id;
      state.setForeground(false);
      Task? task;
      final deadline = DateTime.now().add(const Duration(seconds: 90));
      while (DateTime.now().isBefore(deadline)) {
        task = Task(await state.api.get('/tasks/$taskId') as Json);
        if (task.terminal) break;
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(task?.status, 'succeeded', reason: task?.lastError?.message);
      state.setForeground(true);
      await until(
        () => state.tasks.any((t) => t.id == taskId && t.status == 'succeeded'),
      );
      checked('unattended server task and foreground reconciliation');
      await tester.ensureVisible(find.text('任务'));
      await screen('task-succeeded');
      state.go('me', 'records');
      await state.loadRecords();
      expect(state.history, isNotEmpty);
      expect(state.eventLog, isNotEmpty);
      checked('history and persistent event log');
      await screen('records');
      await state.logout(silent: true);
      expect(state.loggedIn, isFalse);
      expect(state.lastTicket, isNull);
      final (refresh, _, _) = await TokenVault().load();
      expect(refresh, isNull);
      state.go('home');
      checked('logout and local session cleanup');
      await screen('logged-out');
      binding.reportData ??= {};
      binding.reportData!['checks'] = checks;
      binding.reportData!['school'] = 'local mock only';
      await tester.pumpWidget(const SizedBox.shrink());
      semantics.dispose();
      semanticsDisposed = true;
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
