import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';

import 'core/constants.dart';
import 'core/utils/logger.dart';
import 'data/repositories/settings_repository.dart';
import 'services/snap/snap_service.dart';
import 'ui/pages/home_page.dart';
import 'ui/pages/privacy_page.dart';
import 'ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 日志必须在任何业务之前起来，否则第一屏崩了就没有现场
  await AppLog.init();

  // 1) Widget 层异常（build / layout / 手势）
  FlutterError.onError = (details) {
    AppLog.e('Flutter', details.exceptionAsString(), details.exception, details.stack);
    FlutterError.presentError(details);
  };

  // 2) 引擎/平台层异常（isolate、channel）
  PlatformDispatcher.instance.onError = (error, stack) {
    AppLog.e('Platform', '$error', error, stack);
    return false;
  };

  // 3) 异步未捕获（Future 里抛的、没 await 的）
  runZonedGuarded(() {
    // 看屏的 shot 监听挂在全局，不挂页面：用户点完刷新就切到微信了，
    // 那一刻页面已经不在前台，但这一帧还得能跑到 OCR 和结论。
    SnapService.instance.start();
    runApp(const ChatInsightApp());
    AppLog.i('App', 'runApp done');
  }, (error, stack) {
    AppLog.e('Zone', '$error', error, stack);
  });
}

class ChatInsightApp extends StatelessWidget {
  const ChatInsightApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '非谈不可',
      debugShowCheckedModeBanner: false,
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      themeMode: ThemeMode.system,
      home: const _RootGate(),
    );
  }
}

/// 首启闸门：必须先读完隐私与用途说明，才进入主界面。
/// 这是合规要求的硬性一环，不要为了"体验流畅"跳过。
class _RootGate extends StatefulWidget {
  const _RootGate();

  @override
  State<_RootGate> createState() => _RootGateState();
}

class _RootGateState extends State<_RootGate> {
  final _settings = SettingsRepository();
  bool? _accepted;

  @override
  void initState() {
    super.initState();
    _settings.getBool(SK.privacyAccepted).then((v) {
      if (mounted) setState(() => _accepted = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final accepted = _accepted;
    if (accepted == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (!accepted) {
      return PrivacyPage(
        onAccepted: () async {
          await _settings.putBool(SK.privacyAccepted, true);
          if (mounted) setState(() => _accepted = true);
        },
      );
    }
    return const HomePage();
  }
}
