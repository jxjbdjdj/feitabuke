package com.example.chat_insight

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.drawable.GradientDrawable
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.util.DisplayMetrics
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import java.io.File
import java.io.FileOutputStream
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * 悬浮球前台服务。
 *
 * 交互（刻意做成"两步"，杜绝误抓）：
 *   1. 屏幕上一直有个小球，可拖动；
 *   2. 点小球 → 全屏出现半透明遮罩，提示"拖出一个框"；
 *   3. 手指拖出矩形并抬起 → 才真正抓这一帧、只裁这块矩形 → 保存临时 PNG → 通知 Flutter；
 *   4. 抓完立刻释放 VirtualDisplay 和 ImageReader，球继续留着等你下次点。
 *
 * 没有循环采集、没有定时截图、不监听任何系统事件。
 */
class FloatingService : Service() {

    companion object {
        private const val TAG = "FloatingService"
        private const val CHANNEL_ID = "chat_insight_floating"
        private const val NOTIF_ID = 1001

        // 由服务自己维护；FloatingPlugin 只读
        @Volatile
        var isRunning: Boolean = false

        private var projectionCode: Int = 0
        private var projectionData: Intent? = null

        /**
         * 系统给的录屏 token 是**一次性**的：getMediaProjection() 只能用一次，
         * 用过之后再拿同一份 Intent 去换就是 SecurityException。
         * 这也是旧版"抓第二次就提示授权失效"的真正原因。
         */
        @Volatile
        private var tokenUsed: Boolean = false

        /** 正在弹系统授权窗，避免连点拉出好几个弹窗 */
        @Volatile
        private var authPending: Boolean = false

        fun saveProjection(code: Int, data: Intent) {
            projectionCode = code
            projectionData = data
            tokenUsed = false
            authPending = false
        }

        fun markAuthPending(pending: Boolean) {
            authPending = pending
        }

        fun isAuthPending(): Boolean = authPending

        /** 现在还"能直接用"吗：要么手里有活着的 projection，要么有没被用过的 token */
        fun hasProjection(): Boolean {
            if (instance?.isProjectionAlive() == true) return true
            return projectionData != null && !tokenUsed
        }

        /** 彻底作废：token 和实例都不再可用 */
        fun invalidateProjection() {
            projectionData = null
            projectionCode = 0
            tokenUsed = true
        }

        /** 当前是否有服务实例（插件要调用它的框选 / 气泡方法） */
        @Volatile
        var instance: FloatingService? = null
            private set

        /** 是否正在「实时监测」模式（持续抓帧）。停止后必须为 false */
        @Volatile
        var isMonitoring: Boolean = false
            private set
    }

    private lateinit var windowManager: WindowManager
    private val main = Handler(Looper.getMainLooper())

    private var ballView: View? = null
    private var ballParams: WindowManager.LayoutParams? = null
    private var regionView: RegionSelectView? = null

    private var projection: MediaProjection? = null
    private var projectionCallback: MediaProjection.Callback? = null

    /** projection 是否还能用（系统 stop 过就 false） */
    @Volatile
    private var projectionAlive = false

    fun isProjectionAlive(): Boolean = projectionAlive && projection != null

    private var screenW = 0
    private var screenH = 0

    /** 逻辑密度（dp → px 用），例如 2.75 */
    private var dpDensity = 1f

    /** 物理 DPI，给 createVirtualDisplay 用，例如 420 */
    private var densityDpi = 1

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        instance = this
        windowManager = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        readScreenMetrics()
        createChannel()
        startForegroundSafely()
        addBall()
        Log.i(TAG, "service created ${screenW}x$screenH")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // 收到返回 START_NOT_STICKY：进程被杀后不要自动复活，
        // 否则用户会莫名其妙看到一个自己没开的悬浮球。
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        isRunning = false
        isMonitoring = false
        instance = null
        stopMonitorInternal()
        hidePanelInternal()
        hideBubbleInternal()
        removeRegion()
        removeBall()
        releaseProjection()
        super.onDestroy()
        Log.i(TAG, "service destroyed")
    }

    // ---------------------------------------------------------------- 前台通知

    private fun createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val mgr = getSystemService(NotificationManager::class.java)
            if (mgr.getNotificationChannel(CHANNEL_ID) == null) {
                val ch = NotificationChannel(
                    CHANNEL_ID,
                    "悬浮球截屏",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "仅在悬浮球开启时显示，用于随时关闭"
                    setShowBadge(false)
                }
                mgr.createNotificationChannel(ch)
            }
        }
    }

    /** 统一构造前台通知：状态变了只换标题/正文，不重建 channel */
    private fun buildNotification(title: String, text: String): Notification {
        val openIntent = Intent(this, MainActivity::class.java)
        val pi = PendingIntent.getActivity(
            this, 0, openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setContentIntent(pi)
            .setOngoing(true)
            .build()
    }

    /** 只更新通知内容（监测开始/停止时用） */
    private fun notifyText(title: String, text: String) {
        try {
            val mgr = getSystemService(NotificationManager::class.java)
            mgr.notify(NOTIF_ID, buildNotification(title, text))
        } catch (_: Throwable) {
        }
    }

    private fun startForegroundSafely() {
        val notification = buildNotification(
            "悬浮球已开启",
            "停在聊天窗口，点悬浮窗「刷新」看这一屏。点此返回 App。"
        )

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // API 29+ 需要显式声明前台服务类型；34 起 mediaProjection 类型是硬要求
            startForeground(
                NOTIF_ID,
                notification,
                android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            )
        } else {
            startForeground(NOTIF_ID, notification)
        }
    }

    // ---------------------------------------------------------------- 悬浮球

    private fun addBall() {
        if (ballView != null) return
        val size = (52 * dpDensity).toInt()

        val ball = FrameLayout(this)
        val bg = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(Color.parseColor("#E63E5B9B"))
            setStroke((1.5f * dpDensity).toInt(), Color.parseColor("#66FFFFFF"))
        }
        ball.background = bg

        val label = TextView(this).apply {
            text = "窗"
            setTextColor(Color.WHITE)
            textSize = 15f
            gravity = Gravity.CENTER
        }
        ball.addView(label, FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.MATCH_PARENT,
            FrameLayout.LayoutParams.MATCH_PARENT
        ))

        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        else
            @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE

        val params = WindowManager.LayoutParams(
            size, size, type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = screenW - size - (10 * dpDensity).toInt()
            y = (screenH * 0.35f).toInt()
        }

        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        var moved = false

        ball.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    startX = params.x
                    startY = params.y
                    moved = false
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - downX
                    val dy = event.rawY - downY
                    if (abs(dx) > 8 || abs(dy) > 8) moved = true
                    params.x = (startX + dx).toInt().coerceIn(0, max(0, screenW - size))
                    params.y = (startY + dy).toInt().coerceIn(0, max(0, screenH - size))
                    try {
                        windowManager.updateViewLayout(ball, params)
                    } catch (_: Exception) {
                    }
                }
                MotionEvent.ACTION_UP -> {
                    if (!moved) {
                        // 小球只做一件事：打开 / 展开反馈窗。
                        // 原先"框选 -> 抬手抓一帧"的独立截屏流程已取消，
                        // 截屏统一走窗口里的「长截屏」模式。
                        if (panelView == null) {
                            showPanel()
                        } else {
                            setCollapsedInternal(false)
                        }
                    }
                }
            }
            true
        }

        try {
            windowManager.addView(ball, params)
            ballView = ball
            ballParams = params
        } catch (t: Throwable) {
            Log.e(TAG, "addBall failed", t)
        }
    }

    private fun removeBall() {
        ballView?.let {
            try {
                windowManager.removeView(it)
            } catch (_: Exception) {
            }
        }
        ballView = null
        ballParams = null
    }

    // ---------------------------------------------------------------- 区域选择

    /**
     * 弹出全屏框选遮罩。
     * [onRect] 不为空时把矩形交回调用方（实时监测用），否则按"单次截屏"流程走。
     */
    private fun showRegionSelector(onRect: ((Rect?) -> Unit)? = null) {
        if (regionView != null) return
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        else
            @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            type,
            // 需要接收触摸，所以不能 NOT_TOUCHABLE；
            // 用 LAYOUT_IN_SCREEN 覆盖状态栏区域，否则顶部聊天内容选不到
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                    WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
        }

        val view = RegionSelectView(this) { rect ->
            removeRegion()
            if (onRect != null) {
                onRect(rect)
            } else if (rect != null && rect.width() > 40 && rect.height() > 30) {
                captureRegion(rect)
            }
        }

        try {
            windowManager.addView(view, params)
            regionView = view
        } catch (t: Throwable) {
            Log.e(TAG, "addRegion failed", t)
        }
    }

    private fun removeRegion() {
        regionView?.let {
            try {
                windowManager.removeView(it)
            } catch (_: Exception) {
            }
        }
        regionView = null
    }

    // ---------------------------------------------------------------- 抓一帧

    private fun captureRegion(rect: Rect) {
        // 没有活着的 projection 就先要授权（能复用就直接复用，不再让用户重复点）
        if (!ensureProjection()) {
            Log.i(TAG, "captureRegion: projection not ready, requesting auth")
            lastRegion = Rect(rect)
            requestProjectionFor("shot", rect)
            return
        }

        try {
            val reader = ImageReader.newInstance(screenW, screenH, PixelFormat.RGBA_8888, 2)
            val virtualDisplay: VirtualDisplay? = projection?.createVirtualDisplay(
                "chat_insight_capture",
                screenW, screenH, densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                reader.surface, null, main
            )

            if (virtualDisplay == null) {
                reader.close()
                Log.e(TAG, "createVirtualDisplay failed")
                return
            }

            val handled = booleanArrayOf(false)
            reader.setOnImageAvailableListener({ r ->
                if (handled[0]) return@setOnImageAvailableListener
                handled[0] = true

                val image = r.acquireLatestImage()
                if (image == null) {
                    cleanupCapture(r, virtualDisplay)
                    return@setOnImageAvailableListener
                }
                try {
                    val bitmap = imageToBitmap(image)
                    image.close()

                    val safe = Rect(
                        rect.left.coerceIn(0, bitmap.width - 1),
                        rect.top.coerceIn(0, bitmap.height - 1),
                        rect.right.coerceIn(1, bitmap.width),
                        rect.bottom.coerceIn(1, bitmap.height)
                    )
                    if (safe.width() <= 0 || safe.height() <= 0) {
                        bitmap.recycle()
                        return@setOnImageAvailableListener
                    }

                    val cropped = Bitmap.createBitmap(bitmap, safe.left, safe.top, safe.width(), safe.height())
                    bitmap.recycle()

                    val path = saveBitmap(cropped)
                    val w = cropped.width
                    val h = cropped.height
                    cropped.recycle()

                    if (path != null) {
                        CaptureBridge.onShot?.invoke(path, w, h)
                    }
                } catch (t: Throwable) {
                    Log.e(TAG, "capture failed", t)
                } finally {
                    cleanupCapture(r, virtualDisplay)
                }
            }, main)
        } catch (t: Throwable) {
            Log.e(TAG, "captureRegion failed", t)
        }
    }

    /** 抓完必须立刻释放，否则 VirtualDisplay 会一直占着编码器 */
    private fun cleanupCapture(reader: ImageReader, display: VirtualDisplay?) {
        try {
            display?.release()
        } catch (_: Exception) {
        }
        try {
            reader.setOnImageAvailableListener(null, null)
            reader.close()
        } catch (_: Exception) {
        }
    }

    private fun imageToBitmap(image: android.media.Image): Bitmap {
        val plane = image.planes[0]
        val pixelStride = plane.pixelStride
        val rowStride = plane.rowStride
        val rowPadding = rowStride - pixelStride * image.width

        val bmpW = image.width + rowPadding / pixelStride
        val bmp = Bitmap.createBitmap(bmpW, image.height, Bitmap.Config.ARGB_8888)
        bmp.copyPixelsFromBuffer(plane.buffer)
        return if (bmpW != image.width) {
            val cropped = Bitmap.createBitmap(bmp, 0, 0, image.width, image.height)
            bmp.recycle()
            cropped
        } else {
            bmp
        }
    }

    private fun saveBitmap(bitmap: Bitmap): String? {
        return try {
            val dir = File(cacheDir, "floating")
            if (!dir.exists()) dir.mkdirs()
            val file = File(dir, "shot_${System.currentTimeMillis()}.png")
            FileOutputStream(file).use { out ->
                bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
            }
            file.absolutePath
        } catch (t: Throwable) {
            Log.e(TAG, "saveBitmap failed", t)
            null
        }
    }

    /**
     * 释放 projection。
     * clearToken=true：连 token 一起作废（用户点了「结束」，或系统已经 stop 过）；
     * clearToken=false：只丢实例，token 还留着（一般用不上，token 本来就是一次的）。
     */
    private fun releaseProjection(clearToken: Boolean = true) {
        try {
            val cb = projectionCallback
            if (cb != null) projection?.unregisterCallback(cb)
        } catch (_: Exception) {
        }
        try {
            if (projectionAlive) projection?.stop()
        } catch (_: Exception) {
        }
        projection = null
        projectionCallback = null
        projectionAlive = false
        if (clearToken) invalidateProjection()
    }

    /** 拿一份能用的 MediaProjection：能复用就复用，绝不再拿用过的 token 去换 */
    private fun ensureProjection(): Boolean {
        if (isProjectionAlive()) return true
        val data = projectionData
        if (data == null || tokenUsed) {
            Log.i(TAG, "ensureProjection: no usable token (hasData=${data != null}, used=$tokenUsed)")
            return false
        }
        return try {
            val mgr = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            val p = mgr.getMediaProjection(projectionCode, data)
            if (p == null) {
                Log.e(TAG, "ensureProjection: getMediaProjection returned null")
                invalidateProjection()
                return false
            }
            tokenUsed = true
            projection = p
            projectionCallback = object : MediaProjection.Callback() {
                override fun onStop() {
                    Log.i(TAG, "projection stopped by system")
                    projectionAlive = false
                    projection = null
                    projectionCallback = null
                    // 系统停了（用户从状态栏关掉、或系统回收），token 也随之作废
                    invalidateProjection()
                    main.post {
                        stopMonitorInternal()
                        onProjectionLost()
                    }
                }
            }
            p.registerCallback(projectionCallback!!, main)
            projectionAlive = true
            true
        } catch (t: Throwable) {
            Log.e(TAG, "ensureProjection failed", t)
            invalidateProjection()
            false
        }
    }

    private fun readScreenMetrics() {
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val b = wm.currentWindowMetrics.bounds
            screenW = b.width()
            screenH = b.height()
        } else {
            val dm = DisplayMetrics()
            @Suppress("DEPRECATION")
            wm.defaultDisplay.getRealMetrics(dm)
            screenW = dm.widthPixels
            screenH = dm.heightPixels
        }
        dpDensity = resources.displayMetrics.density
        densityDpi = resources.displayMetrics.densityDpi
    }

    // ---------------------------------------------------------------- 实时监测（滚动长截屏）

    /*
     * 合规说明（改这里之前先读）：
     * 1. 只有用户在 App 里点「开始监测」之后才会持续抓帧，停止完全由用户控制；
     * 2. 抓到的帧只裁「用户自己框出来的那块矩形」，不保存整屏，也不落盘；
     * 3. 帧以 JPEG 字节交给 Dart 做离线 OCR，识别完就丢，不写任何服务端；
     * 4. 全程有前台常驻通知 + 系统录屏图标，不存在静默采集；
     * 5. 不申请无障碍服务，不注入、不滚动别人的界面 —— 滚动是用户自己用手指滑的。
     */

    private var monitorDisplay: VirtualDisplay? = null
    private var monitorReader: ImageReader? = null
    private var monitorThread: HandlerThread? = null
    private var monitorHandler: Handler? = null
    private var monitorRegion: Rect = Rect()
    private var monitorIntervalMs: Int = 2500
    private var frameBusy = false
    private var lastFrameSig: Long = 0L

    /** 长截屏模式：连续抓帧，画面静止若干帧后自动收尾 */
    private var longShotMode = false
    private var longShotStatic = 0

    /** 让 Dart 先框一次区域（监测期间不弹遮罩，只框一次） */
    fun pickRegion(cb: (Rect?) -> Unit) {
        main.post { showRegionSelector(cb) }
    }

    fun startMonitor(rect: Rect, intervalMs: Int): Boolean {
        stopMonitorInternal()

        // 没授权就先弹授权，回来以后自动接着开（不再让用户回 App 重来一遍）
        if (!ensureProjection()) {
            Log.i(TAG, "startMonitor: need auth first")
            lastRegion = Rect(rect)
            requestProjectionFor("monitor", rect, intervalMs)
            return true
        }

        monitorRegion = Rect(rect)
        lastRegion = Rect(rect)
        monitorIntervalMs = intervalMs.coerceIn(800, 15000)
        monitorIntervalMsForPanel = monitorIntervalMs
        lastFrameSig = 0L
        monitorFrames = 0

        return try {
            val pj = projection ?: return false
            val reader = ImageReader.newInstance(screenW, screenH, PixelFormat.RGBA_8888, 2)
            val display = pj.createVirtualDisplay(
                "chat_insight_monitor",
                screenW, screenH, densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                reader.surface, null, main
            )
            if (display == null) {
                reader.close()
                Log.e(TAG, "monitor createVirtualDisplay failed")
                return false
            }
            monitorReader = reader
            monitorDisplay = display

            val ht = HandlerThread("chat_insight_monitor")
            ht.start()
            monitorThread = ht
            val h = Handler(ht.looper)
            monitorHandler = h

            isMonitoring = true
            refreshPanelStatus()
            notifyText("实时监测中", "每 ${monitorIntervalMs / 1000.0} 秒抓一次你框的区域，点小球可立即刷新，随时可在 App 内停止。")
            h.postDelayed(object : Runnable {
                override fun run() {
                    if (!isMonitoring) return
                    grabFrame()
                    h.postDelayed(this, monitorIntervalMs.toLong())
                }
            }, 300L)
            Log.i(TAG, "monitor started interval=$monitorIntervalMs region=$monitorRegion")
            true
        } catch (t: Throwable) {
            Log.e(TAG, "startMonitor failed", t)
            stopMonitorInternal()
            false
        }
    }

    /** 用户点小球：立刻补抓一帧 */
    private fun grabFrameNow() {
        val h = monitorHandler
        if (h != null) h.post { grabFrame() } else grabFrame()
    }

    fun stopMonitor(): Boolean {
        main.post { stopMonitorInternal() }
        return true
    }

    private fun stopMonitorInternal() {
        if (!isMonitoring && monitorReader == null && monitorDisplay == null) return
        isMonitoring = false
        try {
            monitorDisplay?.release()
        } catch (_: Exception) {
        }
        try {
            monitorReader?.close()
        } catch (_: Exception) {
        }
        monitorDisplay = null
        monitorReader = null
        try {
            monitorThread?.quitSafely()
        } catch (_: Exception) {
        }
        monitorThread = null
        monitorHandler = null
        lastFrameSig = 0L
        refreshPanelStatus()
        if (isRunning) {
            notifyText("悬浮球已开启", "点小球 → 拖出聊天区域 → 自动识别。点此返回 App。")
        }
        Log.i(TAG, "monitor stopped")
    }

    /** 抓一帧、只裁用户框的区域、压缩成 JPEG 交给 Dart */
    private fun grabFrame() {
        val reader = monitorReader ?: return
        if (frameBusy) return
        frameBusy = true
        var image: android.media.Image? = null
        try {
            image = reader.acquireLatestImage() ?: return
            val full = imageToBitmap(image)
            image.close()
            image = null

            val r = monitorRegion
            val safe = Rect(
                r.left.coerceIn(0, full.width - 1),
                r.top.coerceIn(0, full.height - 1),
                r.right.coerceIn(1, full.width),
                r.bottom.coerceIn(1, full.height)
            )
            if (safe.width() < 30 || safe.height() < 30) {
                full.recycle()
                return
            }
            val cropped = Bitmap.createBitmap(full, safe.left, safe.top, safe.width(), safe.height())
            full.recycle()

            // 内容没变就不重复送 OCR：省电，也避免同一屏反复识别
            val sig = signatureOf(cropped)
            if (sig == lastFrameSig) {
                cropped.recycle()
                // 长截屏模式下，画面连续静止说明用户已经滑到头了 → 自动收尾
                if (longShotMode) {
                    longShotStatic++
                    if (longShotStatic >= 3) main.post { finishLongShot() }
                }
                return
            }
            lastFrameSig = sig
            longShotStatic = 0

            val out = java.io.ByteArrayOutputStream()
            cropped.compress(Bitmap.CompressFormat.JPEG, 72, out)
            val bytes = out.toByteArray()
            out.close()
            val w = cropped.width
            val h = cropped.height
            cropped.recycle()

            monitorFrames++
            if (monitorFrames % 3 == 1) refreshPanelStatus()
            CaptureBridge.onFrame?.invoke(bytes, w, h, System.currentTimeMillis())
        } catch (t: Throwable) {
            Log.e(TAG, "grabFrame failed", t)
        } finally {
            try {
                image?.close()
            } catch (_: Exception) {
            }
            frameBusy = false
        }
    }

    /** 长截屏收尾：停抓帧、把结果交给 Dart 合并入库 */
    private fun finishLongShot() {
        if (!longShotMode) return
        longShotMode = false
        longShotStatic = 0
        stopMonitorInternal()
        setPanelHint("长截屏结束，本次接了 $monitorFrames 屏。\n"
                + "识别结果在 App 的「实时监测」页里，可以校对后导入。")
        CaptureBridge.onPanelState?.invoke("longshot_done", monitorFrames)
        refreshPanelStatus()
    }

    /** 稀疏采样生成指纹，用来判断"这一帧和上一帧是否一样" */
    private fun signatureOf(bmp: Bitmap): Long {
        var h = 1125899906842597L
        val stepX = max(1, bmp.width / 24)
        val stepY = max(1, bmp.height / 32)
        var y = 0
        while (y < bmp.height) {
            var x = 0
            while (x < bmp.width) {
                h = h * 31 + bmp.getPixel(x, y)
                x += stepX
            }
            y += stepY
        }
        return h
    }

    // ---------------------------------------------------------------- 悬浮结果气泡

    private var bubbleView: View? = null
    private var bubbleParams: WindowManager.LayoutParams? = null
    private var bubbleTitle: TextView? = null
    private var bubbleBody: TextView? = null

    /** 在聊天界面上浮一张小卡片：对方说了啥 / 意图 / 一句建议 */
    fun showBubble(title: String, text: String) {
        main.post {
            // 有常驻控制窗时，反馈直接进窗口（保留、可回看），不再弹一次性气泡
            if (panelView != null) {
                updatePanelFeedback(title, text)
                return@post
            }
            try {
                if (bubbleView == null) buildBubble()
                val v = bubbleView ?: return@post
                bubbleTitle?.text = title
                bubbleBody?.text = text
                v.visibility = View.VISIBLE
            } catch (t: Throwable) {
                Log.e(TAG, "showBubble failed", t)
            }
        }
    }

    fun hideBubble() = hideBubbleInternal()

    private fun hideBubbleInternal() {
        bubbleView?.let {
            try {
                windowManager.removeView(it)
            } catch (_: Exception) {
            }
        }
        bubbleView = null
        bubbleParams = null
        bubbleTitle = null
        bubbleBody = null
    }

    private fun buildBubble() {
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        else
            @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE

        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(
                (12 * dpDensity).toInt(), (10 * dpDensity).toInt(),
                (12 * dpDensity).toInt(), (10 * dpDensity).toInt()
            )
            background = GradientDrawable().apply {
                cornerRadius = 14 * dpDensity
                setColor(Color.parseColor("#F21F2430"))
                setStroke((1 * dpDensity).toInt(), Color.parseColor("#334C8DFF"))
            }
        }

        val title = TextView(this).apply {
            text = "实时分析"
            setTextColor(Color.parseColor("#8FB4FF"))
            textSize = 12f
        }
        val body = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 13f
            setLineSpacing(2f * dpDensity, 1f)
            maxLines = 10
            ellipsize = android.text.TextUtils.TruncateAt.END
            setPadding(0, (4 * dpDensity).toInt(), 0, 0)
        }

        card.addView(title)
        card.addView(body)

        // 拖动：按住移动即可挪开；轻点复制内容；长按关闭
        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        var moved = false

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = (12 * dpDensity).toInt()
            y = (90 * dpDensity).toInt()
        }

        card.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    startX = params.x
                    startY = params.y
                    moved = false
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - downX
                    val dy = event.rawY - downY
                    if (abs(dx) > 12 || abs(dy) > 12) moved = true
                    if (moved) {
                        params.x = (startX + dx).toInt().coerceIn(-40, max(-40, screenW - 60))
                        params.y = (startY + dy).toInt().coerceIn(0, max(0, screenH - 60))
                        try {
                            windowManager.updateViewLayout(card, params)
                        } catch (_: Exception) {
                        }
                    }
                }
                MotionEvent.ACTION_UP -> {
                    if (!moved) copyBubbleText()
                }
            }
            true
        }
        card.setOnLongClickListener {
            hideBubbleInternal()
            true
        }

        try {
            windowManager.addView(card, params)
            bubbleView = card
            bubbleParams = params
            bubbleTitle = title
            bubbleBody = body
        } catch (t: Throwable) {
            Log.e(TAG, "addBubble failed", t)
        }
    }

    private fun copyBubbleText() {
        try {
            val text = bubbleBody?.text?.toString().orEmpty()
            if (text.isEmpty()) return
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager
            cm.setPrimaryClip(android.content.ClipData.newPlainText("chat_insight", text))
            notifyText("已复制", "分析结果已复制到剪贴板，可以直接粘贴到聊天框。")
        } catch (t: Throwable) {
            Log.e(TAG, "copyBubbleText failed", t)
        }
    }

    // ---------------------------------------------------------------- 屏幕录制授权入口

    /*
     * 为什么要单独做这一段：
     * 系统给的录屏 token 只能用一次（Android 14 起更严格），
     * 旧版把 token 存下来反复 getMediaProjection，第二次就必然抛 SecurityException，
     * 表现就是"一抓就提示授权失效"。
     * 现在改成：token 只用一次、projection 常驻复用；失效时由窗口里的「授权」按钮
     * 拉一个透明中转 Activity 重新走系统弹窗，不用再回 App 主界面。
     */

    private var pendingAction: String? = null      // monitor / shot / none
    private var pendingRegion: Rect? = null
    private var pendingInterval = 2500

    /** 从悬浮窗直接请求授权 */
    fun requestProjectionFor(action: String, rect: Rect? = null, intervalMs: Int = 2500) {
        if (isAuthPending()) {
            Log.i(TAG, "auth already pending, ignore duplicate request")
            return
        }
        pendingAction = action
        pendingRegion = rect ?: lastRegion
        pendingInterval = intervalMs.coerceIn(800, 15000)
        markAuthPending(true)

        if (panelView == null) showPanel()
        setPanelHint("正在请求屏幕录制授权…\n系统弹窗底部的按钮通常是「开始录制」，"
                + "部分机型写作「立即开始」或「允许」，点它就对了。")
        refreshPanelStatus()
        CaptureBridge.onPanelState?.invoke("need_auth", monitorFrames)

        main.post {
            try {
                startActivity(
                    Intent(this, ProjectionRequestActivity::class.java).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
                    }
                )
            } catch (t: Throwable) {
                Log.e(TAG, "launch auth activity failed", t)
                markAuthPending(false)
                setPanelHint("打不开系统授权页。\n请回到 App → 实时监测 → 重新点一次开始。")
                CaptureBridge.onPanelState?.invoke("failed", monitorFrames)
                refreshPanelStatus()
            }
        }
    }

    /** ProjectionRequestActivity 拿到授权后回调到这里 */
    fun onProjectionGranted(code: Int, data: Intent) {
        saveProjection(code, data)
        main.post {
            val action = pendingAction
            val region = pendingRegion ?: lastRegion
            val interval = pendingInterval
            pendingAction = null
            pendingRegion = null

            CaptureBridge.onPanelState?.invoke("auth_ok", monitorFrames)
            when (action) {
                "monitor" -> if (region != null) {
                    monitorFrames = 0
                    startMonitor(region, interval)
                    if (isMonitoring) {
                        setPanelHint("监测中：对方发来新消息时，这里会自动刷新意图和一句建议。")
                    }
                }
                "shot" -> captureOnce() // 走 captureOnce 才会把悬浮窗先藏起来
                else -> setPanelHint("已授权。停到聊天窗口，点「刷新」抓这一屏。")
            }
            refreshPanelStatus()
        }
    }

    fun onProjectionDenied() {
        main.post {
            pendingAction = null
            markAuthPending(false)
            CaptureBridge.onPanelState?.invoke("auth_denied", monitorFrames)
            setPanelHint("你取消了屏幕录制授权。\n抓屏必须有这个授权，系统不允许 App 自己绕过。点「刷新」可以再来一次。")
            refreshPanelStatus()
        }
    }

    /** 系统把 projection 收走了（用户从状态栏停止录屏 / 系统回收） */
    fun onProjectionLost() {
        main.post {
            markAuthPending(false)
            CaptureBridge.onPanelState?.invoke("auth_lost", monitorFrames)
            setPanelHint("屏幕录制授权被系统收回了。\n点「刷新」，会重新要一次授权，之后一直复用。")
            refreshPanelStatus()
        }
    }

    // ---------------------------------------------------------------- 悬浮控制窗（截屏已集成进来）

    /*
     * 这一版的窗口：
     * · 截屏入口全部在窗里：框选 / 抓一帧 / 开始 / 暂停 / 结束 / 授权 / 复制；
     * · 点击「—」可以缩成一颗小胶囊，只显示状态，点一下再展开；
     * · 状态行明确区分 未授权 / 等待授权 / 已授权待开始 / 监测中 / 授权失效，
     *   不会再出现"点了一下没反应、只弹一句授权失效"的情况。
     */

    private var panelView: LinearLayout? = null
    private var panelParams: WindowManager.LayoutParams? = null
    private var panelStatus: TextView? = null
    private var panelBody: TextView? = null

    /** 「刷新」按钮（v0.13.0 唯一的主按钮：抓一次全屏） */
    private var panelRefreshBtn: TextView? = null

    /**
     * 最近一次刷新的结果摘要，直接显示在状态行。
     * 由 Dart 侧算完推回来（"已抓 4 条 · 14:32" / "这屏不像聊天页"）。
     * 空串表示这一轮还没抓过。
     */
    private var lastShotStatus = ""

    private var panelPill: LinearLayout? = null
    private var pillParams: WindowManager.LayoutParams? = null
    private var pillText: TextView? = null
    private var collapsed = false

    /** 最近一次抓取区域。v0.13.0 起固定是整屏，保留是因为授权回调要带着它重放 */
    private var lastRegion: Rect? = null
    private var monitorFrames = 0
    private var monitorIntervalMsForPanel = 2500
    private var lastHint = ""

    fun hasPanel(): Boolean = panelView != null || panelPill != null

    fun showPanel() {
        main.post {
            buildPanelIfNeeded()
            if (collapsed) addPill(panelParams?.x ?: (screenW / 4), panelParams?.y ?: (60 * dpDensity).toInt())
            refreshPanelStatus()
        }
    }

    fun hidePanel() {
        main.post { hidePanelInternal() }
    }

    fun collapsePanel() {
        main.post { setCollapsedInternal(true) }
    }

    fun expandPanel() {
        main.post { setCollapsedInternal(false) }
    }

    private fun hidePanelInternal() {
        removePill()
        panelView?.let {
            try {
                windowManager.removeView(it)
            } catch (_: Exception) {
            }
        }
        panelView = null
        panelParams = null
        panelStatus = null
        panelBody = null
        panelRefreshBtn = null
        collapsed = false
    }

    /** 窗口里显示的最新反馈（Dart 分析完推过来） */
    fun updatePanelFeedback(title: String, text: String) {
        main.post {
            // 用户已经把面板关掉了，就不要再把它变出来。
            // 之前这里无条件 buildPanelIfNeeded()，所以点 ✕ 之后下一次抓完又自己冒出来，
            // 用户的原话是"应用在运行时是没办法关闭的"。面板的开关权归用户：
            // 要重新打开，从 App 里点「看屏幕（叫出悬浮窗）」。
            if (panelView == null) {
                lastHint = text
            } else {
                setPanelHint(text)
            }
        }
    }

    private fun setPanelHint(text: String) {
        lastHint = text
        panelBody?.text = text
    }

    private fun refreshPanelStatus() {
        val authed = hasProjection()
        val text = when {
            isAuthPending() -> "等待授权 · 去系统弹窗点「立即开始」"
            lastShotStatus.isNotEmpty() -> lastShotStatus
            isMonitoring -> "连续监测中 · 已抓 $monitorFrames 帧"
            authed -> "已授权 · 点「刷新」抓这一屏"
            else -> "点「刷新」开始，第一次要授权录屏"
        }
        panelStatus?.text = text
        panelStatus?.background = null
        panelStatus?.setTextColor(
            if (lastShotStatus.isNotEmpty() && !lastShotStatus.startsWith("这屏不像"))
                Color.parseColor("#7FDCAB")
            else Color.parseColor("#8AA0B8")
        )
        panelStatus?.setPadding(0, (4 * dpDensity).toInt(), 0, (4 * dpDensity).toInt())

        pillText?.text = when {
            isAuthPending() -> "待授权"
            isMonitoring -> "监测中 $monitorFrames"
            lastShotStatus.startsWith("已抓") -> "已刷新"
            authed -> "可刷新"
            else -> "未授权"
        }

        // 授权没下来的时候刷新按钮压暗，但仍然可点（点击会重新拉授权）
        panelRefreshBtn?.alpha = if (isAuthPending()) 0.5f else 1f
    }

    /**
     * 悬浮窗上只有三个动作：刷新 / 收起 / 关闭，加一个复制。
     *
     * v0.13.0 之前这里是 框选 / 开始 / 暂停 / 取消 / 长截屏 / 结束 六档状态机。
     * 用户评价框选「比较鸡肋，应该是整个页面」，连续监测也不是他要的，
     * 所以整个状态机拆掉，只留"抓一次、看一眼"这个动作。
     * 底层 startMonitor / stopMonitor 仍在（FloatingPlugin 还能调），只是窗口不再暴露。
     */
    private fun panelAction(action: String) {
        when (action) {
            "refresh" -> doRefresh()
            "auth" -> {
                if (isAuthPending()) return
                requestProjectionFor("shot", screenRect())
            }
            "collapse" -> setCollapsedInternal(true)
            "close" -> hidePanelInternal()
            "copy" -> copyPanelText()
        }
    }

    /** 整屏矩形。注意要现取，屏幕旋转后 screenW/screenH 会变 */
    private fun screenRect(): Rect = Rect(0, 0, screenW, screenH)

    /**
     * 用户点「刷新」：抓一帧整屏。
     * 抓完通过 CaptureBridge.onShot 交给 Dart 侧识别 + 分析，结果再推回面板。
     * 没授权时 captureRegion 内部会自己拉授权，授权回来后自动重放这一次抓取。
     */
    private fun doRefresh() {
        if (isAuthPending()) {
            setPanelHint("系统授权弹窗还开着。\n在弹窗底部点「立即开始」或「允许」，授权过了会自动抓这一屏。")
            return
        }
        setPanelHint("正在看这一屏…")
        lastShotStatus = ""
        refreshPanelStatus()
        captureOnce()
    }

    /**
     * 抓一帧整屏。给窗口按钮和 Dart 侧（"看屏幕"入口）共用。
     * 内部会处理授权：没有授权就先拉授权，回调里按 pendingAction="shot" 重放。
     *
     * 关键：抓的是整屏，悬浮窗自己也在这一屏里。如果直接抓，面板上的
     * 「刷新 / 收起 / 关闭」会被 OCR 认成聊天内容，而且会挡住真实消息。
     * 所以先把窗口从 WindowManager 摘掉，抓完再加回来（不销毁视图，状态不丢）。
     */
    fun captureOnce() {
        val rect = screenRect()
        lastRegion = rect
        val restore = detachOverlays()
        // 200ms 让合成器把悬浮窗那层真正刷掉，再抓；抓完 450ms 恢复。
        main.postDelayed({
            captureRegion(rect)
            main.postDelayed({ restore() }, 450L)
        }, 200L)
    }

    /** 把悬浮窗/胶囊临时摘下来，返回一个"装回去"的闭包。字段都保留，所以不会丢状态 */
    private fun detachOverlays(): () -> Unit {
        val root = panelView
        val params = panelParams
        val pill = panelPill
        val pillP = pillParams
        try {
            if (root != null && root.parent != null) windowManager.removeView(root)
        } catch (_: Exception) {
        }
        try {
            if (pill != null && pill.parent != null) windowManager.removeView(pill)
        } catch (_: Exception) {
        }
        return {
            try {
                if (root != null && root.parent == null) windowManager.addView(root, params)
            } catch (_: Exception) {
            }
            try {
                if (pill != null && pill.parent == null) windowManager.addView(pill, pillP)
            } catch (_: Exception) {
            }
        }
    }

    /** Dart 侧算完之后把结果摘要写回状态行 */
    fun setShotStatus(status: String) {
        main.post {
            lastShotStatus = status
            refreshPanelStatus()
        }
    }

    private fun copyPanelText() {
        try {
            val text = panelBody?.text?.toString().orEmpty()
            if (text.isEmpty()) return
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager
            cm.setPrimaryClip(android.content.ClipData.newPlainText("chat_insight", text))
            notifyText("已复制", "反馈内容已复制到剪贴板。")
        } catch (_: Throwable) {
        }
    }

    // ---- 缩成小胶囊 / 再展开

    private fun setCollapsedInternal(v: Boolean) {
        if (v) {
            if (panelView == null) buildPanelIfNeeded()
            val root = panelView ?: return
            val params = panelParams ?: return
            try {
                windowManager.removeView(root)
            } catch (_: Exception) {
            }
            collapsed = true
            addPill(params.x, params.y)
            CaptureBridge.onPanelState?.invoke("collapsed", monitorFrames)
        } else {
            removePill()
            collapsed = false
            val root = panelView ?: return
            val params = panelParams ?: return
            try {
                if (root.parent == null) windowManager.addView(root, params)
            } catch (t: Throwable) {
                Log.e(TAG, "expandPanel failed", t)
            }
            CaptureBridge.onPanelState?.invoke("expanded", monitorFrames)
        }
        refreshPanelStatus()
    }

    private fun addPill(x: Int, y: Int) {
        if (pillParams == null) {
            val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            else
                @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE

            val pill = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(
                    (12 * dpDensity).toInt(), (7 * dpDensity).toInt(),
                    (12 * dpDensity).toInt(), (7 * dpDensity).toInt()
                )
                background = GradientDrawable().apply {
                    cornerRadius = 20 * dpDensity
                    setColor(Color.parseColor("#F21B1F28"))
                    setStroke((1.5f * dpDensity).toInt(), Color.parseColor("#885B8DEF"))
                }
                setOnClickListener { setCollapsedInternal(false) }
            }
            val dot = TextView(this).apply {
                text = "●"
                textSize = 12f
                setTextColor(Color.parseColor("#5B8DEF"))
            }
            val label = TextView(this).apply {
                text = "未授权"
                textSize = 12f
                setTextColor(Color.WHITE)
                setPadding((6 * dpDensity).toInt(), 0, 0, 0)
            }
            pill.addView(dot)
            pill.addView(label)

            val params = WindowManager.LayoutParams(
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                type,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                        WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                PixelFormat.TRANSLUCENT
            ).apply {
                gravity = Gravity.TOP or Gravity.START
                this.x = x
                this.y = y
            }

            var downX = 0f
            var downY = 0f
            var startX = 0
            var startY = 0
            var moved = false
            pill.setOnTouchListener { _, event ->
                when (event.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        downX = event.rawX
                        downY = event.rawY
                        startX = params.x
                        startY = params.y
                        moved = false
                    }
                    MotionEvent.ACTION_MOVE -> {
                        val dx = event.rawX - downX
                        val dy = event.rawY - downY
                        if (abs(dx) > 8 * dpDensity || abs(dy) > 8 * dpDensity) moved = true
                        params.x = (startX + dx).toInt().coerceIn(0, max(0, screenW - (120 * dpDensity).toInt()))
                        params.y = (startY + dy).toInt().coerceIn(0, max(0, screenH - (80 * dpDensity).toInt()))
                        try {
                            windowManager.updateViewLayout(pill, params)
                        } catch (_: Exception) {
                        }
                    }
                    MotionEvent.ACTION_UP -> {
                        // 拖动后松手不触发点击展开，避免"想挪一下结果展开了"
                        pillParams?.let {
                            panelParams?.x = params.x
                            panelParams?.y = params.y
                        }
                    }
                }
                moved
            }

            panelPill = pill
            pillParams = params
            pillText = label
        }
        val pill = panelPill ?: return
        val params = pillParams ?: return
        params.x = x
        params.y = y
        try {
            if (pill.parent == null) windowManager.addView(pill, params)
        } catch (t: Throwable) {
            Log.e(TAG, "addPill failed", t)
        }
    }

    private fun removePill() {
        panelPill?.let {
            try {
                windowManager.removeView(it)
            } catch (_: Exception) {
            }
        }
        panelPill = null
        pillParams = null
        pillText = null
    }

    // ---- 大窗构建

    private fun buildPanelIfNeeded() {
        if (panelView != null) return

        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        else
            @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE

        val panelW = min(screenW - (24 * dpDensity).toInt(), (306 * dpDensity).toInt())
        val panelH = (300 * dpDensity).toInt()

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(
                (10 * dpDensity).toInt(), (8 * dpDensity).toInt(),
                (10 * dpDensity).toInt(), (8 * dpDensity).toInt()
            )
            background = GradientDrawable().apply {
                cornerRadius = 14 * dpDensity
                setColor(Color.parseColor("#F21B1F28"))
                setStroke((1.5f * dpDensity).toInt(), Color.parseColor("#885B8DEF"))
            }
        }

        // ---- 顶部：标题 + 缩小 + 关闭
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val title = TextView(this).apply {
            text = "非谈不可 · 看屏"
            setTextColor(Color.parseColor("#9CC0FF"))
            textSize = 13f
            setTypeface(typeface, android.graphics.Typeface.BOLD)
        }
        header.addView(title, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))

        val minimize = TextView(this).apply {
            text = "  —  "
            setTextColor(Color.parseColor("#CCFFFFFF"))
            textSize = 15f
            setOnClickListener { panelAction("collapse") } // 缩成胶囊，窗口内容保留
        }
        header.addView(minimize)

        val close = TextView(this).apply {
            text = "  ✕  "
            setTextColor(Color.parseColor("#CCFFFFFF"))
            textSize = 14f
            setOnClickListener { panelAction("close") } // 只收窗，不动授权
        }
        header.addView(close)

        // ---- 状态行
        val status = TextView(this).apply {
            text = "点「刷新」抓这一屏"
            setTextColor(Color.parseColor("#8AA0B8"))
            textSize = 11f
            setPadding(0, (4 * dpDensity).toInt(), 0, (4 * dpDensity).toInt())
        }

        // ---- 反馈正文
        val scroll = android.widget.ScrollView(this)
        val body = TextView(this).apply {
            text = if (lastHint.isNotEmpty()) lastHint else
                "停在和对方的聊天窗口，点下面的「刷新」。\n" +
                        "抓的是当前这一屏：一次能看到的几条消息都会被认出来。" +
                        "想看更早的，往上滑一屏再点一次刷新。\n\n" +
                        "第一次会要屏幕录制授权，在系统弹窗底部点「立即开始」或「允许」，之后不用再点。"
            setTextColor(Color.WHITE)
            textSize = 13f
            setLineSpacing(2.5f * dpDensity, 1f)
            setTextIsSelectable(true)
        }
        scroll.addView(body)
        val scrollLp = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f
        )
        scrollLp.topMargin = (2 * dpDensity).toInt()

        fun mkBtn(label: String, color: String): TextView = TextView(this).apply {
            text = label
            setTextColor(Color.WHITE)
            textSize = 12.5f
            gravity = Gravity.CENTER
            setPadding(
                (6 * dpDensity).toInt(), (7 * dpDensity).toInt(),
                (6 * dpDensity).toInt(), (7 * dpDensity).toInt()
            )
            background = GradientDrawable().apply {
                cornerRadius = 9 * dpDensity
                setColor(Color.parseColor(color))
            }
        }

        // 唯一一行按钮：刷新（主）/ 收起 / 关闭 / 复制
        // 框选、开始、暂停、取消、长截屏、结束 全部下线——见 panelAction 的注释
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, (7 * dpDensity).toInt(), 0, 0)
        }
        val bRefresh = mkBtn("刷新", "#2F6FE4")
        val bCollapse = mkBtn("收起", "#3A4250")
        val bClose = mkBtn("关闭", "#7A2C3A")
        val bCopy = mkBtn("复制", "#2B3442")
        bRefresh.setOnClickListener { panelAction("refresh") }
        bCollapse.setOnClickListener { panelAction("collapse") }
        bClose.setOnClickListener { panelAction("close") }
        bCopy.setOnClickListener { panelAction("copy") }
        for (b in listOf(bRefresh, bCollapse, bClose, bCopy)) {
            val lp = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            lp.rightMargin = (5 * dpDensity).toInt()
            row.addView(b, lp)
        }

        root.addView(header)
        root.addView(status)
        root.addView(scroll, scrollLp)
        root.addView(row)

        val params = WindowManager.LayoutParams(
            panelW, panelH, type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = ((screenW - panelW) / 2)
            y = (56 * dpDensity).toInt()
        }

        // 只在标题栏拖动，避免和正文的选择/滚动抢手势
        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        header.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    startX = params.x
                    startY = params.y
                }
                MotionEvent.ACTION_MOVE -> {
                    params.x = (startX + (event.rawX - downX)).toInt()
                        .coerceIn(0, max(0, screenW - panelW))
                    params.y = (startY + (event.rawY - downY)).toInt()
                        .coerceIn(0, max(0, screenH - (60 * dpDensity).toInt()))
                    try {
                        windowManager.updateViewLayout(root, params)
                    } catch (_: Exception) {
                    }
                }
            }
            true
        }

        try {
            windowManager.addView(root, params)
            panelView = root
            panelParams = params
            panelStatus = status
            panelBody = body
            panelRefreshBtn = bRefresh
            refreshPanelStatus()
        } catch (t: Throwable) {
            Log.e(TAG, "addPanel failed", t)
        }
    }

    // ================================================================ 选框视图

    /**
     * 全屏半透明遮罩，手指拖出一个矩形。抬手回调最终矩形（屏幕坐标）。
     * 取消（点空白不拖 / 返回键）回调 null。
     */
    private class RegionSelectView(
        context: Context,
        private val onDone: (Rect?) -> Unit
    ) : View(context) {

        private var startX = 0f
        private var startY = 0f
        private var curX = 0f
        private var curY = 0f
        private var dragging = false

        private val dimPaint = Paint().apply { color = Color.parseColor("#99000000") }
        private val borderPaint = Paint().apply {
            color = Color.parseColor("#FF4C8DFF")
            style = Paint.Style.STROKE
            strokeWidth = 3f * context.resources.displayMetrics.density
            isAntiAlias = true
        }

        private val hintPaint = Paint().apply {
            color = Color.WHITE
            textSize = 15f * context.resources.displayMetrics.scaledDensity
            isAntiAlias = true
            textAlign = Paint.Align.CENTER
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            canvas.drawRect(0f, 0f, width.toFloat(), height.toFloat(), dimPaint)

            if (dragging && currentRect().width() > 4 && currentRect().height() > 4) {
                // 矩形内部保持透亮（看清聊天内容），四周继续压暗
                val r = currentRect()
                canvas.drawRect(0f, 0f, width.toFloat(), r.top.toFloat(), dimPaint)
                canvas.drawRect(0f, r.bottom.toFloat(), width.toFloat(), height.toFloat(), dimPaint)
                canvas.drawRect(0f, r.top.toFloat(), r.left.toFloat(), r.bottom.toFloat(), dimPaint)
                canvas.drawRect(r.right.toFloat(), r.top.toFloat(), width.toFloat(), r.bottom.toFloat(), dimPaint)
                canvas.drawRect(r, borderPaint)
            }

            canvas.drawText(
                if (dragging) "松手即识别这块区域" else "拖动框选聊天区域（点空白取消）",
                width / 2f,
                height * 0.12f,
                hintPaint
            )
        }

        private fun currentRect(): Rect = Rect(
            min(startX, curX).toInt(),
            min(startY, curY).toInt(),
            max(startX, curX).toInt(),
            max(startY, curY).toInt()
        )

        override fun onTouchEvent(event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    startX = event.x
                    startY = event.y
                    curX = event.x
                    curY = event.y
                    dragging = true
                    invalidate()
                }
                MotionEvent.ACTION_MOVE -> {
                    curX = event.x
                    curY = event.y
                    invalidate()
                }
                MotionEvent.ACTION_UP -> {
                    val r = currentRect()
                    dragging = false
                    invalidate()
                    if (r.width() > 40 && r.height() > 30) {
                        onDone(r)
                    } else {
                        onDone(null) // 只是点了一下，当取消
                    }
                }
                MotionEvent.ACTION_CANCEL -> onDone(null)
            }
            return true
        }
    }
}
