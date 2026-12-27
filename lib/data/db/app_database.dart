import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../core/constants.dart';
import '../../core/utils/logger.dart';

/// SQLite 单例。整个 App 只有这一个连接，所有仓储共用一个 Database 实例。
///
/// 设计要点：
/// 1. 外键 ON，删联系人会级联删消息/分析/向量，避免脏数据；
/// 2. 每张表都建了查询必需的索引（按联系人 + 时间是最主要的访问路径）；
/// 3. 向量用 BLOB 存 Float32，比 JSON 文本省 4~6 倍空间，且读出来直接可算余弦。
class AppDatabase {
  AppDatabase._();
  static final AppDatabase instance = AppDatabase._();

  Database? _db;

  Future<Database> get db async {
    final cached = _db;
    if (cached != null && cached.isOpen) return cached;
    _db = await _open();
    return _db!;
  }

  Future<Database> _open() async {
    final dir = await getDatabasesPath();
    final path = p.join(dir, kDbName);
    AppLog.i('DB', 'open $path');
    return openDatabase(
      path,
      version: kDbVersion,
      onConfigure: (d) async {
        // 外键默认关闭，必须显式开
        await d.execute('PRAGMA foreign_keys = ON');
      },
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
  }

  Future<void> _onCreate(Database d, int version) async {
    final batch = d.batch();

    // ---- 联系人 ----
    batch.execute('''
      CREATE TABLE ${T.contacts} (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        remark TEXT,
        avatar_path TEXT,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        goal TEXT NOT NULL DEFAULT 'watch',
        relation_stage TEXT NOT NULL DEFAULT 'stranger',
        style_pref TEXT NOT NULL DEFAULT '',
        gender TEXT NOT NULL DEFAULT 'unknown'
      )
    ''');

    // ---- 消息 ----
    batch.execute('''
      CREATE TABLE ${T.messages} (
        id TEXT PRIMARY KEY,
        contact_id TEXT NOT NULL,
        role TEXT NOT NULL,             -- 'me' | 'other'
        content TEXT NOT NULL,
        ts INTEGER NOT NULL,
        source TEXT NOT NULL DEFAULT 'manual',
        image_path TEXT,
        ocr_conf REAL,
        cluster_id TEXT,
        FOREIGN KEY (contact_id) REFERENCES ${T.contacts}(id) ON DELETE CASCADE
      )
    ''');
    batch.execute(
        'CREATE INDEX idx_msg_contact_ts ON ${T.messages}(contact_id, ts)');
    batch.execute(
        'CREATE INDEX idx_msg_cluster ON ${T.messages}(cluster_id)');

    // ---- 意图分析 ----
    batch.execute('''
      CREATE TABLE ${T.analyses} (
        id TEXT PRIMARY KEY,
        contact_id TEXT NOT NULL,
        message_id TEXT NOT NULL,
        literal TEXT,
        intent TEXT,
        emotion TEXT,
        concerns TEXT,                 -- \u0001 分隔
        confidence REAL,
        expects TEXT,
        evidence TEXT,                 -- \u0001 分隔，原文引用
        valence REAL,
        arousal REAL,
        raw TEXT,
        model TEXT,
        created_at INTEGER NOT NULL,
        FOREIGN KEY (contact_id) REFERENCES ${T.contacts}(id) ON DELETE CASCADE
      )
    ''');
    batch.execute(
        'CREATE INDEX idx_ana_msg ON ${T.analyses}(message_id)');
    batch.execute(
        'CREATE INDEX idx_ana_contact ON ${T.analyses}(contact_id, created_at)');

    // ---- 回复建议 ----
    batch.execute('''
      CREATE TABLE ${T.suggestions} (
        id TEXT PRIMARY KEY,
        contact_id TEXT NOT NULL,
        message_id TEXT NOT NULL,
        style TEXT NOT NULL,
        content TEXT NOT NULL,
        rationale TEXT,
        created_at INTEGER NOT NULL,
        FOREIGN KEY (contact_id) REFERENCES ${T.contacts}(id) ON DELETE CASCADE
      )
    ''');
    batch.execute(
        'CREATE INDEX idx_sug_msg ON ${T.suggestions}(message_id)');

    // ---- 评估 ----
    batch.execute('''
      CREATE TABLE ${T.evaluations} (
        id TEXT PRIMARY KEY,
        contact_id TEXT NOT NULL,
        message_id TEXT,
        draft TEXT NOT NULL,
        score INTEGER NOT NULL,
        summary TEXT,
        risks TEXT,                    -- \u0001 分隔
        improvements TEXT,             -- \u0001 分隔
        rewritten TEXT,
        raw TEXT,
        created_at INTEGER NOT NULL,
        FOREIGN KEY (contact_id) REFERENCES ${T.contacts}(id) ON DELETE CASCADE
      )
    ''');
    batch.execute(
        'CREATE INDEX idx_eval_contact ON ${T.evaluations}(contact_id, created_at)');

    // ---- 向量 ----
    batch.execute('''
      CREATE TABLE ${T.embeddings} (
        id TEXT PRIMARY KEY,
        owner_type TEXT NOT NULL,      -- 'message' | 'analysis'
        owner_id TEXT NOT NULL,
        contact_id TEXT NOT NULL,
        dim INTEGER NOT NULL,
        vec BLOB NOT NULL,
        model TEXT,
        created_at INTEGER NOT NULL
      )
    ''');
    batch.execute(
        'CREATE UNIQUE INDEX idx_emb_owner ON ${T.embeddings}(owner_type, owner_id)');
    batch.execute(
        'CREATE INDEX idx_emb_contact ON ${T.embeddings}(contact_id)');

    // ---- 联系人沟通风格（v0.4.0）----
    batch.execute('''
      CREATE TABLE ${T.traits} (
        contact_id TEXT NOT NULL,
        key TEXT NOT NULL,
        value TEXT NOT NULL,
        confidence REAL NOT NULL DEFAULT 0,
        evidence TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (contact_id, key),
        FOREIGN KEY (contact_id) REFERENCES ${T.contacts}(id) ON DELETE CASCADE
      )
    ''');
    batch.execute(
        'CREATE INDEX idx_trait_contact ON ${T.traits}(contact_id)');

    // ---- 会话摘要（v0.4.1）----
    batch.execute('''
      CREATE TABLE ${T.digests} (
        id TEXT PRIMARY KEY,
        contact_id TEXT NOT NULL,
        summary TEXT NOT NULL,
        key_events TEXT,
        open_topics TEXT,
        covered_ids TEXT,
        valence_trend TEXT,
        covered_count INTEGER NOT NULL DEFAULT 0,
        model TEXT,
        created_at INTEGER NOT NULL,
        FOREIGN KEY (contact_id) REFERENCES ${T.contacts}(id) ON DELETE CASCADE
      )
    ''');
    batch.execute(
        'CREATE INDEX idx_digest_contact ON ${T.digests}(contact_id, created_at)');

    // ---- 设置（明文 key/value）----
    batch.execute('''
      CREATE TABLE ${T.settings} (
        key TEXT PRIMARY KEY,
        value TEXT
      )
    ''');

    await batch.commit(noResult: true);
    AppLog.i('DB', 'schema created v$version');
  }

  Future<void> _onUpgrade(Database d, int oldV, int newV) async {
    AppLog.i('DB', 'upgrade $oldV -> $newV');

    // v1 -> v2：联系人画像 + 情绪数值 + 沟通风格表
    if (oldV < 2) {
      Future<void> add(String table, String sql) async {
        try {
          await d.execute('ALTER TABLE $table ADD COLUMN $sql');
        } catch (e) {
          // 列已存在（重复升级/异常恢复）时忽略，保证升级可重入
          AppLog.e('DB', 'alter $table failed: $e');
        }
      }

      await add(T.contacts, "goal TEXT NOT NULL DEFAULT 'watch'");
      await add(T.contacts, "relation_stage TEXT NOT NULL DEFAULT 'stranger'");
      await add(T.contacts, "style_pref TEXT NOT NULL DEFAULT ''");
      await add(T.contacts, "gender TEXT NOT NULL DEFAULT 'unknown'");

      await add(T.analyses, 'expects TEXT');
      await add(T.analyses, 'evidence TEXT');
      await add(T.analyses, 'valence REAL');
      await add(T.analyses, 'arousal REAL');

      await d.execute('''
        CREATE TABLE IF NOT EXISTS ${T.traits} (
          contact_id TEXT NOT NULL,
          key TEXT NOT NULL,
          value TEXT NOT NULL,
          confidence REAL NOT NULL DEFAULT 0,
          evidence TEXT NOT NULL DEFAULT '',
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (contact_id, key),
          FOREIGN KEY (contact_id) REFERENCES ${T.contacts}(id) ON DELETE CASCADE
        )
      ''');
      await d.execute(
          'CREATE INDEX IF NOT EXISTS idx_trait_contact ON ${T.traits}(contact_id)');
    }

    // v2 -> v3：会话摘要表（历史压缩）
    if (oldV < 3) {
      await d.execute('''
        CREATE TABLE IF NOT EXISTS ${T.digests} (
          id TEXT PRIMARY KEY,
          contact_id TEXT NOT NULL,
          summary TEXT NOT NULL,
          key_events TEXT,
          open_topics TEXT,
          covered_ids TEXT,
          valence_trend TEXT,
          covered_count INTEGER NOT NULL DEFAULT 0,
          model TEXT,
          created_at INTEGER NOT NULL,
          FOREIGN KEY (contact_id) REFERENCES ${T.contacts}(id) ON DELETE CASCADE
        )
      ''');
      await d.execute(
          'CREATE INDEX IF NOT EXISTS idx_digest_contact ON ${T.digests}(contact_id, created_at)');
    }

    // v3 -> v4：顾问对话记录（和模型聊天窗口）
    if (oldV < 4) {
      await d.execute('''
        CREATE TABLE IF NOT EXISTS ${T.advice} (
          id TEXT PRIMARY KEY,
          contact_id TEXT NOT NULL,
          role TEXT NOT NULL,
          content TEXT NOT NULL,
          ts INTEGER NOT NULL,
          FOREIGN KEY (contact_id) REFERENCES ${T.contacts}(id) ON DELETE CASCADE
        )
      ''');
      await d.execute(
          'CREATE INDEX IF NOT EXISTS idx_advice_contact ON ${T.advice}(contact_id, ts)');
    }
  }

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }
}
