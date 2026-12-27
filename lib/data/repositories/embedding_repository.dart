import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import '../../core/constants.dart';
import '../db/app_database.dart';
import '../models/models.dart';

/// 向量仓储 + 余弦召回。
///
/// 为什么不用向量数据库：单用户本地场景，一个联系人的向量通常几百到几千条，
/// 全量读进内存算余弦完全够（1 万条 × 1536 维 ≈ 60MB 峰值，可按需分批）。
class EmbeddingRepository {
  Future<Database> get _db => AppDatabase.instance.db;

  Future<void> upsert(EmbeddingRecord r) async {
    final d = await _db;
    await d.insert(T.embeddings, r.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> deleteByOwner(String ownerType, String ownerId) async {
    final d = await _db;
    await d.delete(T.embeddings,
        where: 'owner_type = ? AND owner_id = ?',
        whereArgs: [ownerType, ownerId]);
  }

  /// 取某联系人的全部向量
  Future<List<EmbeddingRecord>> listByContact(String contactId) async {
    final d = await _db;
    final rows = await d.query(
      T.embeddings,
      where: 'contact_id = ?',
      whereArgs: [contactId],
    );
    return rows.map(EmbeddingRecord.fromMap).toList();
  }

  /// 按余弦相似度召回 TopK
  /// 返回 (ownerId, score) 列表，score 已降序排列
  Future<List<EmbeddingHit>> search({
    required String contactId,
    required List<double> queryVec,
    int topK = Limits.recallTopK,
    String ownerType = 'message',
  }) async {
    final all = await listByContact(contactId);
    final hits = <EmbeddingHit>[];
    for (final e in all) {
      if (e.ownerType != ownerType) continue;
      if (e.dim != queryVec.length) continue; // 换了 embedding 模型的老数据直接跳过
      final s = cosine(queryVec, e.vector);
      hits.add(EmbeddingHit(ownerId: e.ownerId, score: s));
    }
    hits.sort((a, b) => b.score.compareTo(a.score));
    return hits.take(topK).toList();
  }

  /// 余弦相似度。两向量都已归一化时等价于点积，这里做了长度保护。
  static double cosine(List<double> a, List<double> b) {
    final n = math.min(a.length, b.length);
    if (n == 0) return 0;
    var dot = 0.0, na = 0.0, nb = 0.0;
    for (var i = 0; i < n; i++) {
      dot += a[i] * b[i];
      na += a[i] * a[i];
      nb += b[i] * b[i];
    }
    if (na == 0 || nb == 0) return 0;
    return dot / (math.sqrt(na) * math.sqrt(nb));
  }
}

class EmbeddingHit {
  final String ownerId;
  final double score;
  const EmbeddingHit({required this.ownerId, required this.score});
}
