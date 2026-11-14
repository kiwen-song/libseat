// 图标：与 public/app.js 的 ICONS 相同的 24×24 描边路径，用 flutter_svg 绘制。
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

const Map<String, String> _paths = {
  'seat': '<rect x="6" y="3.5" width="12" height="9.5" rx="3"/><path d="M4.5 20.5v-4A2.5 2.5 0 0 1 7 14h10a2.5 2.5 0 0 1 2.5 2.5v4"/><path d="M7.5 20.5v-1.5M16.5 20.5v-1.5"/>',
  'slider': '<path d="M5 8h14M5 16h14"/><circle cx="9.5" cy="8" r="2.2"/><circle cx="14.5" cy="16" r="2.2"/>',
  'timer':
      '<circle cx="12" cy="13.5" r="7.2"/><path d="M12 10v3.5l2.4 1.5M9 3h6"/>',
  'person': '<circle cx="12" cy="8" r="3.6"/><path d="M4.5 20c1.4-3.6 4.2-5.4 7.5-5.4S18.1 16.4 19.5 20"/>',
  'archive': '<rect x="3.5" y="4.5" width="17" height="5" rx="2"/><path d="M5.5 9.5v8a2 2 0 0 0 2 2h9a2 2 0 0 0 2-2v-8M10 13.5h4"/>',
  'pin': '<path d="M12 21s6.5-6.2 6.5-10.5a6.5 6.5 0 1 0-13 0C5.5 14.8 12 21 12 21Z"/><circle cx="12" cy="10.5" r="2.4"/>',
  'refresh': '<path d="M19.5 12a7.5 7.5 0 1 1-2.2-5.3"/><path d="M19.6 4.6v4.1h-4.1"/>',
  'more': '<circle cx="6" cy="12" r="1.5" fill="#000" stroke="none"/><circle cx="12" cy="12" r="1.5" fill="#000" stroke="none"/><circle cx="18" cy="12" r="1.5" fill="#000" stroke="none"/>',
  'chevR': '<path d="M9.5 6l6 6-6 6"/>',
  'chevL': '<path d="M15 5.5 8.5 12l6.5 6.5"/>',
  'chevD': '<path d="M6.5 9.5 12 15l5.5-5.5"/>',
  'grid': '<rect x="4" y="4" width="6.5" height="6.5" rx="1.8"/><rect x="13.5" y="4" width="6.5" height="6.5" rx="1.8"/><rect x="4" y="13.5" width="6.5" height="6.5" rx="1.8"/><rect x="13.5" y="13.5" width="6.5" height="6.5" rx="1.8"/>',
  'plus': '<path d="M12 5.5v13M5.5 12h13"/>',
  'minus': '<path d="M5.5 12h13"/>',
  'up': '<path d="M12 18.5v-13M6.5 11 12 5.5l5.5 5.5"/>',
  'down': '<path d="M12 5.5v13M6.5 13l5.5 5.5 5.5-5.5"/>',
  'x': '<path d="M6.5 6.5l11 11M17.5 6.5l-11 11"/>',
  'check': '<path d="M5 12.5l4.5 4.5L19 7.5"/>',
  'alert': '<circle cx="12" cy="12" r="8.5"/><path d="M12 7.8v5M12 16.2v.3"/>',
  'clock': '<circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/>',
  'server': '<rect x="4" y="4.5" width="16" height="6" rx="2"/><rect x="4" y="13.5" width="16" height="6" rx="2"/><path d="M8 7.5h.01M8 16.5h.01"/>',
  'bolt': '<path d="M13 3.5 5.5 13.5H12l-1 7 7.5-10H12l1-7Z"/>',
  'calendar': '<rect x="4" y="5.5" width="16" height="14.5" rx="3"/><path d="M4 10h16M8.5 3.5v4M15.5 3.5v4"/>',
};

String _svg(String name, double stroke) =>
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#000" stroke-width="$stroke" stroke-linecap="round" stroke-linejoin="round">${_paths[name] ?? ''}</svg>';

final Map<String, String> _cache = {};

class ZIcon extends StatelessWidget {
  const ZIcon(
    this.name, {
    super.key,
    this.size = 20,
    this.color,
    this.stroke = 1.8,
  });

  final String name;
  final double size;
  final Color? color;
  final double stroke;

  @override
  Widget build(BuildContext context) {
    final c =
        color ??
        DefaultTextStyle.of(context).style.color ??
        const Color(0xFF000000);
    final key = '$name@$stroke';
    final src = _cache[key] ??= _svg(name, stroke);
    return SizedBox(
      width: size,
      height: size,
      child: SvgPicture.string(
        src,
        width: size,
        height: size,
        colorFilter: ColorFilter.mode(c, BlendMode.srcIn),
        excludeFromSemantics: true,
      ),
    );
  }
}
