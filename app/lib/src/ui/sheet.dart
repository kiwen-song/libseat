// 底部悬浮弹层（iOS 26 Sheet）：一次只显示一个；切换内容时不重放动画（对应 .sheet-mask.again）。
//   .sheet-mask { padding: 0 8px calc(8px + safe-b); background: scrim; fade .25s }
//   .sheet { max-width 520; radius 34; padding 8 20 20; animation: up .48s spring }（宽屏居中 + zoom）
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../icons.dart';
import '../theme.dart';
import 'kit.dart';

class SheetSpec {
  SheetSpec({
    required this.id,
    required this.title,
    required this.body,
    this.extra,
    this.onClose,
  });

  /// 同一 id 视为同一弹层（例如验证码换图），不重建。
  final String id;
  final String title;
  final WidgetBuilder body;
  final Widget? extra;

  /// 点遮罩、关闭按钮或系统返回键时调用；为空则直接关闭。
  final VoidCallback? onClose;
}

class Sheets extends ChangeNotifier {
  SheetSpec? current;
  bool get open => current != null;

  void show(SheetSpec spec) {
    current = spec;
    notifyListeners();
  }

  void close([String? id]) {
    if (current == null) return;
    if (id != null && current!.id != id && !current!.id.startsWith('$id:')) {
      return;
    }
    current = null;
    notifyListeners();
  }

  /// 用户要求关闭（遮罩 / × / 返回键）。
  void dismiss() {
    final c = current;
    if (c == null) return;
    if (c.onClose != null) {
      c.onClose!();
    } else {
      close();
    }
  }

  bool isOpen(String id) =>
      current != null && (current!.id == id || current!.id.startsWith('$id:'));
}

class SheetLayer extends StatefulWidget {
  const SheetLayer({super.key, required this.sheets});
  final Sheets sheets;
  @override
  State<SheetLayer> createState() => _SheetLayerState();
}

class _SheetLayerState extends State<SheetLayer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 480),
    reverseDuration: const Duration(milliseconds: 200),
  );
  SheetSpec? _shown;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    widget.sheets.addListener(_sync);
  }

  @override
  void dispose() {
    widget.sheets.removeListener(_sync);
    _c.dispose();
    super.dispose();
  }

  void _sync() {
    final next = widget.sheets.current;
    if (next == null) {
      if (_shown != null) {
        FocusManager.instance.primaryFocus?.unfocus();
        final g = _generation;
        _c.reverse().then((_) {
          if (mounted && g == _generation && widget.sheets.current == null) {
            setState(() => _shown = null);
          }
        });
      }
      return;
    }
    final fresh = _shown == null || _c.status == AnimationStatus.reverse;
    _generation++;
    setState(() => _shown = next);
    if (fresh) _c.forward(from: _shown == null ? 0 : _c.value);
  }

  @override
  Widget build(BuildContext context) {
    final spec = _shown;
    if (spec == null) return const SizedBox.shrink();
    final t = context.tok;
    final mq = MediaQuery.of(context);
    final wide = context.dims.wide;
    final kb = mq.viewInsets.bottom;
    final bottom = wide ? 24.0 : math.max(8 + mq.padding.bottom, kb + 8);
    final maxH = mq.size.height - mq.padding.top - 28 - (wide ? 24 : bottom);
    final enter = CurvedAnimation(
      parent: _c,
      curve: Curves2.spring,
      reverseCurve: Curves.easeIn,
    );
    final fade = CurvedAnimation(
      parent: _c,
      curve: const Interval(0, .52, curve: Curves.easeOut),
    );

    final panel = ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: 520,
        maxHeight: math.max(200, maxH),
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: t.card,
          borderRadius: BorderRadius.circular(Dims.rSheet),
          boxShadow: t.e2,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(Dims.rSheet),
          child: Material(
            type: MaterialType.transparency,
            child: SingleChildScrollView(
              key: ValueKey(spec.id.split(':').first),
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
              physics: const ClampingScrollPhysics(),
              child: Semantics(
                scopesRoute: true,
                namesRoute: true,
                explicitChildNodes: true,
                label: spec.title,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 5,
                        margin: const EdgeInsets.only(bottom: 8),
                        decoration: BoxDecoration(
                          color: t.ink3.withValues(alpha: t.ink3.a * .6),
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ),
                    Container(
                      constraints: const BoxConstraints(minHeight: 36),
                      margin: const EdgeInsets.only(bottom: 16),
                      child: Row(
                        spacing: 10,
                        children: [
                          Expanded(
                            child: Text(
                              spec.title,
                              style: T.s(20, 25, FontWeight.w700, t.ink),
                            ),
                          ),
                          ?spec.extra,
                          CloseX(onTap: widget.sheets.dismiss),
                        ],
                      ),
                    ),
                    Builder(builder: spec.body),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    return Positioned.fill(
      child: Stack(
        children: [
          Positioned.fill(
            child: FadeTransition(
              opacity: fade,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.sheets.dismiss,
                child: ColoredBox(color: t.scrim),
              ),
            ),
          ),
          Positioned.fill(
            child: Padding(
              padding: wide
                  ? const EdgeInsets.all(24)
                  : EdgeInsets.fromLTRB(8, mq.padding.top + 20, 8, bottom),
              child: Align(
                alignment: wide ? Alignment.center : Alignment.bottomCenter,
                child: AnimatedBuilder(
                  animation: enter,
                  builder: (context, child) {
                    final v = enter.value;
                    final o = fade.value.clamp(0.0, 1.0);
                    if (wide) {
                      return Opacity(
                        opacity: o,
                        child: Transform.scale(
                          scale: .94 + .06 * v,
                          child: child,
                        ),
                      );
                    }
                    return Opacity(
                      opacity: o,
                      child: Transform.translate(
                        offset: Offset(0, 40 * (1 - v)),
                        child: child,
                      ),
                    );
                  },
                  child: panel,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── 弹层内常用块 ─────────────────────────────────────────────

/// .summary：座位号 + 房间 + 一行日期时段。
class Summary extends StatelessWidget {
  const Summary({
    super.key,
    this.seat,
    required this.title,
    required this.line,
  });
  final String? seat;
  final String title, line;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: t.block,
        borderRadius: BorderRadius.circular(Dims.rBlock),
      ),
      child: Row(
        spacing: 14,
        children: [
          if (seat != null)
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 52),
              child: Text(
                seat!.isEmpty ? '—' : seat!,
                style: T.s(34, 34, FontWeight.w700, t.ink, ls: -1, num: true),
              ),
            ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: T.s(16, 21, FontWeight.w600, t.ink)),
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    line,
                    style: T.s(13, 18, FontWeight.w500, t.ink2, num: true),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// .option-list 中的一项。
class OptionItem {
  OptionItem(
    this.label, {
    this.sub,
    this.selected = false,
    this.danger = false,
    this.icon,
    this.onTap,
  });
  final String label;
  final String? sub;
  final bool selected, danger;
  final String? icon;
  final VoidCallback? onTap;
}

class OptionList extends StatelessWidget {
  const OptionList(this.items, {super.key});
  final List<OptionItem> items;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return ClipRRect(
      borderRadius: BorderRadius.circular(Dims.rBlock),
      child: ColoredBox(
        color: t.block,
        child: Column(
          children: [
            for (var i = 0; i < items.length; i++)
              _Option(item: items[i], last: i == items.length - 1),
          ],
        ),
      ),
    );
  }
}

class _Option extends StatefulWidget {
  const _Option({required this.item, required this.last});
  final OptionItem item;
  final bool last;
  @override
  State<_Option> createState() => _OptionState();
}

class _OptionState extends State<_Option> {
  bool _down = false;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final it = widget.item;
    final color = it.danger
        ? t.redInk
        : it.selected
        ? t.accentInk
        : t.ink;
    return Semantics(
      button: true,
      selected: it.selected,
      label: it.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _down = true),
        onTapUp: (_) => setState(() => _down = false),
        onTapCancel: () => setState(() => _down = false),
        onTap: it.onTap == null
            ? null
            : () {
                HapticFeedback.selectionClick();
                it.onTap!();
              },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          constraints: const BoxConstraints(minHeight: 54),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            color: _down ? t.inset : t.inset.withValues(alpha: 0),
            border: widget.last
                ? null
                : Border(bottom: BorderSide(color: t.sep, width: .5)),
          ),
          child: Row(
            spacing: 12,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      it.label,
                      style: T.s(
                        16,
                        21,
                        it.selected || it.danger
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color,
                      ),
                    ),
                    if (it.sub != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Text(
                          it.sub!,
                          style: T.s(12, 16, FontWeight.w400, t.ink2),
                        ),
                      ),
                  ],
                ),
              ),
              if (it.selected)
                ZIcon('check', size: 20, color: t.accentInk)
              else if (it.icon != null)
                ZIcon(
                  it.icon!,
                  size: it.icon == 'chevR' ? 16 : 20,
                  color: it.icon == 'chevR' ? t.ink3 : t.accentInk,
                  stroke: it.icon == 'chevR' ? 2.2 : 1.8,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// .sheet-note
class SheetNote extends StatelessWidget {
  const SheetNote(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Transform.translate(
      offset: const Offset(0, -4),
      child: Text(text, style: T.s(15, 21, FontWeight.w400, context.tok.ink2)),
    ),
  );
}

/// 时间滚轮（替代 input[type=time]）。
class TimeWheel extends StatelessWidget {
  const TimeWheel({
    super.key,
    required this.value,
    required this.onChanged,
    this.height = 168,
  });
  final String value;
  final ValueChanged<String> onChanged;
  final double height;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(value);
    final h = m == null ? 8 : int.parse(m[1]!),
        mi = m == null ? 0 : int.parse(m[2]!) ~/ 5 * 5;
    return SizedBox(
      height: height,
      child: CupertinoTheme(
        data: CupertinoThemeData(
          brightness: t.dark ? Brightness.dark : Brightness.light,
          textTheme: CupertinoTextThemeData(
            dateTimePickerTextStyle: T.s(
              22,
              28,
              FontWeight.w500,
              t.ink,
              num: true,
            ),
          ),
        ),
        child: CupertinoDatePicker(
          mode: CupertinoDatePickerMode.time,
          use24hFormat: true,
          minuteInterval: 5,
          initialDateTime: DateTime(2026, 1, 1, h, mi),
          onDateTimeChanged: (d) => onChanged(
            '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}',
          ),
        ),
      ),
    );
  }
}

/// .sheet-actions：两个并排按钮。
class SheetActions extends StatelessWidget {
  const SheetActions({super.key, required this.children});
  final List<Widget> children;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: Row(
      spacing: 10,
      children: [for (final c in children) Expanded(child: c)],
    ),
  );
}

/// 选择器（替代 <select>）：胶囊显示当前值，点开选项弹层由调用方处理。
class SelectPill extends StatelessWidget {
  const SelectPill({
    super.key,
    required this.label,
    required this.onTap,
    this.icon = 'chevD',
  });
  final String label;
  final VoidCallback onTap;
  final String icon;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return Pressable(
      onTap: onTap,
      scale: .96,
      semantics: label,
      child: Container(
        height: 38,
        padding: const EdgeInsets.fromLTRB(14, 0, 10, 0),
        decoration: BoxDecoration(
          color: t.block,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            Text(label, style: T.s(16, 20, FontWeight.w400, t.ink, num: true)),
            ZIcon(icon, size: 14, color: const Color(0xFF8E8E93), stroke: 1.8),
          ],
        ),
      ),
    );
  }
}
