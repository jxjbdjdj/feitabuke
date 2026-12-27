import 'dart:async';

import 'package:flutter/services.dart';

import '../../core/utils/logger.dart';

/// 屏幕截取区域的像素矩形（屏幕坐标系）
class CaptureRegion {
  final int left, top, right, bottom;
  const CaptureRegion(this.left, this.top, this.right, this.bottom);

  int get width => right - left;
  int get height => bottom - top;

  bool get isValid => width >= 40 && height >= 30;

  Map<String, dynamic> toMap() =>
      {'left': left, 'top': top, 'right': right, 'bottom': bottom};

  factory CaptureRegion.fromMap(Map map) => CaptureRegion(
        (map['left'] as num?)?.toInt() ?? 0,
        (map['top'] as num?)?.toInt() ?? 0,
        (map['right'] as num?)?.toInt() ?? 0,
        (map['bottom'] as num?)?.toInt() ?? 0,
      );

  @override
  String toString() => 'CaptureRegion($left,$top,$right,$bottom)';
}

/// 实时监测的一帧：内存里的 JPEG 字节，不落盘
class MonitorFrame {
  final Uint8List bytes;
  final int width;
  final int height;
  final int ts;
  const MonitorFrame({
    required this.bytes,
    required this.width,
    required this.height,
    required this.ts,
  });
}

/// 悬浮球单次截屏 + 实时监测的 Dart 侧封装。
///
/// 合规要点（与原生层一一对应，改代码时不要破坏）：
/// 1. **单次截屏**：只在用户点悬浮球、拖出矩形并抬手的那一刻抓一帧，抓完立即释放；
/// 2. **实时监测**：只有用户在本 App 内点「开始监测」才会持续抓帧，
///    停止随时可用；监测期间前台通知常驻、系统状态栏有录屏图标；
/// 3. 只截用户自己框选的那块矩形区域，不保存整屏、不写盘（帧只在内存里过一遍 OCR）；
/// 4. 不申请无障碍服务、不监听通知栏、不读取其他 App 的内部数据、不代替用户滚动界面；
/// 5. MediaProjection 的系统授权弹窗必须由用户点"立即开始"，无法后台静默获取。
class FloatingCapture {
  FloatingCapture({
    MethodChannel? channel,
    EventChannel? events,
  })  : _channel = channel ?? const MethodChannel('chat_insight/floating'),
        _events = events ??
            const EventChannel('chat_insight/floating/events');

  final MethodChannel _channel;
  final EventChannel _events;

  Stream<Map<dynamic, dynamic>>? _raw;

  Stream<Map<dynamic, dynamic>> get _stream =>
      _raw ??= _events.receiveBroadcastStream().map(
            (e) => Map<dynamic, dynamic>.from(e as Map),
          );

  /// 是否已授予"显示在其他应用上层"权限
  Future<bool> hasOverlayPermission() async {
    try {
      return await _channel.invokeMethod<bool>('hasOverlayPermission') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 跳系统设置页让用户开启悬浮窗权限（必须有用户操作）
  Future<void> requestOverlayPermission() async {
    try {
      await _channel.invokeMethod('requestOverlayPermission');
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'requestOverlayPermission: ${e.message}');
    }
  }

  /// 悬浮球是否正在显示
  Future<bool> isRunning() async {
    try {
      return await _channel.invokeMethod<bool>('isRunning') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 是否正在实时监测
  Future<bool> isMonitoring() async {
    try {
      return await _channel.invokeMethod<bool>('isMonitoring') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 启动悬浮球。
  ///
  /// 返回：
  /// * `started`：悬浮球已经显示，可以用了；
  /// * `awaiting_permission`：系统正在弹"屏幕录制"授权框，用户点「立即开始」后
  ///   悬浮球才会出现。调用方应提示用户去点授权。
  Future<String> start() async {
    final status = await _channel.invokeMethod<String>('start');
    return status ?? 'started';
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod('stop');
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'stop: ${e.message}');
    }
  }

  /// 弹出全屏框选，让用户框一次聊天区域（监测期间只框一次，之后固定这块）
  Future<CaptureRegion?> pickRegion() async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('pickRegion');
      if (raw == null) return null;
      final r = CaptureRegion.fromMap(raw);
      return r.isValid ? r : null;
    } on PlatformException catch (e) {
      throw PlatformException(code: e.code, message: e.message);
    }
  }

  /// 开始实时监测。
  ///
  /// 返回：
  /// * `true`：已经在抓帧；
  /// * `awaiting_permission`：需要用户在系统弹窗点「立即开始」；
  /// * `awaiting_service`：服务正在启动，稍后会自动开始。
  Future<String> startMonitor({
    required CaptureRegion region,
    int intervalMs = 2500,
  }) async {
    final r = await _channel.invokeMethod<dynamic>('startMonitor', {
      ...region.toMap(),
      'intervalMs': intervalMs,
    });
    if (r is bool) return r ? 'started' : 'failed';
    return r?.toString() ?? 'failed';
  }

  Future<void> stopMonitor() async {
    try {
      await _channel.invokeMethod('stopMonitor');
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'stopMonitor: ${e.message}');
    }
  }

  /// 在聊天界面上浮一张分析卡片（可拖动，轻点复制，长按关闭）
  Future<void> showBubble({required String title, required String text}) async {
    try {
      await _channel
          .invokeMethod('showBubble', {'title': title, 'text': text});
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'showBubble: ${e.message}');
    }
  }

  Future<void> hideBubble() async {
    try {
      await _channel.invokeMethod('hideBubble');
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'hideBubble: ${e.message}');
    }
  }

  /// 显示常驻反馈窗口（框选 / 抓一帧 / 开始 / 暂停 / 结束 / 授权 / 复制 都在窗里）
  Future<void> showPanel() async {
    try {
      await _channel.invokeMethod('showPanel');
    } on PlatformException catch (e) {
      throw PlatformException(code: e.code, message: e.message);
    }
  }

  Future<void> hidePanel() async {
    try {
      await _channel.invokeMethod('hidePanel');
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'hidePanel: ${e.message}');
    }
  }

  /// 现在能不能直接抓帧（有活着的录制授权，或还剩一份没用过的授权）
  Future<bool> hasProjection() async {
    try {
      return await _channel.invokeMethod<bool>('hasProjection') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 把反馈窗缩成小胶囊（监测不中断，只收起界面）
  Future<void> collapsePanel() async {
    try {
      await _channel.invokeMethod('collapsePanel');
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'collapsePanel: ${e.message}');
    }
  }

  Future<void> expandPanel() async {
    try {
      await _channel.invokeMethod('expandPanel');
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'expandPanel: ${e.message}');
    }
  }

  Future<bool> hasPanel() async {
    try {
      return await _channel.invokeMethod<bool>('hasPanel') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 抓一帧**整屏**。这是 v0.13.0 起的主入口。
  ///
  /// 返回：
  /// * `captured`：已经去抓了，结果会从 [shots] 流里回来；
  /// * `awaiting_service`：悬浮服务被系统回收过，正在拉起，稍后自动抓；
  /// * 抛 `no_permission`：还没给悬浮窗权限。
  ///
  /// 原生侧会在这之前把悬浮窗自己藏起来，抓完再露面，
  /// 所以截出来的图里不会有我们自己的面板。
  Future<String> captureOnce() async {
    final r = await _channel.invokeMethod<String>('captureOnce');
    return r ?? 'failed';
  }

  /// 把结果摘要写回悬浮窗的状态行（如「已抓 4 条 · 14:32」）
  Future<void> setShotStatus(String status) async {
    try {
      await _channel.invokeMethod('setShotStatus', {'status': status});
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'setShotStatus: ${e.message}');
    }
  }

  /// 把正文写进悬浮窗（抓完的结论）。没有窗口时会先建出来。
  Future<void> updatePanel({
    required String title,
    required String text,
  }) async {
    try {
      await _channel
          .invokeMethod('updatePanel', {'title': title, 'text': text});
    } on PlatformException catch (e) {
      AppLog.e('Floating', 'updatePanel: ${e.message}');
    }
  }

  /// 窗口里按钮点出来的状态变化
  Stream<PanelState> panelStates() {
    return _stream.where((m) => m['type'] == 'panel').map((m) => PanelState(
          state: (m['state'] as String?) ?? '',
          frames: (m['frames'] as num?)?.toInt() ?? 0,
        ));
  }

  /// 用户每次点悬浮球并成功截图，都会在这里产生一个事件
  Stream<CapturedShot> shots() {
    return _stream
        .where((m) => (m['type'] ?? 'shot') == 'shot')
        .map((m) => CapturedShot(
              path: m['path'] as String,
              width: (m['width'] as num?)?.toInt() ?? 0,
              height: (m['height'] as num?)?.toInt() ?? 0,
            ));
  }

  /// 实时监测的帧流（JPEG 字节）
  Stream<MonitorFrame> frames() {
    return _stream.where((m) => m['type'] == 'frame').map((m) {
      final raw = m['bytes'];
      final bytes = raw is Uint8List
          ? raw
          : (raw is List<int> ? Uint8List.fromList(raw) : Uint8List(0));
      return MonitorFrame(
        bytes: bytes,
        width: (m['width'] as num?)?.toInt() ?? 0,
        height: (m['height'] as num?)?.toInt() ?? 0,
        ts: (m['ts'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch,
      );
    });
  }
}

/// 常驻控制窗（反馈窗口）的状态变化
class PanelState {
  /// started  已开始抓帧
  /// paused   已暂停（授权仍然有效，再点开始不用重新授权）
  /// finished 用户点了「结束」，窗口已收起
  /// need_region 还没框选区域
  /// failed   启动失败
  /// need_auth    正在弹系统录屏授权
  /// auth_ok      授权成功（随后会自动接着开始/抓取）
  /// auth_denied  用户取消了授权
  /// auth_lost    系统收回了授权（需要重新授权）
  /// collapsed / expanded 窗口缩小 / 展开
  /// longshot_started 长截屏开始；longshot_done 长截屏自动收尾（frames 为接到的屏数）
  final String state;
  final int frames;
  const PanelState({required this.state, required this.frames});
}

/// 一次截屏产物：本地临时文件路径 + 像素尺寸
class CapturedShot {
  final String path;
  final int width;
  final int height;
  const CapturedShot({
    required this.path,
    required this.width,
    required this.height,
  });
}
