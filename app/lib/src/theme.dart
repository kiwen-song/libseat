// 座约 · 设计令牌。数值逐项对应 public/app.css 的 :root 变量（浅色 / 深色各一套），
// 便当盒布局参照 FlClash v0.9.3 仪表盘与 Apple HIG。颜色只表达状态与操作。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const _spring = Cubic(.32, .72, 0, 1);
const _ease = Cubic(.2, .8, .2, 1);

/// CSS `--spring` / `--ease`。
abstract final class Curves2 {
  static const Curve spring = _spring;
  static const Curve ease = _ease;
}

Color _rgba(int r, int g, int b, double a) => Color.fromRGBO(r, g, b, a);

/// 一套颜色与阴影令牌（对应 app.css 的 :root）。
@immutable
class Tok {
  const Tok({
    required this.dark,
    required this.page,
    required this.card,
    required this.block,
    required this.inset,
    required this.ink,
    required this.ink2,
    required this.ink3,
    required this.sep,
    required this.hair,
    required this.accent,
    required this.accentInk,
    required this.accentSoft,
    required this.green,
    required this.greenInk,
    required this.greenSoft,
    required this.orange,
    required this.orangeInk,
    required this.orangeSoft,
    required this.red,
    required this.redInk,
    required this.redSoft,
    required this.redFill,
    required this.glass,
    required this.glassLine,
    required this.lens,
    required this.scrim,
    required this.e1,
    required this.e2,
    required this.glow,
  });

  final bool dark;
  final Color page, card, block, inset, ink, ink2, ink3, sep, hair;
  final Color accent, accentInk, accentSoft;
  final Color green, greenInk, greenSoft;
  final Color orange, orangeInk, orangeSoft;
  final Color red, redInk, redSoft, redFill;
  final Color glass, glassLine, lens, scrim;
  final List<BoxShadow> e1, e2;

  /// 主卡片右上角状态光的浓度（--glow）。
  final double glow;

  static final light = Tok(
    dark: false,
    page: const Color(0xFFF2F2F7),
    card: const Color(0xFFFFFFFF),
    block: const Color(0xFFF2F2F7),
    inset: const Color(0xFFE5E5EA),
    ink: const Color(0xFF111114),
    ink2: const Color(0xFF6E6E73),
    ink3: const Color(0xFFAEAEB2),
    sep: _rgba(60, 60, 67, .14),
    hair: _rgba(0, 0, 0, .045),
    accent: const Color(0xFF0071E3),
    accentInk: const Color(0xFF0066CC),
    accentSoft: _rgba(0, 113, 227, .11),
    green: const Color(0xFF34C759),
    greenInk: const Color(0xFF1C7C36),
    greenSoft: _rgba(52, 199, 89, .15),
    orange: const Color(0xFFFF9500),
    orangeInk: const Color(0xFFA64B00),
    orangeSoft: _rgba(255, 149, 0, .15),
    red: const Color(0xFFFF3B30),
    redInk: const Color(0xFFC9001A),
    redSoft: _rgba(255, 59, 48, .11),
    redFill: const Color(0xFFD9271E),
    glass: _rgba(255, 255, 255, .74),
    glassLine: _rgba(0, 0, 0, .06),
    lens: _rgba(120, 120, 128, .14),
    scrim: _rgba(0, 0, 0, .26),
    e1: [
      BoxShadow(
        offset: const Offset(0, .5),
        blurRadius: 1,
        color: _rgba(0, 0, 0, .05),
      ),
      BoxShadow(
        offset: const Offset(0, 2),
        blurRadius: 6,
        color: _rgba(0, 0, 0, .04),
      ),
      BoxShadow(
        offset: const Offset(0, 12),
        blurRadius: 32,
        spreadRadius: -6,
        color: _rgba(0, 0, 0, .09),
      ),
    ],
    e2: [
      BoxShadow(
        offset: const Offset(0, 1),
        blurRadius: 3,
        color: _rgba(0, 0, 0, .06),
      ),
      BoxShadow(
        offset: const Offset(0, 10),
        blurRadius: 24,
        color: _rgba(0, 0, 0, .08),
      ),
      BoxShadow(
        offset: const Offset(0, 32),
        blurRadius: 64,
        spreadRadius: -12,
        color: _rgba(0, 0, 0, .22),
      ),
    ],
    glow: .11,
  );

  static final darkTok = Tok(
    dark: true,
    page: const Color(0xFF000000),
    card: const Color(0xFF1C1C1E),
    block: const Color(0xFF2C2C2E),
    inset: const Color(0xFF3A3A3C),
    ink: const Color(0xFFFFFFFF),
    ink2: _rgba(235, 235, 245, .62),
    ink3: _rgba(235, 235, 245, .3),
    sep: _rgba(84, 84, 88, .6),
    hair: _rgba(255, 255, 255, .06),
    accent: const Color(0xFF0071E3),
    accentInk: const Color(0xFF4DA3FF),
    accentSoft: _rgba(10, 132, 255, .2),
    green: const Color(0xFF30D158),
    greenInk: const Color(0xFF4CD964),
    greenSoft: _rgba(48, 209, 88, .18),
    orange: const Color(0xFFFF9F0A),
    orangeInk: const Color(0xFFFFB340),
    orangeSoft: _rgba(255, 159, 10, .18),
    red: const Color(0xFFFF453A),
    redInk: const Color(0xFFFF6961),
    redSoft: _rgba(255, 69, 58, .18),
    redFill: const Color(0xFFD9271E),
    glass: _rgba(36, 36, 38, .72),
    glassLine: _rgba(255, 255, 255, .09),
    lens: _rgba(120, 120, 128, .32),
    scrim: _rgba(0, 0, 0, .5),
    e1: [
      BoxShadow(
        offset: const Offset(0, 1),
        blurRadius: 2,
        color: _rgba(0, 0, 0, .5),
      ),
      BoxShadow(
        offset: const Offset(0, 10),
        blurRadius: 28,
        spreadRadius: -6,
        color: _rgba(0, 0, 0, .55),
      ),
    ],
    e2: [
      BoxShadow(
        offset: const Offset(0, 2),
        blurRadius: 6,
        color: _rgba(0, 0, 0, .5),
      ),
      BoxShadow(
        offset: const Offset(0, 32),
        blurRadius: 64,
        spreadRadius: -12,
        color: _rgba(0, 0, 0, .7),
      ),
    ],
    glow: .17,
  );

  /// `color-mix(in srgb, c p%, transparent)`。
  static Color mix(Color c, double p) => c.withValues(alpha: c.a * p);

  /// 分段控件选中项：浅色为卡片白，深色为 --inset。
  Color get segOn => dark ? inset : card;

  SystemUiOverlayStyle get overlay => dark
      ? SystemUiOverlayStyle.light.copyWith(
          statusBarColor: const Color(0x00000000),
          systemNavigationBarColor: const Color(0x00000000),
          systemNavigationBarContrastEnforced: false,
        )
      : SystemUiOverlayStyle.dark.copyWith(
          statusBarColor: const Color(0x00000000),
          systemNavigationBarColor: const Color(0x00000000),
          systemNavigationBarContrastEnforced: false,
        );
}

/// 尺寸常量（--r-card、--gap 等）。宽屏（≥720px）与窄屏（<375px）各有覆盖。
@immutable
class Dims {
  const Dims({required this.width});
  final double width;

  bool get wide => width >= 720;
  bool get narrow => width < 375;

  double get gap => wide
      ? 16
      : narrow
      ? 10
      : 12;
  double get side => wide
      ? 24
      : narrow
      ? 12
      : 16;
  double get shell => wide ? 920 : 560;

  static const rCard = 28.0;
  static const rBlock = 18.0;
  static const rField = 12.0;
  static const rSheet = 34.0;
}

/// 主题作用域：令牌 + 尺寸，供所有自绘组件读取。
class Z extends InheritedWidget {
  const Z({
    super.key,
    required this.tok,
    required this.dims,
    required super.child,
  });

  final Tok tok;
  final Dims dims;

  static Z of(BuildContext context) {
    final z = context.dependOnInheritedWidgetOfExactType<Z>();
    assert(z != null, 'Z scope missing');
    return z!;
  }

  static Tok tokOf(BuildContext context) => of(context).tok;

  @override
  bool updateShouldNotify(Z old) =>
      old.tok != tok || old.dims.width != dims.width;
}

extension ZContext on BuildContext {
  Tok get tok => Z.of(this).tok;
  Dims get dims => Z.of(this).dims;
  bool get reduceMotion => MediaQuery.maybeDisableAnimationsOf(this) ?? false;
}

/// 文字样式：字号 / 行高 / 字重逐项来自 app.css。行高以 height = 行高 / 字号 表达。
abstract final class T {
  static const _tab = [FontFeature.tabularFigures()];

  static TextStyle s(
    double size,
    double line,
    FontWeight w,
    Color c, {
    double ls = 0,
    bool num = false,
  }) => TextStyle(
    fontSize: size,
    height: line / size,
    fontWeight: w,
    color: c,
    letterSpacing: ls,
    fontFeatures: num ? _tab : null,
    leadingDistribution: TextLeadingDistribution.even,
  );

  static TextStyle body(Tok t) => s(15, 21.75, FontWeight.w400, t.ink);
  static TextStyle cap(Tok t) => s(13, 18, FontWeight.w600, t.ink2);
  static TextStyle h1(Tok t, {double size = 34, double line = 41}) =>
      s(size, line, FontWeight.w700, t.ink, ls: size * .01);
  static TextStyle label(Tok t) => s(13, 18, FontWeight.w600, t.ink2);
  static TextStyle value(Tok t, {double size = 22, double line = 27}) =>
      s(size, line, FontWeight.w700, t.ink, ls: -.02 * size, num: true);
  static TextStyle sub(Tok t) => s(13, 18, FontWeight.w400, t.ink2);
  static TextStyle foot(Tok t) => s(13, 19, FontWeight.w400, t.ink2);
}
