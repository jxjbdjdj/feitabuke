package com.example.chat_insight

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * OCR 原生通道：chat_insight/ocr
 *
 * 方法：
 *   isReady        -> Boolean，模型是否加载成功
 *   recognizeFile  -> {width,height,mock,lines:[{text,conf,x1,y1,x2,y2}]}
 *   version        -> String，引擎与模型版本描述
 *
 * 所有推理都在后台线程跑，结果回主线程返回，避免卡住 Flutter 的 UI 线程。
 */
class OcrPlugin(private val engine: MLKitOcrEngine) : MethodChannel.MethodCallHandler {

    companion object {
        private const val TAG = "OcrPlugin"
        private const val CHANNEL = "chat_insight/ocr"

        /** 单张图最长边上限：超过就采样，防止长截图 OOM */
        private const val MAX_SIDE = 4096
    }

    private val main = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isReady" -> {
                runAsync(result) { engine.init() }
            }

            "version" -> result.success("ML Kit 中文识别 / bundled offline")

            "recognizeFile" -> {
                val path = call.argument<String>("path")
                if (path.isNullOrEmpty()) {
                    result.error("bad_args", "缺少 path 参数", null)
                    return
                }
                runAsync(result) { recognize(path) }
            }

            else -> result.notImplemented()
        }
    }

    private fun <T> runAsync(result: MethodChannel.Result, block: () -> T) {
        Thread {
            try {
                val value = block()
                main.post { result.success(value) }
            } catch (t: Throwable) {
                Log.e(TAG, "async failed", t)
                main.post {
                    result.error("ocr_failed", t.message ?: t.javaClass.simpleName, null)
                }
            }
        }.start()
    }

    private fun recognize(path: String): Map<String, Any> {
        val file = File(path)
        if (!file.exists()) throw IllegalArgumentException("文件不存在：$path")

        val ready = engine.init()
        val bitmap = decodeBounded(file)
            ?: throw IllegalArgumentException("图片解码失败：$path")

        try {
            if (!ready) {
                // 打桩模式：明确告诉 Dart 侧"这不是真识别"，UI 会显示醒目提示
                return mapOf(
                    "width" to bitmap.width,
                    "height" to bitmap.height,
                    "mock" to true,
                    "lines" to emptyList<Map<String, Any>>()
                )
            }

            val lines = engine.recognize(bitmap)
            val list = lines.map {
                mapOf(
                    "text" to it.text,
                    "conf" to it.confidence.toDouble(),
                    "x1" to it.left.toDouble(),
                    "y1" to it.top.toDouble(),
                    "x2" to it.right.toDouble(),
                    "y2" to it.bottom.toDouble()
                )
            }
            return mapOf(
                "width" to bitmap.width,
                "height" to bitmap.height,
                "mock" to false,
                "lines" to list
            )
        } finally {
            bitmap.recycle()
        }
    }

    /**
     * 按最长边 [MAX_SIDE] 做采样解码。
     * 注意：这里如果发生了采样，返回的 width/height 是采样后的尺寸，
     * Dart 侧必须以返回值为准（长截图管线会先切成 <=1600 高的块，通常不会触发）。
     */
    private fun decodeBounded(file: File): Bitmap? {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, opts)
        if (opts.outWidth <= 0 || opts.outHeight <= 0) return null

        var sample = 1
        var longest = maxOf(opts.outWidth, opts.outHeight)
        while (longest / sample > MAX_SIDE) {
            sample *= 2
            longest = maxOf(opts.outWidth / sample, opts.outHeight / sample)
        }

        val decodeOpts = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        return BitmapFactory.decodeFile(file.absolutePath, decodeOpts)
    }
}
