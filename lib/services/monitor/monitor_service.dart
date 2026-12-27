import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../../core/utils/logger.dart';
import '../../core/utils/text_utils.dart';
import '../../data/models/models.dart';
import '../../data/repositories/message_repository.dart';
import '../analysis/analysis_service.dart';
import '../floating/floating_capture.dart';
import '../llm/llm_config.dart';
import '../ocr/ocr_service.dart';
import '../ocr/screenshot_pipeline.dart';
import '../../data/repositories/settings_repository.dart';

/// 实时监测里的一条消息
class MonitoredMessage {
  final String id;
  final MessageRole role;
  final String content;
  final double confidence;
  final int ts;

  const MonitoredMessage({
    required this.id,
    required this.role,
    required this.content,
    required this.confidence,
    required this.ts,
  });

  bool get isOther => role == MessageRole.other;
}

/// 一次监测更新：这一帧新认出来的消息 + 统计 +（可选）分析结果
class MonitorUpdate {
  final List<MonitoredMessage> added;
  final int frames;
  final int total;

  /// 最新一条对方消息的意图摘要（供 App 内卡片 / 悬浮气泡）
  final String? intentText;

  /// 一条建议回复
  final String? suggestionText;

  /// 非空表示这一轮出错（识别失败 / 未配置模型等），UI 上提示但不中断监测
  final String? error;

  const MonitorUpdate({
    this.added = const [],
    this.frames = 0,
    this.total = 0,
    this.intentText,
    this.suggestionText,
    this.error,
  });
}

/// 实时监测（准实时）+ 滚动拼接长截屏的核心编排。
///
/// 流程：
/// ```
/// 原生按间隔抓「用户框选的那块区域」→ JPEG 字节
///   → 落一个临时文件（ML Kit 只吃文件）
///   → ScreenshotPipeline（切块/去重/聚气泡/左右角色判定）
///   → 与上一次累积结果做尾部重叠对齐，只取真正新增的部分
///   → 写入 SQLite（同一 clusterId，整批可撤销）
///   → 对最新一条"对方"消息做意图分析 → 悬浮气泡 + App 内卡片
///   → 临时文件立即删除，帧不保留
/// ```
///
/// 滚动拼接长截屏就是这么实现的：用户自己往上/往下滑，App 把每帧新出现的
/// 消息接上去，最终得到一整段连续的对话 —— 不需要（也不允许）代替用户滚动界面。
class MonitorService {
  MonitorService({
    required this.contactId,
    required this.contactName,
    FloatingCapture? capture,
    OcrService? ocr,
    ScreenshotPipeline? pipeline,
    MessageRepository? messages,
    AnalysisService? analysis,
    SettingsRepository? settings,
  })  : _capture = capture ?? FloatingCapture(),
        _pipeline = pipeline ?? ScreenshotPipeline(ocr: ocr ?? OcrService()),
        _messages = messages ?? MessageRepository(),
        _analysis = analysis ?? AnalysisService(),
        _settings = settings ?? SettingsRepository();

  static const _uuid = Uuid();

  final String contactId;
  final String contactName;

  final FloatingCapture _capture;
  final ScreenshotPipeline _pipeline;
  final MessageRepository _messages;
  final AnalysisService _analysis;
  final SettingsRepository _settings;

  final _updates = StreamController<MonitorUpdate>.broadcast();
  Stream<MonitorUpdate> get updates => _updates.stream;

  final List<MonitoredMessage> _all = [];
  List<MonitoredMessage> get messages => List.unmodifiable(_all);

  /// 本次监测产生的消息共享这个 clusterId，方便整批撤销
  String? _clusterId;
  String? get clusterId => _clusterId;

  StreamSubscription<MonitorFrame>? _sub;
  bool _busy = false;
  bool _running = false;
  bool get isRunning => _running;

  int _frames = 0;
  int _lastAnalyzeMs = 0;

  /// 连续"识别到 0 条新消息"的帧数。
  /// 这是用户最常问的现象——小窗显示「监测中」，但一条也没进来——
  /// 唯一能区分原因的信号：是没抓到帧、抓到了但 OCR 没认出来、还是认出来了全是重复。
  int _emptyStreak = 0;

  /// 开始监测（[region] 由用户框选得到）
  Future<String> start({
    required CaptureRegion region,
    int intervalMs = 2500,
  }) async {
    _clusterId ??= _uuid.v4();
    await _sub?.cancel();
    _sub = _capture.frames().listen(
      _onFrame,
      onError: (Object e) => _emit(MonitorUpdate(
        frames: _frames,
        total: _all.length,
        error: '帧流中断：$e',
      )),
    );
    AppLog.i('Monitor',
        'start region=${region.width.toInt()}x${region.height.toInt()} interval=${intervalMs}ms');
    final status =
        await _capture.startMonitor(region: region, intervalMs: intervalMs);
    if (status == 'failed') {
      await _sub?.cancel();
      _sub = null;
      AppLog.e('Monitor', 'start failed: 授权或悬浮窗权限不足');
      throw StateError('启动监测失败：请确认已授权屏幕录制、且悬浮窗权限已开启');
    }
    _running = status == 'started';
    AppLog.i('Monitor', 'start status=$status');
    return status;
  }

  /// 待命（预备）：只挂上帧监听，**不触发抓帧**。
  ///
  /// 为什么要这一步：用户点了"启动"之后要切回聊天软件，真正开始抓是在悬浮窗里点「开始」。
  /// 抓帧由原生侧发起，但帧要靠 Dart 侧订阅才有人处理（OCR / 落库 / 分析），
  /// 所以必须在"开始"之前就把监听挂好，否则那一轮帧会被丢掉。
  Future<void> arm() async {
    _clusterId ??= _uuid.v4();
    if (_sub != null) return;
    _sub = _capture.frames().listen(
      _onFrame,
      onError: (Object e) => _emit(MonitorUpdate(
        frames: _frames,
        total: _all.length,
        error: '帧流中断：$e',
      )),
    );
  }

  /// 取消本轮：停抓帧 + 撤销本轮已写入的消息（授权不动）
  Future<void> cancelSession() async {
    await stop();
    await undoSession();
    _frames = 0;
  }

  /// 停止监测，并撤掉悬浮气泡（已识别的消息保留在库里）
  Future<void> stop() async {
    _running = false;
    await _sub?.cancel();
    _sub = null;
    await _capture.stopMonitor();
    await _capture.hideBubble();
    AppLog.i('Monitor', 'stop frames=$_frames total=${_all.length}');
  }

  /// 撤销本次监测写入的全部消息
  Future<void> undoSession() async {
    final id = _clusterId;
    if (id == null) return;
    await _messages.deleteByCluster(id);
    _all.clear();
    _clusterId = null;
  }

  Future<void> dispose() async {
    await stop();
    await _updates.close();
  }

  // ------------------------------------------------------------ 单帧处理

  Future<void> _onFrame(MonitorFrame frame) async {
    // 上一帧还没 OCR 完就丢掉这一帧：宁可慢一点，也不要堆积任务把手机烫起来
    if (_busy) return;
    _busy = true;
    File? tmp;
    try {
      final dir = await getTemporaryDirectory();
      tmp = File(p.join(dir.path, 'monitor_${frame.ts}.jpg'));
      await tmp.writeAsBytes(frame.bytes, flush: false);

      final report = await _pipeline.parseFile(tmp.path);
      _frames++;

      final fresh = report.messages;
      if (fresh.isEmpty) {
        _onEmptyFrame('OCR 没认出文字');
        _emit(MonitorUpdate(frames: _frames, total: _all.length));
        return;
      }

      final overlap = _overlapWithTail(fresh);
      var newOnes = overlap > 0 ? fresh.sublist(overlap) : _filterUnseen(fresh);
      if (newOnes.isEmpty) {
        _onEmptyFrame('识别到 ${fresh.length} 条但全是重复（overlap=$overlap）');
        _emit(MonitorUpdate(frames: _frames, total: _all.length));
        return;
      }
      _emptyStreak = 0;

      final added = <MonitoredMessage>[];
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final m in newOnes) {
        final id = _uuid.v4();
        await _messages.insertOne(ChatMessage(
          id: id,
          contactId: contactId,
          role: m.role,
          content: m.content,
          ts: now,
          source: MessageSource.ocr,
          ocrConf: m.confidence,
          clusterId: _clusterId,
        ));
        final mm = MonitoredMessage(
          id: id,
          role: m.role,
          content: m.content,
          confidence: m.confidence,
          ts: now,
        );
        _all.add(mm);
        added.add(mm);
      }
      _emit(MonitorUpdate(
        added: added,
        frames: _frames,
        total: _all.length,
      ));
      AppLog.i('Monitor',
          'frame#$_frames +${added.length} 条（识别 ${fresh.length}，overlap=$overlap）total=${_all.length}');
      unawaited(_maybeAnalyze(added));
    } catch (e) {
      AppLog.e('Monitor', 'frame#${_frames + 1} 识别失败', e);
      _emit(MonitorUpdate(
        frames: _frames,
        total: _all.length,
        error: '识别失败：$e',
      ));
    } finally {
      _busy = false;
      // 帧不保留：临时文件立刻删，避免相册/缓存里留下聊天截图
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  /// 空帧的记账：只在每 10 帧说一次，避免把日志刷成噪音，
  /// 但必须留下"为什么没有新消息"的分支原因。
  void _onEmptyFrame(String reason) {
    _emptyStreak++;
    if (_emptyStreak % 10 == 1) {
      AppLog.i('Monitor',
          'frame#$_frames 无新增（$reason，连续 $_emptyStreak 帧）total=${_all.length}');
    }
  }

  /// 本帧开头与"已累积的尾部"能对上的条数（滚动拼接的对齐点）
  int _overlapWithTail(List<ParsedMessage> fresh) {
    if (_all.isEmpty) return 0;
    final maxK = fresh.length < _all.length ? fresh.length : _all.length;
    final limit = maxK > 12 ? 12 : maxK;
    for (var k = limit; k >= 1; k--) {
      var ok = true;
      for (var i = 0; i < k; i++) {
        final a = _all[_all.length - k + i];
        final b = fresh[i];
        if (a.role != b.role) {
          ok = false;
          break;
        }
        if (TextUtils.similarity(a.content, b.content) < 0.72) {
          ok = false;
          break;
        }
      }
      if (ok) return k;
    }
    return 0;
  }

  /// 完全没有重叠时（滚太快 / 往上翻历史）的兜底：
  /// 只收"最近没出现过"的内容，避免把历史消息重复插到末尾。
  List<ParsedMessage> _filterUnseen(List<ParsedMessage> fresh) {
    final start = _all.length > 60 ? _all.length - 60 : 0;
    final seen = <String>{
      for (var i = start; i < _all.length; i++)
        TextUtils.normalize(_all[i].content),
    };
    return fresh
        .where((m) => !seen.contains(TextUtils.normalize(m.content)))
        .toList();
  }

  // ------------------------------------------------------------ 分析 + 悬浮反馈

  Future<void> _maybeAnalyze(List<MonitoredMessage> added) async {
    final latestOther = added.lastWhere(
      (m) => m.isOther,
      orElse: () => const MonitoredMessage(
        id: '',
        role: MessageRole.me,
        content: '',
        confidence: 1,
        ts: 0,
      ),
    );
    if (latestOther.id.isEmpty) return;

    // 同一屏里连着来好几条时，别把接口打爆（10 秒最多一次）
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastAnalyzeMs < 10000) return;

    // 没配模型就只做识别，不在悬浮窗上撒谎
    try {
      final cfg = await LlmConfig.load(_settings);
      if (cfg.baseUrl.trim().isEmpty || cfg.chatModel.trim().isEmpty) return;
    } catch (_) {
      return;
    }
    _lastAnalyzeMs = now;

    try {
      final target = ChatMessage(
        id: latestOther.id,
        contactId: contactId,
        role: latestOther.role,
        content: latestOther.content,
        ts: latestOther.ts,
        source: MessageSource.ocr,
        ocrConf: latestOther.confidence,
        clusterId: _clusterId,
      );
      // v0.4.0：一次调用同时拿意图 / 情绪 / 三条建议（省钱一半）
      final outcome = await _analysis.analyzeAndSuggest(
        contactId: contactId,
        contactName: contactName,
        target: target,
      );
      final record = outcome.analysis;
      String? suggestion;
      for (final s in outcome.suggestions) {
        if (s.style == ReplyStyle.hold && s.content.trim().isNotEmpty) {
          suggestion = s.content;
          break;
        }
      }
      if (suggestion == null) {
        for (final s in outcome.suggestions) {
          if (s.content.trim().isNotEmpty) {
            suggestion = s.content;
            break;
          }
        }
      }

      final intentText = [
        latestOther.content.length > 60
            ? '${latestOther.content.substring(0, 60)}…'
            : latestOther.content,
        '意图：${record.intent}${record.expects.isEmpty ? '' : '（${record.expects}）'}',
        '情绪：${record.emotion}·${record.valence.toStringAsFixed(2)}',
        if (outcome.fallback) '（离线兜底：未拿到模型结果）',
        if (record.confidence < 0.4) '（依据不足，仅供参考）',
      ].join('\n');

      final bubbleText = [
        intentText,
        if (suggestion != null) '建议：$suggestion',
      ].join('\n');

      await _capture.showBubble(title: '对方刚才说', text: bubbleText);

      _emit(MonitorUpdate(
        frames: _frames,
        total: _all.length,
        intentText: intentText,
        suggestionText: suggestion,
      ));
    } catch (e) {
      _emit(MonitorUpdate(
        frames: _frames,
        total: _all.length,
        error: '分析失败（不影响识别）：$e',
      ));
    }
  }

  void _emit(MonitorUpdate u) {
    if (!_updates.isClosed) _updates.add(u);
  }
}
