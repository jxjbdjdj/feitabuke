import 'dart:math' as math;

import '../../core/constants.dart';
import '../../core/utils/text_utils.dart';
import '../ocr/ocr_service.dart';
import '../ocr/screenshot_pipeline.dart' show ParsedMessage;

/// 一屏解析的结果。
///
/// 和 `PipelineReport` 的区别：那个处理的是"用户给的长截图"，默认整张都是聊天；
/// 这个处理的是"用户手机当前整屏"，里面混着状态栏、标题栏、输入框、键盘，
/// 所以必须自己判断哪一块才是聊天内容，并且要能说出"这屏不像聊天页"。
class ChatScreenParse {
  const ChatScreenParse({
    required this.messages,
    required this.looksLikeChat,
    required this.rawLineCount,
    required this.keptLineCount,
    required this.contentTop,
    required this.contentBottom,
    required this.scene,
    this.reason,
    this.uncertainCount = 0,
    this.roleDebug = '',
  });

  final List<ParsedMessage> messages;

  /// 这屏是不是聊天页。false 时 [messages] 为空，[reason] 说明原因。
  final bool looksLikeChat;

  final int rawLineCount;
  final int keptLineCount;

  /// 判定出的聊天内容区（像素，基于 OCR 输入图）
  final double contentTop;
  final double contentBottom;

  /// 判定出的场景特征：`chat` 有来有回 / `oneSided` 只有一侧 / `unknown`
  final String scene;

  final String? reason;

  /// 有几条"左右没把握"（跨满屏或这一屏只有一条，锚点起不了作用）。
  /// >0 时 UI 要提醒用户核对，不能假装全判对了。
  final int uncertainCount;

  /// 调试串：每条气泡的左/右边界与判定依据，写进日志供导出分析
  final String roleDebug;

  int get count => messages.length;
}

/// 整屏 → 聊天消息。
///
/// 设计原则：**宁可说"没认出聊天页"，也不要硬凑一堆假消息**。
/// 用户去掉框选是为了省事，不是为了看胡说八道。
class ChatScreenParser {
  /// [lines] 是整屏 OCR 的结果，[width]/[height] 是 OCR 输入图的像素尺寸。
  ChatScreenParse parse(List<OcrLine> lines, int width, int height) {
    if (lines.isEmpty) {
      return ChatScreenParse(
        messages: const [],
        looksLikeChat: false,
        rawLineCount: 0,
        keptLineCount: 0,
        contentTop: 0,
        contentBottom: height.toDouble(),
        scene: 'unknown',
        reason: '整屏一个字都没认出来。可能屏太暗、字体太小，或者不是文字界面。',
      );
    }

    // ---- 1. 行清洗：去空行、去系统 UI 噪声 ----
    final cleaned = <OcrLine>[];
    for (final l in lines) {
      final t = TextUtils.cleanLine(l.text);
      if (t.isEmpty) continue;
      if (TextUtils.isChromeNoise(t)) continue;
      if (_isOperationHint(t)) continue;
      cleaned.add(OcrLine(
        text: t,
        confidence: l.confidence,
        left: l.left,
        top: l.top,
        right: l.right,
        bottom: l.bottom,
      ));
    }
    if (cleaned.isEmpty) {
      return ChatScreenParse(
        messages: const [],
        looksLikeChat: false,
        rawLineCount: lines.length,
        keptLineCount: 0,
        contentTop: 0,
        contentBottom: height.toDouble(),
        scene: 'unknown',
        reason: '只认出了状态栏之类的界面文字，没有聊天内容。',
      );
    }
    cleaned.sort((a, b) => a.top.compareTo(b.top));

    // ---- 2. 找聊天内容区：顶部标题栏以下、底部输入栏以上 ----
    final region = _detectContentRegion(cleaned, width, height);

    // ---- 3. 先排掉"列表布局"：左边一列名字、右边一列时间 ----
    // 微信首页 / 通讯录 / 公众号列表都是这个结构。它们的右侧时间会被左右判定
    // 错当成"我方消息"，从而让"左右都有"这条强判据失效。所以先单独识别出来。
    // 依据：聊天页的气泡永远纵向排列，同一水平线上不可能同时出现相距很远的左右两段文字。
    if (_looksLikeListLayout(cleaned, width)) {
      return ChatScreenParse(
        messages: const [],
        looksLikeChat: false,
        rawLineCount: lines.length,
        keptLineCount: 0,
        contentTop: region.top,
        contentBottom: region.bottom,
        scene: 'list',
        reason: '这屏是列表布局（左边一列标题、右边一列时间），不是聊天窗口。'
            '先点进和这个人的聊天，再刷新。',
      );
    }

    // ---- 4. 只保留内容区内的行 ----
    final inRegion = cleaned
        .where((l) =>
            l.centerY >= region.top && l.centerY <= region.bottom)
        .toList();

    if (inRegion.isEmpty) {
      return ChatScreenParse(
        messages: const [],
        looksLikeChat: false,
        rawLineCount: lines.length,
        keptLineCount: 0,
        contentTop: region.top,
        contentBottom: region.bottom,
        scene: 'unknown',
        reason: '这屏中间没有可读的文字，可能停在了没有消息的页面。',
      );
    }

    // ---- 5. 去掉居中提示（时间条 / "对方正在输入"）----
    final kept = <OcrLine>[];
    for (final l in inRegion) {
      if (_isCenteredSystemNote(l, width)) continue;
      kept.add(l);
    }
    if (kept.isEmpty) {
      return ChatScreenParse(
        messages: const [],
        looksLikeChat: false,
        rawLineCount: lines.length,
        keptLineCount: 0,
        contentTop: region.top,
        contentBottom: region.bottom,
        scene: 'unknown',
        reason: '中间区域只有时间或提示文字，没有可识别的聊天消息。',
      );
    }

    // ---- 6. 聚合气泡 + 判定角色 ----
    final bubbles = _groupIntoBubbles(kept, width);
    final uncertainCount = _assignRoles(bubbles, width);
    final roleDebug = bubbles
        .map((b) => '${b.roleBasis}:${b.left.round()}-${b.right.round()}'
            ':${b.role == MessageRole.me ? "我" : "他"}'
            ':${b.text.length > 8 ? b.text.substring(0, 8) : b.text}')
        .join(' | ');

    final hasOther = bubbles.any((b) => b.role == MessageRole.other);
    final hasMe = bubbles.any((b) => b.role == MessageRole.me);

    // ---- 7. 像不像聊天页 ----
    // 判据一（强）：左右都有气泡。联系人列表、朋友圈、公众号列表都不会左右分栏。
    // 判据二（弱，必须叠加）：只有一侧时，额外要求底部有输入栏特征。
    //   因为"全屏都是对方连发"在单聊里是常见的，但"全屏只有左对齐文字"也正好是
    //   微信首页联系人列表的样子——两个场景长得一样，只能靠输入栏区分。
    final asymCount =
        bubbles.where((b) => _isClearlyAsymmetric(b, width)).length;

    String scene;
    if (hasOther && hasMe) {
      scene = 'chat';
    } else if (region.hasInputBar && bubbles.length >= 2 && asymCount >= 2) {
      scene = 'oneSided';
    } else {
      final hint = region.hasInputBar
          ? '文字排布不像聊天气泡'
          : '没看到底部输入栏（聊天页一定有），而且左右没有分栏';
      return ChatScreenParse(
        messages: const [],
        looksLikeChat: false,
        rawLineCount: lines.length,
        keptLineCount: kept.length,
        contentTop: region.top,
        contentBottom: region.bottom,
        scene: 'unknown',
        reason: '这屏不像聊天页：$hint。'
            '先回到和这个人的聊天窗口，再点一次刷新。',
      );
    }

    final messages = bubbles
        .map((b) => ParsedMessage(
              role: b.role,
              content: b.text,
              confidence: b.confidence,
              timeLabel: null,
              topY: b.top,
            ))
        .toList()
      ..sort((a, b) => a.topY.compareTo(b.topY));

    return ChatScreenParse(
      messages: messages,
      looksLikeChat: true,
      rawLineCount: lines.length,
      keptLineCount: kept.length,
      contentTop: region.top,
      contentBottom: region.bottom,
      scene: scene,
      uncertainCount: uncertainCount,
      roleDebug: roleDebug,
    );
  }

  // ---------------------------------------------------------------- 区域检测

  _Region _detectContentRegion(List<OcrLine> lines, int width, int height) {
    // 顶部：状态栏 + 标题栏。标题栏文字通常居中或带返回箭头，左右边距接近对称；
    // 聊天气泡一定是一侧贴边。取"前 6 行里第一条明显不对称的"作为聊天起点，
    // 前一条就是标题栏。
    var top = height * 0.06;
    final headWindow = lines.take(6).toList();
    for (var i = 0; i < headWindow.length; i++) {
      final l = headWindow[i];
      if (_asymRatio(l, width) > 0.10) {
        // 上一条的底部当边界（没有上一条就用这条的顶部）
        top = i == 0
            ? math.max(height * 0.06, l.top - 8)
            : math.min(l.top, headWindow[i - 1].bottom + 4);
        break;
      }
    }
    if (top < height * 0.05) top = height * 0.05;

    // 底部：输入栏。特征是"按住 说话""发送"这类词，位置在屏幕下半部分。
    // 键盘弹起时输入栏会更靠上，所以不限定在 80% 以下，只要在下半屏且命中特征就收边界。
    var bottom = height * 0.90;
    var hasInputBar = false;
    // 输入栏上方可能还有已输入但没发的草稿（会向上长好几行）。
    // 原来只退到 "发送" 按钮顶部上方 4px，行数一多草稿就留在内容区里被当成消息。
    //
    // 余量取 3 个行高是刻意的取舍：OCR 拿不到输入框那块浅色矩形，只能靠文字坐标猜边界。
    // 宁可把紧贴输入栏的最后一条真消息一起裁掉（用户看得出"少了一句"，补发一次刷新即可），
    // 也不能让草稿混进消息里——草稿会被当成对方说的话去做分析，那是直接污染判断。
    final heights = <double>[
      for (final l in lines)
        if (l.height > 0) l.height,
    ]..sort();
    final medianH = heights.isEmpty ? 40.0 : heights[heights.length ~/ 2];
    for (final l in lines) {
      if (l.centerY <= height * 0.55) continue;
      if (_looksLikeInputBar(l.text)) {
        hasInputBar = true;
        bottom = math.min(bottom, l.top - medianH * 3.0);
      }
    }
    if (bottom > height * 0.96) bottom = height * 0.96;
    if (bottom <= top) {
      top = height * 0.06;
      bottom = height * 0.92;
    }
    return _Region(top, bottom, hasInputBar: hasInputBar);
  }

  /// 列表布局判定：同一水平线上是否成对出现"左段 + 远处右段"。
  /// 微信首页每行都是 `名字 ……         时间`，就是这种成对结构；
  /// 聊天页的气泡纵向排列，不会在同一 y 上左右各有一段并且隔得很远。
  /// 命中 2 对以上即认定是列表页（1 对可能是巧合，比如两条短消息碰巧对齐）。
  bool _looksLikeListLayout(List<OcrLine> lines, int width) {
    var pairs = 0;
    for (var i = 0; i < lines.length; i++) {
      for (var j = i + 1; j < lines.length; j++) {
        final a = lines[i];
        final b = lines[j];
        final dy = (a.centerY - b.centerY).abs();
        if (dy > math.max(a.height, b.height) * 0.6) continue;
        final left = a.left <= b.left ? a : b;
        final right = a.left <= b.left ? b : a;
        if (right.left - left.right > width * 0.35) pairs++;
      }
    }
    return pairs >= 2;
  }

  /// 一行有多"贴边"：0 = 完全居中对称，1 = 完全贴一侧
  double _asymRatio(OcrLine l, int width) {
    final leftM = l.left;
    final rightM = width - l.right;
    final gap = (leftM - rightM).abs();
    return (gap / width).clamp(0.0, 1.0);
  }

  bool _isClearlyAsymmetric(_Bubble b, int width) {
    final leftM = b.left;
    final rightM = width - b.right;
    return ((leftM - rightM).abs() / width).clamp(0.0, 1.0) > 0.10;
  }

  /// 输入法/按住说话的操作浮层提示。
  ///
  /// 真机反馈里 "可按住转文字" 被当成了一条聊天消息。它既不在屏幕底部（长按时提示浮在
  /// 屏幕中间），文字也不像界面元件，所以前面两道过滤都没拦住。
  /// 这类文字的共同点是**本身就是一条操作说明**，出现在任何位置都不是聊天内容。
  bool _isOperationHint(String text) {
    final t = TextUtils.normalize(text);
    if (t.length > 16) return false;
    const hints = [
      '可按住转文字', '按住转文字', '转文字',
      '松开结束', '松手发送', '松手 发送',
      '上滑取消', '手指上滑', '滑到这里取消',
      '正在录音', '正在讲话', '录音中',
      '移开手指取消', '松开发送',
    ];
    return hints.any((k) => t.contains(TextUtils.normalize(k)));
  }

  bool _looksLikeInputBar(String text) {
    final t = TextUtils.normalize(text);
    if (t.length > 12) return false;
    const keys = [
      '按住说话', '按住 说话', '发送', '表情', '语音', '相册', '拍摄',
      '视频通话', '转账', '位置', '红包', '文件', '收藏',
    ];
    return keys.any((k) => t.contains(k));
  }

  /// 居中的时间条 / 系统提示："14:32" "昨天 21:05" "对方正在输入…" "以下为新消息"
  bool _isCenteredSystemNote(OcrLine l, int width) {
    final centered = (l.centerX - width / 2).abs() < width * 0.12;
    if (!centered) return false;
    final t = TextUtils.normalize(l.text);
    if (RegExp(r'^\d{1,2}:\d{2}$').hasMatch(t)) return true;
    if (RegExp(r'^(昨天|今天|前天|凌晨|上午|下午|晚上)?\s*\d{1,2}:\d{2}$')
        .hasMatch(t)) {
      return true;
    }
    if (RegExp(r'^\d{4}年\d{1,2}月\d{1,2}日').hasMatch(t)) return true;
    if (RegExp(r'^(星期|周)[一二三四五六日]').hasMatch(t)) return true;
    if (t.contains('正在输入')) return true;
    if (t.contains('以下为新消息')) return true;
    if (t.contains('消息已发出') || t.contains('已读')) return true;
    return false;
  }

  // ---------------------------------------------------------------- 聚合

  List<_Bubble> _groupIntoBubbles(List<OcrLine> lines, int width) {
    if (lines.isEmpty) return const [];
    final sorted = [...lines]..sort((a, b) => a.top.compareTo(b.top));

    final heights = sorted.map((e) => e.height).toList()..sort();
    final medianH = heights[heights.length ~/ 2];
    final gapTol = math.max(6.0, medianH * 0.85);

    final bubbles = <_Bubble>[];
    _Bubble? cur;
    for (final line in sorted) {
      if (cur == null) {
        cur = _Bubble.fromLine(line, line.text);
        bubbles.add(cur);
      } else if (_sameBubble(cur, line, gapTol)) {
        cur.append(line, line.text);
      } else {
        cur = _Bubble.fromLine(line, line.text);
        bubbles.add(cur);
      }
    }
    return bubbles.where((b) => b.text.trim().isNotEmpty).toList();
  }

  bool _sameBubble(_Bubble cur, OcrLine line, double gapTol) {
    final vGap = line.top - cur.bottom;
    // 同一气泡内的换行：间距小
    if (vGap > gapTol) return false;
    if (vGap < -gapTol) return false;
    // 并且左右边界大体在同一侧（同一气泡内换行不会左右横跳）
    final gapLeft = (line.left - cur.left).abs();
    final gapRight = (line.right - cur.right).abs();
    final tol = math.max(40.0, (cur.right - cur.left) * 0.35);
    return gapLeft < tol && gapRight < tol;
  }

  /// 判定角色，返回"没把握"的条数。
  ///
  /// v0.13.1 之前这里是逐条比较左右边距（谁小算谁那一侧）。这个做法在**长消息**上必错：
  /// 用户解释一件事时句子很长，气泡跨掉屏宽的大半，左右边距都不小了，
  /// 于是"边距小"这个信号消失，短行、长行各自算出相反的结果——
  /// 用户看到的就是"我发的两条被当成对方发的"。
  ///
  /// 换成**锚点法**：IM 里同一侧的气泡共用同一条边线。
  /// 我方所有气泡的**右边缘**都贴在同一个 x，对方所有气泡的**左边缘**都贴在同一个 x。
  /// 这是全屏统计量，不依赖单条消息有多长。
  ///
  /// 判据顺序：
  /// 1. 左边缘贴左锚点 → 对方；
  /// 2. 右边缘贴右锚点 → 我；
  /// 3. 两个都贴（超长消息跨满屏）或都不贴（这一屏只有一条）→ 退回边距比较，并记一条"没把握"。
  int _assignRoles(List<_Bubble> bubbles, int width) {
    if (bubbles.isEmpty) return 0;

    final leftAnchor = _anchor(
      bubbles.map((b) => b.left).toList(),
      width * 0.03,
      preferMin: true,
    );
    final rightAnchor = _anchor(
      bubbles.map((b) => b.right).toList(),
      width * 0.03,
      preferMin: false,
    );
    final tol = width * 0.05;

    var uncertain = 0;
    for (final b in bubbles) {
      final hitLeft = (b.left - leftAnchor).abs() <= tol;
      final hitRight = (b.right - rightAnchor).abs() <= tol;

      if (hitLeft && !hitRight) {
        b.role = MessageRole.other;
        b.roleBasis = 'L';
      } else if (hitRight && !hitLeft) {
        b.role = MessageRole.me;
        b.roleBasis = 'R';
      } else {
        final leftM = b.left;
        final rightM = width - b.right;
        b.role = rightM < leftM ? MessageRole.me : MessageRole.other;
        b.roleBasis = hitLeft && hitRight ? 'LR' : 'M';
        uncertain++;
      }
    }
    return uncertain;
  }

  /// 找一条"边线"：把一组 x 值按容差聚簇，取元素最多的那簇的均值。
  /// 数量并列时，贴左取更小的、贴右取更大的（真锚点一定在最外侧）。
  double _anchor(List<double> values, double tol, {required bool preferMin}) {
    final sorted = [...values]..sort();
    var bestStart = 0;
    var bestLen = 0;
    var i = 0;
    while (i < sorted.length) {
      var j = i;
      while (j + 1 < sorted.length && sorted[j + 1] - sorted[i] <= tol) {
        j++;
      }
      final len = j - i + 1;
      final better = len > bestLen ||
          (len == bestLen &&
              (preferMin
                  ? sorted[i] < sorted[bestStart]
                  : sorted[i] > sorted[bestStart]));
      if (better) {
        bestStart = i;
        bestLen = len;
      }
      i = j + 1;
    }
    final cluster = sorted.sublist(bestStart, bestStart + bestLen);
    return cluster.reduce((a, b) => a + b) / cluster.length;
  }
}

class _Region {
  final double top;
  final double bottom;

  /// 底部检测到输入栏特征（"按住说话"/"发送"等）。这是判断"是不是聊天页"的关键证据。
  final bool hasInputBar;

  const _Region(this.top, this.bottom, {required this.hasInputBar});
}

class _Bubble {
  MessageRole role = MessageRole.other;

  /// 角色是怎么判出来的：L=贴左锚点 / R=贴右锚点 / LR=两侧都贴(跨满) / M=退回边距比较
  /// 只用于日志，用户导诊断包时能看出"这条为什么被判成对方"
  String roleBasis = '';

  String text = '';
  double confidence = 0;
  double left = 0, right = 0, top = 0, bottom = 0;
  int _confCount = 0;

  _Bubble();

  factory _Bubble.fromLine(OcrLine line, String text) => _Bubble()
    ..left = line.left
    ..right = line.right
    ..top = line.top
    ..bottom = line.bottom
    ..text = text
    ..confidence = line.confidence
    .._confCount = line.confidence >= 0 ? 1 : 0;

  void append(OcrLine line, String text) {
    this.text = TextUtils.joinBroken(this.text, text);
    if (line.confidence >= 0) {
      confidence = _confCount == 0
          ? line.confidence
          : (confidence * _confCount + line.confidence) / (_confCount + 1);
      _confCount++;
    }
    left = math.min(left, line.left);
    right = math.max(right, line.right);
    bottom = math.max(bottom, line.bottom);
  }
}
