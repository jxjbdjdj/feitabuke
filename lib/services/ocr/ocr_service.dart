import 'package:flutter/services.dart';

import '../../core/utils/logger.dart';

/// OCR 识别出的一行文字（含坐标，坐标基于传给原生的那张图的像素）
class OcrLine {
  final String text;
  final double confidence;

  /// 行外接矩形（左上 / 右下），单位：像素
  final double left;
  final double top;
  final double right;
  final double bottom;

  const OcrLine({
    required this.text,
    required this.confidence,
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
  });

  double get height => bottom - top;
  double get width => right - left;
  double get centerX => (left + right) / 2;
  double get centerY => (top + bottom) / 2;
}

class OcrResult {
  final int imageWidth;
  final int imageHeight;
  final List<OcrLine> lines;

  /// 原生层是否用的是打桩实现（没放模型时会为 true，UI 上要提示用户）
  final bool mock;

  const OcrResult({
    required this.imageWidth,
    required this.imageHeight,
    required this.lines,
    this.mock = false,
  });

  bool get isEmpty => lines.isEmpty;
}

class OcrException implements Exception {
  final String message;
  const OcrException(this.message);
  @override
  String toString() => 'OcrException: $message';
}

/// PaddleOCR（PP-OCRv4）的 Dart 侧封装。
///
/// 只做两件事：把图片路径交给原生做推理、把结果解析成 OcrLine。
/// 识别本身全部在原生离线完成，不经过网络。
class OcrService {
  OcrService({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('chat_insight/ocr');

  final MethodChannel _channel;

  /// 原生引擎是否就绪（模型是否加载成功）
  Future<bool> isReady() async {
    try {
      final r = await _channel.invokeMethod<bool>('isReady');
      return r ?? false;
    } on PlatformException catch (e) {
      AppLog.e('OCR', 'isReady failed: ${e.code}');
      return false;
    } on MissingPluginException {
      // iOS / 未集成原生实现时走这里，提示用户而不是崩
      return false;
    }
  }

  /// 识别一张本地图片
  Future<OcrResult> recognizeFile(String absolutePath) async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'recognizeFile',
        {'path': absolutePath},
      );
      if (raw == null) throw const OcrException('OCR 返回为空');
      return _parse(raw);
    } on PlatformException catch (e) {
      throw OcrException(e.message ?? 'OCR 失败(${e.code})');
    } on MissingPluginException {
      throw const OcrException('当前平台未集成 OCR 原生模块（iOS 请按 README 说明配置）');
    }
  }

  OcrResult _parse(Map<String, dynamic> raw) {
    final w = (raw['width'] as num?)?.toInt() ?? 0;
    final h = (raw['height'] as num?)?.toInt() ?? 0;
    final mock = (raw['mock'] as bool?) ?? false;
    final list = (raw['lines'] as List?) ?? const [];
    final lines = <OcrLine>[];
    for (final item in list) {
      if (item is! Map) continue;
      final text = (item['text'] as String?)?.trim() ?? '';
      if (text.isEmpty) continue;
      lines.add(OcrLine(
        text: text,
        confidence: ((item['conf'] as num?) ?? 0).toDouble(),
        left: ((item['x1'] as num?) ?? 0).toDouble(),
        top: ((item['y1'] as num?) ?? 0).toDouble(),
        right: ((item['x2'] as num?) ?? 0).toDouble(),
        bottom: ((item['y2'] as num?) ?? 0).toDouble(),
      ));
    }
    return OcrResult(
      imageWidth: w,
      imageHeight: h,
      lines: lines,
      mock: mock,
    );
  }
}
