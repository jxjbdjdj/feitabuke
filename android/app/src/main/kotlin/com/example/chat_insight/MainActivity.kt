package com.example.chat_insight

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * 原生入口：注册两条通道。
 *
 * 1. chat_insight/ocr      —— PaddleOCR 离线识别
 * 2. chat_insight/floating —— 悬浮球 + 单次区域截屏（含 events 事件流）
 *
 * 注意：这里不申请任何危险权限，所有权限都由 Dart 侧在用户点击时按需申请，
 * 或跳系统设置页由用户自己开，避免"一装就要一堆权限"。
 */
class MainActivity : FlutterActivity() {

    private lateinit var ocrEngine: MLKitOcrEngine
    private var floatingPlugin: FloatingPlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val messenger = flutterEngine.dartExecutor.binaryMessenger

        // ---- OCR ----
        ocrEngine = MLKitOcrEngine(applicationContext)
        MethodChannel(messenger, "chat_insight/ocr")
            .setMethodCallHandler(OcrPlugin(ocrEngine))

        // ---- 悬浮球 ----
        val floatingChannel = MethodChannel(messenger, "chat_insight/floating")
        val floatingEvents = EventChannel(messenger, "chat_insight/floating/events")
        val plugin = FloatingPlugin(this, floatingEvents)
        floatingPlugin = plugin
        floatingChannel.setMethodCallHandler(plugin)
        floatingEvents.setStreamHandler(plugin)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        // 屏幕录制授权结果必须自己转发，否则 FloatingPlugin 拿不到 token
        val handled = floatingPlugin?.onActivityResult(requestCode, resultCode, data) ?: false
        if (!handled) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun onDestroy() {
        if (::ocrEngine.isInitialized) ocrEngine.release()
        super.onDestroy()
    }
}
