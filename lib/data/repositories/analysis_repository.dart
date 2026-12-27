import 'package:sqflite/sqflite.dart';

import '../../core/constants.dart';
import '../db/app_database.dart';
import '../models/models.dart';

/// 分析 / 建议 / 评估 三类记录的读写。
/// 它们都是"对某条消息的派生产物"，所以放在同一个仓储里，按 contact 维度查询。
class AnalysisRepository {
  Future<Database> get _db => AppDatabase.instance.db;

  // ---------------- 意图分析 ----------------

  Future<void> saveAnalysis(AnalysisRecord r) async {
    final d = await _db;
    await d.insert(T.analyses, r.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// 某条消息的最新一次分析（重复分析时只取最新）
  Future<AnalysisRecord?> latestAnalysisFor(String messageId) async {
    final d = await _db;
    final rows = await d.query(
      T.analyses,
      where: 'message_id = ?',
      whereArgs: [messageId],
      orderBy: 'created_at DESC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return AnalysisRecord.fromMap(rows.first);
  }

  /// 会话内所有分析，按时间正序，用于在消息流里内联展示
  Future<Map<String, AnalysisRecord>> analysisMapForContact(
      String contactId) async {
    final d = await _db;
    final rows = await d.query(
      T.analyses,
      where: 'contact_id = ?',
      whereArgs: [contactId],
      orderBy: 'created_at ASC',
    );
    final map = <String, AnalysisRecord>{};
    for (final r in rows) {
      final rec = AnalysisRecord.fromMap(r);
      map[rec.messageId] = rec; // 后写入的覆盖旧的
    }
    return map;
  }

  // ---------------- 回复建议 ----------------

  Future<void> saveSuggestions(List<ReplySuggestion> items) async {
    if (items.isEmpty) return;
    final d = await _db;
    final batch = d.batch();
    for (final s in items) {
      batch.insert(T.suggestions, s.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<List<ReplySuggestion>> suggestionsFor(String messageId) async {
    final d = await _db;
    final rows = await d.query(
      T.suggestions,
      where: 'message_id = ?',
      whereArgs: [messageId],
      orderBy: 'created_at ASC',
    );
    return rows.map(ReplySuggestion.fromMap).toList();
  }

  // ---------------- 评估 ----------------

  Future<void> saveEvaluation(EvaluationRecord r) async {
    final d = await _db;
    await d.insert(T.evaluations, r.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<EvaluationRecord>> evaluationsFor(String contactId,
      {int limit = 30}) async {
    final d = await _db;
    final rows = await d.query(
      T.evaluations,
      where: 'contact_id = ?',
      whereArgs: [contactId],
      orderBy: 'created_at DESC',
      limit: limit,
    );
    return rows.map(EvaluationRecord.fromMap).toList();
  }

  // ---------------- 沟通风格（v0.4.0） ----------------

  Future<void> saveTraits(List<ContactTrait> items) async {
    if (items.isEmpty) return;
    final d = await _db;
    final batch = d.batch();
    for (final t in items) {
      batch.insert(T.traits, t.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<List<ContactTrait>> traitsFor(String contactId) async {
    final d = await _db;
    final rows = await d.query(T.traits,
        where: 'contact_id = ?', whereArgs: [contactId]);
    return rows.map(ContactTrait.fromMap).toList();
  }

  // ---------------- 会话摘要（v0.4.1） ----------------

  Future<void> saveDigest(HistoryDigest d0) async {
    final d = await _db;
    await d.insert(T.digests, d0.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<HistoryDigest?> latestDigest(String contactId) async {
    final d = await _db;
    final rows = await d.query(
      T.digests,
      where: 'contact_id = ?',
      whereArgs: [contactId],
      orderBy: 'created_at DESC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return HistoryDigest.fromMap(rows.first);
  }

  // ---------------- 情绪趋势（v0.4.0） ----------------

  /// 最近 N 条分析的 valence，按时间正序；本地算温度，不交给模型
  Future<List<double>> recentValences(String contactId, {int limit = 10}) async {
    final d = await _db;
    final rows = await d.query(
      T.analyses,
      columns: ['valence'],
      where: 'contact_id = ? AND valence IS NOT NULL',
      whereArgs: [contactId],
      orderBy: 'created_at DESC',
      limit: limit,
    );
    return rows
        .map((r) => ((r['valence'] as num?) ?? 0).toDouble())
        .toList()
        .reversed
        .toList();
  }

  // ---------------- 备份导出 ----------------

  Future<List<AnalysisRecord>> exportAnalyses(String contactId) async {
    final d = await _db;
    final rows = await d
        .query(T.analyses, where: 'contact_id = ?', whereArgs: [contactId]);
    return rows.map(AnalysisRecord.fromMap).toList();
  }

  Future<List<ReplySuggestion>> exportSuggestions(String contactId) async {
    final d = await _db;
    final rows = await d
        .query(T.suggestions, where: 'contact_id = ?', whereArgs: [contactId]);
    return rows.map(ReplySuggestion.fromMap).toList();
  }

  Future<List<EvaluationRecord>> exportEvaluations(String contactId) async {
    final d = await _db;
    final rows = await d
        .query(T.evaluations, where: 'contact_id = ?', whereArgs: [contactId]);
    return rows.map(EvaluationRecord.fromMap).toList();
  }
}
