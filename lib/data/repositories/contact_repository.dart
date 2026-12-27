import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../db/app_database.dart';
import '../models/models.dart';

/// 联系人仓储：增删改查 + 聚合统计（消息条数、最近一条时间）。
class ContactRepository {
  static const _uuid = Uuid();

  Future<Database> get _db => AppDatabase.instance.db;

  Future<String> create({
    required String name,
    String? remark,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = _uuid.v4();
    final d = await _db;
    await d.insert(T.contacts, {
      'id': id,
      'name': name.trim(),
      'remark': remark?.trim(),
      'avatar_path': null,
      'created_at': now,
      'updated_at': now,
      'goal': Goal.watch,
      'relation_stage': Stage.stranger,
      'style_pref': '',
      'gender': GenderKnown.unknown,
    });
    return id;
  }

  /// 列表页数据：带上消息条数和最后一条时间，方便排序。
  Future<List<Contact>> listAll() async {
    final d = await _db;
    final rows = await d.rawQuery('''
      SELECT c.*,
             (SELECT COUNT(*) FROM ${T.messages} m WHERE m.contact_id = c.id) AS message_count,
             (SELECT MAX(ts) FROM ${T.messages} m WHERE m.contact_id = c.id)   AS last_ts
      FROM ${T.contacts} c
      ORDER BY COALESCE(last_ts, c.updated_at) DESC
    ''');
    return rows.map(Contact.fromMap).toList();
  }

  Future<Contact?> findById(String id) async {
    final d = await _db;
    final rows = await d.query(T.contacts, where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return Contact.fromMap(rows.first);
  }

  Future<void> update(Contact c) async {
    final d = await _db;
    await d.update(
      T.contacts,
      {
        'name': c.name,
        'remark': c.remark,
        'avatar_path': c.avatarPath,
        'goal': c.goal,
        'relation_stage': c.relationStage,
        'style_pref': c.stylePref,
        'gender': c.gender,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [c.id],
    );
  }

  /// 更新画像（目标 / 关系阶段 / 我的风格 / 对方性别）
  /// 只更新传进来的字段，其它保持原值，避免误清空。
  Future<void> updateProfile(
    String id, {
    String? goal,
    String? relationStage,
    String? stylePref,
    String? gender,
  }) async {
    final d = await _db;
    final values = <String, Object?>{
      'updated_at': DateTime.now().millisecondsSinceEpoch,
      if (goal != null) 'goal': goal,
      if (relationStage != null) 'relation_stage': relationStage,
      if (stylePref != null) 'style_pref': stylePref,
      if (gender != null) 'gender': gender,
    };
    await d.update(T.contacts, values, where: 'id = ?', whereArgs: [id]);
  }

  /// 删除联系人（级联删除消息、分析、向量）
  Future<void> delete(String id) async {
    final d = await _db;
    await d.delete(T.contacts, where: 'id = ?', whereArgs: [id]);
  }

  /// 导入备份时用：按 id 覆盖写入
  Future<void> upsertAll(List<Contact> items) async {
    final d = await _db;
    final batch = d.batch();
    for (final c in items) {
      batch.insert(T.contacts, c.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }
}
