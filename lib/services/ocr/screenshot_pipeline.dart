import 'dart:io';
import 'dart:math' as math;

import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants.dart';
import '../../core/utils/text_utils.dart';
import '../../data/models/models.dart';
import 'ocr_service.dart';

/// 一条从截图里还原出来的消息（还没有 id / 时间戳，交给上层落库时生成）
class ParsedMessage {
  final MessageRole role;
  final String content;
  final double confidence;

  /// 截图里该消息上方最近出现的时间标签（如 "14:32"），仅用于人工核对
  final String? timeLabel;

  /// 在整张长截图里的纵坐标，用于保持顺序 / 调试
  final double topY;

  const ParsedMessage({
    required this.role,
    required this.content,
    required this.confidence,
    this.timeLabel,
    required this.topY,
  });
}

/// 一次解析的诊断信息，直接展示给用户，让"识别错了"这件事可被理解。
class PipelineReport {
  final List<ParsedMessage> messages;
  final int sliceCount;
  final int rawLineCount;
  final int droppedDuplicateLines;
  final bool ocrMock;
  final int imageWidth;
  final int imageHeight;
  final List<String> warnings;

  const PipelineReport({
    required this.messages,
    required this.sliceCount,
    required this.rawLineCount,
    required this.droppedDuplicateLines,
    required this.ocrMock,
    required this.imageWidth,
    required this.imageHeight,
    required this.warnings,
  });

  int get count => messages.length;
}

/// 长截屏 → 消息列表 的完整管线：
///
/// ```
/// 图片解码/缩放
///   → 垂直切块（带重叠）
///   → 逐块 OCR（原生离线）
///   → 坐标还原到整图 + 重叠区去重
///   → 行聚合成气泡
///   → 全局角色判定（左=对方，右=我方）
///   → 过滤状态栏/时间等噪声
/// ```
class ScreenshotPipeline {
  ScreenshotPipeline({OcrService? ocr}) : _ocr = ocr ?? OcrService();

  final OcrService _ocr;

  /// 主入口。[onProgress] 回调 0~1，用于导入页进度条。
  Future<PipelineReport> parseFile(
    String absolutePath, {
    void Function(double progress, String stage)? onProgress,
  }) async {
    final warnings = <String>[];
    final file = File(absolutePath);
    if (!await file.exists()) {
      throw OcrException('图片不存在：$absolutePath');
    }

    onProgress?.call(0.05, '解码图片');
    final bytes = await file.readAsBytes();
    var decoded = img.decodeImage(bytes);
    if (decoded == null) {
      throw const OcrException('无法解码该图片（支持 jpg / png / webp）');
    }

    // 超宽图先缩到 1080，既提速又保证 PP-OCRv4 的输入分布接近训练集
    decoded = _downscale(decoded);

    final width = decoded.width;
    final height = decoded.height;
    if (height < 60) {
      throw const OcrException('图片高度过小，无法识别');
    }

    final tmpDir = await getTemporaryDirectory();
    final sessionDir = Directory(
        p.join(tmpDir.path, 'ocr_slice_${DateTime.now().millisecondsSinceEpoch}'));
    await sessionDir.create(recursive: true);

    final allLines = <OcrLine>[];
    var sliceIndex = 0;
    var y = 0;
    var ocrMock = false;

    try {
      while (y < height) {
        final sliceTop = y;
        final sliceHeight = math.min(Limits.sliceHeight, height - sliceTop);
        // 保证每个切片至少有一点高度，且最后一块不与前一块完全重合
        if (sliceHeight < 24) break;

        final crop = img.copyCrop(
          decoded,
          x: 0,
          y: sliceTop,
          width: width,
          height: sliceHeight,
        );
        final slicePath = p.join(sessionDir.path, 'slice_$sliceIndex.png');
        await File(slicePath).writeAsBytes(img.encodePng(crop), flush: true);

        final t = sliceIndex / math.max(1, (height / Limits.sliceHeight).ceil());
        onProgress?.call(
          0.1 + t * 0.75,
          '识别第 ${sliceIndex + 1} 块（共 ${(height / Limits.sliceHeight).ceil()} 块）',
        );

        final res = await _ocr.recognizeFile(slicePath);
        ocrMock = ocrMock || res.mock;
        // 把切片内坐标还原到整图坐标
        for (final l in res.lines) {
          allLines.add(OcrLine(
            text: l.text,
            confidence: l.confidence,
            left: l.left,
            top: l.top + sliceTop,
            right: l.right,
            bottom: l.bottom + sliceTop,
          ));
        }

        sliceIndex++;
        // 下一块顶部回退 overlap，形成重叠区供去重
        y = sliceTop + sliceHeight - Limits.sliceOverlap;
        if (y <= sliceTop) y = sliceTop + sliceHeight; // 防止死循环
      }
    } finally {
      // 切片是临时文件，用完就删，不占用户空间
      try {
        await sessionDir.delete(recursive: true);
      } catch (_) {}
    }

    onProgress?.call(0.9, '合并去重');

    final rawCount = allLines.length;
    final deduped = _dedupeLines(allLines);
    final dropped = rawCount - deduped.length;

    final bubbles = _groupIntoBubbles(deduped, width, height);

    if (bubbles.isEmpty) {
      warnings.add('没有识别到任何文字。请确认截图里聊天内容清晰、未被过度压缩。');
    }
    if (ocrMock) {
      warnings.add('原生 OCR 处于打桩模式（未加载 PP-OCRv4 模型），结果仅用于验证链路。');
    }
    final lowConf = bubbles.where((b) => b.confidence >= 0 && b.confidence < 0.8).length;
    if (lowConf > 0) {
      warnings.add('有 $lowConf 条消息识别置信度偏低，建议在会话里逐条校对。');
    }

    onProgress?.call(1.0, '完成');

    return PipelineReport(
      messages: bubbles.map((b) => b.toParsed()).toList(),
      sliceCount: sliceIndex,
      rawLineCount: rawCount,
      droppedDuplicateLines: dropped,
      ocrMock: ocrMock,
      imageWidth: width,
      imageHeight: height,
      warnings: warnings,
    );
  }

  /// 超宽降采样（只缩宽，等比）
  img.Image _downscale(img.Image src) {
    const maxW = 1080;
    if (src.width <= maxW) return src;
    final ratio = maxW / src.width;
    final h = (src.height * ratio).round();
    return img.copyResize(src, width: maxW, height: h,
        interpolation: img.Interpolation.average);
  }

  /// 重叠区去重：
  /// 重叠带里的同一行会被识别两次，坐标几乎相同（±几个像素），文字高度相似。
  /// 策略：按 y 排序后，只跟"纵向足够近"的行比较，保留置信度更高 / 文本更长的那条。
  List<OcrLine> _dedupeLines(List<OcrLine> lines) {
    final sorted = [...lines]..sort((a, b) => a.centerY.compareTo(b.centerY));
    final kept = <OcrLine>[];

    for (final cur in sorted) {
      var isDup = false;
      // 只回看最近若干条，重叠带通常很小
      for (var i = kept.length - 1; i >= 0 && i >= kept.length - 12; i--) {
        final prev = kept[i];
        final dy = (prev.centerY - cur.centerY).abs();
        if (dy > math.max(8.0, prev.height * 0.6)) continue;
        final sim = TextUtils.similarity(prev.text, cur.text);
        if (sim >= Limits.dedupeThreshold) {
          // 判定重复：保留质量更好的那条
          final better = _better(cur, prev);
          kept[i] = better;
          isDup = true;
          break;
        }
        // 半截被切断的行：相似度中等且前缀相同，保留更长的那条
        if (sim >= 0.5 && (cur.text.startsWith(prev.text) || prev.text.startsWith(cur.text))) {
          kept[i] = cur.text.length >= prev.text.length ? cur : prev;
          isDup = true;
          break;
        }
      }
      if (!isDup) kept.add(cur);
    }
    kept.sort((a, b) => a.centerY.compareTo(b.centerY));
    return kept;
  }

  OcrLine _better(OcrLine a, OcrLine b) {
    if (a.confidence > b.confidence + 0.05) return a;
    if (b.confidence > a.confidence + 0.05) return b;
    return a.text.length >= b.text.length ? a : b;
  }

  /// 行 → 气泡。
  /// 判定同一气泡：纵向间距够小 + 水平方向有重叠（同侧）。
  List<_Bubble> _groupIntoBubbles(List<OcrLine> lines, int width, int height) {
    if (lines.isEmpty) return const [];
    final sorted = [...lines]..sort((a, b) => a.top.compareTo(b.top));

    // 用中位行高当基准，避免个别超大字体带歪阈值
    final heights = sorted.map((e) => e.height).toList()..sort();
    final medianH = heights[heights.length ~/ 2];
    final gapTol = math.max(6.0, medianH * 0.85);

    final bubbles = <_Bubble>[];
    _Bubble? cur;
    String? pendingTime;

    for (final line in sorted) {
      final text = TextUtils.cleanLine(line.text);
      if (text.isEmpty) continue;

      // 时间分隔符：单独成行、位于中间、形如 14:32
      if (_isTimeSeparator(text, line, width)) {
        pendingTime = _extractTime(text);
        cur = null; // 时间条一定会打断气泡
        continue;
      }

      // 顶部状态栏 / 返回箭头等噪声
      if (TextUtils.isChromeNoise(text)) continue;

      // 顶部居中的"对方昵称"标题栏，丢掉
      if (line.centerY < height * 0.06 && _isCentered(line, width)) {
        continue;
      }

      if (cur == null) {
        cur = _Bubble.fromLine(line, text, pendingTime);
        bubbles.add(cur);
      } else if (_sameBubble(cur, line, gapTol, width)) {
        cur.append(line, text);
      } else {
        cur = _Bubble.fromLine(line, text, pendingTime);
        bubbles.add(cur);
      }
    }

    // 过滤掉纯噪声气泡（例如系统提示 "对方正在输入" 之外的空白）
    final out = bubbles.where((b) => b.text.trim().isNotEmpty).toList();
    out.sort((a, b) => a.top.compareTo(b.top));
    // 关键一步：全局统一角色判定（不逐行判，避免同一气泡里换行被判成两个人）
    _assignRoles(out, width);
    return out;
  }

  /// 全局角色判定：气泡贴近右边 = 我方，贴近左边 = 对方。
  ///
  /// 用"比较左右外边距"而不是"比较中心点"，是因为短消息（"嗯"、"好的"）
  /// 中心点偏移很小，用边距判断才稳。左右边距接近时（超宽气泡跨满整行）
  /// 再退回按中心点判断。
  void _assignRoles(List<_Bubble> bubbles, int width) {
    for (final b in bubbles) {
      final leftMargin = b.left;
      final rightMargin = width - b.right;
      final centerOffset = (b.left + b.right) / 2 - width / 2;
      if ((leftMargin - rightMargin).abs() < width * 0.04) {
        b.role = centerOffset > 0 ? MessageRole.me : MessageRole.other;
      } else {
        b.role = rightMargin < leftMargin ? MessageRole.me : MessageRole.other;
      }
    }
  }

  bool _isTimeSeparator(String text, OcrLine line, int width) {
    final t = TextUtils.normalize(text);
    final isTime = RegExp(r'^\d{1,2}:\d{2}$').hasMatch(t) ||
        RegExp(r'^(昨天|今天|前天|星期[一二三四五六日]|周[一二三四五六日])\s*\d{0,2}:?\d{0,2}$')
            .hasMatch(t) ||
        RegExp(r'^\d{4}年\d{1,2}月\d{1,2}日').hasMatch(t);
    if (!isTime) return false;
    // 时间条通常居中
    return (line.centerX - width / 2).abs() < width * 0.25;
  }

  String _extractTime(String text) {
    final m = RegExp(r'\d{1,2}:\d{2}').firstMatch(text);
    return m?.group(0) ?? text.trim();
  }

  bool _isCentered(OcrLine line, int width) =>
      (line.centerX - width / 2).abs() < width * 0.18;

  /// 同一气泡判定：紧跟上一行、且水平区间有重叠（同一侧对齐）
  bool _sameBubble(_Bubble cur, OcrLine line, double gapTol, int width) {
    final vGap = line.top - cur.bottom;
    if (vGap > gapTol) return false;      // 彼此离得远，肯定是两条消息
    if (vGap < -gapTol) return false;     // 乱序，安全起见另起
    // 水平重叠率：同一气泡内的换行文字，左右边界大体一致
    final overlap =
        math.max(0.0, math.min(cur.right, line.right) - math.max(cur.left, line.left));
    final minW = math.min(cur.right - cur.left, line.width);
    if (minW <= 0) return true;
    return overlap / minW > 0.25;
  }
}

/// 气泡（一组同一条消息的若干行）
class _Bubble {
  MessageRole role = MessageRole.other;
  String text = '';
  double confidence = 0;
  double left = 0, right = 0, top = 0, bottom = 0;
  String? timeLabel;
  int _lineCount = 0;

  /// 有效置信度条数（引擎不给置信度时 confidence 保持 -1）
  int _confCount = 0;

  _Bubble();

  factory _Bubble.fromLine(OcrLine line, String text, String? timeLabel) {
    final b = _Bubble()
      ..left = line.left
      ..right = line.right
      ..top = line.top
      ..bottom = line.bottom
      ..text = text
      ..confidence = line.confidence
      ..timeLabel = timeLabel
      .._lineCount = 1
      .._confCount = line.confidence >= 0 ? 1 : 0;
    return b;
  }

  void append(OcrLine line, String text) {
    text = TextUtils.joinBroken(this.text, text);
    _lineCount++;
    // 置信度取平均；-1 表示引擎没给，不参与平均也不拉低整体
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

  ParsedMessage toParsed() => ParsedMessage(
        role: role,
        content: text,
        confidence: confidence,
        timeLabel: timeLabel,
        topY: top,
      );
}
