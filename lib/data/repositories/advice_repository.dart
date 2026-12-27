import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../db/app_database.dart';

/// 顾问对话的一条消息。
///
/// role 只有两种：
/// - `me`：用户自己打的字
/// - `advisor`：模型回答
class AdviceMessage {
  final String id;
  final String contactId;
  final String role;
  final String content;
  final int ts;

  const AdviceMessage({
    required this.id,
    required this.contactId,
    required this.role,
    required this.content,
    required this.ts,
  });

  bool get isMe => role == 'me';

  factory AdviceMessage.fromRow(Map<String, Object?> r) => AdviceMessage(
        id: r['id'] as String,
        contactId: r['contact_id'] as String,
        role: (r['role'] as String?) ?? 'advisor',
        content: (r['content'] as String?) ?? '',
        ts: (r['ts'] as int?) ?? 0,
      );
}

/// 顾问对话仓储：按联系人各存一份，本地 SQLite，不出机（除了发给模型接口）。
class AdviceRepository {
  static const _uuid = Uuid();

  Future<Database> get _db => AppDatabase.instance.db;

  Future<List<AdviceMessage>> list(String contactId, {int limit = 200}) async {
    final d = await _db;
    final rows = await d.query(
      T.advice,
      where: 'contact_id = ?',
      whereArgs: [contactId],
      orderBy: 'ts ASC',
      limit: limit,
    );
    return rows.map(AdviceMessage.fromRow).toList();
  }

  Future<AdviceMessage> append({
    required String contactId,
    required String role,
    required String content,
  }) async {
    final m = AdviceMessage(
      id: _uuid.v4(),
      contactId: contactId,
      role: role,
      content: content,
      ts: DateTime.now().millisecondsSinceEpoch,
    );
    final d = await _db;
    await d.insert(T.advice, {
      'id': m.id,
      'contact_id': m.contactId,
      'role': m.role,
      'content': m.content,
      'ts': m.ts,
    });
    return m;
  }

  Future<void> clear(String contactId) async {
    final d = await _db;
    await d.delete(T.advice, where: 'contact_id = ?', whereArgs: [contactId]);
  }
}
