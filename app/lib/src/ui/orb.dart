// 圆形主操作（FlClash 启动键）：自习中 / 处理中由圆形变为九瓣花形，处理中缓慢旋转、标签闪烁。
//   .orb-wrap 100×100，.orb 88×88；drop-shadow(0 10px 14px accent 34%)
//   circle → path：opacity .35s ease，transform .5s spring；花形 rotate(-40deg) scale(.8) → none
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';
import 'kit.dart';

/// 九瓣花形：r = 50 · (1 − d + d·cos 9t)，d = 0.05（与 app.js 的 cookie() 相同）。
Path cookiePath(double size, {double depth = .05}) {
  final p = Path();
  final k = size / 100;
  for (var i = 0; i < 108; i++) {
    final t = i / 108 * math.pi * 2;
    final r = 50 * (1 - depth + depth * math.cos(9 * t));
    final x = (50 + r * math.sin(t)) * k, y = (50 - r * math.cos(t)) * k;
    i == 0 ? p.moveTo(x, y) : p.lineTo(x, y);
  }
  return p..close();
}

class Orb extends StatefulWidget {
  const Orb({
    super.key,
    required this.label,
    this.onTap,
    this.on = false,
    this.busy = false,
    this.enabled = true,
    this.semantics,
  });

  final String label;
  final VoidCallback? onTap;

  /// 自习进行中：花形。
  final bool on;

  /// 处理中：花形 + 旋转 + 标签闪烁。
  final bool busy;
  final bool enabled;
  final String? semantics;

  @override
  State<Orb> createState() => _OrbState();
}

class _OrbState extends State<Orb> with TickerProviderStateMixin {
  late final AnimationController _morph = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 500),
    value: _flower ? 1 : 0,
  );
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 4),
  );
  bool _down = false;

  bool get _flower => widget.on || widget.busy;

  @override
  void initState() {
    super.initState();
    if (widget.busy) _spin.repeat();
  }

  @override
  void didUpdateWidget(Orb old) {
    super.didUpdateWidget(old);
    if (_flower != (old.on || old.busy)) {
      _flower ? _morph.forward() : _morph.reverse();
    }
    if (widget.busy && !_spin.isAnimating) {
      _spin.repeat();
    } else if (!widget.busy && _spin.isAnimating) {
      _spin
          .animateTo(
            _spin.value < .5 ? 0 : 1,
            duration: const Duration(milliseconds: 400),
            curve: Curves2.ease,
          )
          .then((_) {
            if (!widget.busy) _spin.value = 0;
          });
    }
  }

  @override
  void dispose() {
    _morph.dispose();
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final narrow = context.dims.narrow;
    final wrap = narrow ? 88.0 : 100.0, size = narrow ? 80.0 : 88.0;
    final long = widget.label.characters.length > 2;
    final fontSize = narrow ? (long ? 14.0 : 16.0) : (long ? 15.0 : 17.0);
    final disabled = !widget.enabled && !widget.busy;
    final active = widget.enabled && !widget.busy && widget.onTap != null;
    final reduce = context.reduceMotion;

    Widget label = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Text(
        widget.label,
        textAlign: TextAlign.center,
        style: T.s(
          fontSize,
          fontSize * 1.15,
          FontWeight.w600,
          disabled ? t.ink3 : Colors.white,
        ),
      ),
    );
    if (widget.busy && !reduce) label = Pulse(child: label);

    return SizedBox(
      width: wrap,
      height: wrap,
      child: Center(
        child: Semantics(
          button: true,
          enabled: active,
          label: widget.semantics ?? widget.label,
          child: GestureDetector(
            onTapDown: active ? (_) => setState(() => _down = true) : null,
            onTapUp: active ? (_) => setState(() => _down = false) : null,
            onTapCancel: active ? () => setState(() => _down = false) : null,
            onTap: active
                ? () {
                    HapticFeedback.mediumImpact();
                    widget.onTap!();
                  }
                : null,
            child: AnimatedScale(
              scale: _down ? .92 : 1,
              duration: Duration(milliseconds: _down ? 150 : 350),
              curve: Curves2.spring,
              child: SizedBox(
                width: size,
                height: size,
                child: Stack(
                  alignment: Alignment.center,
                  clipBehavior: Clip.none,
                  children: [
                    Positioned.fill(
                      child: AnimatedBuilder(
                        animation: Listenable.merge([_morph, _spin]),
                        builder: (context, _) => CustomPaint(
                          painter: _OrbPainter(
                            morph: _morph.value,
                            spin: reduce ? 0 : _spin.value,
                            fill: disabled ? t.block : t.accent,
                            shadow: disabled ? null : Tok.mix(t.accent, .34),
                          ),
                        ),
                      ),
                    ),
                    label,
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _OrbPainter extends CustomPainter {
  _OrbPainter({
    required this.morph,
    required this.spin,
    required this.fill,
    required this.shadow,
  });

  final double morph, spin;
  final Color fill;
  final Color? shadow;

  static final Map<double, Path> _paths = {};

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width;
    final c = Offset(s / 2, s / 2);
    // 透明度：0.35s ease（时间轴前 70%）；形变：0.5s spring。
    final fade = Curves2.ease.transform((morph / .7).clamp(0, 1));
    final shape = Curves2.spring.transform(morph.clamp(0, 1));
    final circleOpacity = 1 - fade, circleScale = 1 - .14 * shape;
    final flowerOpacity = fade,
        flowerScale = .8 + .2 * shape,
        flowerTurn = -40 * (1 - shape) * math.pi / 180;
    final flower = _paths[s] ??= cookiePath(s);

    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(spin * math.pi * 2);
    canvas.translate(-c.dx, -c.dy);

    void drawCircle(Paint p, Offset off) {
      canvas.drawCircle(c + off, s / 2 * circleScale, p);
    }

    void drawFlower(Paint p, Offset off) {
      canvas.save();
      canvas.translate(c.dx + off.dx, c.dy + off.dy);
      canvas.rotate(flowerTurn);
      canvas.scale(flowerScale);
      canvas.translate(-c.dx, -c.dy);
      canvas.drawPath(flower, p);
      canvas.restore();
    }

    if (shadow != null) {
      // 阴影方向固定朝下，不随旋转：把偏移量反向旋转。
      final a = -spin * math.pi * 2;
      final off = Offset(-10 * math.sin(a), 10 * math.cos(a));
      final sp = Paint()
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7);
      if (circleOpacity > 0) {
        drawCircle(
          sp..color = shadow!.withValues(alpha: shadow!.a * circleOpacity),
          off,
        );
      }
      if (flowerOpacity > 0) {
        drawFlower(
          sp..color = shadow!.withValues(alpha: shadow!.a * flowerOpacity),
          off,
        );
      }
    }
    final p = Paint()..isAntiAlias = true;
    if (circleOpacity > 0) {
      drawCircle(
        p..color = fill.withValues(alpha: fill.a * circleOpacity),
        Offset.zero,
      );
    }
    if (flowerOpacity > 0) {
      drawFlower(
        p..color = fill.withValues(alpha: fill.a * flowerOpacity),
        Offset.zero,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OrbPainter old) =>
      old.morph != morph ||
      old.spin != spin ||
      old.fill != fill ||
      old.shadow != shadow;
}
