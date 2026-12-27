import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../constants.dart';

/// 轻量日志：控制台 + 本地滚动文件。
///
/// 目标：用户说"闪了一下就用不了"时，能把"到底发生了什么"带出来，
/// 而不是只能靠回忆描述。
///
/// 三条硬约束：
/// 1. **不写聊天正文**：调用方只记长度 / 条数 / 错误码 / 状态；
/// 2. **疑似密钥打码**：`sk-xxx`、连续 11 位以上数字统一替换；
/// 3. **日志本身不能拖垮 App**：所有 IO 都 try/catch 吞掉，失败就只在内存里留一份。
class AppLog {
  AppLog._();

  /// debug 下打开可看到 d 级日志；release 下保持 false，避免刷屏
  static bool verbose = false;

  static const int _rotateBytes = 512 * 1024; // 单文件 512KB 滚动
  static const int _keepFiles = 5; // app.log + app.1..4
  static const int _bufCap = 800;

  static Directory? _dir;
  static File? _file;
  static final List<String> _buf = <String>[];
  // ignore: unused_field — 只为了持有引用，不让 +3 秒 flush 的定时器被回收
  static Timer? _timer;
  static bool _ready = false;

  /// 最后一次致命错误的摘要，诊断包里单独列出来
  static String? lastError;

  static String get logDirPath => _dir?.path ?? '(日志未初始化)';
  static bool get isReady => _ready;

  /// 在 runApp 之前调用一次。失败不影响 App 启动。
  static Future<void> init() async {
    if (_ready) return;
    try {
      final base = await getApplicationSupportDirectory();
      final dir = Directory(p.join(base.path, 'logs'));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      _dir = dir;
      _file = File(p.join(dir.path, 'app.log'));
      await _rotateIfNeeded();
      _ready = true;
      _write('I', 'App', '==== 启动 v$kAppVersion($kAppBuild) ====');
      _write('I', 'App',
          'sys=${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
      _timer = Timer.periodic(const Duration(seconds: 3), (_) => flush());
    } catch (_) {
      // 日志系统本身失败也必须静默
    }
  }

  static void d(String tag, String msg) {
    if (!verbose) return;
    developer.log(msg, name: tag, level: 500);
    _write('D', tag, msg);
  }

  static void i(String tag, String msg) {
    developer.log(msg, name: tag, level: 800);
    _write('I', tag, msg);
  }

  static void e(String tag, String msg, [Object? error, StackTrace? st]) {
    final detail = error == null ? '' : ' | $error';
    developer.log('$msg$detail', name: tag, level: 1000, error: error, stackTrace: st);
    _write('E', tag, '$msg$detail');
    lastError = '$tag: $msg$detail';
  }

  /// 强刷缓冲到磁盘（导出诊断包前必须调一次）
  static Future<void> flush() async {
    final f = _file;
    if (f == null || _buf.isEmpty) return;
    final lines = _buf.join('\n');
    _buf.clear();
    try {
      await f.writeAsString('$lines\n', mode: FileMode.append, flush: true);
      if (await f.length() > _rotateBytes) await _rotateIfNeeded();
    } catch (_) {}
  }

  /// 读最近 maxLines 行（给「查看最近日志」用）
  static Future<String> tail({int maxLines = 300}) async {
    final f = _file;
    if (f == null || !f.existsSync()) return '';
    try {
      final all = await f.readAsLines();
      final start = all.length > maxLines ? all.length - maxLines : 0;
      return all.sublist(start).join('\n');
    } catch (e) {
      return '读取日志失败：$e';
    }
  }

  /// 当前目录下所有日志文件（按新旧排序），诊断包用
  static List<File> existingFiles() {
    final dir = _dir;
    if (dir == null || !dir.existsSync()) return const [];
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.log'))
        .toList();
    files.sort((a, b) => b.path.compareTo(a.path));
    return files;
  }

  static Future<void> clear() async {
    _buf.clear();
    for (final f in existingFiles()) {
      try {
        await f.delete();
      } catch (_) {}
    }
    i('App', '日志已清空');
  }

  // ---------------------------------------------------------------- 内部

  static void _write(String level, String tag, String msg) {
    if (!_ready) return;
    final now = DateTime.now();
    final ts = '${now.year.toString().padLeft(4, '0')}-'
        '${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}.'
        '${now.millisecond.toString().padLeft(3, '0')}';
    final line = '$ts [$level][$tag] ${_sanitize(msg)}';
    if (_buf.length >= _bufCap) _buf.removeAt(0);
    _buf.add(line);
  }

  /// 打码：密钥、长数字串、手机号
  static String _sanitize(String s) {
    var out = s;
    out = out.replaceAllMapped(RegExp(r'sk-[A-Za-z0-9_\-]{6,}'), (m) => 'sk-***');
    out = out.replaceAllMapped(RegExp(r'\b\d{11,}\b'), (m) => '***');
    out = out.replaceAllMapped(RegExp(r'\b1[3-9]\d{9}\b'), (m) => '1**********');
    return out;
  }

  static Future<void> _rotateIfNeeded() async {
    final dir = _dir;
    final f = _file;
    if (dir == null || f == null) return;
    try {
      if (!f.existsSync()) return;
      if (await f.length() < _rotateBytes) return;
      // app.log → app.1.log → app.2.log … 最老的丢弃
      for (var i = _keepFiles - 1; i >= 1; i--) {
        final src =
            File(p.join(dir.path, i == 1 ? 'app.log' : 'app.${i - 1}.log'));
        final dst = File(p.join(dir.path, 'app.$i.log'));
        if (dst.existsSync()) {
          try {
            await dst.delete();
          } catch (_) {}
        }
        if (src.existsSync()) {
          try {
            await src.rename(dst.path);
          } catch (_) {}
        }
      }
      // 此时 app.log 已不存在，下一次 append 会自动新建
    } catch (_) {}
  }
}
