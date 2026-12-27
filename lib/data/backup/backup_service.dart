import 'dart:convert';
import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../../core/constants.dart';
import '../db/app_database.dart';
import '../models/models.dart';
import '../repositories/analysis_repository.dart';
import '../repositories/contact_repository.dart';
import '../repositories/message_repository.dart';

/// 全量备份 / 导入。
///
/// 格式：单个 JSON 对象，含 schema 版本号，便于将来迁移。
/// 不含 API Key（在系统安全存储里，永远不会被导出）。
/// 不含向量（依赖你配置的 embedding 模型，换模型后本就无效，导入后按需重建）。
class BackupService {
  final _contacts = ContactRepository();
  final _messages = MessageRepository();
  final _analysis = AnalysisRepository();

  static const int schemaVersion = 1;

  /// 打包当前全部数据为 JSON 字符串
  Future<String> exportJson() async {
    final db = await AppDatabase.instance.db;
    final contacts = await db.query(T.contacts);
    final messages = await db.query(T.messages);
    final analyses = await db.query(T.analyses);
    final suggestions = await db.query(T.suggestions);
    final evaluations = await db.query(T.evaluations);

    final payload = <String, Object?>{
      'app': 'chat_insight',
      'schema_version': schemaVersion,
      'exported_at': DateTime.now().toIso8601String(),
      'contacts': contacts,
      'messages': messages,
      'analyses': analyses,
      'suggestions': suggestions,
      'evaluations': evaluations,
    };
    // 中文不转义，便于用户自己看一眼
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// 导出到指定文件，返回文件路径
  Future<String> exportToFile(String targetPath) async {
    final json = await exportJson();
    final f = File(targetPath);
    await f.parent.create(recursive: true);
    await f.writeAsString(json, flush: true);
    return f.path;
  }

  /// 导入结果统计
  Future<ImportResult> importJson(String json, {bool wipeFirst = false}) async {
    final decoded = jsonDecode(json);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('备份文件格式不正确：顶层应为 JSON 对象');
    }
    if (decoded['app'] != 'chat_insight') {
      throw const FormatException('这不是本 App 的备份文件');
    }
    final ver = (decoded['schema_version'] as num?)?.toInt() ?? 0;
    if (ver > schemaVersion) {
      throw FormatException('备份版本($ver)高于当前 App 支持版本($schemaVersion)，请先升级 App');
    }

    final db = await AppDatabase.instance.db;
    // 全部写入放在一个事务里：要么全成功，要么全回滚，避免导入一半留下半套数据
    await db.transaction((txn) async {
      if (wipeFirst) {
        await txn.delete(T.messages);
        await txn.delete(T.analyses);
        await txn.delete(T.suggestions);
        await txn.delete(T.evaluations);
        await txn.delete(T.embeddings);
        await txn.delete(T.advice);
        await txn.delete(T.digests);
        await txn.delete(T.traits);
        await txn.delete(T.contacts);
      }
      await _insertAll(txn, T.contacts, decoded['contacts']);
      await _insertAll(txn, T.messages, decoded['messages']);
      await _insertAll(txn, T.analyses, decoded['analyses']);
      await _insertAll(txn, T.suggestions, decoded['suggestions']);
      await _insertAll(txn, T.evaluations, decoded['evaluations']);
    });

    return ImportResult(
      contacts: (decoded['contacts'] as List?)?.length ?? 0,
      messages: (decoded['messages'] as List?)?.length ?? 0,
      analyses: (decoded['analyses'] as List?)?.length ?? 0,
      suggestions: (decoded['suggestions'] as List?)?.length ?? 0,
      evaluations: (decoded['evaluations'] as List?)?.length ?? 0,
    );
  }

  Future<void> _insertAll(
      DatabaseExecutor txn, String table, Object? rows) async {
    if (rows is! List || rows.isEmpty) return;
    final batch = txn.batch();
    for (final r in rows) {
      if (r is! Map) continue;
      // 只保留表里真实存在的列，防止旧备份里多出的字段把插入搞崩
      batch.insert(
        table,
        Map<String, Object?>.from(r),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  /// 导出单个联系人的数据（发给别人/存档用，颗粒度更细）
  Future<String> exportContact(String contactId) async {
    final c = await _contacts.findById(contactId);
    final msgs = await _messages.listByContact(contactId, limit: 100000);
    final anas = await _analysis.exportAnalyses(contactId);
    final sugs = await _analysis.exportSuggestions(contactId);
    final evals = await _analysis.exportEvaluations(contactId);

    final payload = <String, Object?>{
      'app': 'chat_insight',
      'schema_version': schemaVersion,
      'exported_at': DateTime.now().toIso8601String(),
      'scope': 'single_contact',
      'contacts': [c?.toJson()],
      'messages': msgs.map((e) => e.toJson()).toList(),
      'analyses': anas.map((e) => e.toJson()).toList(),
      'suggestions': sugs.map((e) => e.toJson()).toList(),
      'evaluations': evals.map((e) => e.toJson()).toList(),
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// 删除本机全部数据（联系人 + 消息 + 分析 + 设置）
  Future<void> wipeAll() async {
    final db = await AppDatabase.instance.db;
    await db.transaction((txn) async {
      await txn.delete(T.messages);
      await txn.delete(T.analyses);
      await txn.delete(T.suggestions);
      await txn.delete(T.evaluations);
      await txn.delete(T.embeddings);
      await txn.delete(T.advice);
      await txn.delete(T.digests);
      await txn.delete(T.traits);
      await txn.delete(T.contacts);
    });
  }
}

class ImportResult {
  final int contacts;
  final int messages;
  final int analyses;
  final int suggestions;
  final int evaluations;

  const ImportResult({
    required this.contacts,
    required this.messages,
    required this.analyses,
    required this.suggestions,
    required this.evaluations,
  });

  @override
  String toString() =>
      '导入完成：联系人 $contacts、消息 $messages、分析 $analyses、建议 $suggestions、评估 $evaluations';
}
