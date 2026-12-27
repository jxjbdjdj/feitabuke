package com.example.chat_insight

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.widget.Toast

/**
 * 透明中转页：只为了拿到一次系统"屏幕录制"授权。
 *
 * 为什么需要它：
 * MediaProjection 的授权弹窗必须由 Activity 用 startActivityForResult 发起，
 * 而我们的悬浮窗是 Service，收不到 onActivityResult。所以用这个没有界面的
 * Activity 中转一下：它自己弹出系统授权窗，拿到结果直接交给 FloatingService。
 *
 * 合规说明：
 * 1. 只有用户在悬浮窗里点了「授权 / 开始 / 抓一帧」才会进到这里，不存在自动触发；
 * 2. 授权窗是系统自己的界面，用户点「立即开始」才生效，App 无法绕过；
 * 3. 这里不抓任何画面，只把系统给的 token 转交给服务。
 */
class ProjectionRequestActivity : Activity() {

    companion object {
        private const val TAG = "ProjRequest"
        private const val REQ = 0x5B01
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        try {
            val mgr = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            startActivityForResult(mgr.createScreenCaptureIntent(), REQ)
        } catch (t: Throwable) {
            Log.e(TAG, "createScreenCaptureIntent failed", t)
            Toast.makeText(this, "无法请求屏幕录制授权", Toast.LENGTH_SHORT).show()
            FloatingService.instance?.onProjectionDenied()
            finish()
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ) return

        val service = FloatingService.instance
        if (resultCode == RESULT_OK && data != null) {
            if (service != null) {
                service.onProjectionGranted(resultCode, data)
            } else {
                // 服务被系统回收了：先把 token 存好，再把服务拉起来
                FloatingService.saveProjection(resultCode, data)
                try {
                    val i = Intent(this, FloatingService::class.java)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(i)
                    } else {
                        startService(i)
                    }
                } catch (t: Throwable) {
                    Log.e(TAG, "restart service failed", t)
                }
            }
        } else {
            service?.onProjectionDenied()
        }
        finish()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }
}
