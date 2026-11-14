// 应用作用域：把状态与弹层控制器交给所有页面。
import 'package:flutter/widgets.dart';

import 'state/app_state.dart';
import 'ui/sheet.dart';

class AppScope extends InheritedNotifier<AppState> {
  const AppScope({
    super.key,
    required AppState state,
    required this.sheets,
    required super.child,
  }) : super(notifier: state);

  final Sheets sheets;

  static AppState of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;
  static AppState read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
  static Sheets sheetsOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppScope>()!.sheets;
}

extension AppContext on BuildContext {
  AppState get app => AppScope.of(this);
  AppState get appRead => AppScope.read(this);
  Sheets get sheets => AppScope.sheetsOf(this);
}
