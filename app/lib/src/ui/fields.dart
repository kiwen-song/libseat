// 输入框与表单行：
//   input { height 44; padding 0 14; radius 12; background block; 1px transparent border; 16px }
//   input:focus { border accent; background card; box-shadow 0 0 0 4px accent-soft }
//   .fl（登录表单行）、.row-field（分组表单行）、.stepper（时长加减）
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../icons.dart';
import '../theme.dart';
import 'kit.dart';

/// 带聚焦光圈的输入框。
class ZField extends StatefulWidget {
  const ZField({
    super.key,
    required this.controller,
    this.placeholder,
    this.height = 44,
    this.radius = Dims.rField,
    this.fontSize = 16,
    this.align = TextAlign.start,
    this.keyboard,
    this.obscure = false,
    this.autofill,
    this.onSubmit,
    this.onChanged,
    this.focusNode,
    this.action,
    this.semantics,
    this.formatters,
    this.numeric = false,
  });

  final TextEditingController controller;
  final String? placeholder;
  final double height, radius, fontSize;
  final TextAlign align;
  final TextInputType? keyboard;
  final bool obscure, numeric;
  final Iterable<String>? autofill;
  final ValueChanged<String>? onSubmit, onChanged;
  final FocusNode? focusNode;
  final TextInputAction? action;
  final String? semantics;
  final List<TextInputFormatter>? formatters;

  @override
  State<ZField> createState() => _ZFieldState();
}

class _ZFieldState extends State<ZField> {
  late FocusNode _focus = widget.focusNode ?? FocusNode();
  bool _own = true;

  @override
  void initState() {
    super.initState();
    _own = widget.focusNode == null;
    _focus.addListener(_onFocus);
  }

  void _onFocus() => setState(() {});

  @override
  void didUpdateWidget(ZField old) {
    super.didUpdateWidget(old);
    if (old.focusNode != widget.focusNode) {
      _focus.removeListener(_onFocus);
      if (_own) _focus.dispose();
      _focus = widget.focusNode ?? FocusNode();
      _own = widget.focusNode == null;
      _focus.addListener(_onFocus);
    }
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocus);
    if (_own) _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final on = _focus.hasFocus;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      curve: Curves2.ease,
      height: widget.height,
      decoration: BoxDecoration(
        color: on ? t.card : t.block,
        borderRadius: BorderRadius.circular(widget.radius),
        border: Border.all(
          color: on ? t.accent : t.accent.withValues(alpha: 0),
          width: 1,
        ),
        boxShadow: on
            ? [BoxShadow(color: t.accentSoft, spreadRadius: 4)]
            : const [],
      ),
      alignment: Alignment.center,
      child: _BareField(
        controller: widget.controller,
        focusNode: _focus,
        placeholder: widget.placeholder,
        fontSize: widget.fontSize,
        align: widget.align,
        keyboard: widget.keyboard,
        obscure: widget.obscure,
        autofill: widget.autofill,
        onSubmit: widget.onSubmit,
        onChanged: widget.onChanged,
        action: widget.action,
        semantics: widget.semantics,
        formatters: widget.formatters,
        numeric: widget.numeric,
        padding: const EdgeInsets.symmetric(horizontal: 14),
      ),
    );
  }
}

class _BareField extends StatelessWidget {
  const _BareField({
    required this.controller,
    required this.focusNode,
    this.placeholder,
    this.fontSize = 16,
    this.align = TextAlign.start,
    this.keyboard,
    this.obscure = false,
    this.autofill,
    this.onSubmit,
    this.onChanged,
    this.action,
    this.semantics,
    this.formatters,
    this.numeric = false,
    this.padding = EdgeInsets.zero,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String? placeholder;
  final double fontSize;
  final TextAlign align;
  final TextInputType? keyboard;
  final bool obscure, numeric;
  final Iterable<String>? autofill;
  final ValueChanged<String>? onSubmit, onChanged;
  final TextInputAction? action;
  final String? semantics;
  final List<TextInputFormatter>? formatters;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final style = T.s(
      fontSize,
      fontSize * 1.3,
      FontWeight.w400,
      t.ink,
      num: numeric,
    );
    return Semantics(
      textField: true,
      label: semantics,
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        obscureText: obscure,
        keyboardType: keyboard,
        textInputAction: action,
        autofillHints: autofill,
        onSubmitted: onSubmit,
        onChanged: onChanged,
        inputFormatters: formatters,
        textAlign: align,
        style: style,
        cursorColor: t.accent,
        cursorWidth: 2,
        cursorRadius: const Radius.circular(1),
        autocorrect: false,
        enableSuggestions:
            !obscure && keyboard != TextInputType.visiblePassword,
        decoration: InputDecoration(
          isCollapsed: true,
          border: InputBorder.none,
          contentPadding: padding,
          hintText: placeholder,
          hintStyle: style.copyWith(color: t.ink3),
        ),
      ),
    );
  }
}

/// 无边框输入（用于 .fl 行内）。
class BareField extends StatelessWidget {
  const BareField({
    super.key,
    required this.controller,
    required this.focusNode,
    this.placeholder,
    this.keyboard,
    this.obscure = false,
    this.autofill,
    this.onSubmit,
    this.action,
    this.semantics,
    this.align = TextAlign.start,
    this.formatters,
    this.onChanged,
  });
  final TextEditingController controller;
  final FocusNode focusNode;
  final String? placeholder;
  final TextInputType? keyboard;
  final bool obscure;
  final Iterable<String>? autofill;
  final ValueChanged<String>? onSubmit, onChanged;
  final TextInputAction? action;
  final String? semantics;
  final TextAlign align;
  final List<TextInputFormatter>? formatters;

  @override
  Widget build(BuildContext context) => _BareField(
    controller: controller,
    focusNode: focusNode,
    placeholder: placeholder,
    keyboard: keyboard,
    obscure: obscure,
    autofill: autofill,
    onSubmit: onSubmit,
    onChanged: onChanged,
    action: action,
    semantics: semantics,
    align: align,
    formatters: formatters,
    padding: const EdgeInsets.only(right: 10),
  );
}

/// .form-block：灰底圆角块，内含若干 .fl 行。
class FormBlock extends StatelessWidget {
  const FormBlock({super.key, required this.children});
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return ClipRRect(
      borderRadius: BorderRadius.circular(Dims.rBlock),
      child: ColoredBox(
        color: t.block,
        child: Column(
          children: [
            for (var i = 0; i < children.length; i++)
              DecoratedBox(
                decoration: BoxDecoration(
                  border: i == children.length - 1
                      ? null
                      : Border(bottom: BorderSide(color: t.sep, width: .5)),
                ),
                child: children[i],
              ),
          ],
        ),
      ),
    );
  }
}

/// .fl：标签 52px + 输入 + 可选尾部；聚焦时整行淡蓝。
class FlRow extends StatelessWidget {
  const FlRow({
    super.key,
    required this.label,
    required this.focus,
    required this.field,
    this.trailing,
  });
  final String label;
  final FocusNode focus;
  final Widget field;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return ListenableBuilder(
      listenable: focus,
      builder: (context, _) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: focus.requestFocus,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          constraints: const BoxConstraints(minHeight: 54),
          padding: const EdgeInsets.fromLTRB(16, 0, 6, 0),
          color: focus.hasFocus
              ? Tok.mix(t.accent, .06)
              : t.accent.withValues(alpha: 0),
          child: Row(
            spacing: 12,
            children: [
              SizedBox(
                width: 52,
                child: Text(label, style: T.s(16, 21, FontWeight.w400, t.ink)),
              ),
              Expanded(
                child: SizedBox(
                  height: 50,
                  child: Align(alignment: Alignment.centerLeft, child: field),
                ),
              ),
              ?trailing,
            ],
          ),
        ),
      ),
    );
  }
}

/// .group：卡片内分组表单（左右 18px）。
class GroupCard extends StatelessWidget {
  const GroupCard({super.key, required this.children, this.head});
  final List<Widget> children;
  final Widget? head;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    return ZCard(
      padding: const EdgeInsets.fromLTRB(18, 2, 18, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ?head,
          for (var i = 0; i < children.length; i++)
            DecoratedBox(
              decoration: BoxDecoration(
                border: i == children.length - 1
                    ? null
                    : Border(bottom: BorderSide(color: t.sep, width: .5)),
              ),
              child: children[i],
            ),
        ],
      ),
    );
  }
}

/// .row-field：左侧 17pt 标签，右侧控件；最小高度 58。
class RowField extends StatelessWidget {
  const RowField({
    super.key,
    required this.label,
    required this.control,
    this.sub,
    this.onTap,
  });
  final String label;
  final String? sub;
  final Widget control;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final labels = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: T.s(17, 22, FontWeight.w400, t.ink)),
        if (sub != null)
          Text(sub!, style: T.s(12, 16, FontWeight.w400, t.ink2)),
      ],
    );
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 58),
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          spacing: 12,
          children: sub == null
              ? [
                  Flexible(flex: 0, child: labels),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: control,
                    ),
                  ),
                ]
              // 有说明文字时说明换行，开关等控件保持原尺寸，不会被挤出卡片。
              : [Expanded(child: labels), control],
        ),
      ),
    );
  }
}

/// .group-head
class GroupHead extends StatelessWidget {
  const GroupHead({super.key, required this.title, this.action});
  final String title;
  final Widget? action;
  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(minHeight: 52),
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: T.s(15, 20, FontWeight.w600, context.tok.ink),
          ),
        ),
        if (action != null)
          Transform.translate(offset: const Offset(10, 0), child: action),
      ],
    ),
  );
}

/// .stepper：− [n] + 小时
class HourStepper extends StatelessWidget {
  const HourStepper({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.unit = '小时',
  });
  final int value, min, max;
  final ValueChanged<int> onChanged;
  final String unit;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    Widget step(String icon, int d, String label) => Pressable(
      onTap: () {
        final v = (value + d).clamp(min, max);
        if (v != value) {
          HapticFeedback.selectionClick();
          onChanged(v);
        }
      },
      scale: .9,
      semantics: label,
      child: Container(
        width: 36,
        height: 36,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: t.block, shape: BoxShape.circle),
        child: ZIcon(icon, size: 16, color: t.ink, stroke: 2.4),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        step('minus', -1, '减少时长'),
        Container(
          width: 52,
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: t.block,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            '$value',
            style: T.s(16, 20, FontWeight.w400, t.ink, num: true),
          ),
        ),
        step('plus', 1, '增加时长'),
        Padding(
          padding: const EdgeInsets.only(left: 2),
          child: Text(unit, style: T.s(15, 20, FontWeight.w400, t.ink2)),
        ),
      ],
    );
  }
}
