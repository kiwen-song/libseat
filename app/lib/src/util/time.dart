// 日期与时间：学校日期一律按 Asia/Shanghai（UTC+8，无夏令时）解释。
// 对应 app.js 的 todayStr / shiftDate / fmtDate / relDay / hm / fmtRemain 等。

const _week = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'];

/// 服务器时钟偏移（server_time − 本机时间），用于倒计时与“今天”的判断。
Duration serverSkew = Duration.zero;

DateTime nowUtc() => DateTime.now().toUtc().add(serverSkew);

/// 上海当地时间（以 UTC DateTime 表达当地墙上时间）。
DateTime shanghaiNow() => nowUtc().add(const Duration(hours: 8));

String _two(int v) => v.toString().padLeft(2, '0');

String ymd(DateTime d) => '${d.year}-${_two(d.month)}-${_two(d.day)}';

String todayStr() => ymd(shanghaiNow());

String shiftDate(String d, int days) {
  final p = parseYmd(d);
  if (p == null) return d;
  return ymd(p.add(Duration(days: days)));
}

DateTime? parseYmd(String? d) {
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(d ?? '');
  if (m == null) return null;
  return DateTime.utc(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!), 12);
}

class DayParts {
  const DayParts(this.m, this.day, this.week);
  final int m, day;
  final String week;
}

DayParts? dayParts(String? d) {
  final p = parseYmd(d);
  if (p == null) return null;
  return DayParts(p.month, p.day, _week[p.weekday % 7]);
}

/// 11月6日 周五
String fmtDate(String? d) {
  final p = dayParts(d);
  return p != null
      ? '${p.m}月${p.day}日 ${p.week}'
      : (d == null || d.isEmpty ? '日期待同步' : d);
}

/// 11月6日
String fmtMD(String? d) {
  final p = dayParts(d);
  return p != null ? '${p.m}月${p.day}日' : '待同步';
}

/// 今天 / 明天 / 后天 / 昨天，其余为空。
String relDay(String? d, {String? today}) {
  final a = parseYmd(d), b = parseYmd(today ?? todayStr());
  if (a == null || b == null) return '';
  final diff = a.difference(b).inHours ~/ 24;
  return const {0: '今天', 1: '明天', 2: '后天', -1: '昨天'}[diff] ?? '';
}

/// 统一为 HH:MM；数字视为当天分钟数。
String hm(Object? v) {
  if (v == null || v == '') return '—';
  final s = v.toString();
  final m = RegExp(r'(\d{1,2}):(\d{2})').firstMatch(s);
  if (m != null) return '${m[1]!.padLeft(2, '0')}:${m[2]}';
  final n = num.tryParse(s);
  if (n != null && n >= 0 && n <= 1440) {
    return '${_two(n ~/ 60)}:${_two(n.toInt() % 60)}';
  }
  return s;
}

/// HH:MM → 分钟；无效返回 null。
int? minutesOf(Object? v) {
  final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(hm(v));
  return m == null ? null : int.parse(m[1]!) * 60 + int.parse(m[2]!);
}

String hmOf(int minutes) => '${_two(minutes ~/ 60)}:${_two(minutes % 60)}';

/// 倒计时 mm:ss 或 h:mm:ss。
String fmtRemain(Duration d) {
  final s = d.inSeconds < 0 ? 0 : d.inSeconds;
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, ss = s % 60;
  return h > 0 ? '$h:${_two(m)}:${_two(ss)}' : '${_two(m)}:${_two(ss)}';
}

/// 1 小时 20 分 / 45 分钟
String fmtMinutes(num total) {
  final m = total.round() < 0 ? 0 : total.round();
  final h = m ~/ 60;
  return h > 0 ? '$h 小时${m % 60 > 0 ? ' ${m % 60} 分' : ''}' : '$m 分钟';
}

String fmtDur(Duration d) => fmtMinutes(d.inMilliseconds / 60000);

/// 学校当地日期 + HH:MM → UTC 时刻。
DateTime? schoolInstant(String date, String time) {
  final d = parseYmd(date), m = minutesOf(time);
  if (d == null || m == null) return null;
  return DateTime.utc(
    d.year,
    d.month,
    d.day,
  ).add(Duration(minutes: m)).subtract(const Duration(hours: 8));
}

/// RFC3339 → 上海当地 HH:MM。
String localHm(DateTime utc) {
  final l = utc.toUtc().add(const Duration(hours: 8));
  return '${_two(l.hour)}:${_two(l.minute)}';
}

/// 记录页时间：11/6 21:05
String fmtStamp(DateTime utc) {
  final l = utc.toUtc().add(const Duration(hours: 8));
  return '${l.month}/${l.day} ${_two(l.hour)}:${_two(l.minute)}';
}

String shortBuilding(String? name) =>
    (name ?? '').replaceAll(RegExp(r'图书馆$'), '').replaceAll(RegExp(r'校区$'), '');

/// 崇山 · 3F
String placeOf(String? building, int? floor) => [
  shortBuilding(building),
  if (floor != null && floor > 0) '${floor}F',
].where((s) => s.isNotEmpty).join(' · ');

const weekNames = ['一', '二', '三', '四', '五', '六', '日'];
