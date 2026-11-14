import 'dart:convert';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zuoyue/main.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/api/school_client.dart';
import 'package:zuoyue/src/state/app_state.dart';
import 'package:zuoyue/src/ui/flows.dart';
import 'package:zuoyue/src/ui/kit.dart';
import 'package:zuoyue/src/ui/seats.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('manual native flow works with the app API server stopped', (
    tester,
  ) async {
    final origin = Uri.parse(schoolOrigin);
    expect(
      ['10.0.2.2', '127.0.0.1', 'localhost'],
      contains(origin.host),
      reason: 'Local mock school only.',
    );
    expect(kDefaultApi, isEmpty);
    final semantics = tester.ensureSemantics();
    var disposed = false;
    addTearDown(() {
      if (!disposed) semantics.dispose();
    });
    final control = http.Client();
    addTearDown(control.close);
    Future<Json> mockState() async {
      final res = await control.get(origin.replace(path: '/__mock/state'));
      expect(res.statusCode, 200);
      return jsonDecode(res.body) as Json;
    }

    Future<void> configure(Json data) async {
      final res = await control.post(
        origin.replace(path: '/__mock/config'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode(data),
      );
      expect(res.statusCode, 200);
    }

    await mockState();
    final reset = await control.post(
      origin.replace(path: '/__mock/reset'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'scope': 'all'}),
    );
    expect(reset.statusCode, 200);
    await configure({
      'allow_early_checkin': false,
      'end_step_minutes': 60,
      'search_building_id': false,
    });
    addTearDown(
      () => configure({
        'allow_early_checkin': false,
        'end_step_minutes': 60,
        'search_building_id': false,
      }),
    );
    await TokenVault().clear();
    await TokenVault(namespace: 'zuoyue.school').clear();
    await CredentialVault().clear();
    await (await SharedPreferences.getInstance()).clear();
    var state = AppState();
    final checks = <String>[];
    void checked(String label) {
      checks.add(label);
      debugPrint('DIRECT_CHECK $label');
    }

    Future<void> until(bool Function() ready, {int seconds = 60}) async {
      final deadline = DateTime.now().add(Duration(seconds: seconds));
      while (!ready() && DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 150));
      }
      expect(
        ready(),
        isTrue,
        reason:
            'phase=${state.phase}, error=${state.error}, notice=${state.notice}, load=${state.loadError}',
      );
      expect(tester.takeException(), isNull);
    }

    Future<void> press(String label) async {
      await tester.pump(const Duration(milliseconds: 600));
      final cta = find.byWidgetPredicate((w) => w is Cta && w.label == label);
      final target = cta.evaluate().isNotEmpty
          ? cta.last
          : find.text(label).last;
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pump(const Duration(milliseconds: 600));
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

    Future<Finder> seatRow(String name) async {
      final row = find.byWidgetPredicate(
        (w) =>
            w is SeatOptionTile &&
            w.option.name == name &&
            w.option.room.id == '29',
      );
      while (row.evaluate().isEmpty &&
          find.text('显示更多座位').evaluate().isNotEmpty) {
        await press('显示更多座位');
      }
      expect(row, findsOneWidget);
      await tester.ensureVisible(row);
      return row;
    }

    Future<void> onlyScienceRoom() async {
      await press('房间');
      for (final target in [
        ...state.seatFilter!.targets,
      ].where((t) => t.roomId != '29')) {
        final remove = find.bySemanticsLabel(
          '删除 ${state.roomName(target.roomId)}',
        );
        await tester.ensureVisible(remove);
        await tester.tap(remove);
        await tester.pump(const Duration(milliseconds: 300));
      }
      await press('完成');
    }

    final capture = GlobalKey();
    Widget appWidget() => RepaintBoundary(
      key: capture,
      child: ZuoyueApp(state: state),
    );
    Future<void> screen(String name) async {
      await tester.pump(const Duration(milliseconds: 800));
      expect(tester.takeException(), isNull);
      final boundary =
          capture.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage();
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        binding.reportData ??= {};
        binding.reportData!['screenshots'] ??= <dynamic>[];
        (binding.reportData!['screenshots'] as List).add({
          'screenshotName': name,
          'bytes': bytes!.buffer.asUint8List(),
        });
      } finally {
        image.dispose();
      }
    }

    Future<void> solve() async {
      await until(() => state.pending != null && state.phase == Phase.captcha);
      final ch = state.pending!.ch;
      expect(ch.count, 3);
      expect(ch.image, startsWith('data:image/jpg'));
      final digest = sha256
          .convert(base64Decode(ch.image.split(',').last))
          .toString();
      final raw = (await mockState())['booking_captchas'] as List;
      final answer = raw.cast<Map>().singleWhere(
        (v) => v['image_sha256'] == digest,
      );
      await screen('direct-captcha');
      final rect = tester.getRect(
        find.byKey(const ValueKey('booking-captcha-image')),
      );
      for (final point in (answer['targets'] as List).cast<Map>()) {
        await tester.tapAt(
          Offset(
            rect.left + (point['x'] as num) / ch.width * rect.width,
            rect.top + (point['y'] as num) / ch.height * rect.height,
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
      }
      await until(
        () =>
            state.txn == null &&
            state.reservations.any((r) => r.status == 'reserved'),
      );
    }

    addTearDown(() => state.dispose());
    await state.init();
    await tester.pumpWidget(appWidget());
    expect(state.isManual, isTrue);
    expect(state.serverBase, isEmpty);
    expect(find.text('服务'), findsNothing);
    expect(find.text('自动预约'), findsNothing);
    await screen('direct-home');
    checked('manual default without server address');
    state.go('me', 'account');
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byIcon(Icons.arrow_back_rounded), findsOneWidget);
    await tester.tap(find.byTooltip('返回我的'));
    await until(() => state.page.isEmpty && state.tab == 'me');
    checked('Android toolbar arrow returns to the parent page');
    state.go('me', 'account');
    await press('登录');
    await until(() => find.byType(LoginBody).evaluate().isNotEmpty);
    expect(find.text('服务器'), findsNothing);
    expect(find.text('保存密码'), findsNothing);
    final fields = find.byType(EditableText);
    expect(fields, findsNWidgets(3));
    final username =
        '2026${(DateTime.now().microsecondsSinceEpoch % 100000000).toString().padLeft(8, '0')}';
    await tester.enterText(fields.at(0), username);
    await tester.enterText(fields.at(1), '000000');
    await until(() => find.byType(Image).evaluate().isNotEmpty);
    await tester.enterText(fields.at(2), 'abcd');
    FocusManager.instance.primaryFocus?.unfocus();
    await screen('direct-login');
    await press('登录');
    await until(
      () =>
          state.loggedIn &&
          state.overview != null &&
          find.byType(LoginBody).evaluate().isEmpty,
    );
    expect(state.account!.credentialsStored, isTrue);
    final remembered = await CredentialVault().load();
    expect(remembered?.username, username);
    expect(remembered?.password, '000000');
    final (schoolToken, _, _) = await TokenVault(namespace: 'zuoyue.school')
        .load();
    final (serverToken, _, _) = await TokenVault().load();
    expect(schoolToken, isNotNull);
    expect(serverToken, isNull);
    checked('direct school login and isolated secure token');
    state.go('home');
    await press('另有 1 个备选');
    await press('添加房间');
    await until(() => !state.catalogLoading);
    await press('二楼书库南');
    expect(find.text('房间顺序'), findsOneWidget);
    expect(state.draft.targets.map((target) => target.roomId), ['29', '30']);
    await screen('direct-room-order');
    await press('添加房间');
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('房间顺序'), findsOneWidget);
    expect(tester.takeException(), isNull);
    checked('room picker back restores the unsaved room order');
    await press('完成');
    await until(() => state.draft.targets.length == 3);
    expect(state.draft.targets.map((target) => target.roomId), [
      '29',
      '30',
      '11',
    ]);
    checked('home adds and commits a fallback room through the actual picker');
    state.touchDraft((d) {
      // Keep the mock booking valid even when the suite runs near midnight.
      d.dateMode = 'tomorrow';
      d.startMode = 'fixed';
      d.fixedStart = '08:00';
      d.hours = 2;
      d.fallback.allowShorter = true;
    });
    await press('找座');
    await solve();
    checked('native HTTP school booking with three ordered JPG clicks');
    await screen('direct-reserved');
    await configure({'allow_early_checkin': true});
    await press('签到');
    await until(
      () =>
          !state.actionBusy &&
          state.reservations.any((r) => r.status == 'in_use'),
    );
    await configure({'allow_early_checkin': false});
    checked('direct check-in');
    await screen('direct-in-use');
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
    checked('direct leave and return deadline');
    await screen('direct-away');
    await press('返回座位');
    await until(
      () =>
          !state.actionBusy &&
          state.reservations.any((r) => r.status == 'in_use'),
    );
    checked('direct return');
    await manage('结束自习');
    await until(
      () => !state.actionBusy && state.lastTicket?.status == 'completed',
    );
    checked('direct stop');
    await screen('direct-completed');
    await configure({'end_step_minutes': 30});
    final seeded = await control.post(
      origin.replace(path: '/__mock/seed'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'username': '202699998',
        'room': 29,
        'seat': '64',
        'date': state.draftDate(),
        'begin': '11:30',
        'end': '12:30',
        'status': 'RESERVE',
      }),
    );
    expect(seeded.statusCode, 201);
    final savedPreferences = jsonEncode(state.defaults.toJson());
    await state.openSeats();
    await tester.pump(const Duration(milliseconds: 800));
    expect(
      state.seatFilter!.targets.map((t) => t.roomId),
      state.defaults.targets.map((t) => t.roomId),
    );
    await press('房间');
    await press('添加房间');
    await press('二楼书库南');
    await press('完成');
    expect(state.seatFilter!.targets.map((t) => t.roomId), contains('11'));
    await press('筛选座位');
    await until(() => !state.seatSearching, seconds: 240);
    expect(state.seatSearchError, isEmpty);
    expect(
      state.seatOptions.map((s) => s.room.id).toSet(),
      containsAll(state.seatFilter!.targets.map((t) => t.roomId)),
    );
    expect(jsonEncode(state.defaults.toJson()), savedPreferences);
    await screen('direct-seat-multiroom');
    checked(
      'adding a temporary room shows seats from every selected room when school results omit building IDs',
    );
    await onlyScienceRoom();
    await press('筛选座位');
    await until(
      () => !state.seatSearching && state.seatOptions.isNotEmpty,
      seconds: 240,
    );
    final ranked = [...state.seatOptions]..sort(SeatOption.compare);
    expect(state.seatOptions, ranked);
    expect(state.seatOptions.every((s) => s.durationMinutes <= 360), isTrue);
    final chosen = state.seatOptions.singleWhere((s) => s.name == '64');
    expect(chosen.start, '08:00');
    expect(chosen.end, '11:30');
    expect(chosen.durationMinutes, 210);
    expect(jsonEncode(state.defaults.toJson()), savedPreferences);
    checked(
      'temporary room filter ranks the longest continuous windows without overwriting preferences',
    );
    await tester.tap(await seatRow('64'));
    await tester.pump(const Duration(milliseconds: 600));
    await screen('direct-seat-options');
    await press('查看房间座位图');
    await until(() => state.layoutView?.layout != null);
    final layout = state.layoutView!.layout!;
    expect(layout.rows, 10);
    expect(layout.cols, 20);
    expect(layout.cells, hasLength(200));
    expect(
      layout.cells.values.where((cell) => cell.type == 'seat'),
      hasLength(140),
    );
    expect(
      layout.cells.values.singleWhere((cell) => cell.name == '64').free,
      isFalse,
    );
    checked(
      'time-filtered seat map keeps a seat available before its later reservation',
    );
    await screen('direct-seat-map');
    final seat = find.bySemanticsLabel(RegExp(r'^64 号可预约(?:\n|$)'));
    await tester.ensureVisible(seat);
    await tester.tap(seat);
    await tester.pump(const Duration(milliseconds: 600));
    await press('加入预约偏好');
    await until(() => state.page == 'prefs');
    expect(state.editor!.targets.first.seatNames, contains('64'));
    checked('a free seat can be tapped and added to manual preferences');
    final decrease = find.bySemanticsLabel('减少时长');
    await tester.ensureVisible(decrease);
    await tester.tap(decrease);
    await tester.pump(const Duration(milliseconds: 600));
    expect(state.editor!.hours, 2);
    await press('添加');
    await press('二楼书库北');
    expect(find.text('添加房间'), findsNothing);
    expect(
      state.editor!.targets.map((target) => target.roomId),
      contains('12'),
    );
    await screen('direct-preferences');
    await press('保存');
    await until(() => !state.saving && state.page.isEmpty);
    expect(state.defaults.hours, 2);
    expect(state.defaults.targets.first.seatNames, contains('64'));
    expect(
      state.defaults.targets.map((target) => target.roomId),
      contains('12'),
    );
    checked('manual preference controls save seat, room and duration locally');
    state.go('home');
    state.again();
    state.touchDraft((d) {
      d.dateMode = 'tomorrow';
      d.startMode = 'fixed';
      d.fixedStart = '08:00';
      d.hours = 2;
    });
    await press('自己选座');
    await until(() => state.page == 'seats' && state.seatFilter != null);
    expect(state.seatFilter!.targets.first.seatNames, isEmpty);
    await onlyScienceRoom();
    await press('筛选座位');
    await until(
      () => !state.seatSearching && state.seatOptions.isNotEmpty,
      seconds: 240,
    );
    await tester.tap(await seatRow('64'));
    await tester.pump(const Duration(milliseconds: 600));
    await press('预约这个座位');
    await solve();
    expect(state.reservations.single.start, '08:00');
    expect(state.reservations.single.end, '11:30');
    checked(
      'choosing a seat books its exact three-and-a-half-hour continuous window',
    );
    await configure({'end_step_minutes': 60});
    await manage('取消预约');
    await until(
      () => !state.actionBusy && state.lastTicket?.status == 'cancelled',
    );
    checked('direct cancellation');
    await press('再约一次');
    state.touchDraft((d) {
      d.dateMode = 'tomorrow';
      d.startMode = 'fixed';
      d.fixedStart = '08:00';
    });
    await press('找座');
    await solve();
    checked('booking is usable immediately after cancellation');
    final cancelledId = state.reservations.single.upstreamId;
    await configure({
      'history_unavailable': true,
      'drop_next_action_response': true,
    });
    await manage('取消预约');
    await until(() => state.actionBusy && !state.actionChecking);
    expect(find.text('查询结果'), findsOneWidget);
    await screen('direct-cancel-pending');
    checked('lost cancellation response exposes a visible query button');
    await press('查询结果');
    await until(() => state.actionBusy && !state.actionChecking);
    await configure({'history_unavailable': false});
    await press('查询结果');
    await until(
      () => !state.actionBusy && state.lastTicket?.status == 'cancelled',
    );
    final actionCalls = ((await mockState())['action_calls'] as List)
        .cast<Map>();
    expect(
      actionCalls
          .where(
            (call) =>
                call['reservation_id'] == cancelledId &&
                call['action'] == 'cancel',
          )
          .length,
      1,
    );
    checked(
      'query recovers cancellation from real history aliases without another write',
    );
    state.go('me', 'records');
    await state.loadRecords();
    expect(state.history, isNotEmpty);
    expect(state.eventLog, isNotEmpty);
    expect(
      state.history.every(
        (r) => r.roomName.isNotEmpty && r.seatName.isNotEmpty,
      ),
      isTrue,
    );
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.text('房间待同步'), findsNothing);
    expect(find.text('预约成功'), findsWidgets);
    expect(find.text('取消预约成功'), findsWidgets);
    expect(find.text('还没有操作记录'), findsNothing);
    checked('compact school history locations and visible local operation log');
    await screen('direct-records');
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
    state = AppState();
    await state.init();
    await tester.pumpWidget(appWidget());
    await until(() => state.loggedIn && state.overview != null);
    expect(state.isManual, isTrue);
    expect(state.defaults.hours, 2);
    expect(state.defaults.targets.first.seatNames, contains('64'));
    expect(
      state.defaults.targets.map((target) => target.roomId),
      contains('12'),
    );
    checked('recreated client reads school token and local preferences');
    state.go('me');
    await tester.pump(const Duration(milliseconds: 800));
    await press('自动预约');
    await until(() => !state.isManual && state.page == 'automation');
    checked('automatic service opens from My above live settings');
    expect(state.loggedIn, isFalse);
    expect(state.serverBase, isEmpty);
    state.go('me', 'account');
    await press('登录');
    await until(() => find.byType(LoginBody).evaluate().isNotEmpty);
    expect(find.byType(EditableText), findsNWidgets(4));
    await screen('automatic-server-required');
    await tester.tap(find.byTooltip('关闭').last);
    await tester.pump(const Duration(milliseconds: 600));
    state.go('me', 'automation');
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byTooltip('返回我的'));
    await until(
      () => state.isManual && state.tab == 'me' && state.page.isEmpty,
    );
    expect(find.text('自动预约服务'), findsNothing);
    state.go('home');
    expect(state.loggedIn, isTrue);
    checked(
      'automatic secondary page returns to the ordinary App with the manual session intact',
    );
    await state.logout(silent: true);
    expect(state.loggedIn, isFalse);
    final (afterLogout, _, _) = await TokenVault(namespace: 'zuoyue.school')
        .load();
    expect(afterLogout, isNull);
    checked('manual logout clears its secure token');
    binding.reportData ??= {};
    binding.reportData!['checks'] = checks;
    binding.reportData!['school'] = 'standalone local mock, Go API stopped';
    binding.reportData!['service'] = 'manual direct';
    binding.reportData!['server_address'] = '';
    await tester.pumpWidget(const SizedBox.shrink());
    semantics.dispose();
    disposed = true;
  }, timeout: const Timeout(Duration(minutes: 10)));
}
