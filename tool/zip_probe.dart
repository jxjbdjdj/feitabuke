// 纯 Dart 复刻 DiagnosticsService.exportBundle 的打包段（不含 Flutter 依赖），
// 用来验证 zip 结构合法、中文内容能往返。真机链路仍无法在此验证。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';

void main() {
  final archive = Archive();

  void addText(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  final info = StringBuffer()
    ..writeln('非谈不可 · 诊断包')
    ..writeln('生成时间：2026-12-26 10:15:30')
    ..writeln('版本：v0.10.0 (15)')
    ..writeln('平台：android 15')
    ..writeln('【配置】')
    ..writeln('分析引擎：local')
    ..writeln('接口 host：https://api.example.com')
    ..writeln('【最近一次错误】')
    ..writeln('(无)');
  addText('info.txt', info.toString());

  addText(
    'feedback.json',
    const JsonEncoder.withIndent('  ').convert({
      'generated_at': DateTime.now().toIso8601String(),
      'app_version': '0.10.0 (15)',
      'area': '实时监测与悬浮窗',
      'frequency': '每次都出现',
      'impact': '影响体验但能用',
      'context': ['悬浮窗/小窗开着', '锁屏后解锁'],
      'description': '点开始后一直显示监测中，抓不到任何一条',
      'steps': '1 打开微信 2 复制一条 3 点抓取 4 无反应',
      'expectation': '抓不到时告诉我为什么失败',
      'include_logs': true,
      'include_data_stats': true,
    }),
  );

  final log = utf8.encode('[2026-12-26 10:14:02] [I] [App] runApp done\n'
      '[2026-12-26 10:14:05] [E] [Monitor] capture failed: null\n');
  archive.addFile(ArchiveFile('logs/app.log', log.length, log));

  final bytes = ZipEncoder().encode(archive) ?? const <int>[];
  final out = File('C:\\dev\\ci_build\\zip_probe.zip');
  out.writeAsBytesSync(bytes, flush: true);
  print('bytes=${bytes.length} files=${archive.files.length}');
}
