import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../../core/utils/logger.dart';
import '../../data/models/models.dart';
import '../../data/repositories/message_repository.dart';
import '../analysis/analysis_service.dart';
import '../floating/floating_capture.dart';
import '../ocr/ocr_service.dart';
import 'chat_screen_parser.dart';

/// 一次「看屏」的结果，给页面和悬浮窗共用。
class SnapResult {
  /// 这屏是否真的认成了聊天页并出了结论
  final bool ok;

  /// 短句，直接写进悬浮窗状态行（一行放得下）
  final String statusLine;

  /// 长文本，写进面板正文（可以换行、可复制）
  final String detail;

  final int totalCount;
  final int newCount;
  final DateTime at;

  const SnapResult({
    required this.ok,
    required this.statusLine,
    required this.detail,
    this.totalCount = 0,
    this.newCount = 0,
    required this.at,
  });
}

/// 「看屏刷新」的编排层（v0.13.0）。
///
/// 和 monitor_service 的区别：那个是**有状态的连续监测**（起 / 停 / 暂停 / 取消），
/// 这个是**无状态的单次拉取**——点一次刷新，抓一帧，出一次结论，结束。
/// 没有"当前是否在监测"这种状态，所以不会有"忘了停"、"卡在某一步"的问题。
///
/// 关键设计：不绑定页面生命周期。绑定在 main.dart 一次，
/// 因为用户点完刷新就切到微信去了，那一刻页面已经不在前台，但 Dart 侧还要能
/// 收到 shot 事件、跑 OCR、算建议、把结果推回悬浮窗。
class SnapService {
  SnapService({
    FloatingCapture? floating,
    OcrService? ocr,
    MessageRepository? messages,
    AnalysisService? analysis,
  })  : _floating = floating ?? FloatingCapture(),
        _ocr = ocr ?? OcrService(),
        _messages = messages ?? MessageRepository(),
        _analysis = analysis ?? AnalysisService();

  static final SnapService instance = SnapService();

  static const _uuid = Uuid();

  final FloatingCapture _floating;
  final OcrService _ocr;
  final MessageRepository _messages;
  final AnalysisService _analysis;
  final ChatScreenParser _parser = ChatScreenParser();

  StreamSubscription<CapturedShot>? _sub;

  /// 当前在聊的那个联系人。由详情页/监测页在点「看屏幕」前设置。
  String? _contactId;
  String? _contactName;

  /// 正在处理一帧（防止连点刷新重叠）
  bool _busy = false;

  /// 最近一次结果，页面 watch 它
  final ValueNotifier<SnapResult?> lastResult = ValueNotifier<SnapResult?>(null);

  /// 是否正在处理，页面据此显示 loading
  final ValueNotifier<bool> busy = ValueNotifier<bool>(false);

  String? get activeContactId => _contactId;
  String? get activeContactName => _contactName;
  bool get isBusy => _busy;

  /// 绑定要分析的联系人。每进一次详情页调一次。
  void bindContact({required String contactId, required String contactName}) {
    _contactId = contactId;
    _contactName = contactName;
    // 换人就把上一个人的结果清掉，避免张冠李戴
    if (lastResult.value != null) lastResult.value = null;
  }

  /// 全局订阅开始（main.dart 调一次）。重复调用安全。
  void start() {
    if (_sub != null) return;
    _sub = _floating.shots().listen(
      _onShot,
      onError: (Object e) => AppLog.e('Snap', 'shot stream error: $e'),
    );
    AppLog.i('Snap', 'listening for shots');
  }

  void stop() {
    _sub?.cancel();
    _sub = null;
  }

  /// 把悬浮窗叫出来（用户在 App 里点「看屏幕」时调）
  Future<void> showPanel() async {
    try {
      await _floating.showPanel();
    } on PlatformException catch (e) {
      AppLog.e('Snap', 'showPanel: ${e.message}');
    }
  }

  /// 主动抓一次整屏（面板按钮和 App 内按钮都走这里）
  Future<String> refresh() async {
    if (_busy) return 'busy';
    _busy = true;
    busy.value = true;
    // 兜底：万一 shot 事件丢了（服务被回收、图片没落盘），别让按钮永久灰住
    unawaited(Future<void>.delayed(const Duration(seconds: 12), () {
      if (_busy) {
        _busy = false;
        busy.value = false;
        AppLog.i('Snap', 'busy flag released by watchdog');
      }
    }));
    try {
      return await _floating.captureOnce();
    } on PlatformException catch (e) {
      _busy = false;
      busy.value = false;
      AppLog.e('Snap', 'captureOnce: ${e.code} ${e.message}');
      if (e.code == 'no_permission') {
        await _floating.requestOverlayPermission();
        return 'no_permission';
      }
      return 'failed';
    } catch (e) {
      _busy = false;
      busy.value = false;
      AppLog.e('Snap', 'captureOnce failed: $e');
      return 'failed';
    }
  }

  // ------------------------------------------------------------ 收到一帧

  Future<void> _onShot(CapturedShot shot) async {
    final contactId = _contactId;
    final contactName = _contactName;

    if (contactId == null || contactName == null) {
      // 没有绑定联系人 = 用户还没选这个人。不能瞎猜是谁的聊天。
      await _publish(SnapResult(
        ok: false,
        statusLine: '还没选人 · 回 App 选一个联系人',
        detail: '先在 App 里点开一个联系人的详情页，点「看屏幕」，再切到微信刷新。\n'
            '这样我才知道这屏消息该记到谁名下。',
        at: DateTime.now(),
      ));
      return;
    }

    try {
      final ocr = await _ocr.recognizeFile(shot.path);
      if (ocr.mock) {
        await _publish(SnapResult(
          ok: false,
          statusLine: 'OCR 未就绪',
          detail: '当前装的是打桩版 OCR，认不出真实文字。需要用正式打包的 APK。',
          at: DateTime.now(),
        ));
        return;
      }

      final parsed = _parser.parse(
        ocr.lines,
        ocr.imageWidth > 0 ? ocr.imageWidth : shot.width,
        ocr.imageHeight > 0 ? ocr.imageHeight : shot.height,
      );

      if (!parsed.looksLikeChat) {
        await _publish(SnapResult(
          ok: false,
          statusLine: '这屏不像聊天页',
          detail: '${parsed.reason ?? "没认出聊天内容。"}\n\n'
              '（这屏认出 ${parsed.rawLineCount} 行文字，其中 ${parsed.keptLineCount} 行落在聊天区）',
          at: DateTime.now(),
        ));
        return;
      }

      // 角色判定的原始依据必须落日志：用户报"我发的被当成对方发的"时，
      // 没有这张坐标表就只能靠猜。导诊断包能看到每条气泡的左右边界和判定依据。
      AppLog.i(
        'Snap',
        'parse ok=${parsed.looksLikeChat} count=${parsed.count} '
        'uncertain=${parsed.uncertainCount} '
        'region=${parsed.contentTop.round()}-${parsed.contentBottom.round()} '
        'lines=${parsed.rawLineCount}/${parsed.keptLineCount}',
      );
      if (parsed.roleDebug.isNotEmpty) {
        AppLog.i('Snap', 'roles ${parsed.roleDebug}');
      }

      // ---- 落库：先按库内最近 200 条去重 ----
      final clusterId = 'snap-${_uuid.v4()}';
      final now = DateTime.now().millisecondsSinceEpoch;
      final incoming = <ChatMessage>[];
      for (var i = 0; i < parsed.messages.length; i++) {
        final m = parsed.messages[i];
        incoming.add(MessageRepository.build(
          contactId: contactId,
          role: m.role,
          content: m.content,
          source: MessageSource.ocr,
          // 同一屏里从上到下按秒递增，保证顺序稳定
          ts: now + i * 1000,
          ocrConf: m.confidence,
          clusterId: clusterId,
        ));
      }
      final fresh = await _messages.filterDuplicated(contactId, incoming);
      if (fresh.isNotEmpty) {
        await _messages.insertMany(fresh);
      }

      // ---- 分析：拿这一屏里最后一条对方消息作为 target ----
      ChatMessage? target;
      for (final m in parsed.messages.reversed) {
        if (m.role == MessageRole.other) {
          target = incoming.firstWhere(
            (x) => x.content == m.content && x.role == MessageRole.other,
            orElse: () => incoming.last,
          );
          break;
        }
      }
      target ??= incoming.last;

      final outcome = await _analysis.analyzeAndSuggest(
        contactId: contactId,
        contactName: contactName,
        target: target,
      );

      final detail = _composeDetail(
        contactName: contactName,
        parsed: parsed,
        newCount: fresh.length,
        outcome: outcome,
      );

      await _publish(SnapResult(
        ok: true,
        statusLine: '已抓 ${parsed.count} 条 · '
            '${_hhmm(DateTime.now())}'
            '${fresh.isEmpty ? "（无新增）" : "（新增 ${fresh.length}）"}',
        detail: detail,
        totalCount: parsed.count,
        newCount: fresh.length,
        at: DateTime.now(),
      ));
    } catch (e, st) {
      AppLog.e('Snap', 'onShot failed: $e\n$st');
      await _publish(SnapResult(
        ok: false,
        statusLine: '这一屏没处理成功',
        detail: '出错了：$e\n\n可以直接再点一次「刷新」。',
        at: DateTime.now(),
      ));
    } finally {
      _busy = false;
      busy.value = false;
    }
  }

  String _composeDetail({
    required String contactName,
    required ChatScreenParse parsed,
    required int newCount,
    required AnalysisOutcome outcome,
  }) {
    final b = StringBuffer();

    // 先摆证据：我到底看到了什么，用户可以立刻判断认得对不对
    b.writeln('这一屏看到 ${parsed.count} 条'
        '${newCount > 0 ? "，新记下 $newCount 条" : "，都记过了"}：');
    final preview = parsed.messages.take(4).map((m) {
      final who = m.role == MessageRole.me ? '你' : contactName;
      return '· $who：${m.content.length > 18 ? '${m.content.substring(0, 18)}…' : m.content}';
    });
    b.writeln(preview.join('\n'));
    if (parsed.count > 4) {
      b.writeln('· ……后略 ${parsed.count - 4} 条');
    }
    if (parsed.uncertainCount > 0) {
      b.writeln('（有 ${parsed.uncertainCount} 条"是你发的还是 TA 发的"没把握，'
          '可能判反了。回 App 长按那条可以改角色。）');
    }
    b.writeln();

    // 再给结论
    final a = outcome.analysis;
    b.writeln('【对方的意思】${a.intent}');
    if (a.emotion.isNotEmpty) {
      b.writeln('【情绪】${a.emotion}');
    }
    if (a.expects.isNotEmpty) {
      b.writeln('【在等你】${a.expects}');
    }
    b.writeln();

    if (outcome.suggestions.isNotEmpty) {
      b.writeln('【可以这样回】');
      for (final s in outcome.suggestions.take(2)) {
        b.writeln('· ${s.content}');
        if (s.rationale.isNotEmpty) {
          b.writeln('    ${s.rationale}');
        }
      }
    } else {
      b.writeln('【可以这样回】这屏还看不出他想干嘛，先别急着发长句。');
    }

    if (outcome.fallback) {
      b.writeln();
      b.writeln('（模型没接通，这条是本地规则给的，仅供参考）');
    }
    return b.toString().trimRight();
  }

  String _hhmm(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  Future<void> _publish(SnapResult r) async {
    lastResult.value = r;
    try {
      await _floating.setShotStatus(r.statusLine);
      await _floating.updatePanel(title: '非谈不可 · 看屏', text: r.detail);
    } catch (e) {
      AppLog.e('Snap', 'publish failed: $e');
    }
  }
}
