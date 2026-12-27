import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../data/db/app_database.dart';
import '../data/repositories/settings_repository.dart';
import 'constants.dart';
import 'utils/logger.dart';

/// 诊断包：把「运行记录 + 环境信息 + 用户填的问卷」打成一个 zip。
///
/// 设计原则：
/// - **用户主动导出**，App 不上传任何东西（没有服务器）；
/// - 包里**不含聊天正文**，只有条数、表计数、错误摘要；
/// - 目录结构固定，便于拿到后先看 info.txt。
class DiagnosticsService {
  final _settings = SettingsRepository();

  /// 生成诊断包，返回文件路径
  Future<File> exportBundle({
    required Map<String, dynamic> feedback,
    bool includeLogs = true,
    bool includeDataStats = true,
  }) async {
    await AppLog.flush();

    final archive = Archive();
    final stamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());

    // 1) info.txt —— 先看这个
    final info = await _buildInfo(includeDataStats: includeDataStats);
    _addText(archive, 'info.txt', info);

    // 2) feedback.json —— 用户填的问卷
    _addText(
      archive,
      'feedback.json',
      const JsonEncoder.withIndent('  ').convert({
        'generated_at': DateTime.now().toIso8601String(),
        'app_version': '$kAppVersion ($kAppBuild)',
        ...feedback,
      }),
    );

    // 3) 日志
    if (includeLogs) {
      for (final f in AppLog.existingFiles()) {
        try {
          final bytes = await f.readAsBytes();
          archive.addFile(
            ArchiveFile('logs/${p.basename(f.path)}', bytes.length, bytes),
          );
        } catch (_) {}
      }
    }

    final bytes = ZipEncoder().encode(archive) ?? const <int>[];
    final dir = await _outputDir();
    final file = File(p.join(dir.path, '非谈不可-诊断包-$stamp.zip'));
    await file.writeAsBytes(bytes, flush: true);
    AppLog.i('Diag', 'bundle exported: ${bytes.length} bytes');
    return file;
  }

  /// 只读最近日志（页面里预览用）
  Future<String> recentLog({int lines = 120}) => AppLog.tail(maxLines: lines);

  Future<String> _buildInfo({required bool includeDataStats}) async {
    final b = StringBuffer();
    final now = DateTime.now();
    b.writeln('非谈不可 · 诊断包');
    b.writeln('生成时间：${DateFormat('yyyy-MM-dd HH:mm:ss').format(now)}');
    b.writeln('版本：v$kAppVersion ($kAppBuild)');
    b.writeln('平台：${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
    b.writeln('日志目录：${AppLog.logDirPath}');
    b.writeln('日志是否就绪：${AppLog.isReady}');
    b.writeln('');

    // 配置（脱敏：只留 host，Key 永不出现）
    try {
      final base = await _settings.getOrDefault(SK.baseUrl, '');
      String host = '(未配置)';
      if (base.isNotEmpty) {
        final u = Uri.tryParse(base);
        host = u == null ? '(无法解析)' : '${u.scheme}://${u.host}';
      }
      final engine = await _settings.getOrDefault(SK.engine, 'local');
      final model = await _settings.getOrDefault(SK.chatModel, '');
      final embed = await _settings.getBool(SK.embedEnabled);
      final privacy = await _settings.getBool(SK.privacyAccepted);
      b.writeln('【配置】');
      b.writeln('分析引擎：$engine');
      b.writeln('接口 host：$host');
      b.writeln('模型名：${model.isEmpty ? '(空)' : model}');
      b.writeln('语义召回：${embed ? '开' : '关'}');
      b.writeln('隐私条款已同意：$privacy');
      b.writeln('');
    } catch (e) {
      b.writeln('【配置】读取失败：$e');
      b.writeln('');
    }

    b.writeln('【最近一次错误】');
    b.writeln(AppLog.lastError ?? '(无)');
    b.writeln('');

    if (includeDataStats) {
      b.writeln('【数据规模】（只有条数，不含内容）');
      try {
        final db = await AppDatabase.instance.db;
        const tables = <String>[
          T.contacts,
          T.messages,
          T.analyses,
          T.suggestions,
          T.evaluations,
          T.embeddings,
          T.traits,
          T.digests,
          T.advice,
        ];
        for (final t in tables) {
          final r = await db.rawQuery('SELECT COUNT(*) AS c FROM $t');
          b.writeln('$t：${Sqflite.firstIntValue(r) ?? 0}');
        }
        b.writeln('db 版本：$kDbVersion');
      } catch (e) {
        b.writeln('读取失败：$e');
      }
      b.writeln('');
    }

    b.writeln('【怎么读这份包】');
    b.writeln('1. 打开 logs/app.log（最新），从最后往前找 [E] 开头的行；');
    b.writeln('2. 看 feedback.json 里用户填的现象、频率、复现步骤；');
    b.writeln('3. 时间对齐：日志时间与问卷里"大概几点出的问题"对照。');
    return b.toString();
  }

  void _addText(Archive a, String name, String content) {
    final bytes = utf8.encode(content);
    a.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  Future<Directory> _outputDir() async {
    // Android 上这是 App 专属外部目录，不需要存储权限，用户能在文件管理里找到
    try {
      final d = await getExternalStorageDirectory();
      if (d != null) {
        final dir = Directory(p.join(d.path, 'diagnostics'));
        if (!dir.existsSync()) dir.createSync(recursive: true);
        return dir;
      }
    } catch (_) {}
    final d = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(d.path, 'diagnostics'));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }
}
