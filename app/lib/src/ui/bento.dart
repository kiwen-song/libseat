// 便当盒网格：等价于 CSS
//   .bento { display:grid; grid-template-columns: repeat(4, 1fr); grid-auto-flow: row dense; gap }
//   .bento > * { grid-column: span c; grid-row: span r }（宽屏使用 C / R 覆盖）
// 行高为 auto：由单行项目决定，跨行项目不够高时把差额平均分给所跨的行；项目拉伸填满所占区域。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme.dart';

class Cell extends ParentDataWidget<_CellData> {
  const Cell({
    super.key,
    this.c = 4,
    this.r = 1,
    this.wc,
    this.wr,
    this.center = false,
    required super.child,
  });

  /// 列跨度（手机）。
  final int c;

  /// 行跨度（手机）。
  final int r;

  /// 宽屏（≥720px）覆盖：CSS 中的 --C / --R。
  final int? wc, wr;

  /// justify-self: center（.text-btn）。
  final bool center;

  @override
  void applyParentData(RenderObject renderObject) {
    final d = renderObject.parentData as _CellData;
    if (d.c != c ||
        d.r != r ||
        d.wc != wc ||
        d.wr != wr ||
        d.center != center) {
      d
        ..c = c
        ..r = r
        ..wc = wc
        ..wr = wr
        ..center = center;
      renderObject.parent?.markNeedsLayout();
    }
  }

  @override
  Type get debugTypicalAncestorWidgetClass => Bento;
}

class _CellData extends ContainerBoxParentData<RenderBox> {
  int c = 4, r = 1;
  int? wc, wr;
  bool center = false;
}

class Bento extends MultiChildRenderObjectWidget {
  const Bento({super.key, required super.children});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderBento(gap: context.dims.gap, wide: context.dims.wide);

  @override
  // ignore: library_private_types_in_public_api
  void updateRenderObject(BuildContext context, _RenderBento renderObject) {
    renderObject
      ..gap = context.dims.gap
      ..wide = context.dims.wide;
  }
}

class _RenderBento extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CellData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CellData> {
  _RenderBento({required double gap, required bool wide})
    : _gap = gap, // ignore: prefer_initializing_formals
      _wide = wide; // ignore: prefer_initializing_formals

  static const cols = 4;

  double _gap;
  set gap(double v) {
    if (v != _gap) {
      _gap = v;
      markNeedsLayout();
    }
  }

  bool _wide;
  set wide(bool v) {
    if (v != _wide) {
      _wide = v;
      markNeedsLayout();
    }
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CellData) child.parentData = _CellData();
  }

  ({int c, int r}) _span(_CellData d) {
    final c = (_wide ? (d.wc ?? d.c) : d.c).clamp(1, cols);
    final r = math.max(1, _wide ? (d.wr ?? d.r) : d.r);
    return (c: c, r: r);
  }

  /// 稠密放置：每个项目都从网格起点寻找第一个放得下的位置。
  List<({int row, int col, int c, int r})> _place() {
    final occ = <List<bool>>[];
    bool free(int row, int col, int c, int r) {
      for (var y = row; y < row + r; y++) {
        if (y >= occ.length) continue;
        for (var x = col; x < col + c; x++) {
          if (occ[y][x]) return false;
        }
      }
      return true;
    }

    final out = <({int row, int col, int c, int r})>[];
    var child = firstChild;
    while (child != null) {
      final d = child.parentData as _CellData;
      final s = _span(d);
      var placed = false;
      for (var row = 0; !placed; row++) {
        for (var col = 0; col <= cols - s.c; col++) {
          if (free(row, col, s.c, s.r)) {
            while (occ.length < row + s.r) {
              occ.add(List.filled(cols, false));
            }
            for (var y = row; y < row + s.r; y++) {
              for (var x = col; x < col + s.c; x++) {
                occ[y][x] = true;
              }
            }
            out.add((row: row, col: col, c: s.c, r: s.r));
            placed = true;
            break;
          }
        }
      }
      child = d.nextSibling;
    }
    return out;
  }

  // 首帧可能拿到 0 宽度（窗口尺寸尚未下发），宽度不能为负。
  double _colW(double width) => math.max(0, (width - _gap * (cols - 1)) / cols);
  double _spanW(double width, int c) =>
      math.max(0, _colW(width) * c + _gap * (c - 1));

  ({
    List<({int row, int col, int c, int r})> slots,
    List<double> rows,
    List<double> natural,
  })
  _measure(
    double width,
    Size Function(RenderBox child, BoxConstraints c) measure,
  ) {
    final slots = _place();
    final rowCount = slots.fold<int>(0, (m, s) => math.max(m, s.row + s.r));
    final rows = List<double>.filled(rowCount, 0);
    final natural = <double>[];
    var child = firstChild;
    var i = 0;
    while (child != null) {
      final s = slots[i];
      final h = measure(
        child,
        BoxConstraints(
          minWidth: _spanW(width, s.c),
          maxWidth: _spanW(width, s.c),
        ),
      ).height;
      natural.add(h);
      if (s.r == 1) rows[s.row] = math.max(rows[s.row], h);
      child = (child.parentData as _CellData).nextSibling;
      i++;
    }
    // 跨行项目：不足部分平均分给所跨的行。
    for (var k = 0; k < slots.length; k++) {
      final s = slots[k];
      if (s.r < 2) continue;
      var have = _gap * (s.r - 1);
      for (var y = s.row; y < s.row + s.r; y++) {
        have += rows[y];
      }
      final extra = natural[k] - have;
      if (extra > 0) {
        for (var y = s.row; y < s.row + s.r; y++) {
          rows[y] += extra / s.r;
        }
      }
    }
    return (slots: slots, rows: rows, natural: natural);
  }

  double _height(List<double> rows) => rows.isEmpty
      ? 0
      : rows.reduce((a, b) => a + b) + _gap * (rows.length - 1);

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final width = constraints.maxWidth;
    final m = _measure(width, (c, k) => c.getDryLayout(k));
    return constraints.constrain(Size(width, _height(m.rows)));
  }

  @override
  void performLayout() {
    final width = constraints.maxWidth;
    final m = _measure(width, (c, k) {
      c.layout(k, parentUsesSize: true);
      return c.size;
    });
    final tops = <double>[];
    var y = 0.0;
    for (final h in m.rows) {
      tops.add(y);
      y += h + _gap;
    }
    var child = firstChild;
    var i = 0;
    while (child != null) {
      final s = m.slots[i];
      final d = child.parentData as _CellData;
      var h = _gap * (s.r - 1);
      for (var r = s.row; r < s.row + s.r; r++) {
        h += m.rows[r];
      }
      final w = _spanW(width, s.c);
      final x = s.col * (_colW(width) + _gap);
      if (d.center) {
        child.layout(
          BoxConstraints(maxWidth: w, minHeight: h, maxHeight: h),
          parentUsesSize: true,
        );
        d.offset = Offset(x + (w - child.size.width) / 2, tops[s.row]);
      } else {
        // 保留自然高度的依赖：tight 会让卡片成为独立布局边界，
        // 任务状态等内容变高时无法通知网格重算行高。minHeight 仍保证同排拉伸。
        child.layout(
          BoxConstraints(minWidth: w, maxWidth: w, minHeight: h),
          parentUsesSize: true,
        );
        d.offset = Offset(x, tops[s.row]);
      }
      child = d.nextSibling;
      i++;
    }
    size = constraints.constrain(Size(width, _height(m.rows)));
  }

  @override
  double computeMinIntrinsicHeight(double width) =>
      computeDryLayout(BoxConstraints(maxWidth: width)).height;
  @override
  double computeMaxIntrinsicHeight(double width) =>
      computeMinIntrinsicHeight(width);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}

/// 入场动画：#view.enter .bento > * { animation: rise .5s var(--spring) backwards; } 逐项延迟 30ms。
/// 只在页面或预约状态切换时播放；数据刷新原地更新、不闪动。
class ViewEnter extends InheritedWidget {
  const ViewEnter({super.key, required this.animation, required super.child});
  final Animation<double> animation;

  static Animation<double>? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ViewEnter>()?.animation;

  @override
  bool updateShouldNotify(ViewEnter old) => old.animation != animation;
}

/// 总时长：最后一项延迟 180ms + 500ms。
const kEnterMs = 680;

class Rise extends StatelessWidget {
  const Rise({super.key, required this.index, required this.child});
  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final a = ViewEnter.of(context);
    if (a == null || context.reduceMotion) return child;
    final delay = index < 0 ? 0 : math.min(index + 1, 6) * 30;
    final curve = CurvedAnimation(
      parent: a,
      curve: Interval(
        delay / kEnterMs,
        (delay + 500) / kEnterMs,
        curve: Curves2.spring,
      ),
    );
    return AnimatedBuilder(
      animation: curve,
      child: child,
      builder: (context, child) {
        final v = curve.value;
        if (v >= 1) return child!;
        return Opacity(
          opacity: v.clamp(0, 1),
          child: Transform.translate(
            offset: Offset(0, 14 * (1 - v)),
            child: Transform.scale(scale: .985 + .015 * v, child: child),
          ),
        );
      },
    );
  }
}

/// 生成带入场动画的单元格。
List<Widget> cells(List<Cell> items) => [
  for (var i = 0; i < items.length; i++)
    Cell(
      key: items[i].key,
      c: items[i].c,
      r: items[i].r,
      wc: items[i].wc,
      wr: items[i].wr,
      center: items[i].center,
      child: Rise(index: i, child: items[i].child),
    ),
];
