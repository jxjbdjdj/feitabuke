package com.example.chat_insight

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 悬浮球 / 实时监测通道：chat_insight/floating + chat_insight/floating/events
 *
 * 合规约束（改这个文件前先读）：
 * 1. 单次截屏：只有用户点悬浮球、并且自己拖出一个矩形后，才抓一帧；
 * 2. 实时监测：必须由 App 里「开始监测」显式调用才持续抓帧，停止随时可停；
 *    监测期间前台通知常驻，系统状态栏有录屏图标，不存在静默采集；
 * 3. MediaProjection 必须由系统弹窗 + 用户点"立即开始"授权，无法静默获取；
 * 4. 不申请无障碍服务，不读通知，不注入其他 App。
 */
class FloatingPlugin(
    private val activity: Activity,
    private val events: EventChannel
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private const val TAG = "FloatingPlugin"
        const val REQ_PROJECTION = 0x5A01
    }

    private var sink: EventChannel.EventSink? = null
    private val main = Handler(Looper.getMainLooper())

    /** 用户已授权但服务还没启动（等 onActivityResult 回来再启动） */
    private var pendingStart = false

    /** 点「开始监测」前如果还没授权，授权回来后自动接着开监测 */
    private var pendingMonitorRect: android.graphics.Rect? = null
    private var pendingMonitorInterval = 2500

    init {
        // 服务截到图 / 抓到帧以后，通过这个桥把结果送回 Dart
        CaptureBridge.onShot = { path, w, h ->
            main.post {
                sink?.success(
                    mapOf(
                        "type" to "shot",
                        "path" to path,
                        "width" to w,
                        "height" to h
                    )
                )
            }
        }
        CaptureBridge.onPanelState = { state, frames ->
            main.post {
                sink?.success(
                    mapOf(
                        "type" to "panel",
                        "state" to state,
                        "frames" to frames
                    )
                )
            }
        }
        CaptureBridge.onFrame = { bytes, w, h, ts ->
            main.post {
                sink?.success(
                    mapOf(
                        "type" to "frame",
                        "bytes" to bytes,
                        "width" to w,
                        "height" to h,
                        "ts" to ts
                    )
                )
            }
        }
    }

    // ---------------------------------------------------------------- MethodChannel

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hasOverlayPermission" -> result.success(canDrawOverlays())

            "requestOverlayPermission" -> {
                try {
                    val intent = Intent(
                        Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                        Uri.parse("package:${activity.packageName}")
                    )
                    activity.startActivity(intent)
                    result.success(null)
                } catch (e: Exception) {
                    result.error("no_settings", "无法打开悬浮窗设置页", e.message)
                }
            }

            "isRunning" -> result.success(FloatingService.isRunning)

            "isMonitoring" -> result.success(FloatingService.isMonitoring)

            // ---- 实时监测 ----
            "startMonitor" -> startMonitor(call, result)
            "stopMonitor" -> {
                FloatingService.instance?.stopMonitor()
                FloatingService.instance?.hideBubble()
                result.success(true)
            }

            // ---- 悬浮结果气泡 ----
            "showBubble" -> {
                val service = FloatingService.instance
                if (service == null) {
                    result.error("no_service", "悬浮服务未启动", null)
                    return
                }
                val title = call.argument<String>("title") ?: "实时分析"
                val text = call.argument<String>("text") ?: ""
                service.showBubble(title, text)
                result.success(null)
            }
            "hideBubble" -> {
                FloatingService.instance?.hideBubble()
                result.success(null)
            }

            // ---- 常驻控制窗（带开始/暂停/结束的反馈窗口）----
            "showPanel" -> {
                val service = FloatingService.instance
                if (service == null) {
                    result.error("no_service", "悬浮服务未启动，请先开启悬浮球", null)
                    return
                }
                service.showPanel()
                result.success(true)
            }
            "hidePanel" -> {
                FloatingService.instance?.hidePanel()
                result.success(null)
            }
            "hasPanel" -> result.success(FloatingService.instance?.hasPanel() ?: false)
            "collapsePanel" -> {
                FloatingService.instance?.collapsePanel()
                result.success(true)
            }
            "expandPanel" -> {
                FloatingService.instance?.expandPanel()
                result.success(true)
            }
            // 现在能不能直接抓（有活着的 projection，或还剩一份没用过的 token）
            "hasProjection" -> result.success(FloatingService.hasProjection())

            // ---- 监测前框一次区域 ----
            "pickRegion" -> {
                val service = FloatingService.instance
                if (service == null) {
                    result.error("no_service", "悬浮服务未启动，请先开启悬浮球", null)
                    return
                }
                service.pickRegion { rect ->
                    if (rect == null) {
                        result.success(null)
                    } else {
                        result.success(
                            mapOf(
                                "left" to rect.left,
                                "top" to rect.top,
                                "right" to rect.right,
                                "bottom" to rect.bottom
                            )
                        )
                    }
                }
            }

            "start" -> {
                if (!canDrawOverlays()) {
                    result.error("no_permission", "未获得悬浮窗权限", null)
                    return
                }
                // 如果已经有可用的 projection token，直接起服务
                if (FloatingService.hasProjection()) {
                    startService()
                    result.success("started")
                    return
                }
                // 否则弹系统授权（这一步必须有用户点击）
                pendingStart = true
                try {
                    val mgr = activity.getSystemService(Context.MEDIA_PROJECTION_SERVICE)
                            as MediaProjectionManager
                    activity.startActivityForResult(mgr.createScreenCaptureIntent(), REQ_PROJECTION)
                    result.success("awaiting_permission")
                } catch (e: Exception) {
                    pendingStart = false
                    result.error("projection_failed", "无法发起录屏授权", e.message)
                }
            }

            // ---- 看屏刷新（v0.13.0）：抓一帧整屏，结果从 events 的 shot 事件回 Dart ----
            // 不需要框选：固定整屏。悬浮窗会在这之前自动藏起来，抓完自动恢复。
            "captureOnce" -> {
                if (!canDrawOverlays()) {
                    result.error("no_permission", "未获得悬浮窗权限", null)
                    return
                }
                val service = FloatingService.instance
                if (service != null) {
                    service.captureOnce()
                    result.success("captured")
                    return
                }
                // 服务被系统回收了：先拉起来，稍等再抓
                startService()
                main.postDelayed({
                    val s = FloatingService.instance
                    if (s != null) {
                        s.captureOnce()
                    } else {
                        Log.w(TAG, "captureOnce: service still not ready")
                    }
                }, 900L)
                result.success("awaiting_service")
            }

            // Dart 侧算完之后把结果摘要写回悬浮窗状态行
            "setShotStatus" -> {
                val status = call.argument<String>("status") ?: ""
                FloatingService.instance?.setShotStatus(status)
                result.success(null)
            }

            // 把结论正文写回窗口（没有窗口会先建一个）
            "updatePanel" -> {
                val service = FloatingService.instance
                if (service == null) {
                    result.error("no_service", "悬浮服务未启动", null)
                    return
                }
                val title = call.argument<String>("title") ?: "看屏"
                val text = call.argument<String>("text") ?: ""
                service.updatePanelFeedback(title, text)
                result.success(null)
            }

            "stop" -> {
                FloatingService.instance?.stopMonitor()
                stopService()
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    /**
     * 开始实时监测。
     * 参数：left/top/right/bottom（屏幕像素）+ intervalMs。
     * 服务没起来或还没有录屏授权时，先走授权流程，授权回来再自动开。
     */
    private fun startMonitor(call: MethodCall, result: MethodChannel.Result) {
        if (!canDrawOverlays()) {
            result.error("no_permission", "未获得悬浮窗权限", null)
            return
        }
        val l = call.argument<Int>("left") ?: 0
        val t = call.argument<Int>("top") ?: 0
        val r = call.argument<Int>("right") ?: 0
        val b = call.argument<Int>("bottom") ?: 0
        val interval = call.argument<Int>("intervalMs") ?: 2500
        val rect = android.graphics.Rect(l, t, r, b)
        if (rect.width() < 40 || rect.height() < 40) {
            result.error("bad_region", "框选区域太小", null)
            return
        }

        val service = FloatingService.instance
        if (service != null && FloatingService.hasProjection()) {
            service.startMonitor(rect, interval)
            // 内部可能因为授权缺失转成"等待授权"，如实告诉 Dart
            result.success(if (FloatingService.isMonitoring) "started" else "awaiting_permission")
            return
        }

        // 需要先起服务 + 授权
        pendingMonitorRect = rect
        pendingMonitorInterval = interval
        if (FloatingService.hasProjection()) {
            // token 还在但服务被系统回收了：先起服务，再自动接着开监测
            startService()
            resumePendingMonitor(900L)
            result.success("awaiting_service")
            return
        }
        pendingStart = true
        try {
            val mgr = activity.getSystemService(Context.MEDIA_PROJECTION_SERVICE)
                    as MediaProjectionManager
            activity.startActivityForResult(mgr.createScreenCaptureIntent(), REQ_PROJECTION)
            result.success("awaiting_permission")
        } catch (e: Exception) {
            pendingStart = false
            pendingMonitorRect = null
            result.error("projection_failed", "无法发起录屏授权", e.message)
        }
    }

    /** 服务起来后自动接着开监测（授权回来 / 服务被回收两种情况共用） */
    private fun resumePendingMonitor(delayMs: Long) {
        val rect = pendingMonitorRect ?: return
        val interval = pendingMonitorInterval
        main.postDelayed({
            val s = FloatingService.instance
            if (s != null) {
                val ok = s.startMonitor(rect, interval)
                Log.i(TAG, "monitor resumed=$ok")
            } else {
                Log.w(TAG, "monitor resume skipped: service not ready")
            }
            pendingMonitorRect = null
        }, delayMs)
    }

    /** 由 MainActivity 转发 */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ_PROJECTION) return false
        if (resultCode == Activity.RESULT_OK && data != null) {
            FloatingService.saveProjection(resultCode, data)
            if (pendingStart) {
                pendingStart = false
                startService()
                Log.i(TAG, "projection granted, service started")
                // 授权是为了开监测：服务起来后稍等再开监测
                resumePendingMonitor(600L)
            }
        } else {
            pendingStart = false
            pendingMonitorRect = null
            Log.w(TAG, "projection denied by user")
        }
        return true
    }

    // ---------------------------------------------------------------- EventChannel

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    // ---------------------------------------------------------------- 工具

    private fun canDrawOverlays(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Settings.canDrawOverlays(activity)
        } else {
            true
        }

    private fun startService() {
        val intent = Intent(activity, FloatingService::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            activity.startForegroundService(intent)
        } else {
            activity.startService(intent)
        }
    }

    private fun stopService() {
        activity.stopService(Intent(activity, FloatingService::class.java))
    }
}

/**
 * 服务 → 插件的单向桥。用静态回调是因为两者在同一进程，
 * 比广播更简单也更快；进程被杀时一起失效，不存在残留监听。
 *
 * onShot: 单次区域截屏（落盘 PNG 的路径）
 * onFrame: 实时监测的一帧（内存里的 JPEG 字节，不落盘）
 */
object CaptureBridge {
    var onShot: ((String, Int, Int) -> Unit)? = null
    var onFrame: ((ByteArray, Int, Int, Long) -> Unit)? = null

    /** 控制窗里的按钮动作：start / pause / finished / need_region / failed */
    var onPanelState: ((String, Int) -> Unit)? = null
}
