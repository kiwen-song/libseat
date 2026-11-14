import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zuoyue/main.dart';
import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/direct_api_client.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/state/app_state.dart';
import 'package:zuoyue/src/ui/fields.dart';
import 'package:zuoyue/src/ui/seats.dart';
import 'package:zuoyue/src/ui/sheet.dart';

import 'seat_search_test.dart' show SeatFixture;
import 'support.dart';

Finder sheet(Finder finder) =>
    find.descendant(of: find.byType(SheetLayer), matching: finder);

void main() {
  for (final width in [360.0, 390.0, 430.0]) {
    for (final theme in ['light', 'dark']) {
      testWidgets(
        'seat filters and ranked results fit ${width.toInt()}px in $theme',
        (tester) async {
          tester.view.physicalSize = Size(width, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          SharedPreferences.setMockInitialValues({
            'base': 'https://server.example',
          });
          final fixture = SeatFixture();
          final state = AppState(
            api: ApiClient(MemoryVault(), client: MockClient(fixture.handle)),
            directApi: DirectApiClient(
              vault: MemoryVault(),
              credentials: MemoryCredentials(),
            ),
          );
          await tester.runAsync(() async {
            await state.init();
            await state.api.adoptTokens(testTokens());
            state.themeMode = theme;
            state.defaults.targets = [Target(buildingId: '2', roomId: '29')];
            state.draft
              ..dateMode = fixture.date
              ..startMode = 'fixed'
              ..fixedStart = '08:00';
            await state.openSeats();
          });
          await tester.pumpWidget(ZuoyueApp(state: state));
          await tester.pump(const Duration(milliseconds: 800));
          expect(
            tester.getTopLeft(find.text('房间')).dy,
            lessThan(tester.getTopLeft(find.text('开始时间')).dy),
          );
          expect(find.text('1 三楼理科书库'), findsOneWidget);
          await tester.tap(find.text('房间'));
          await tester.pump(const Duration(milliseconds: 800));
          expect(
            sheet(find.byType(ZField)),
            findsNothing,
            reason: 'this editor filters rooms, not pinned seat numbers',
          );
          await tester.tap(sheet(find.text('添加房间')));
          await tester.pump(const Duration(milliseconds: 800));
          await tester.ensureVisible(sheet(find.text('二楼书库北')));
          await tester.tap(sheet(find.text('二楼书库北')));
          await tester.pump(const Duration(milliseconds: 800));
          await tester.tap(sheet(find.bySemanticsLabel('上移 二楼书库北')));
          await tester.pump(const Duration(milliseconds: 400));
          await tester.tap(sheet(find.text('完成')));
          await tester.pump(const Duration(milliseconds: 800));
          expect(state.seatFilter!.targets.map((t) => t.roomId), ['12', '29']);
          expect(state.defaults.targets.single.roomId, '29');
          await tester.runAsync(state.searchSeats);
          await tester.pump(const Duration(milliseconds: 800));
          final rows = tester
              .widgetList<SeatOptionTile>(find.byType(SeatOptionTile))
              .toList();
          expect(rows.map((row) => row.option.name), ['64', '8', '65', '67']);
          expect(rows.map((row) => row.option.durationMinutes), [
            360,
            300,
            210,
            150,
          ]);
          expect(tester.takeException(), isNull);
          final chosen = find.byKey(const ValueKey('seat-option:2'));
          await tester.ensureVisible(chosen);
          await tester.tap(chosen);
          await tester.pump(const Duration(milliseconds: 800));
          expect(sheet(find.textContaining('08:00–11:30')), findsOneWidget);
          expect(sheet(find.text('连续可约 3 小时 30 分')), findsOneWidget);
          await tester.tap(sheet(find.text('预约这个座位')));
          await tester.pump(const Duration(milliseconds: 800));
          expect(fixture.booking!['duration_minutes'], 210);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          state.dispose();
        },
      );
    }
  }
}
