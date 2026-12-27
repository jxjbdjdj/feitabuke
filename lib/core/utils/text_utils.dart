import 'dart:math' as math;

/// 文本处理工具：长截屏 OCR 结果的去重、断句、清洗都靠这里。
class TextUtils {
  /// 归一化：去掉所有空白与零宽字符，全角转半角标点，便于比较。
  /// 只用于"比较"，不要拿去覆盖用户可见文本。
  static String normalize(String s) {
    final sb = StringBuffer();
    for (final rune in s.runes) {
      final c = String.fromCharCode(rune);
      if (c.trim().isEmpty) continue;        // 空白
      if (rune == 0x200B || rune == 0x200C || rune == 0x200D) continue; // 零宽
      sb.write(_fullWidthToHalf(c));
    }
    return sb.toString();
  }

  static String _fullWidthToHalf(String c) {
    const map = {
      '，': ',', '。': '.', '！': '!', '？': '?', '：': ':', '；': ';',
      '（': '(', '）': ')', '“': '"', '”': '"', '‘': "'", '’': "'",
      '、': ',', '～': '~', '　': ' ',
    };
    return map[c] ?? c;
  }

  /// 归一化后的编辑距离相似度，1.0 表示完全一致。
  /// 长文本走"前后缀 + 长度差"快速剪枝，避免 O(n*m) 在超长行上爆掉。
  static double similarity(String a, String b) {
    final x = normalize(a);
    final y = normalize(b);
    if (x.isEmpty && y.isEmpty) return 1;
    if (x.isEmpty || y.isEmpty) return 0;
    if (x == y) return 1;

    // 长度差过大直接判定不相似（代价换速度）
    final maxLen = math.max(x.length, y.length);
    if ((x.length - y.length).abs() / maxLen > 0.5) return 0;

    // 超长文本截断比较（OCR 行通常 < 200 字，这里兜底 400）
    final sx = x.length > 400 ? x.substring(0, 400) : x;
    final sy = y.length > 400 ? y.substring(0, 400) : y;
    final d = _levenshtein(sx, sy);
    return 1 - d / math.max(sx.length, sy.length);
  }

  static int _levenshtein(String a, String b) {
    if (a == b) return 0;
    if (a.isEmpty) return b.length;
    if (b.isEmpty) return a.length;

    var prev = List<int>.generate(b.length + 1, (i) => i);
    var curr = List<int>.filled(b.length + 1, 0);
    for (var i = 1; i <= a.length; i++) {
      curr[0] = i;
      final ca = a.codeUnitAt(i - 1);
      for (var j = 1; j <= b.length; j++) {
        final cost = ca == b.codeUnitAt(j - 1) ? 0 : 1;
        curr[j] = math.min(
          math.min(curr[j - 1] + 1, prev[j] + 1),
          prev[j - 1] + cost,
        );
      }
      final tmp = prev;
      prev = curr;
      curr = tmp;
    }
    return prev[b.length];
  }

  /// 判断一句话是否"看起来没说完"，用于跨块/跨气泡拼接。
  static bool isLikelyIncomplete(String s) {
    final t = s.trimRight();
    if (t.isEmpty) return false;
    const enders = '。！？!?.~…，,、；;:：）)】」』"\'';
    if (enders.contains(t.characters_last)) return false;
    return true;
  }

  /// 清洗单行 OCR 文本：合并多余空格、去掉纯符号行。
  static String cleanLine(String raw) {
    var s = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    // 纯符号/纯数字的时间戳行（如 "12:30"）保留，交给上层判断
    if (s.isEmpty) return '';
    // 去掉常见 UI 噪声：电量、wifi 图标被 OCR 出来的碎片
    const noise = {'•••', '...', '···', '⋯'};
    if (noise.contains(s)) return '';
    return s;
  }

  /// 是否是聊天界面顶部状态栏/标题栏噪声（时间、电量、返回箭头等）
  static bool isChromeNoise(String s) {
    final t = normalize(s);
    if (t.isEmpty) return true;
    // 纯时间 12:30 / 12:30:45
    if (RegExp(r'^\d{1,2}:\d{2}(:\d{2})?$').hasMatch(t)) return true;
    // 纯电量百分比
    if (RegExp(r'^\d{1,3}%$').hasMatch(t)) return true;
    if (RegExp(r'^\d{1,3}(%|)$').hasMatch(t) && t.length <= 3) return true;
    // 孤立箭头/返回
    if (t == '<' || t == '>' || t == 'v' || t == '^') return true;
    return false;
  }

  /// 把多行合并成一段话（跨块被切断的同一句话）。
  static String joinBroken(String head, String tail) {
    final a = head.trimRight();
    final b = tail.trimLeft();
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    final last = a.characters_last;
    final first = b[0];
    final lastIsCjk = _isCjk(last);
    final firstIsCjk = _isCjk(first);
    // 中文之间不加空格，英文/数字之间补一个空格
    if (lastIsCjk && firstIsCjk) return '$a$b';
    return '$a $b';
  }

  static bool _isCjk(String c) {
    final code = c.runes.first;
    return (code >= 0x4E00 && code <= 0x9FFF) ||
        (code >= 0x3400 && code <= 0x4DBF) ||
        (code >= 0x3000 && code <= 0x303F);
  }

  /// 估算 token（中文按 1 字 ≈ 1 token 粗估，英文按 4 字符 ≈ 1 token）
  static int estimateTokens(String s) {
    var cjk = 0;
    var other = 0;
    for (final r in s.runes) {
      if (r >= 0x4E00 && r <= 0x9FFF) {
        cjk++;
      } else {
        other++;
      }
    }
    return cjk + (other / 4).ceil();
  }

  /// 截断到指定字符数，保留结尾
  static String truncate(String s, int max) {
    if (s.length <= max) return s;
    return '${s.substring(0, max)}…';
  }
}

extension _CharHelpers on String {
  /// 取最后一个字符（按 rune 取，emoji / 代理对不会被截断）
  String get characters_last =>
      isEmpty ? '' : String.fromCharCode(runes.last);
}
