// 座约 · 辽大图书馆座位预约（原生 Flutter 客户端，对接 backend-go /api/v1）。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'src/scope.dart';
import 'src/state/app_state.dart';
import 'src/theme.dart';
import 'src/ui/bento.dart';
import 'src/ui/flows.dart';
import 'src/ui/home.dart';
import 'src/ui/me.dart';
import 'src/ui/seats.dart';
import 'src/ui/sheet.dart';
import 'src/ui/shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  final state = AppState();
  runApp(ZuoyueApp(state: state));
  unawaited(state.init());
}

class ZuoyueApp extends StatefulWidget {
  const ZuoyueApp({super.key, required this.state});
  final AppState state;
  @override
  State<ZuoyueApp> createState() => _ZuoyueAppState();
}

class _ZuoyueAppState extends State<ZuoyueApp> {
  final sheets = Sheets();

  @override
  void dispose() {
    sheets.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppScope(
      state: widget.state,
      sheets: sheets,
      child: Builder(
        builder: (context) {
          final app = context.app;
          final platform = MediaQuery.platformBrightnessOf(context);
          final dark =
              app.themeMode == 'dark' ||
              (app.themeMode == 'system' && platform == Brightness.dark);
          final tok = dark ? Tok.darkTok : Tok.light;
          return MaterialApp(
            title: '座约',
            debugShowCheckedModeBanner: false,
            locale: const Locale('zh', 'CN'),
            supportedLocales: const [Locale('zh', 'CN')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            theme: ThemeData(
              useMaterial3: true,
              brightness: dark ? Brightness.dark : Brightness.light,
              scaffoldBackgroundColor: tok.page,
              canvasColor: tok.page,
              colorScheme: ColorScheme.fromSeed(
                seedColor: tok.accent,
                brightness: dark ? Brightness.dark : Brightness.light,
                primary: tok.accent,
              ),
              splashFactory: InkRipple.splashFactory,
              highlightColor: Colors.transparent,
              textSelectionTheme: TextSelectionThemeData(
                cursorColor: tok.accent,
                selectionColor: tok.accentSoft,
                selectionHandleColor: tok.accent,
              ),
            ),
            builder: (context, child) {
              final mq = MediaQuery.of(context);
              return MediaQuery(
                data: mq.copyWith(
                  textScaler: mq.textScaler.clamp(
                    minScaleFactor: .9,
                    maxScaleFactor: 1.15,
                  ),
                ),
                child: Z(
                  tok: tok,
                  dims: Dims(width: mq.size.width),
                  child: child!,
                ),
              );
            },
            home: Root(sheets: sheets),
          );
        },
      ),
    );
  }
}

class Root extends StatefulWidget {
  const Root({super.key, required this.sheets});
  final Sheets sheets;
  @override
  State<Root> createState() => _RootState();
}

class _RootState extends State<Root>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: kEnterMs),
    value: 1,
  );
  StreamSubscription<UiCommand>? _sub;
  String _viewKey = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sub = context.appRead.commands.listen(_onCommand);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sub?.cancel();
    _enter.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    context.appRead.setForeground(state == AppLifecycleState.resumed);
  }

  void _onCommand(UiCommand c) {
    if (!mounted) return;
    final sheets = widget.sheets;
    switch (c) {
      case UiCommand.login:
        openLogin(context);
      case UiCommand.relogin:
        openLogin(context, mode: 'relogin');
      case UiCommand.captcha:
        openCaptcha(context);
      case UiCommand.confirm:
        openConfirmBooking(context);
      case UiCommand.closeCaptcha:
        sheets.close('captcha');
        sheets.close('confirm');
      case UiCommand.closeSheets:
        sheets.close();
    }
  }

  String _key(AppState app) {
    final layout = app.layoutView?.layout != null ? app.layoutView!.roomId : '';
    return [
      app.tab,
      app.page,
      layout,
      app.tab == 'home' && app.page.isEmpty ? homeStateKey(app) : '',
    ].join('|');
  }

  Widget _page(AppState app) {
    if (app.tab == 'home') {
      return app.page == 'seats' ? const SeatsPage() : const HomePage();
    }
    return switch (app.page) {
      'prefs' => const PrefsPage(),
      'automation' => const AutomationPage(),
      'account' => const AccountPage(),
      'records' => const RecordsPage(),
      _ => const MePage(),
    };
  }

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final t = context.tok;
    final mq = MediaQuery.of(context);
    final key = _key(app);
    if (key != _viewKey && app.ready) {
      _viewKey = key;
      _enter.forward(from: 0);
    }
    final locked = app.pending != null || app.phase == Phase.submitting;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: t.overlay,
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (widget.sheets.open) {
            widget.sheets.dismiss();
          } else if (!app.back()) {
            SystemNavigator.pop();
          }
        },
        child: Scaffold(
          backgroundColor: t.page,
          resizeToAvoidBottomInset: false,
          body: Stack(
            // 子项多为 Positioned；必须撑满，否则空的弹层占位会把整个 Stack 压成 0×0。
            fit: StackFit.expand,
            children: [
              Positioned.fill(
                child: ViewEnter(
                  animation: _enter,
                  child: app.ready
                      ? KeyedSubtree(
                          key: ValueKey(
                            '${app.tab}/${app.page}/${app.layoutView?.roomId}',
                          ),
                          child: _page(app),
                        )
                      : const SizedBox.shrink(),
                ),
              ),
              // 内容滚到状态栏下方时柔和淡出（iOS 滚动边缘效果）。
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: mq.padding.top + 10,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [t.page, t.page, t.page.withValues(alpha: 0)],
                        stops: const [0, .45, 1],
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: context.dims.wide
                    ? 24
                    : (mq.padding.bottom - 4).clamp(16, double.infinity),
                child: Center(
                  child: Dock(
                    index: app.inAutomation ? 1 : (app.tab == 'me' ? 2 : 0),
                    locked: locked,
                    onTap: (i) {
                      if (i == 0) {
                        app.go('home');
                      } else if (i == 1) {
                        app.openAutomationFromHome();
                      } else {
                        app.go('me');
                      }
                    },
                  ),
                ),
              ),
              SheetLayer(sheets: widget.sheets),
              Toasts(items: app.toasts),
            ],
          ),
        ),
      ),
    );
  }
}
