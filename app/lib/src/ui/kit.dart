// 组件：卡片、小组件、状态签、按钮、分段控件、开关、提示条、头像、骨架。
// 每个组件对应 public/app.css 中的同名类，尺寸与动效保持一致。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../icons.dart';
import '../theme.dart';

/// 按下缩小（CSS :active { transform: scale(x) }）。
class Pressable extends StatefulWidget {
  const Pressable({
    super.key,
    required this.child,
    this.onTap,
    this.scale = .97,
    this.enabled = true,
    this.semantics,
    this.haptic = false,
    this.behavior = HitTestBehavior.opaque,
  });

  final Widget child;
  final VoidCallback? onTap;
  final double scale;
  final bool enabled;
  final String? semantics;
  final bool haptic;
  final HitTestBehavior behavior;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> {
  bool _down = false;

  void _set(bool v) {
    if (_down != v && mounted) setState(() => _down = v);
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.enabled && widget.onTap != null;
    return Semantics(
      button: true,
      enabled: active,
      label: widget.semantics,
      child: GestureDetector(
        behavior: widget.behavior,
        onTapDown: active ? (_) => _set(true) : null,
        onTapUp: active ? (_) => _set(false) : null,
        onTapCancel: active ? () => _set(false) : null,
        onTap: active
            ? () {
                if (widget.haptic) HapticFeedback.lightImpact();
                widget.onTap!();
              }
            : null,
        child: AnimatedScale(
          scale: _down ? widget.scale : 1,
          duration: Duration(milliseconds: _down ? 120 : 280),
          curve: Curves2.ease,
          child: widget.child,
        ),
      ),
    );
  }
}

/// .card：白色大圆角卡片，--e1 阴影 + 0.5px 发丝描边。
class ZCard extends StatelessWidget {
  const ZCard({
    super.key,
    required this.child,
    this.padding = EdgeInsets.zero,
    this.onTap,
    this.enabled = true,
    this.color,
    this.gradient,
    this.radius = Dims.rCard,
    this.semantics,
    this.minHeight = 0,
    this.clip = true,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final bool enabled;
  final Color? color;
  final Gradient? gradient;
  final double radius;
  final String? semantics;
  final double minHeight;
  final bool clip;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final br = BorderRadius.circular(radius);
    Widget box = DecoratedBox(
      decoration: BoxDecoration(
        color: color ?? t.card,
        borderRadius: br,
        boxShadow: t.e1,
      ),
      child: ClipRRect(
        borderRadius: br,
        clipBehavior: clip ? Clip.antiAlias : Clip.none,
        child: DecoratedBox(
          decoration: BoxDecoration(gradient: gradient),
          position: DecorationPosition.background,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: br,
              border: Border.all(color: t.hair, width: .5),
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: minHeight),
              child: Padding(padding: padding, child: child),
            ),
          ),
        ),
      ),
    );
    if (onTap == null) {
      return Semantics(container: true, label: semantics, child: box);
    }
    if (!enabled) box = Opacity(opacity: .55, child: box);
    return Pressable(
      onTap: onTap,
      enabled: enabled,
      semantics: semantics,
      child: box,
    );
  }
}

/// .tile：标签在上、数值在下（justify-content: space-between），最小高度 96。
class Tile extends StatelessWidget {
  const Tile({
    super.key,
    required this.top,
    this.bottom,
    this.onTap,
    this.enabled = true,
    this.square = false,
    this.dim = false,
    this.minHeight = 96,
    this.color,
    this.gradient,
    this.semantics,
    this.padding,
  });

  final Widget top;
  final Widget? bottom;
  final VoidCallback? onTap;
  final bool enabled, square, dim;
  final double minHeight;
  final Color? color;
  final Gradient? gradient;
  final String? semantics;
  final EdgeInsets? padding;

  @override
  Widget build(BuildContext context) {
    final narrow = context.dims.narrow;
    final pad =
        padding ??
        (square
            ? (narrow
                  ? const EdgeInsets.fromLTRB(13, 14, 13, 14)
                  : const EdgeInsets.fromLTRB(14, 15, 12, 16))
            : (narrow
                  ? const EdgeInsets.fromLTRB(13, 14, 13, 14)
                  : const EdgeInsets.fromLTRB(16, 15, 16, 16)));
    Widget body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      spacing: 6,
      children: [top, ?bottom],
    );
    if (dim) body = Opacity(opacity: .5, child: body);
    return ZCard(
      onTap: onTap,
      enabled: enabled,
      padding: pad,
      minHeight: minHeight,
      color: color,
      gradient: gradient,
      semantics: semantics,
      child: body,
    );
  }
}

/// .t-label
class TLabel extends StatelessWidget {
  const TLabel(
    this.text, {
    super.key,
    this.icon,
    this.color,
    this.size = 13,
    this.line = 18,
    this.maxLines = 1,
    this.trailing,
  });
  final String text;
  final String? icon;
  final Color? color;
  final double size, line;
  final int maxLines;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final c = color ?? t.ink2;
    return Row(
      spacing: 6,
      crossAxisAlignment: maxLines > 1
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: [
        if (icon != null) ZIcon(icon!, size: 20, color: c),
        Flexible(
          child: Text(
            text,
            maxLines: maxLines,
            overflow: TextOverflow.ellipsis,
            softWrap: maxLines > 1,
            style: T.s(size, line, FontWeight.w600, c),
          ),
        ),
        ?trailing,
      ],
    );
  }
}

/// .t-value，可带 small 单位；时段用 en dash 分隔。
class TValue extends StatelessWidget {
  const TValue(
    this.text, {
    super.key,
    this.small,
    this.size,
    this.line,
    this.color,
    this.noWrap = false,
  });
  final String text;
  final String? small;
  final double? size, line;
  final Color? color;
  final bool noWrap;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final style = T
        .value(
          t,
          size: size ?? (context.dims.narrow ? 20 : 22),
          line: line ?? 27,
        )
        .copyWith(color: color ?? t.ink);
    final parts = text.split('–');
    final spans = <InlineSpan>[];
    for (var i = 0; i < parts.length; i++) {
      if (i > 0) {
        spans.add(
          TextSpan(
            text: ' – ',
            style: style.copyWith(
              color: t.ink3,
              fontWeight: FontWeight.w600,
              letterSpacing: -2,
            ),
          ),
        );
      }
      spans.add(TextSpan(text: parts[i]));
    }
    if (small != null) {
      spans.add(const WidgetSpan(child: SizedBox(width: 3)));
      spans.add(
        TextSpan(text: small, style: T.s(13, 13, FontWeight.w600, t.ink2)),
      );
    }
    return Text.rich(
      TextSpan(style: style, children: spans),
      maxLines: noWrap ? 1 : null,
      softWrap: !noWrap,
      overflow: noWrap ? TextOverflow.fade : null,
    );
  }
}

/// .t-sub
class TSub extends StatelessWidget {
  const TSub(this.text, {super.key, this.maxLines});
  final String text;
  final int? maxLines;
  @override
  Widget build(BuildContext context) => Text(
    text,
    maxLines: maxLines,
    overflow: maxLines == null ? null : TextOverflow.ellipsis,
    style: T.sub(context.tok),
  );
}

/// 数值块：value + 可选 sub。
class ValueBlock extends StatelessWidget {
  const ValueBlock({super.key, required this.value, this.sub});
  final Widget value;
  final String? sub;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [value, if (sub != null && sub!.isNotEmpty) TSub(sub!)],
  );
}

enum Tone { accent, ok, warn, bad, idle }

/// .chip 状态签：圆点 + 短词；live 时圆点闪烁。
class ZChip extends StatelessWidget {
  const ZChip(
    this.label, {
    super.key,
    this.tone = Tone.idle,
    this.dot = false,
    this.live = false,
    this.icon,
    this.wrap = false,
  });
  final String label;
  final Tone tone;
  final bool dot, live, wrap;
  final String? icon;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final (bg, fg) = switch (tone) {
      Tone.accent => (t.accentSoft, t.accentInk),
      Tone.ok => (t.greenSoft, t.greenInk),
      Tone.warn => (t.orangeSoft, t.orangeInk),
      Tone.bad => (t.redSoft, t.redInk),
      Tone.idle => (t.block, t.ink2),
    };
    final text = Text(
      label,
      maxLines: wrap ? null : 1,
      softWrap: wrap,
      overflow: wrap ? null : TextOverflow.ellipsis,
      style: T.s(12, wrap ? 16 : 14, FontWeight.w600, fg, num: true),
    );
    return Container(
      constraints: BoxConstraints(
        minHeight: wrap ? 28 : 26,
        maxHeight: wrap ? double.infinity : 26,
      ),
      padding: EdgeInsets.symmetric(
        horizontal: wrap ? 12 : 10,
        vertical: wrap ? 6 : 0,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          if (dot) live ? _Pulse(child: _Dot(fg)) : _Dot(fg),
          if (icon != null) ZIcon(icon!, size: 14, color: fg, stroke: 2),
          wrap ? Flexible(child: text) : Flexible(child: text),
        ],
      ),
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot(this.color);
  final Color color;
  @override
  Widget build(BuildContext context) => Container(
    width: 6,
    height: 6,
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
  );
}

/// @keyframes pulse { 50% { opacity: .45 } }，周期 1.5s。
class _Pulse extends StatefulWidget {
  const _Pulse({required this.child});
  final Widget child;
  @override
  State<_Pulse> createState() => _PulseState();
}

class _PulseState extends State<_Pulse> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );
  late final Animation<double> _a = TweenSequence([
    TweenSequenceItem(tween: Tween(begin: 1.0, end: .45), weight: 1),
    TweenSequenceItem(tween: Tween(begin: .45, end: 1.0), weight: 1),
  ]).animate(CurvedAnimation(parent: _c, curve: Curves.easeInOut));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (context.reduceMotion) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      FadeTransition(opacity: _a, child: widget.child);
}

class Pulse extends StatelessWidget {
  const Pulse({super.key, required this.child, this.on = true});
  final Widget child;
  final bool on;
  @override
  Widget build(BuildContext context) => on ? _Pulse(child: child) : child;
}

/// .banner 提示条：橙色（警示）或蓝色（信息），可带一个下划线动作。
class ZBanner extends StatelessWidget {
  const ZBanner(
    this.text, {
    super.key,
    this.info = false,
    this.action,
    this.onAction,
  });
  final String text;
  final bool info;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final bg = info ? t.accentSoft : t.orangeSoft;
    final fg = info ? t.accentInk : t.orangeInk;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(Dims.rBlock),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: ZIcon('alert', size: 18, color: fg),
            ),
            Expanded(
              child: Text(text, style: T.s(14, 20, FontWeight.w500, fg)),
            ),
            if (action != null)
              TextButton(
                onPressed: onAction,
                style: TextButton.styleFrom(
                  foregroundColor: fg,
                  minimumSize: const Size(64, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  textStyle: T.s(15, 20, FontWeight.w600, fg),
                ),
                child: Text(action!),
              ),
          ],
        ),
      ),
    );
  }
}

enum CtaKind { primary, danger, ghost, ghostDanger }

/// 主按钮沿用配色，使用 Material 涟漪和轻圆角。
class Cta extends StatelessWidget {
  const Cta(
    this.label, {
    super.key,
    this.onTap,
    this.kind = CtaKind.primary,
    this.icon,
    this.enabled = true,
    this.height = 52,
    this.fontSize = 17,
    this.busy = false,
  });
  final String label;
  final VoidCallback? onTap;
  final CtaKind kind;
  final String? icon;
  final bool enabled, busy;
  final double height, fontSize;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final (bg, fg) = switch (kind) {
      CtaKind.primary => (t.accent, Colors.white),
      CtaKind.danger => (t.redFill, Colors.white),
      CtaKind.ghost => (t.block, t.ink),
      CtaKind.ghostDanger => (t.block, t.redInk),
    };
    final on = enabled && !busy && onTap != null;
    return SizedBox(
      height: height,
      child: FilledButton(
        onPressed: on ? onTap : null,
        style: FilledButton.styleFrom(
          backgroundColor: bg,
          foregroundColor: fg,
          disabledBackgroundColor: Tok.mix(bg, .45),
          disabledForegroundColor: Tok.mix(fg, .55),
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 22),
          minimumSize: Size(0, height),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          textStyle: T.s(fontSize, 22, FontWeight.w600, fg),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            if (busy)
              Spinner(color: fg)
            else if (icon != null)
              ZIcon(icon!, size: 19, color: fg),
            Flexible(
              child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ],
        ),
      ),
    );
  }
}

/// Material 文字按钮，保留现有文本和颜色。
class TextBtn extends StatelessWidget {
  const TextBtn(
    this.label, {
    super.key,
    this.onTap,
    this.icon,
    this.enabled = true,
    this.color,
  });
  final String label;
  final VoidCallback? onTap;
  final String? icon;
  final bool enabled;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final on = enabled && onTap != null;
    final c = on ? (color ?? t.accentInk) : t.ink3;
    return TextButton(
      onPressed: on ? onTap : null,
      style: TextButton.styleFrom(
        foregroundColor: c,
        disabledForegroundColor: t.ink3,
        minimumSize: const Size(44, 44),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        textStyle: T.s(15, 20, FontWeight.w600, c),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          if (icon != null) ZIcon(icon!, size: 18, color: c),
          Text(label),
        ],
      ),
    );
  }
}

/// .pill-btn
class PillBtn extends StatelessWidget {
  const PillBtn(this.label, {super.key, this.onTap});
  final String label;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return Pressable(
      onTap: onTap,
      scale: .94,
      semantics: label,
      child: Container(
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: t.block,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(label, style: T.s(13, 13, FontWeight.w600, t.ink)),
      ),
    );
  }
}

/// 工具按钮使用 Material 点击反馈；小按钮保留轻背景。
class IconBtn extends StatelessWidget {
  const IconBtn(
    this.icon, {
    super.key,
    this.onTap,
    this.small = false,
    this.semantics,
    this.spinning = false,
  });
  final String icon;
  final VoidCallback? onTap;
  final bool small, spinning;
  final String? semantics;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final size = small ? 40.0 : 48.0;
    Widget ic = ZIcon(
      icon,
      size: small ? 18 : 21,
      color: small ? t.ink2 : t.ink,
    );
    if (spinning) ic = Spin(child: ic);
    return IconButton(
      onPressed: onTap,
      tooltip: semantics,
      constraints: BoxConstraints(minWidth: size, minHeight: size),
      padding: const EdgeInsets.all(10),
      style: IconButton.styleFrom(
        backgroundColor: small ? t.block : Colors.transparent,
        minimumSize: Size(size, size),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      icon: ic,
    );
  }
}

/// 弹层关闭按钮。
class CloseX extends StatelessWidget {
  const CloseX({super.key, this.onTap});
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) => IconButton(
    onPressed: onTap,
    tooltip: '关闭',
    constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
    icon: Icon(Icons.close_rounded, size: 22, color: context.tok.ink2),
  );
}

/// 匀速旋转。
class Spin extends StatefulWidget {
  const Spin({
    super.key,
    required this.child,
    this.period = const Duration(milliseconds: 800),
  });
  final Widget child;
  final Duration period;
  @override
  State<Spin> createState() => _SpinState();
}

class _SpinState extends State<Spin> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: widget.period,
  )..repeat();
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      RotationTransition(turns: _c, child: widget.child);
}

/// .spinner：16px 圆环，右侧缺口。
class Spinner extends StatelessWidget {
  const Spinner({super.key, this.color, this.size = 16});
  final Color? color;
  final double size;
  @override
  Widget build(BuildContext context) => Semantics(
    label: '正在读取',
    child: Spin(
      child: SizedBox(
        width: size,
        height: size,
        child: CustomPaint(
          painter: _RingPainter(color ?? context.tok.accentInk),
        ),
      ),
    ),
  );
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    final r = Rect.fromLTWH(1, 1, size.width - 2, size.height - 2);
    canvas.drawArc(r, -0.75 * 3.14159, 1.5 * 3.14159, false, p);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.color != color;
}

/// .seg 分段控件（iOS 26 胶囊）。
class Seg<V> extends StatelessWidget {
  const Seg({
    super.key,
    required this.items,
    required this.value,
    required this.onChanged,
    this.label,
  });
  final List<(V, String)> items;
  final V value;
  final ValueChanged<V> onChanged;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return Semantics(
      label: label,
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: t.block,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          spacing: 2,
          children: [
            for (final (v, l) in items)
              Expanded(
                child: Semantics(
                  selected: v == value,
                  button: true,
                  label: l,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      if (v != value) HapticFeedback.selectionClick();
                      onChanged(v);
                    },
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 250),
                      curve: Curves2.ease,
                      constraints: const BoxConstraints(minHeight: 34),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: v == value
                            ? t.segOn
                            : t.segOn.withValues(alpha: 0),
                        borderRadius: BorderRadius.circular(999),
                        boxShadow: v == value
                            ? const [
                                BoxShadow(
                                  offset: Offset(0, 1),
                                  blurRadius: 3,
                                  color: Color(0x1F000000),
                                ),
                                BoxShadow(
                                  offset: Offset(0, 1),
                                  blurRadius: 1,
                                  color: Color(0x0A000000),
                                ),
                              ]
                            : null,
                      ),
                      child: AnimatedDefaultTextStyle(
                        duration: const Duration(milliseconds: 250),
                        style: T.s(
                          13,
                          13,
                          FontWeight.w600,
                          v == value ? t.ink : t.ink2,
                        ),
                        child: Text(
                          l,
                          maxLines: 1,
                          overflow: TextOverflow.fade,
                          softWrap: false,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Material 开关，操作和返回交互与 Android 保持一致。
class ZSwitch extends StatelessWidget {
  const ZSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.label,
    this.enabled = true,
  });
  final bool value, enabled;
  final ValueChanged<bool> onChanged;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return Semantics(
      label: label,
      child: SizedBox(
        width: 52,
        height: 40,
        child: Switch(
          value: value,
          onChanged: enabled ? onChanged : null,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          activeThumbColor: Colors.white,
          activeTrackColor: t.accent,
          inactiveThumbColor: t.ink3,
          inactiveTrackColor: t.inset,
        ),
      ),
    );
  }
}

/// .avatar：灰色渐变圆，显示名字首字。
class Avatar extends StatelessWidget {
  const Avatar({super.key, this.name, this.large = false});
  final String? name;
  final bool large;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final size = large ? 56.0 : 38.0;
    final n = name ?? '';
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFFA9ADB6), Color(0xFF868A93)],
        ),
        boxShadow: large ? null : t.e1,
      ),
      child: n.isNotEmpty
          ? Text(
              n.characters.first,
              style: T.s(
                large ? 23 : 16,
                large ? 23 : 16,
                FontWeight.w600,
                Colors.white,
              ),
            )
          : ZIcon('person', size: large ? 28 : 20, color: Colors.white),
    );
  }
}

/// 骨架块（.sk）。
class SkeletonCard extends StatelessWidget {
  const SkeletonCard({super.key, this.minHeight = 96, this.lines = 2});
  final double minHeight;
  final int lines;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    Widget bar(double w, double h) => FractionallySizedBox(
      widthFactor: w,
      alignment: Alignment.centerLeft,
      child: Container(
        height: h,
        margin: const EdgeInsets.only(top: 4, bottom: 12),
        decoration: BoxDecoration(
          color: t.block,
          borderRadius: BorderRadius.circular(7),
        ),
      ),
    );
    return ZCard(
      padding: const EdgeInsets.all(18),
      minHeight: minHeight,
      child: Pulse(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [bar(.4, 14), if (lines > 1) bar(.62, 28)],
        ),
      ),
    );
  }
}

/// .sec 小节标题（楼层）。
class SecTitle extends StatelessWidget {
  const SecTitle(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
    child: Text(text, style: T.cap(context.tok)),
  );
}

/// .foot 说明文字。
class Foot extends StatelessWidget {
  const Foot(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8),
    child: Text(text, style: T.foot(context.tok)),
  );
}

/// .empty
class EmptyNote extends StatelessWidget {
  const EmptyNote(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 24),
    child: Center(
      child: Text(text, style: T.s(14, 20, FontWeight.w400, context.tok.ink2)),
    ),
  );
}

/// .tile-icon：36px 圆角方块图标。
class TileIcon extends StatelessWidget {
  const TileIcon(this.icon, {super.key, this.tone = Tone.accent});
  final String icon;
  final Tone tone;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final (bg, fg) = switch (tone) {
      Tone.ok => (t.greenSoft, t.greenInk),
      Tone.idle => (t.block, t.ink2),
      _ => (t.accentSoft, t.accentInk),
    };
    return Container(
      width: 36,
      height: 36,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: ZIcon(icon, size: 20, color: fg),
    );
  }
}

/// .chev
class Chev extends StatelessWidget {
  const Chev({super.key, this.color, this.size = 16, this.icon = 'chevR'});
  final Color? color;
  final double size;
  final String icon;
  @override
  Widget build(BuildContext context) =>
      ZIcon(icon, size: size, color: color ?? context.tok.ink3, stroke: 2.2);
}
