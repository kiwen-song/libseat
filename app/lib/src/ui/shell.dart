// 外壳：底部悬浮 Dock（毛玻璃 + 滑动镜片）、顶部提示（toast）、页头与子页导航。
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../icons.dart';
import '../state/app_state.dart';
import '../theme.dart';
import 'kit.dart';

/// 毛玻璃：backdrop-filter: blur(24px) saturate(180%)。
class Glass extends StatelessWidget {
  const Glass({
    super.key,
    required this.child,
    required this.radius,
    this.shadow = true,
  });
  final Widget child;
  final double radius;
  final bool shadow;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final br = BorderRadius.circular(radius);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: br,
        boxShadow: shadow ? t.e2 : null,
      ),
      child: ClipRRect(
        borderRadius: br,
        child: BackdropFilter(
          filter: ImageFilter.compose(
            outer: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
            inner: const ColorFilter.matrix(_saturate180),
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: t.glass,
              borderRadius: br,
              border: Border.all(color: t.glassLine, width: .5),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

// saturate(1.8) 颜色矩阵。
const _saturate180 = <double>[
  1.6302, -0.5722, -0.0580, 0, 0, //
  -0.1698, 1.2278, -0.0580, 0, 0,
  -0.1698, -0.5722, 1.7420, 0, 0,
  0, 0, 0, 1, 0,
];

/// .dock：两项，宽 88，高 54；选中项下的镜片随标签滑动（.5s spring）。
class Dock extends StatelessWidget {
  const Dock({
    super.key,
    required this.index,
    required this.onTap,
    this.locked = false,
  });
  final int index;
  final ValueChanged<int> onTap;
  final bool locked;

  static const items = [('seat', '预约'), ('clock', '自动'), ('person', '我的')];

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return RepaintBoundary(
      child: Glass(
        radius: 999,
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: SizedBox(
          width: 88.0 * items.length,
          height: 54,
          child: Stack(
            children: [
              AnimatedPositioned(
                duration: context.reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 500),
                curve: Curves2.spring,
                left: 88.0 * index,
                top: 0,
                bottom: 0,
                width: 88,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: t.lens,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              Row(
                children: [
                  for (var i = 0; i < items.length; i++)
                    Pressable(
                      scale: .9,
                      semantics: items[i].$2,
                      onTap: locked
                          ? null
                          : () {
                              if (i != index) HapticFeedback.selectionClick();
                              onTap(i);
                            },
                      child: SizedBox(
                        width: 88,
                        height: 54,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          spacing: 1,
                          children: [
                            ZIcon(
                              items[i].$1,
                              size: 27,
                              color: i == index ? t.accentInk : t.ink,
                              stroke: i == index ? 2 : 1.7,
                            ),
                            Text(
                              items[i].$2,
                              style: T.s(
                                10,
                                13,
                                FontWeight.w600,
                                i == index ? t.accentInk : t.ink,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }
}

/// 顶部提示（.toast）：毛玻璃胶囊，从上方落下，4.2 秒后消失。
class Toasts extends StatelessWidget {
  const Toasts({super.key, required this.items});
  final List<ToastItem> items;

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top + 10;
    return Positioned(
      top: top,
      left: 16,
      right: 16,
      child: IgnorePointer(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [
                for (final t in items) _Toast(key: ValueKey(t.id), item: t),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Toast extends StatefulWidget {
  const _Toast({super.key, required this.item});
  final ToastItem item;
  @override
  State<_Toast> createState() => _ToastState();
}

class _ToastState extends State<_Toast> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 450),
  )..forward();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final err = widget.item.error;
    final a = CurvedAnimation(parent: _c, curve: Curves2.spring);
    return Semantics(
      liveRegion: true,
      child: AnimatedBuilder(
        animation: a,
        builder: (context, child) => Opacity(
          opacity: a.value.clamp(0, 1),
          child: Transform.translate(
            offset: Offset(0, -14 * (1 - a.value)),
            child: Transform.scale(scale: .96 + .04 * a.value, child: child),
          ),
        ),
        child: Glass(
          radius: 22,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 11, 18, 11),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [
                ZIcon(
                  err ? 'alert' : 'check',
                  size: 18,
                  color: err ? t.red : t.green,
                  stroke: 2.2,
                ),
                Flexible(
                  child: Text(
                    widget.item.message,
                    style: T.s(15, 20, FontWeight.w600, err ? t.redInk : t.ink),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// .hdr：说明行 + 34pt 大标题，右侧操作。
class PageHead extends StatelessWidget {
  const PageHead({
    super.key,
    required this.title,
    this.caption,
    this.actions = const [],
  });
  final String title;
  final String? caption;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final d = context.dims;
    return Padding(
      padding: EdgeInsets.fromLTRB(4, 10, 4, d.wide ? 22 : 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        spacing: 12,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (caption != null) Text(caption!, style: T.cap(t)),
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: T.h1(
                      t,
                      size: d.narrow ? 30 : 34,
                      line: d.narrow ? 36 : 41,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (actions.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Row(spacing: 10, children: actions),
            ),
        ],
      ),
    );
  }
}

/// 子页面使用 Android 返回箭头和紧凑标题。
class SubHead extends StatelessWidget {
  const SubHead({
    super.key,
    required this.title,
    required this.backLabel,
    required this.onBack,
    this.caption,
    this.action,
  });
  final String title, backLabel;
  final VoidCallback onBack;
  final String? caption;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 6, 4, 18),
      child: Row(
        spacing: 8,
        children: [
          IconButton(
            onPressed: onBack,
            tooltip: '返回$backLabel',
            icon: Icon(Icons.arrow_back_rounded, color: t.ink),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(title, style: T.h1(t, size: 28, line: 34)),
                ),
                if (caption != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(caption!, style: T.cap(t)),
                  ),
              ],
            ),
          ),
          ?action,
        ],
      ),
    );
  }
}
