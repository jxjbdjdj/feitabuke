import 'package:uuid/uuid.dart';

import '../../core/utils/logger.dart';
import '../../data/models/models.dart';
import '../../data/repositories/embedding_repository.dart';
import '../../data/repositories/message_repository.dart';
import '../llm/llm_client.dart';

/// 向量索引与语义召回。
///
/// 作用：把"很久以前说过类似的话"找出来，塞进意图分析的上下文里，
/// 让模型知道"对方一向这么说话"，而不是只看最近 40 条。
///
/// 注意成本：每条消息一次 embedding 调用。所以：
/// * 只有用户显式开启 embedding、且点了"建立索引"才跑；
/// * 已索引过的消息不会重复调用（按 owner_id 去重）；
/// * 太短的消息（"嗯""好"）跳过，没有语义价值还费钱。
class VectorStore {
  VectorStore({
    MessageRepository? messages,
    EmbeddingRepository? embeddings,
  })  : _messages = messages ?? MessageRepository(),
        _embeddings = embeddings ?? EmbeddingRepository();

  static const _uuid = Uuid();
  final MessageRepository _messages;
  final EmbeddingRepository _embeddings;

  /// 为某联系人的全部消息建索引。[onProgress] 报告 (已完成, 总数)。
  /// 返回实际新增索引条数。
  Future<int> buildIndex(
    String contactId,
    LlmClient client, {
    void Function(int done, int total)? onProgress,
    bool onlyUnindexed = true,
  }) async {
    final all = await _messages.listByContact(contactId, limit: 20000);
    final existing = <String>{};
    if (onlyUnindexed) {
      for (final e in await _embeddings.listByContact(contactId)) {
        if (e.ownerType == 'message') existing.add(e.ownerId);
      }
    }

    final targets = all
        .where((m) => m.content.trim().length >= 4)
        .where((m) => !existing.contains(m.id))
        .toList();

    var done = 0;
    var added = 0;
    for (final m in targets) {
      try {
        final vec = await client.embed(m.content);
        await _embeddings.upsert(EmbeddingRecord(
          id: _uuid.v4(),
          ownerType: 'message',
          ownerId: m.id,
          contactId: contactId,
          dim: vec.length,
          vector: vec,
          model: client.config.embedModel,
          createdAt: DateTime.now().millisecondsSinceEpoch,
        ));
        added++;
      } catch (e) {
        // 单条失败不中断整批：可能是内容超长或接口偶发错误
        AppLog.e('Vector', 'embed failed for ${m.id}: $e');
      }
      done++;
      onProgress?.call(done, targets.length);
    }
    return added;
  }

  /// 语义召回：找与该文本最相近的历史消息。
  /// embedding 未启用 / 无索引时安全返回空列表（调用方按"无召回"处理）。
  Future<List<ChatMessage>> recall(
    String contactId,
    String query,
    LlmClient client, {
    int topK = 8,
  }) async {
    if (!client.config.embedReady) return const [];
    try {
      final q = await client.embed(query);
      final hits = await _embeddings.search(
        contactId: contactId,
        queryVec: q,
        topK: topK,
      );
      final out = <ChatMessage>[];
      for (final h in hits) {
        if (h.score < 0.35) continue; // 相似度过低的不值得进上下文
        final m = await _messages.findById(h.ownerId);
        if (m != null) out.add(m);
      }
      return out;
    } catch (e) {
      AppLog.e('Vector', 'recall failed: $e');
      return const []; // 召回是增强项，失败不影响主流程
    }
  }

  /// 索引统计（用于设置页展示）
  Future<int> indexedCount(String contactId) async {
    final list = await _embeddings.listByContact(contactId);
    return list.where((e) => e.ownerType == 'message').length;
  }
}
