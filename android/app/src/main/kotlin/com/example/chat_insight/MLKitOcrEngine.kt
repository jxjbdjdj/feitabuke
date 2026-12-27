package com.example.chat_insight

import android.content.Context
import android.graphics.Bitmap
import android.util.Log
import com.google.android.gms.tasks.Tasks
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.Text
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.TextRecognizer
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions
import java.util.concurrent.TimeUnit

/**
 * OCR 引擎：Google ML Kit 文字识别（中文模型，随 APK 打包，完全离线）。
 *
 * 为什么用它而不是 PaddleOCR：
 * PaddleOCR 的 .nb 模型必须在 PC 上用 paddle_lite_opt 转换，体积另算、流程很长；
 * ML Kit 的中文模型是「bundled」版本，直接打进 APK，装完就能用，且同样不出设备。
 * 如果你想换回 PP-OCRv4，把 PaddleOcrEngine 放回来、改掉 OcrPlugin 里的类型即可
 * （项目里保留了 PaddleOcrEngine 源码，见 android/paddle_optional/）。
 *
 * 坐标约定：返回的框是「传进来的那张 bitmap 的像素坐标」，
 * 和 Dart 侧裁剪时用的尺寸一致，不需要再做缩放换算。
 */
class MLKitOcrEngine(private val context: Context) {

    companion object {
        private const val TAG = "MLKitOcr"

        /** 引擎是否可用（初始化没抛异常即为 true） */
        @Volatile
        var ready: Boolean = false
            private set

        /** 单次识别的超时；超长截图切块后每块都应该远小于这个时间 */
        private const val TIMEOUT_SEC = 40L
    }

    data class OcrLine(
        val text: String,
        val confidence: Float,   // -1 表示该引擎没给出置信度
        val left: Float,
        val top: Float,
        val right: Float,
        val bottom: Float
    )

    private var recognizer: TextRecognizer? = null

    /** 初始化识别器。失败时 [ready] 保持 false，通道会回退成"打桩"返回空结果。 */
    @Synchronized
    fun init(): Boolean {
        if (ready && recognizer != null) return true
        return try {
            recognizer = TextRecognition.getClient(
                ChineseTextRecognizerOptions.Builder().build()
            )
            ready = true
            Log.i(TAG, "ML Kit chinese recognizer ready (bundled, offline)")
            true
        } catch (t: Throwable) {
            Log.e(TAG, "init failed", t)
            ready = false
            false
        }
    }

    /**
     * 识别一张图，按阅读顺序（自上而下、自左而右）返回行。
     * 注意：本方法会阻塞等待 ML Kit 的异步结果，必须在线程池里调用，
     * 不能放在主线程（OcrPlugin 已经用 Thread 包住了）。
     */
    @Synchronized
    fun recognize(bitmap: Bitmap): List<OcrLine> {
        val client = recognizer ?: run {
            if (!init()) return emptyList()
            recognizer ?: return emptyList()
        }

        val image = InputImage.fromBitmap(bitmap, 0)
        val result: Text = try {
            Tasks.await(client.process(image), TIMEOUT_SEC, TimeUnit.SECONDS)
        } catch (t: Throwable) {
            Log.e(TAG, "process failed", t)
            return emptyList()
        }

        val lines = ArrayList<OcrLine>(result.textBlocks.size * 3)
        for (block in result.textBlocks) {
            for (line in block.lines) {
                val box = line.boundingBox ?: continue
                val text = line.text.trim()
                if (text.isEmpty() || box.width() <= 0 || box.height() <= 0) continue

                lines.add(
                    OcrLine(
                        text = text,
                        confidence = averageConfidence(line),
                        left = box.left.toFloat(),
                        top = box.top.toFloat(),
                        right = box.right.toFloat(),
                        bottom = box.bottom.toFloat()
                    )
                )
            }
        }
        return sortReadingOrder(lines)
    }

    /**
     * 中文模型经常不返回置信度，此时返回 -1，
     * Dart 侧会把它当作"未知"，不再据此标黄提示（不编造置信度）。
     */
    private fun averageConfidence(line: Text.Line): Float {
        val confs = line.elements.mapNotNull { it.confidence }
        if (confs.isEmpty()) return -1f
        var sum = 0f
        for (c in confs) sum += c
        return sum / confs.size
    }

    /** 纵向中心差 < 半行高视为同一行，行内按 x 升序 */
    private fun sortReadingOrder(lines: List<OcrLine>): List<OcrLine> {
        val sorted = lines.sortedBy { it.top }
        val rows = ArrayList<MutableList<OcrLine>>()
        for (line in sorted) {
            val centerY = (line.top + line.bottom) / 2f
            val halfH = (line.bottom - line.top) / 2f
            val row = rows.firstOrNull { r ->
                val ref = (r[0].top + r[0].bottom) / 2f
                kotlin.math.abs(ref - centerY) < halfH * 0.8f
            }
            if (row != null) row.add(line) else rows.add(mutableListOf(line))
        }
        val out = ArrayList<OcrLine>(lines.size)
        for (row in rows) out.addAll(row.sortedBy { it.left })
        return out
    }

    @Synchronized
    fun release() {
        try {
            recognizer?.close()
        } catch (_: Throwable) {
        }
        recognizer = null
        ready = false
    }
}
