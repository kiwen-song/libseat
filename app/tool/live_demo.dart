// 设备上手动验证实况通知（不含账号和学校请求）：
//   flutter build apk --debug --target=tool/live_demo.dart
//   adb install -r build/app/outputs/flutter-apk/app-debug.apk
//   adb shell am start -n com.zuoyue.app/com.zuoyue.zuoyue.MainActivity --ez enable-impeller false
// 依次显示“自习中”（25 秒）→“暂离中”（25 秒）→ 清除；期间用
//   adb shell dumpsys notification --noredact
// 查看 flags（FLAG_PROMOTED_ONGOING = 0x40000）、chronometer 和 shortCriticalText。
import 'package:flutter/material.dart';
import 'package:zuoyue/src/api/models.dart';
import 'package:zuoyue/src/live/live_status.dart';
import 'package:zuoyue/src/util/time.dart';

String _hm(DateTime utc) {
  final s = utc.add(const Duration(hours: 8));
  // Each demo reservation belongs to today; cap relative times at its edges.
  final day = ymd(s).compareTo(todayStr());
  if (day > 0) return '24:00';
  if (day < 0) return '00:00';
  return '${s.hour.toString().padLeft(2, '0')}:${s.minute.toString().padLeft(2, '0')}';
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final status = ValueNotifier('准备中');
  runApp(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: ValueListenableBuilder(
            valueListenable: status,
            builder: (_, v, _) => Text(v),
          ),
        ),
      ),
    ),
  );
  final live = LiveStatus();
  status.value = '权限：${await live.requestPermission()}';
  final now = nowUtc();
  Reservation r(String s, {DateTime? returnBy}) => Reservation.from({
    'id': 'live-demo',
    'booking_date': todayStr(),
    'room_name': '三楼理科书库',
    'seat_name': '64',
    'start_time': _hm(now.subtract(const Duration(minutes: 30))),
    'end_time': _hm(now.add(const Duration(minutes: 90))),
    'status': s,
    'return_deadline': returnBy?.toIso8601String(),
  });
  const demo = String.fromEnvironment('LIVE_DEMO');
  if (demo == 'reserved' || demo == 'reserved_persistent') {
    // 下一分钟开始、3 分钟后签到截止：用于验证 App 进程不在时由闹钟切换到“请签到”。
    // reserved_persistent 留出 15 分钟，供锁屏截图和进程回收检查使用。
    final start = DateTime.utc(
      now.year,
      now.month,
      now.day,
      now.hour,
      now.minute,
    ).add(Duration(minutes: demo == 'reserved_persistent' ? 15 : 1));
    await live.sync([
      Reservation.from({
        'id': 'live-demo-reserved',
        'booking_date': todayStr(),
        'room_name': '三楼理科书库',
        'seat_name': '64',
        'start_time': _hm(start),
        'end_time': _hm(start.add(const Duration(hours: 2))),
        'status': 'reserved',
        'check_in_deadline': start
            .add(Duration(minutes: demo == 'reserved_persistent' ? 30 : 3))
            .toIso8601String(),
      }),
    ]);
    status.value = 'reserved → check_in at ${_hm(start)}';
    return;
  }
  await live.sync([r('in_use')]);
  status.value = 'in_use';
  await Future<void>.delayed(const Duration(seconds: 25));
  await live.sync([r('away', returnBy: now.add(const Duration(minutes: 20)))]);
  status.value = 'away';
  await Future<void>.delayed(const Duration(seconds: 25));
  await live.clear();
  status.value = 'cleared';
}
