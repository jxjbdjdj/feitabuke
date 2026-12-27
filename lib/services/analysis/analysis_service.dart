import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../../core/utils/logger.dart';
import '../../core/utils/text_utils.dart';
import '../../data/models/models.dart';
import '../../data/repositories/analysis_repository.dart';
import '../../data/repositories/contact_repository.dart';
import '../../data/repositories/message_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../llm/llm_client.dart';
import '../llm/llm_config.dart';
import '../llm/prompts.dart';
import 'local_engine.dart';
import 'vector_store.dart';

/// 顾问给的一个下一步动作
class AdviceStep {
  final String when;   // 今晚 / 明天 / 这周 / 等对方先动
  final String action; // 做什么（≤20 字）
  final String script; // 可直接复制的话术，可能为空

  const AdviceStep({required this.when, required this.action, this.script = ''});
}

/// 顾问一次判断的结果（mode=advise）。
///
/// 模型回的是结构化 JSON，这里解析成"结论 / 依据 / 下一步 / 还缺什么"四段，
/// 再渲染成一段人类可读的正文存库、展示。
class AdviceOutcome {
  static const verdicts = ['继续', '放缓', '收手', '等对方先动'];

  final String verdict; // 四选一；兜底时是「—」
  final String conclusion;
  final List<String> evidence;
  final List<AdviceStep> steps;
  final List<String> gaps;
  final bool fallback; // true = 模型没给出可用结果，正文是友好提示
  final String raw;

  const AdviceOutcome({
    required this.verdict,
    required this.conclusion,
    this.evidence = const [],
    this.steps = const [],
    this.gaps = const [],
    this.fallback = false,
    this.raw = '',
  });

  factory AdviceOutcome.fallback(String message) => AdviceOutcome(
        verdict: '—',
        conclusion: message,
        fallback: true,
      );

  /// 渲染成展示/落库用的正文
  String get text {
    final sb = StringBuffer();
    sb.writeln('【结论】$verdict');
    if (conclusion.isNotEmpty) sb.writeln(conclusion);
    if (evidence.isNotEmpty) {
      sb.writeln();
      sb.writeln('【依据】');
      for (final e in evidence) {
        sb.writeln('- $e');
      }
    }
    if (steps.isNotEmpty) {
      sb.writeln();
      sb.writeln('【下一步】');
      for (final s in steps) {
        final head = s.when.isEmpty ? '' : '${s.when} · ';
        final tail = s.script.isEmpty ? '' : ' 「${s.script}」';
        sb.writeln('- $head${s.action}$tail');
      }
    }
    if (gaps.isNotEmpty) {
      sb.writeln();
      sb.writeln('【还缺】');
      for (final g in gaps) {
        sb.writeln('- $g');
      }
    }
    return sb.toString().trimRight();
  }
}

/// 一次分析 + 建议的结果（v0.4.0 起合并为一次模型调用）
class AnalysisOutcome {
  final AnalysisRecord analysis;
  final List<ReplySuggestion> suggestions;

  /// true = 模型不可用/输出不合规，走了本地模板兜底
  final bool fallback;

  const AnalysisOutcome({
    required this.analysis,
    required this.suggestions,
    this.fallback = false,
  });
}

/// 四个 AI 能力的编排层：意图+情绪+建议（合并）/ 评估 / 画像 / 索引。
///
/// 分层职责：
/// 1. 读画像（目标、阶段、性别、我的风格、对方沟通风格）→ 拼进提示词；
/// 2. 组上下文（最近对话 + 语义召回）；
/// 3. 调模型 → 解析 JSON → **校验（枚举白名单 + 原文 evidence 校验）** → 兜底 → 落库。
///
/// 任何不合规的返回都不会让 App 崩，而是降级为「依据不足」或本地模板。
class AnalysisService {
  AnalysisService({
    SettingsRepository? settings,
    MessageRepository? messages,
    AnalysisRepository? analysis,
    ContactRepository? contacts,
    VectorStore? vectors,
  })  : _settings = settings ?? SettingsRepository(),
        _messages = messages ?? MessageRepository(),
        _analysis = analysis ?? AnalysisRepository(),
        _contacts = contacts ?? ContactRepository(),
        _vectors = vectors ?? VectorStore();

  static const _uuid = Uuid();

  final SettingsRepository _settings;
  final MessageRepository _messages;
  final AnalysisRepository _analysis;
  final ContactRepository _contacts;
  final VectorStore _vectors;

  Future<LlmClient> _client() async {
    final cfg = await LlmConfig.load(_settings);
    return LlmClient(config: cfg);
  }

  /// 当前引擎：'local'（默认，离线规则）或 'api'（调模型接口）
  Future<String> engineMode() async =>
      await _settings.getOrDefault(SK.engine, 'local');

  Future<bool> _engineIsLocal() async => (await engineMode()) == 'local';

  Future<String> _myNickname() async =>
      await _settings.getOrDefault(SK.myNickname, '我');

  Future<_Ctx> _context(String contactId, ChatMessage target, LlmClient client) async {
    final recent =
        await _messages.recentContext(contactId, limit: Limits.contextWindow);
    final history = recent.where((m) => m.id != target.id).toList();
    final recalled = await _vectors.recall(
      contactId,
      target.content,
      client,
      topK: Limits.recallTopK,
    );
    final recentIds = history.map((e) => e.id).toSet();
    final extra = recalled
        .where((m) => !recentIds.contains(m.id) && m.id != target.id)
        .toList();
    return _Ctx(history: history, recalled: extra);
  }

  // ------------------------------------------------------------ 分析 + 建议

  /// 一次调用同时拿到：意图枚举 / 情绪数值 / 三条目标驱动建议 / 画像更新
  Future<AnalysisOutcome> analyzeAndSuggest({
    required String contactId,
    required String contactName,
    required ChatMessage target,
  }) async {
    final profile = await _contacts.findById(contactId);
    final traits = await _analysis.traitsFor(contactId);

    // 历史太长时先把旧消息压成 digest（失败不影响主流程）
    try {
      await autoDigestIfNeeded(contactId: contactId, contactName: contactName);
    } catch (e) {
      AppLog.e('Analysis', 'autoDigest skipped: $e');
    }
    final digest = await _analysis.latestDigest(contactId);

    // 本地引擎：不联网、不花钱，直接出同构 JSON
    if (await _engineIsLocal()) {
      final history =
          await _messages.recentContext(contactId, limit: Limits.contextWindow);
      final json = LocalEngine.analyzeJson(
        target: target.content,
        history: history,
        goal: profile?.goal ?? Goal.watch,
      );
      final outcome = _buildOutcome(
        json: json,
        raw: '本地规则引擎',
        model: LocalEngine.modelName,
        contactId: contactId,
        target: target,
        haystack: _haystack(history, target.content),
      );
      await _analysis.saveAnalysis(outcome.analysis);
      await _analysis.saveSuggestions(outcome.suggestions);
      return outcome;
    }

    LlmClient? client;
    try {
      client = await _client();
      final ctx = await _context(contactId, target, client);
      final raw = await client.chat(
        systemPrompt: Prompts.system(),
        userPrompt: Prompts.analyzeUser(
          contactName: contactName,
          profile: profile,
          traits: traits,
          history: ctx.history,
          targetContent: target.content,
          recalled: ctx.recalled,
          digest: digest,
          myNickname: await _myNickname(),
        ),
        jsonMode: true,
      );

      final json = extractJsonObject(raw);
      final haystack = _haystack(ctx.history, target.content);
      final outcome = _buildOutcome(
        json: json,
        raw: raw,
        model: client.config.chatModel,
        contactId: contactId,
        target: target,
        haystack: haystack,
      );

      await _analysis.saveAnalysis(outcome.analysis);
      await _analysis.saveSuggestions(outcome.suggestions);
      await _saveTraits(contactId, json['traits_update'], haystack);
      return outcome;
    } catch (e) {
      AppLog.e('Analysis', 'analyzeAndSuggest failed: $e');
      final outcome = _fallbackOutcome(
        contactId: contactId,
        target: target,
        goal: profile?.goal ?? Goal.watch,
        reason: '$e',
      );
      await _analysis.saveAnalysis(outcome.analysis);
      await _analysis.saveSuggestions(outcome.suggestions);
      return outcome;
    } finally {
      client?.close();
    }
  }

  /// 兼容旧调用：只要分析记录
  Future<AnalysisRecord> analyzeIntent({
    required String contactId,
    required String contactName,
    required ChatMessage target,
  }) async {
    final o = await analyzeAndSuggest(
      contactId: contactId,
      contactName: contactName,
      target: target,
    );
    return o.analysis;
  }

  /// 兼容旧调用：只要建议
  Future<List<ReplySuggestion>> suggestReplies({
    required String contactId,
    required String contactName,
    required ChatMessage target,
  }) async {
    final o = await analyzeAndSuggest(
      contactId: contactId,
      contactName: contactName,
      target: target,
    );
    return o.suggestions.where((s) => s.content.trim().isNotEmpty).toList();
  }

  // ------------------------------------------------------------ 评估

  Future<EvaluationRecord> evaluateDraft({
    required String contactId,
    required String contactName,
    required ChatMessage target,
    required String draft,
  }) async {
    final text = draft.trim();
    if (text.isEmpty) {
      throw const LlmException('请先写下你想发的内容');
    }
    final profile = await _contacts.findById(contactId);

    // 本地引擎：启发式打分（只查硬伤，不装精确）
    if (await _engineIsLocal()) {
      final json = LocalEngine.evaluateJson(
        draft: text,
        target: target.content,
        goal: profile?.goal ?? Goal.watch,
      );
      return _saveEvaluation(
        json: json,
        raw: '本地规则引擎',
        contactId: contactId,
        target: target,
        draft: text,
      );
    }

    final client = await _client();
    try {
      final traits = await _analysis.traitsFor(contactId);
      final digest = await _analysis.latestDigest(contactId);
      final ctx = await _context(contactId, target, client);

      final raw = await client.chat(
        systemPrompt: Prompts.system(),
        userPrompt: Prompts.evaluateUser(
          contactName: contactName,
          profile: profile,
          traits: traits,
          history: ctx.history,
          targetContent: target.content,
          draft: text,
          digest: digest,
          myNickname: await _myNickname(),
        ),
        jsonMode: true,
      );

      final json = extractJsonObject(raw);
      return _saveEvaluation(
        json: json,
        raw: raw,
        contactId: contactId,
        target: target,
        draft: text,
      );
    } finally {
      client.close();
    }
  }

  /// 评估结果落库（本地/API 共用同一套打分与字段）
  Future<EvaluationRecord> _saveEvaluation({
    required Map<String, dynamic> json,
    required String raw,
    required String contactId,
    required ChatMessage target,
    required String draft,
  }) async {
    final scores = (json['scores'] as Map?) ?? const {};
    int dim(String k) =>
        (((scores[k] as num?)?.toDouble() ?? 0).clamp(0, 100)).round();

    final need = dim('neediness');
    final warm = dim('warmth');
    final frame = dim('frame');
    final revoke = dim('revocability');
    // 总分：框架与温度权重更高，因为它们直接决定"发出去会不会坏事"
    final total =
        ((need * 0.2) + (warm * 0.3) + (frame * 0.3) + (revoke * 0.2)).round();

    final record = EvaluationRecord(
      id: _uuid.v4(),
      contactId: contactId,
      messageId: target.id,
      draft: draft,
      score: total.clamp(0, 100),
      summary: _str(json['verdict'], fallback: '模型未给出结论'),
      risks: _stringList(json['risks'], max: 3),
      improvements: [
        '需求感 $need / 温度 $warm / 框架 $frame / 可撤回 $revoke',
      ],
      rewritten: _str(json['rewrite'], fallback: ''),
      raw: raw,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    await _analysis.saveEvaluation(record);
    return record;
  }

  // ------------------------------------------------------------ 顾问对话（advise）

  /// 顾问一问一答：读画像 + 摘要 + 最近窗口 + 前若干轮，输出结构化的四段式判断。
  ///
  /// 与 analyze 的区别：analyze 判断"对方这条消息"，advise 判断"我该不该继续投入、下一步怎么走"。
  Future<AdviceOutcome> advise({
    required String contactId,
    required String contactName,
    required String question,
    List<AdviseTurn> turns = const [],
  }) async {
    final contact = await _contacts.findById(contactId);

    // 本地引擎：纯统计推断（谁在加码、值不值得继续），不联网
    if (await _engineIsLocal()) {
      final recent = await _messages.listByContact(contactId, limit: 24);
      final json = LocalEngine.adviseJson(
        recent: recent,
        question: question,
        goal: contact?.goal ?? Goal.watch,
        contactName: contactName,
      );
      return _buildAdvice(json, '本地规则引擎');
    }

    final client = await _client();
    try {
      final traits = await _analysis.traitsFor(contactId);
      final digest = await _analysis.latestDigest(contactId);
      final recent = await _messages.listByContact(contactId, limit: 24);
      final myName = await _myNickname();

      final raw = await client.chat(
        systemPrompt: Prompts.system(),
        userPrompt: Prompts.adviseUser(
          contactName: contactName,
          profile: contact,
          traits: traits,
          digest: digest,
          recent: recent,
          question: question,
          turns: turns,
          myNickname: myName,
        ),
        temperature: 0.6,
        maxTokens: 1100,
      );
      final json = extractJsonObject(raw);
      AppLog.i('Advise', 'verdict=${json['verdict']}');
      return _buildAdvice(json, raw);
    } on LlmException catch (e) {
      return AdviceOutcome.fallback(
        '这次没问出来：${e.message}\n\n'
        '先确认设置里的 Base URL（要以 /v1 结尾）、API Key、模型名三项都对，再问一次。',
      );
    } catch (e) {
      AppLog.e('Advise', 'failed: $e');
      return AdviceOutcome.fallback(
        '这次没问出来：$e\n\n模型没按格式回，重问一次通常就好；一直不行就换 deepseek-chat。',
      );
    } finally {
      client.close();
    }
  }

  AdviceOutcome _buildAdvice(Map<String, dynamic> json, String raw) {
    final vRaw = _str(json['verdict'], fallback: '');
    final verdict = AdviceOutcome.verdicts.contains(vRaw) ? vRaw : '放缓';
    final conclusion = _str(json['conclusion'], fallback: '', maxLen: 120);

    final evidence = <String>[];
    final evRaw = json['evidence'];
    if (evRaw is List) {
      for (final e in evRaw) {
        final s = e is String ? e.trim() : '';
        if (s.isEmpty) continue;
        evidence.add(s.length > 40 ? '${s.substring(0, 40)}…' : s);
        if (evidence.length >= 4) break;
      }
    }

    final steps = <AdviceStep>[];
    final stepRaw = json['next_steps'];
    if (stepRaw is List) {
      for (final s in stepRaw) {
        if (s is! Map) continue;
        final action = _str(s['action'], fallback: '', maxLen: 40);
        if (action.isEmpty) continue;
        steps.add(AdviceStep(
          when: _str(s['when'], fallback: '', maxLen: 12),
          action: action,
          script: _str(s['script'], fallback: '', maxLen: 40),
        ));
        if (steps.length >= 3) break;
      }
    }

    final gaps = <String>[];
    final gapRaw = json['gaps'];
    if (gapRaw is List) {
      for (final g in gapRaw) {
        final s = g is String ? g.trim() : '';
        if (s.isEmpty) continue;
        gaps.add(s.length > 40 ? '${s.substring(0, 40)}…' : s);
        if (gaps.length >= 4) break;
      }
    }

    final fallback = json['fallback'] == true;
    return AdviceOutcome(
      verdict: verdict,
      conclusion: conclusion,
      evidence: evidence,
      steps: steps,
      gaps: gaps,
      fallback: fallback,
      raw: raw,
    );
  }

  // ------------------------------------------------------------ 会话摘要（compress）

  /// 把未压缩过的历史消息压成 digest。返回最新的 digest（不需要压缩时返回旧摘要）。
  Future<HistoryDigest?> compressHistory({
    required String contactId,
    required String contactName,
    bool force = false,
    int maxMessages = 120,
  }) async {
    final profile = await _contacts.findById(contactId);
    final prev = await _analysis.latestDigest(contactId);

    final all = await _messages.listByContact(contactId, limit: 600);
    final covered = (prev?.coveredIds ?? const <String>[]).toSet();
    var fresh = all.where((m) => !covered.contains(m.id)).toList();
    // 太短没必要压（force 时也至少 3 条，否则摘要没有信息量）
    final need = force ? 3 : 12;
    if (fresh.length < need) {
      AppLog.i('Analysis', 'compress skipped: only ${fresh.length} new messages');
      return prev;
    }
    if (fresh.length > maxMessages) {
      fresh = fresh.sublist(fresh.length - maxMessages);
    }

    // 本地引擎：不做生成，只做"原话摘录式摘要"，保证离线也能滚雪球
    if (await _engineIsLocal()) {
      String clip(String s) {
        final one = s.replaceAll('\n', ' ').trim();
        return one.length <= 24 ? one : one.substring(0, 24);
      }

      final pick = fresh.length > 40 ? fresh.sublist(fresh.length - 40) : fresh;
      final lines = pick
          .take(12)
          .map((m) => '${m.role == MessageRole.me ? '我' : contactName}：${clip(m.content)}')
          .toList();
      final merged = <String>[
        ...(prev?.coveredIds ?? const <String>[]),
        ...fresh.map((m) => m.id),
      ];
      final digest = HistoryDigest(
        id: _uuid.v4(),
        contactId: contactId,
        summary: '本地原话摘录（${pick.length} 条）：\n${lines.join('\n')}',
        keyEvents: prev?.keyEvents ?? const [],
        openTopics: const <String>[],
        coveredIds:
            merged.length > 500 ? merged.sublist(merged.length - 500) : merged,
        valenceTrend: prev?.valenceTrend ?? '',
        coveredCount: fresh.length,
        model: LocalEngine.modelName,
        createdAt: DateTime.now().millisecondsSinceEpoch,
      );
      await _analysis.saveDigest(digest);
      return digest;
    }

    final client = await _client();
    try {
      final raw = await client.chat(
        systemPrompt: Prompts.system(),
        userPrompt: Prompts.compressUser(
          contactName: contactName,
          profile: profile,
          messages: fresh,
          previous: prev,
          myNickname: await _myNickname(),
        ),
        jsonMode: true,
      );
      final json = extractJsonObject(raw);
      final ids = _stringList(json['covered_message_ids'], max: 300, maxLen: 64);
      final validIds = ids.where((id) => fresh.any((m) => m.id == id)).toList();
      final coveredIds = <String>[
        ...(prev?.coveredIds ?? const <String>[]),
        ...(validIds.isEmpty ? fresh.map((m) => m.id) : validIds),
      ];
      // 只保留最近 500 条，避免这张表无限长
      final capped = coveredIds.length > 500
          ? coveredIds.sublist(coveredIds.length - 500)
          : coveredIds;

      final events = <DigestEvent>[];
      final rawEvents = (json['key_events'] as List?) ?? const [];
      for (final e in rawEvents.take(8)) {
        if (e is! Map) continue;
        final desc = _str(e['desc'], fallback: '', maxLen: 60);
        if (desc.isEmpty) continue;
        events.add(DigestEvent(
          desc: desc,
          evidence: _str(e['evidence'], fallback: '', maxLen: 24),
        ));
      }

      final trendParts = <String>[];
      final rawTrend = (json['valence_trend'] as List?) ?? const [];
      for (final seg in rawTrend.take(6)) {
        if (seg is! Map) continue;
        final range = _str(seg['range'], fallback: '', maxLen: 40);
        final v = (seg['valence'] as num?)?.toDouble() ?? 0;
        if (range.isEmpty) continue;
        trendParts.add('$range ${v >= 0 ? '+' : ''}${v.toStringAsFixed(2)}');
      }

      final digest = HistoryDigest(
        id: _uuid.v4(),
        contactId: contactId,
        summary: _str(json['summary'], fallback: prev?.summary ?? ''),
        keyEvents: events.isEmpty ? (prev?.keyEvents ?? const []) : events,
        openTopics: _stringList(json['open_topics'], max: 5, maxLen: 40),
        coveredIds: capped,
        valenceTrend: trendParts.join('; '),
        coveredCount: fresh.length,
        model: client.config.chatModel,
        createdAt: DateTime.now().millisecondsSinceEpoch,
      );
      if (digest.summary.trim().isEmpty) return prev;
      await _analysis.saveDigest(digest);
      await _saveTraits(contactId, json['traits_update'], _haystack(fresh, ''));
      return digest;
    } catch (e) {
      AppLog.e('Analysis', 'compressHistory failed: $e');
      return prev;
    } finally {
      client.close();
    }
  }

  /// 历史积累到阈值就自动压一次：没摘要且消息够多，或摘要之后又积累了一批
  Future<void> autoDigestIfNeeded({
    required String contactId,
    required String contactName,
    int triggerAt = 30,
    int firstTriggerAt = 40,
  }) async {
    final prev = await _analysis.latestDigest(contactId);
    final all = await _messages.listByContact(contactId, limit: 400);
    if (all.isEmpty) return;

    int freshCount;
    if (prev == null) {
      freshCount = all.length;
      if (freshCount < firstTriggerAt) return;
    } else {
      final covered = prev.coveredIds.toSet();
      freshCount = all.where((m) => !covered.contains(m.id)).length;
      if (freshCount < triggerAt) return;
    }
    await compressHistory(contactId: contactId, contactName: contactName);
  }

  // ------------------------------------------------------------ 情绪趋势

  /// 关系温度：最近 N 条 valence 的滑动平均（本地算，不交给模型）
  Future<double?> temperatureOf(String contactId, {int window = 10}) async {
    final list = await _analysis.recentValences(contactId, limit: window);
    if (list.isEmpty) return null;
    final sum = list.fold<double>(0, (a, b) => a + b);
    return sum / list.length;
  }

  // ------------------------------------------------------------ 索引

  Future<int> buildVectorIndex(
    String contactId, {
    void Function(int done, int total)? onProgress,
  }) async {
    final client = await _client();
    try {
      if (!client.config.embedReady) {
        throw const LlmException('向量检索未启用：请先在设置里配置 Embedding 模型');
      }
      return await _vectors.buildIndex(contactId, client, onProgress: onProgress);
    } finally {
      client.close();
    }
  }

  // ------------------------------------------------------------ 解析与校验

  static const _intentTypes = <String>[
    '试探', '索取信息', '求认同', '情绪宣泄', '邀约', '试探边界', '冷处理', '明确请求', '其他',
  ];

  /// 把模型 JSON 转成强类型结果，并做三道校验：
  /// 1) 枚举白名单；2) evidence 原文命中；3) 建议条数与 strategy 固定。
  AnalysisOutcome _buildOutcome({
    required Map<String, dynamic> json,
    required String raw,
    required String model,
    required String contactId,
    required ChatMessage target,
    required String haystack,
  }) {
    final intent = (json['intent'] as Map?) ?? const {};
    final emotion = (json['emotion'] as Map?) ?? const {};

    var conf = _clamp01(intent['confidence']);
    final rawEvidence = _stringList(intent['evidence'], max: 3, maxLen: 24);
    final evidence = rawEvidence.where((e) => _evidenceHits(e, haystack)).toList();
    // 一条都对不上 → 结论不可信，压到 0.3 以下（不允许凭空断言）
    if (evidence.isEmpty) conf = conf > 0.3 ? 0.3 : conf;

    final type0 = _str(intent['type'], fallback: '其他');
    final type = _intentTypes.contains(type0) ? type0 : '其他';

    final analysis = AnalysisRecord(
      id: _uuid.v4(),
      contactId: contactId,
      messageId: target.id,
      literal: _str(intent['summary'], fallback: target.content),
      intent: type,
      emotion: _str(emotion['label'], fallback: '未判定'),
      concerns: evidence,
      confidence: conf,
      expects: _str(intent['expects'], fallback: ''),
      evidence: evidence,
      valence: _clampSigned(emotion['valence']),
      arousal: _clamp01(emotion['arousal']),
      raw: raw,
      model: model,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );

    final now = DateTime.now().millisecondsSinceEpoch;
    final items = (json['suggestions'] as List?) ?? const [];
    final out = <ReplySuggestion>[];
    for (final s in items) {
      if (s is! Map) continue;
      final strategy = _str(s['strategy'], fallback: '');
      if (!ReplyStyle.all.contains(strategy)) continue;
      final text = _str(s['text'], fallback: '');
      final available = (s['available'] as bool?) ?? text.isNotEmpty;
      // 信息不足时模型会返回空 text + available:false，这里要如实保留"这条没给"
      out.add(ReplySuggestion(
        id: _uuid.v4(),
        contactId: contactId,
        messageId: target.id,
        style: strategy,
        content: text,
        rationale: available ? _str(s['why'], fallback: '') : '信息不足，这条先不给建议',
        createdAt: now + out.length,
      ));
    }

    // 至少要有"稳住"这一条，否则视为不可用
    if (out.isEmpty) {
      return _fallbackOutcome(
        contactId: contactId,
        target: target,
        goal: Goal.watch,
        reason: '模型未返回合规建议',
        partialAnalysis: analysis,
      );
    }
    return AnalysisOutcome(analysis: analysis, suggestions: out);
  }

  /// 本地兜底：模型不可用/输出不合规时，给一条"不会出错"的骨架 + 如实标注
  AnalysisOutcome _fallbackOutcome({
    required String contactId,
    required ChatMessage target,
    required String goal,
    required String reason,
    AnalysisRecord? partialAnalysis,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final analysis = partialAnalysis ??
        AnalysisRecord(
          id: _uuid.v4(),
          contactId: contactId,
          messageId: target.id,
          literal: TextUtils.truncate(target.content, 40),
          intent: '其他',
          emotion: '未判定',
          concerns: const [],
          confidence: 0.15,
          expects: '信息不足，需要更多上下文',
          evidence: const [],
          valence: 0,
          arousal: 0,
          raw: reason,
          model: 'local-fallback',
          createdAt: now,
        );

    final hold = _localHold(goal);
    return AnalysisOutcome(
      analysis: analysis,
      fallback: true,
      suggestions: [
        ReplySuggestion(
          id: _uuid.v4(),
          contactId: contactId,
          messageId: target.id,
          style: ReplyStyle.push,
          content: '',
          rationale: '离线兜底：只给保底答复',
          createdAt: now,
        ),
        ReplySuggestion(
          id: _uuid.v4(),
          contactId: contactId,
          messageId: target.id,
          style: ReplyStyle.hold,
          content: hold,
          rationale: '离线模板（未调用模型），按你的目标给的中性答复',
          createdAt: now + 1,
        ),
        ReplySuggestion(
          id: _uuid.v4(),
          contactId: contactId,
          messageId: target.id,
          style: ReplyStyle.cool,
          content: '',
          rationale: '离线兜底：只给保底答复',
          createdAt: now + 2,
        ),
      ],
    );
  }

  /// 离线模板：没有模型时至少能给你一句不会出错的话
  static String _localHold(String goal) {
    switch (goal) {
      case Goal.push:
        return '刚看到，这个我还挺想聊的，晚点细说';
      case Goal.keep:
        return '嗯嗯看到了，我先忙一会儿，等下回你';
      case Goal.work:
        return '收到，我确认一下再回复你';
      case Goal.close:
        return '好的，我知道了';
      default:
        return '看到了，我想想怎么回你';
    }
  }

  /// 画像更新：只接受四维固定 key + 固定值 + evidence 命中原文
  Future<void> _saveTraits(
    String contactId,
    Object? raw,
    String haystack,
  ) async {
    if (raw is! List) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final out = <ContactTrait>[];
    final seen = <String>{};
    for (final item in raw) {
      if (item is! Map) continue;
      final rawKey = _str(item['key'], fallback: '');
      final rawValue = _str(item['value'], fallback: '', maxLen: 20);
      // 模型可能按中文七类给（表达型/工具型/情绪优先/句长特征…），统一映射到四个维度
      var key = _normalizeTraitKey(rawKey, rawValue);
      if (key == null || seen.contains(key) || rawValue.isEmpty) continue;
      // 旧提示词把"整段表达/碎句连发/极简"塞在「节奏」下，新提示词归到「表达」；
      // 遇到这种就地把维度纠正过来，避免同一个含义记到两个维度里。
      if (key == TraitDim.pace &&
          const ['整段表达', '碎句连发', '极简'].contains(rawValue)) {
        key = TraitDim.expression;
      }
      final value = _canonicalTraitValue(key, rawValue) ?? '';
      if (value.isEmpty) continue;
      final ev = _str(item['evidence'], fallback: '', maxLen: 24);
      if (ev.isNotEmpty && !_evidenceHits(ev, haystack)) continue;
      seen.add(key);
      out.add(ContactTrait(
        contactId: contactId,
        key: key,
        value: value,
        confidence: _clamp01(item['confidence']),
        evidence: ev,
        updatedAt: now,
      ));
      // 说明：value 已落在固定枚举（pace 除外），可直接用于跨联系人对比
    }
    if (out.isNotEmpty) await _analysis.saveTraits(out);
  }

  // ------------------------------------------------------------ 画像 key 归一化

  static String? _normalizeTraitKey(String rawKey, String rawValue) {
    if (TraitDim.all.contains(rawKey)) return rawKey;
    // v0.8.0 提示词直接用中文四档 key（表达 / 关注点 / 主动性 / 节奏）；
    // 下面同时兼容旧提示词把"值"当"key"给的情况，保证老数据不脏。
    const byKey = {
      '表达': TraitDim.expression,
      '表达方式': TraitDim.expression,
      '关注点': TraitDim.priority,
      '主动性': TraitDim.initiative,
      '节奏': TraitDim.pace,
      '句长特征': TraitDim.expression,
      '表达型': TraitDim.expression,
      '工具型': TraitDim.expression,
      '情绪优先': TraitDim.priority,
      '事实优先': TraitDim.priority,
      '主动': TraitDim.initiative,
      '被动': TraitDim.initiative,
    };
    return byKey[rawKey];
  }

  /// 把模型给的值归一到我们的固定枚举；归不了就返回 null（宁可不记，也不写脏数据）
  static String? _canonicalTraitValue(String key, String value) {
    final allowed = TraitDim.values[key];
    if (allowed == null) return null;
    if (allowed.contains(value)) return value;
    for (final v in allowed) {
      if (value.contains(v)) return v;
    }
    // 同义兜底
    if (key == TraitDim.expression) {
      if (value.contains('长句') || value.contains('整段') || value.contains('表达型')) {
        return '整段表达';
      }
      if (value.contains('碎句') || value.contains('连发') || value.contains('多段')) {
        return '碎句连发';
      }
      if (value.contains('极简') || value.contains('短句') || value.contains('工具型')) {
        return '极简';
      }
    }
    if (key == TraitDim.pace) {
      if (value.contains('快') || value.contains('频繁') || value.contains('秒回')) return '快';
      if (value.contains('慢') || value.contains('隔天') || value.contains('半天')) return '慢';
      if (value == '中' || value.contains('一般')) return '中';
    }
    if (key == TraitDim.priority) {
      if (value.contains('态度') || value.contains('回应')) return '情绪优先';
      if (value.contains('答案') || value.contains('方案')) return '事实优先';
    }
    if (key == TraitDim.initiative) {
      if (value.contains('发起') || value.contains('追问')) return '主动';
      if (value.contains('回应') || value.contains('少')) return '被动';
    }
    return null;
  }

  // ------------------------------------------------------------ 小工具

  /// 用于 evidence 校验的文本：历史 + 当前消息，归一化后拼接
  static String _haystack(List<ChatMessage> history, String target) {
    final sb = StringBuffer();
    for (final m in history) {
      sb.write(TextUtils.normalize(m.content));
      sb.write('\u0001');
    }
    sb.write(TextUtils.normalize(target));
    return sb.toString();
  }

  /// evidence 是否真的出现在原文里。
  /// OCR 文本有空格/换行/全半角差异，所以两边都先 normalize 再比。
  static bool _evidenceHits(String evidence, String haystack) {
    final e = TextUtils.normalize(evidence);
    if (e.isEmpty) return false;
    if (haystack.contains(e)) return true;
    // 长句被 OCR 断行时，退一步按 70% 以上字符命中判定
    if (e.length < 6) return false;
    var hit = 0;
    for (var i = 0; i + 2 <= e.length; i += 2) {
      if (haystack.contains(e.substring(i, i + 2))) hit++;
    }
    final total = (e.length / 2).floor();
    return total > 0 && hit / total >= 0.7;
  }

  static String _str(Object? v, {required String fallback, int maxLen = 0}) {
    if (v is String && v.trim().isNotEmpty) {
      final s = v.trim();
      return maxLen > 0 ? TextUtils.truncate(s, maxLen) : s;
    }
    return fallback;
  }

  static List<String> _stringList(Object? v, {int max = 5, int maxLen = 60}) {
    if (v is! List) return const [];
    return v
        .whereType<String>()
        .map((e) => TextUtils.truncate(e.trim(), maxLen))
        .where((e) => e.isNotEmpty)
        .take(max)
        .toList();
  }

  static double _clamp01(Object? v) {
    final d = (v as num?)?.toDouble() ?? 0;
    return d.clamp(0.0, 1.0);
  }

  static double _clampSigned(Object? v) {
    final d = (v as num?)?.toDouble() ?? 0;
    return d.clamp(-1.0, 1.0);
  }
}

/// 一次请求用的上下文：最近对话 + 语义召回片段
class _Ctx {
  final List<ChatMessage> history;
  final List<ChatMessage> recalled;
  const _Ctx({required this.history, required this.recalled});
}
