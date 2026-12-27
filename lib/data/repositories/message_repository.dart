import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../../core/utils/text_utils.dart';
import '../db/app_database.dart';
import '../models/models.dart';

/// 消息仓储。
class MessageRepository {
  static const _uuid = Uuid();

  Future<Database> get _db => AppDatabase.instance.db;

  /// 批量写入一次导入产生的消息（同一 clusterId，便于整批撤销）。
  Future<int> insertMany(
    List<ChatMessage> items, {
    bool touchContact = true,
  }) async {
    if (items.isEmpty) return 0;
    final d = await _db;
    final batch = d.batch();
    for (final m in items) {
      batch.insert(T.messages, m.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    if (touchContact) {
      batch.update(
        T.contacts,
        {'updated_at': DateTime.now().millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [items.first.contactId],
      );
    }
    await batch.commit(noResult: true);
    return items.length;
  }

  Future<String> insertOne(ChatMessage m) async {
    final d = await _db;
    await d.insert(T.messages, m.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace);
    await d.update(
      T.contacts,
      {'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [m.contactId],
    );
    return m.id;
  }

  /// 会话视图：按时间正序（最早 -> 最新），方便上下滚动阅读。
  Future<List<ChatMessage>> listByContact(
    String contactId, {
    int limit = 500,
    int offset = 0,
  }) async {
    final d = await _db;
    // 先按倒序取最近 limit 条，再翻回正序，避免超长会话一次性加载
    final rows = await d.query(
      T.messages,
      where: 'contact_id = ?',
      whereArgs: [contactId],
      orderBy: 'ts DESC',
      limit: limit,
      offset: offset,
    );
    final list = rows.map(ChatMessage.fromMap).toList();
    return list.reversed.toList();
  }

  /// 给模型用的上下文：最近 N 条（正序返回）
  Future<List<ChatMessage>> recentContext(String contactId,
      {int limit = Limits.contextWindow}) async {
    final list = await listByContact(contactId, limit: limit);
    return list;
  }

  Future<ChatMessage?> findById(String id) async {
    final d = await _db;
    final rows = await d.query(T.messages, where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return ChatMessage.fromMap(rows.first);
  }

  Future<int> countByContact(String contactId) async {
    final d = await _db;
    final r = await d.rawQuery(
      'SELECT COUNT(*) AS c FROM ${T.messages} WHERE contact_id = ?',
      [contactId],
    );
    return (r.first['c'] as int?) ?? 0;
  }

  Future<void> updateRole(String messageId, MessageRole role) async {
    final d = await _db;
    await d.update(T.messages, {'role': role.db},
        where: 'id = ?', whereArgs: [messageId]);
  }

  Future<void> updateContent(String messageId, String content) async {
    final d = await _db;
    await d.update(T.messages, {'content': content},
        where: 'id = ?', whereArgs: [messageId]);
  }

  Future<void> deleteById(String messageId) async {
    final d = await _db;
    await d.delete(T.messages, where: 'id = ?', whereArgs: [messageId]);
  }

  /// 撤销整次导入
  Future<void> deleteByCluster(String clusterId) async {
    final d = await _db;
    await d.delete(T.messages, where: 'cluster_id = ?', whereArgs: [clusterId]);
  }

  /// 关键词搜索（LIKE，够用；量大再换 FTS5）
  Future<List<ChatMessage>> search(String contactId, String keyword) async {
    final d = await _db;
    final rows = await d.query(
      T.messages,
      where: 'contact_id = ? AND content LIKE ?',
      whereArgs: [contactId, '%${keyword.trim()}%'],
      orderBy: 'ts ASC',
      limit: 200,
    );
    return rows.map(ChatMessage.fromMap).toList();
  }

  /// 本地去重：新导入的一批里，若与库里最近消息高度相似则跳过。
  /// 只比较最近 [window] 条，避免全表扫描。
  Future<Set<String>> _recentNormalized(String contactId,
      {int window = 200}) async {
    final recent = await listByContact(contactId, limit: window);
    return recent.map((m) => TextUtils.normalize(m.content)).toSet();
  }

  /// 过滤掉与最近历史重复的消息（同内容 + 同角色视为重复）
  Future<List<ChatMessage>> filterDuplicated(
      String contactId, List<ChatMessage> incoming) async {
    final existing = await _recentNormalized(contactId);
    final out = <ChatMessage>[];
    for (final m in incoming) {
      final key = TextUtils.normalize(m.content);
      if (key.isEmpty) continue;
      if (existing.contains(key)) continue;
      existing.add(key); // 同批内也去重
      out.add(m);
    }
    return out;
  }

  /// 造一条待写库的消息
  static ChatMessage build({
    required String contactId,
    required MessageRole role,
    required String content,
    required MessageSource source,
    int? ts,
    String? imagePath,
    double? ocrConf,
    String? clusterId,
  }) =>
      ChatMessage(
        id: _uuid.v4(),
        contactId: contactId,
        role: role,
        content: content,
        ts: ts ?? DateTime.now().millisecondsSinceEpoch,
        source: source,
        imagePath: imagePath,
        ocrConf: ocrConf,
        clusterId: clusterId,
      );
}
