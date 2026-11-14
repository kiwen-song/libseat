import 'package:flutter_test/flutter_test.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/live/live_status.dart';

Reservation res(
  String status, {
  String id = 'r1',
  String date = '2026-11-08',
  String start = '10:30',
  String end = '13:00',
  String? checkIn,
  String? returnBy,
}) => Reservation.from({
  'id': id,
  'booking_date': date,
  'room_name': '三楼理科书库',
  'seat_name': '64',
  'start_time': start,
  'end_time': end,
  'status': status,
  'check_in_deadline': checkIn,
  'return_deadline': returnBy,
});

/// 上海时间 → UTC。
DateTime sh(String hm) => shanghaiAt('2026-11-08', hm)!;

void main() {
  test('school times are interpreted in Asia/Shanghai', () {
    expect(sh('10:30'), DateTime.utc(2026, 11, 8, 2, 30));
  });

  test('reserved seat counts down to start, then to the check-in deadline', () {
    final r = res('reserved', checkIn: '2026-11-08T03:00:00Z');
    final phases = liveTimeline(r, sh('09:00'));
    expect(phases.map((p) => p.stage), ['reserved', 'check_in']);
    expect(phases[0].until, sh('10:30'));
    expect(phases[0].countdownTo, sh('10:30'));
    expect(phases[0].text, contains('签到截止 11:00'));
    expect(phases[1].from, sh('10:30'));
    expect(phases[1].until, sh('11:00'));
    expect(phases[1].urgent, isTrue);
    expect(phases[1].short.length, lessThanOrEqualTo(7));
    expect(phases[0].short, '64号');
    expect(phases[1].title, '请签到 · 64号 · 三楼理科书库');

    final late = liveTimeline(r, sh('10:45'));
    expect(late.map((p) => p.stage), ['check_in']);
    expect(liveTimeline(r, sh('11:05')), isEmpty);
  });

  test(
    'studying shows progress to the end; away counts to return deadline',
    () {
      final study = liveTimeline(res('in_use'), sh('11:00')).single;
      expect(study.stage, 'in_use');
      expect(study.progressFrom, sh('10:30'));
      expect(study.progressTo, sh('13:00'));
      expect(study.countdownTo, sh('13:00'));

      final away = liveTimeline(
        res('away', returnBy: '2026-11-08T03:45:00Z'),
        sh('11:20'),
      ).single;
      expect(away.until, sh('11:45'));
      expect(away.text, '请在 11:45 前返回座位 · 10:30–13:00');
      expect(liveTimeline(res('in_use'), sh('13:00')), isEmpty);
    },
  );

  test('picks today\'s most urgent reservation and ignores other days', () {
    final now = sh('09:00');
    final tomorrow = res('reserved', id: 'tomorrow', date: '2026-11-09');
    final later = res('reserved', id: 'later', start: '15:00', end: '17:00');
    final early = res('reserved', id: 'early', start: '10:00', end: '12:00');
    final done = res('completed', id: 'done');
    expect(liveReservation([tomorrow, done], now), isNull);
    expect(liveReservation([later, early, tomorrow], now)!.id, 'early');
    final away = res('away', id: 'away', start: '08:00', end: '12:00');
    expect(liveReservation([early, away], now)!.id, 'away');
  });
}
