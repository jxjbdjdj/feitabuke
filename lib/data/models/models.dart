import 'dart:typed_data';

import '../../core/constants.dart';

/// 一切实体共用一个 id 生成规则：uuid v4（在 repository 层生成）。

/// ---------------- 联系人 ----------------
class Contact {
  final String id;
  final String name;
  final String? remark;      // 备注：单位、关系、认识渠道
  final String? avatarPath;  // 本地头像文件路径（可选）
  final int createdAt;
  final int updatedAt;

  // ---- v0.4.0 画像：这些字段直接决定分析/建议的方向 ----
  final String goal;          // Goal.*   我对这个人的目标
  final String relationStage; // Stage.*  关系阶段
  final String stylePref;     // 我自己的说话风格偏好（送进提示词）
  final String gender;        // GenderKnown.*  对方性别（用户确认，不自动猜）

  // 聚合统计（来自 JOIN，不落库）
  final int messageCount;
  final int? lastMessageTs;

  const Contact({
    required this.id,
    required this.name,
    this.remark,
    this.avatarPath,
    required this.createdAt,
    required this.updatedAt,
    this.goal = Goal.watch,
    this.relationStage = Stage.stranger,
    this.stylePref = '',
    this.gender = GenderKnown.unknown,
    this.messageCount = 0,
    this.lastMessageTs,
  });

  Contact copyWith({
    String? name,
    String? remark,
    String? avatarPath,
    String? goal,
    String? relationStage,
    String? stylePref,
    String? gender,
    int? updatedAt,
  }) =>
      Contact(
        id: id,
        name: name ?? this.name,
        remark: remark ?? this.remark,
        avatarPath: avatarPath ?? this.avatarPath,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        goal: goal ?? this.goal,
        relationStage: relationStage ?? this.relationStage,
        stylePref: stylePref ?? this.stylePref,
        gender: gender ?? this.gender,
        messageCount: messageCount,
        lastMessageTs: lastMessageTs,
      );

  /// 画像是否已经由用户配置过（决定首页/详情页是否提示去设置）
  bool get profileReady => goal != Goal.watch || relationStage != Stage.stranger;

  Map<String, Object?> toMap() => {
        'id': id,
        'name': name,
        'remark': remark,
        'avatar_path': avatarPath,
        'created_at': createdAt,
        'updated_at': updatedAt,
        'goal': goal,
        'relation_stage': relationStage,
        'style_pref': stylePref,
        'gender': gender,
      };

  factory Contact.fromMap(Map<String, Object?> m) => Contact(
        id: m['id'] as String,
        name: (m['name'] as String?) ?? '未命名',
        remark: m['remark'] as String?,
        avatarPath: m['avatar_path'] as String?,
        createdAt: (m['created_at'] as int?) ?? 0,
        updatedAt: (m['updated_at'] as int?) ?? 0,
        goal: (m['goal'] as String?) ?? Goal.watch,
        relationStage: (m['relation_stage'] as String?) ?? Stage.stranger,
        stylePref: (m['style_pref'] as String?) ?? '',
        gender: (m['gender'] as String?) ?? GenderKnown.unknown,
        messageCount: (m['message_count'] as int?) ?? 0,
        lastMessageTs: m['last_ts'] as int?,
      );

  Map<String, Object?> toJson() => toMap();

  factory Contact.fromJson(Map<String, Object?> m) => Contact.fromMap(m);
}

/// ---------------- 消息 ----------------
class ChatMessage {
  final String id;
  final String contactId;
  final MessageRole role;
  final String content;
  final int ts;              // 毫秒时间戳；OCR 拿不到精确时间时用导入时间
  final MessageSource source;
  final String? imagePath;   // 来源截图（可选，便于回溯核对）
  final double? ocrConf;     // OCR 平均置信度，低于阈值 UI 上标黄提示用户校对
  final String? clusterId;   // 同一次导入产生的消息共享一个 clusterId，便于整批撤销

  const ChatMessage({
    required this.id,
    required this.contactId,
    required this.role,
    required this.content,
    required this.ts,
    this.source = MessageSource.manual,
    this.imagePath,
    this.ocrConf,
    this.clusterId,
  });

  ChatMessage copyWith({
    MessageRole? role,
    String? content,
    int? ts,
    double? ocrConf,
  }) =>
      ChatMessage(
        id: id,
        contactId: contactId,
        role: role ?? this.role,
        content: content ?? this.content,
        ts: ts ?? this.ts,
        source: source,
        imagePath: imagePath,
        ocrConf: ocrConf ?? this.ocrConf,
        clusterId: clusterId,
      );

  Map<String, Object?> toMap() => {
        'id': id,
        'contact_id': contactId,
        'role': role.db,
        'content': content,
        'ts': ts,
        'source': source.db,
        'image_path': imagePath,
        'ocr_conf': ocrConf,
        'cluster_id': clusterId,
      };

  factory ChatMessage.fromMap(Map<String, Object?> m) => ChatMessage(
        id: m['id'] as String,
        contactId: m['contact_id'] as String,
        role: MessageRole.fromDb(m['role'] as String?),
        content: (m['content'] as String?) ?? '',
        ts: (m['ts'] as int?) ?? 0,
        source: MessageSource.fromDb(m['source'] as String?),
        imagePath: m['image_path'] as String?,
        ocrConf: (m['ocr_conf'] as num?)?.toDouble(),
        clusterId: m['cluster_id'] as String?,
      );

  Map<String, Object?> toJson() => toMap();

  factory ChatMessage.fromJson(Map<String, Object?> m) => ChatMessage.fromMap(m);

  /// 低置信度（<0.85）需要在 UI 上提醒校对。
  /// 置信度为负表示"引擎没给"，按未知处理，不打扰用户。
  bool get needsReview {
    final c = ocrConf;
    if (c == null || c < 0) return false;
    return c < 0.85;
  }
}

/// ---------------- 意图分析 ----------------
class AnalysisRecord {
  final String id;
  final String contactId;
  final String messageId;    // 被分析的那条（对方）消息
  final String literal;      // 字面含义
  final String intent;       // 潜在意图
  final String emotion;      // 情绪标签，如"试探+不满"
  final List<String> concerns; // 隐含顾虑（v0.4 起复用为 evidence 原文引用）
  final double confidence;   // 0~1

  // ---- v0.4.0 ----
  final String expects;       // 对方在等我做什么
  final List<String> evidence;// 支撑判断的原文片段（≤20 字）
  final double valence;       // -1~1 对方对"我"的态度倾向
  final double arousal;       // 0~1 情绪激动程度
  final String? raw;         // 模型原始返回，便于回溯/调试
  final String? model;
  final int createdAt;

  const AnalysisRecord({
    required this.id,
    required this.contactId,
    required this.messageId,
    required this.literal,
    required this.intent,
    required this.emotion,
    required this.concerns,
    required this.confidence,
    this.expects = '',
    this.evidence = const [],
    this.valence = 0,
    this.arousal = 0,
    this.raw,
    this.model,
    required this.createdAt,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'contact_id': contactId,
        'message_id': messageId,
        'literal': literal,
        'intent': intent,
        'emotion': emotion,
        'concerns': concerns.join('\u0001'), // 用不可见分隔符存 list
        'confidence': confidence,
        'expects': expects,
        'evidence': evidence.join('\u0001'),
        'valence': valence,
        'arousal': arousal,
        'raw': raw,
        'model': model,
        'created_at': createdAt,
      };

  factory AnalysisRecord.fromMap(Map<String, Object?> m) => AnalysisRecord(
        id: m['id'] as String,
        contactId: m['contact_id'] as String,
        messageId: (m['message_id'] as String?) ?? '',
        literal: (m['literal'] as String?) ?? '',
        intent: (m['intent'] as String?) ?? '',
        emotion: (m['emotion'] as String?) ?? '',
        concerns: ((m['concerns'] as String?) ?? '')
            .split('\u0001')
            .where((e) => e.isNotEmpty)
            .toList(),
        confidence: ((m['confidence'] as num?) ?? 0).toDouble(),
        expects: (m['expects'] as String?) ?? '',
        evidence: ((m['evidence'] as String?) ?? '')
            .split('\u0001')
            .where((e) => e.isNotEmpty)
            .toList(),
        valence: ((m['valence'] as num?) ?? 0).toDouble(),
        arousal: ((m['arousal'] as num?) ?? 0).toDouble(),
        raw: m['raw'] as String?,
        model: m['model'] as String?,
        createdAt: (m['created_at'] as int?) ?? 0,
      );

  Map<String, Object?> toJson() => toMap();

  factory AnalysisRecord.fromJson(Map<String, Object?> m) =>
      AnalysisRecord.fromMap(m);
}

/// ---------------- 回复建议 ----------------
class ReplySuggestion {
  final String id;
  final String contactId;
  final String messageId;
  final String style;      // ReplyStyle
  final String content;    // 建议话术
  final String rationale;  // 为什么这么说
  final int createdAt;

  const ReplySuggestion({
    required this.id,
    required this.contactId,
    required this.messageId,
    required this.style,
    required this.content,
    required this.rationale,
    required this.createdAt,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'contact_id': contactId,
        'message_id': messageId,
        'style': style,
        'content': content,
        'rationale': rationale,
        'created_at': createdAt,
      };

  factory ReplySuggestion.fromMap(Map<String, Object?> m) => ReplySuggestion(
        id: m['id'] as String,
        contactId: m['contact_id'] as String,
        messageId: (m['message_id'] as String?) ?? '',
        style: (m['style'] as String?) ?? '',
        content: (m['content'] as String?) ?? '',
        rationale: (m['rationale'] as String?) ?? '',
        createdAt: (m['created_at'] as int?) ?? 0,
      );

  Map<String, Object?> toJson() => toMap();

  factory ReplySuggestion.fromJson(Map<String, Object?> m) =>
      ReplySuggestion.fromMap(m);
}

/// ---------------- 回复合理性评估 ----------------
class EvaluationRecord {
  final String id;
  final String contactId;
  final String messageId;      // 针对的对方消息（可为空：评估的是我下一句要说的话）
  final String draft;          // 用户拟回复
  final int score;             // 0~100
  final String summary;        // 一句话结论
  final List<String> risks;    // 风险点
  final List<String> improvements; // 优化方向
  final String? rewritten;     // 优化后的示范
  final String? raw;
  final int createdAt;

  const EvaluationRecord({
    required this.id,
    required this.contactId,
    this.messageId = '',
    required this.draft,
    required this.score,
    required this.summary,
    required this.risks,
    required this.improvements,
    this.rewritten,
    this.raw,
    required this.createdAt,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'contact_id': contactId,
        'message_id': messageId,
        'draft': draft,
        'score': score,
        'summary': summary,
        'risks': risks.join('\u0001'),
        'improvements': improvements.join('\u0001'),
        'rewritten': rewritten,
        'raw': raw,
        'created_at': createdAt,
      };

  factory EvaluationRecord.fromMap(Map<String, Object?> m) => EvaluationRecord(
        id: m['id'] as String,
        contactId: m['contact_id'] as String,
        messageId: (m['message_id'] as String?) ?? '',
        draft: (m['draft'] as String?) ?? '',
        score: (m['score'] as int?) ?? 0,
        summary: (m['summary'] as String?) ?? '',
        risks: ((m['risks'] as String?) ?? '')
            .split('\u0001')
            .where((e) => e.isNotEmpty)
            .toList(),
        improvements: ((m['improvements'] as String?) ?? '')
            .split('\u0001')
            .where((e) => e.isNotEmpty)
            .toList(),
        rewritten: m['rewritten'] as String?,
        raw: m['raw'] as String?,
        createdAt: (m['created_at'] as int?) ?? 0,
      );

  Map<String, Object?> toJson() => toMap();

  factory EvaluationRecord.fromJson(Map<String, Object?> m) =>
      EvaluationRecord.fromMap(m);
}

/// ---------------- 向量 ----------------
class EmbeddingRecord {
  final String id;
  final String ownerType; // 'message' | 'analysis'
  final String ownerId;
  final String contactId;
  final int dim;
  final List<double> vector;
  final String model;
  final int createdAt;

  const EmbeddingRecord({
    required this.id,
    required this.ownerType,
    required this.ownerId,
    required this.contactId,
    required this.dim,
    required this.vector,
    required this.model,
    required this.createdAt,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'owner_type': ownerType,
        'owner_id': ownerId,
        'contact_id': contactId,
        'dim': dim,
        'vec': Float32Like.toBytes(vector),
        'model': model,
        'created_at': createdAt,
      };

  factory EmbeddingRecord.fromMap(Map<String, Object?> m) => EmbeddingRecord(
        id: m['id'] as String,
        ownerType: (m['owner_type'] as String?) ?? 'message',
        ownerId: m['owner_id'] as String,
        contactId: (m['contact_id'] as String?) ?? '',
        dim: (m['dim'] as int?) ?? 0,
        vector: Float32Like.fromBytes(m['vec'] as List<int>? ?? const []),
        model: (m['model'] as String?) ?? '',
        createdAt: (m['created_at'] as int?) ?? 0,
      );
}

/// Float32 与 BLOB 互转（SQLite 用 BLOB 存，体积比 JSON 小 4~6 倍）
class Float32Like {
  static Uint8List toBytes(List<double> v) {
    final out = Uint8List(v.length * 4);
    for (var i = 0; i < v.length; i++) {
      final bits = _floatToIntBits(v[i]);
      out[i * 4] = bits & 0xFF;
      out[i * 4 + 1] = (bits >> 8) & 0xFF;
      out[i * 4 + 2] = (bits >> 16) & 0xFF;
      out[i * 4 + 3] = (bits >> 24) & 0xFF;
    }
    return out;
  }

  static List<double> fromBytes(List<int> b) {
    final n = b.length ~/ 4;
    final out = List<double>.filled(n, 0);
    for (var i = 0; i < n; i++) {
      final bits = b[i * 4] |
          (b[i * 4 + 1] << 8) |
          (b[i * 4 + 2] << 16) |
          (b[i * 4 + 3] << 24);
      out[i] = _intBitsToFloat(bits);
    }
    return out;
  }

  // 用 ByteData 做 IEEE754 转换，避免依赖 typed_data 的额外引入
  static int _floatToIntBits(double d) {
    final bd = _buf();
    bd.setFloat32(0, d, Endian.little);
    return bd.getInt32(0, Endian.little);
  }

  static double _intBitsToFloat(int bits) {
    final bd = _buf();
    bd.setInt32(0, bits, Endian.little);
    return bd.getFloat32(0, Endian.little);
  }

  static ByteData _buf() => ByteData(4);
}

/// ---------------- 联系人沟通风格（v0.4.0） ----------------
/// 一个维度一行，(contact_id, key) 唯一；value 用固定枚举，便于跨联系人对比与趋势。
class ContactTrait {
  final String contactId;
  final String key;      // TraitDim.*
  final String value;    // TraitDim.values[key] 中的一个
  final double confidence;
  final String evidence; // 原文引用（≤20 字）
  final int updatedAt;

  const ContactTrait({
    required this.contactId,
    required this.key,
    required this.value,
    this.confidence = 0,
    this.evidence = '',
    required this.updatedAt,
  });

  Map<String, Object?> toMap() => {
        'contact_id': contactId,
        'key': key,
        'value': value,
        'confidence': confidence,
        'evidence': evidence,
        'updated_at': updatedAt,
      };

  factory ContactTrait.fromMap(Map<String, Object?> m) => ContactTrait(
        contactId: (m['contact_id'] as String?) ?? '',
        key: (m['key'] as String?) ?? '',
        value: (m['value'] as String?) ?? '',
        confidence: ((m['confidence'] as num?) ?? 0).toDouble(),
        evidence: (m['evidence'] as String?) ?? '',
        updatedAt: (m['updated_at'] as int?) ?? 0,
      );
}
/// ---------------- 会话摘要（v0.4.1，mode=compress 的产物） ----------------
class DigestEvent {
  final String desc;     // ≤30 字事件描述
  final String evidence; // ≤20 字原文引用
  const DigestEvent({required this.desc, this.evidence = ''});
}

/// 一段历史的压缩摘要：作为 analyze/evaluate 的背景，
/// 规则上**不得**当作 evidence 使用（原文才算法定证据）。
class HistoryDigest {
  final String id;
  final String contactId;
  final String summary;          // ≤200 字：关系状态 + 主要话题 + 情绪基调
  final List<DigestEvent> keyEvents;
  final List<String> openTopics; // 未决话题
  final List<String> coveredIds; // 已覆盖的消息 id，用于增量压缩
  final String valenceTrend;     // 走势文字，如 "m1~m5 +0.2; m6~m9 -0.3"
  final int coveredCount;
  final String? model;
  final int createdAt;

  const HistoryDigest({
    required this.id,
    required this.contactId,
    required this.summary,
    this.keyEvents = const [],
    this.openTopics = const [],
    this.coveredIds = const [],
    this.valenceTrend = '',
    this.coveredCount = 0,
    this.model,
    required this.createdAt,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'contact_id': contactId,
        'summary': summary,
        'key_events': keyEvents
            .map((e) => '${e.desc}\u0002${e.evidence}')
            .join('\u0001'),
        'open_topics': openTopics.join('\u0001'),
        'covered_ids': coveredIds.join('\u0001'),
        'valence_trend': valenceTrend,
        'covered_count': coveredCount,
        'model': model,
        'created_at': createdAt,
      };

  factory HistoryDigest.fromMap(Map<String, Object?> m) {
    final events = ((m['key_events'] as String?) ?? '')
        .split('\u0001')
        .where((e) => e.isNotEmpty)
        .map((e) {
      final parts = e.split('\u0002');
      return DigestEvent(
        desc: parts.isNotEmpty ? parts[0] : '',
        evidence: parts.length > 1 ? parts[1] : '',
      );
    }).toList();
    List<String> list(String? s) =>
        (s ?? '').split('\u0001').where((e) => e.isNotEmpty).toList();
    return HistoryDigest(
      id: (m['id'] as String?) ?? '',
      contactId: (m['contact_id'] as String?) ?? '',
      summary: (m['summary'] as String?) ?? '',
      keyEvents: events,
      openTopics: list(m['open_topics'] as String?),
      coveredIds: list(m['covered_ids'] as String?),
      valenceTrend: (m['valence_trend'] as String?) ?? '',
      coveredCount: (m['covered_count'] as int?) ?? 0,
      model: m['model'] as String?,
      createdAt: (m['created_at'] as int?) ?? 0,
    );
  }

  /// 拼进提示词的紧凑文本（控制 token，不要把整段 JSON 塞进去）
  String toPromptText() {
    final sb = StringBuffer();
    sb.writeln('summary: $summary');
    if (keyEvents.isNotEmpty) {
      sb.writeln('key_events:');
      for (final e in keyEvents.take(8)) {
        sb.writeln('- ${e.desc}${e.evidence.isEmpty ? '' : '（原句：${e.evidence}）'}');
      }
    }
    if (openTopics.isNotEmpty) {
      sb.writeln('open_topics: ${openTopics.take(5).join('、')}');
    }
    if (valenceTrend.isNotEmpty) sb.writeln('valence_trend: $valenceTrend');
    return sb.toString().trimRight();
  }
}

/// 顾问对话的一轮历史（送进 advise_history；role 只有 user / assistant）
class AdviseTurn {
  final String role;
  final String content;

  const AdviseTurn({required this.role, required this.content});

  bool get isUser => role == 'user';

  factory AdviseTurn.user(String c) => AdviseTurn(role: 'user', content: c);
  factory AdviseTurn.assistant(String c) =>
      AdviseTurn(role: 'assistant', content: c);
}