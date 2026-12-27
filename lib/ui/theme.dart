import 'package:flutter/material.dart';

/// 主题：Material 3，深色/浅色都照顾到，主色用偏冷的靛蓝，
/// 避免社交类 App 常见的"粉紫"观感，强调这是一个工具而不是聊天软件。
ThemeData buildLightTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF3E5B9B),
    brightness: Brightness.light,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: const Color(0xFFF7F8FA),
    appBarTheme: const AppBarTheme(centerTitle: false, elevation: 0),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: scheme.outlineVariant),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: scheme.outlineVariant),
      ),
    ),
  );
}

ThemeData buildDarkTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF3E5B9B),
    brightness: Brightness.dark,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    appBarTheme: const AppBarTheme(centerTitle: false, elevation: 0),
  );
}

/// 全 App 统一语义色（UI/UX v1.0 §7.1）：同一含义只有一个色值，不在各页自定义。
/// 风险闸三色：红 #D93025 / 黄 #F9AB00 / 绿 #1E8E3E；温度：暖 #E8710A / 冷 #5F6368。
/// 底色按亮/暗主题分别取浅底/深底，避免深色模式下"浅黄底白字"看不清。
class AppSemantics {
  static const red = Color(0xFFD93025);
  static const yellow = Color(0xFFF9AB00);
  static const green = Color(0xFF1E8E3E);
  static const tempWarm = Color(0xFFE8710A);
  static const tempCool = Color(0xFF5F6368);

  static bool _dark(BuildContext c) =>
      Theme.of(c).brightness == Brightness.dark;

  /// 文字/图标前景色：黄灯在浅底上用深一档的黄，保证对比度
  static Color redFg(BuildContext c) =>
      _dark(c) ? const Color(0xFFF28B82) : const Color(0xFFC5221F);
  static Color yellowFg(BuildContext c) =>
      _dark(c) ? const Color(0xFFFDD663) : const Color(0xFFA86A00);
  static Color greenFg(BuildContext c) =>
      _dark(c) ? const Color(0xFF81C995) : const Color(0xFF188038);

  static Color redBg(BuildContext c) =>
      _dark(c) ? const Color(0xFF3A1714) : const Color(0xFFFDECEA);
  static Color yellowBg(BuildContext c) =>
      _dark(c) ? const Color(0xFF3A2C0A) : const Color(0xFFFFF6E0);
  static Color greenBg(BuildContext c) =>
      _dark(c) ? const Color(0xFF12301F) : const Color(0xFFE8F5E9);
  static Color innerCard(BuildContext c) =>
      _dark(c) ? const Color(0xFF262A31) : Colors.white;

  /// 温度 → 颜色：null 用冷灰；>=0 暖色；<0 冷色
  static Color temp(double? t) =>
      t == null ? tempCool : (t >= 0 ? tempWarm : tempCool);

  /// 温度数字文案：带正负号、两位小数
  static String tempText(double? t) => t == null
      ? '暂无'
      : '${t >= 0 ? '+' : ''}${t.toStringAsFixed(2)}';
}

/// 角色气泡配色：对方=浅灰，我=主色浅底
Color bubbleColor(BuildContext c, bool isMe) {
  final scheme = Theme.of(c).colorScheme;
  return isMe
      ? scheme.primaryContainer.withOpacity(0.55)
      : (Theme.of(c).brightness == Brightness.dark
          ? const Color(0xFF2A2D33)
          : Colors.white);
}
