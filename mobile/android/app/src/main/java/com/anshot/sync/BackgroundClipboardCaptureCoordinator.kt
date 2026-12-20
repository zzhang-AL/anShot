package com.anshot.sync

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.graphics.PixelFormat
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.provider.Settings
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/**
 * 后台剪贴板四级逐层升级捕获协调器（唯一事实源）：
 *
 * 彻底解决 Android 10–16 与各厂商 ROM（ColorOS / HyperOS / OriginOS / OneUI）后台读取剪贴板失败难题：
 * 1. Tier 1：零窗口直读（App 在前台或用户已授予 ADB/Shizuku `READ_CLIPBOARD_IN_BACKGROUND` 时 0ms 零弹窗完成）；
 * 2. Tier 2：`TYPE_ACCESSIBILITY_OVERLAY` 1×1px 全透明焦点微窗（去除导致失焦的 `FLAG_ALT_FOCUSABLE_IM` 并主动 `requestFocus()`）；
 * 3. Tier 3：`TYPE_APPLICATION_OVERLAY` 1×1px 全透明焦点微窗（当已授予悬浮窗权限且无障碍覆层被 Android 13–16 拦截焦点时自动接棒）；
 * 4. Tier 4：1 帧无动画透明 `ClipboardCaptureActivity` 兜底（仅对明确复制动作启用且严格 1.5s 节流，锁屏/息屏绝不拉起）。
 *
 * 所有层级均遵循「主线程仅做轻量读 primaryClip + 1ms 抢占图片 FD → 立即销毁浮窗 → 后台线程流式哈希与推送」，
 * 零主线程大图 I/O、零 `content://` URI 权限失效、零提前污染去重表。
 */
internal object BackgroundClipboardCaptureCoordinator {

    private const val OVERLAY_TIMEOUT_MS = 220L
    private const val FOLLOW_UP_DELAY_MS = 600L
    private const val ACTIVITY_FALLBACK_COOLDOWN_MS = 1_500L

    private val mainHandler = Handler(Looper.getMainLooper())
    private val captureIo = ThreadPoolExecutor(
        0,
        1,
        15L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ) { r -> Thread(r, "anshot-clip-capture").apply { isDaemon = true } }

    private var activeOverlayView: View? = null
    private var activeOverlayWm: WindowManager? = null
    private var pendingCaptureRunnable: Runnable? = null
    private var pendingFollowUpRunnable: Runnable? = null

    @Volatile
    private var lastActivityFallbackAtMs: Long = 0L

    /**
     * 延迟调度一次后台捕获（自动合并同一复制动作触发的连续多路信号）。
     */
    fun scheduleCapture(
        context: Context,
        delayMs: Long,
        allowFollowUp: Boolean,
        allowActivityFallback: Boolean
    ) {
        val appCtx = context.applicationContext
        mainHandler.post {
            pendingCaptureRunnable?.let { mainHandler.removeCallbacks(it) }
            pendingFollowUpRunnable?.let { mainHandler.removeCallbacks(it) }
            pendingFollowUpRunnable = null

            val task = Runnable {
                pendingCaptureRunnable = null
                captureNowOnMain(
                    appCtx = appCtx,
                    allowFollowUp = allowFollowUp,
                    allowActivityFallback = allowActivityFallback
                )
            }
            pendingCaptureRunnable = task
            if (delayMs <= 0L) {
                mainHandler.post(task)
            } else {
                mainHandler.postDelayed(task, delayMs)
            }
        }
    }

    /**
     * 由 `OnPrimaryClipChangedListener` 直接触发（不引入额外延迟，优先零窗口直读，受限时自动升档）。
     */
    fun onSystemPrimaryClipChanged(context: Context) {
        val appCtx = context.applicationContext
        val prefs = SyncPrefs(appCtx)
        if (!prefs.isEnabled || !prefs.isConfigured) return
        mainHandler.post {
            // 优先零窗口直读；若系统回调到达但后台读剪贴板返回 null，自动借无障碍/悬浮窗瞬时焦点读取
            if (!tryDirectReadAndDispatch(appCtx, isManual = false)) {
                if (canAttemptBackgroundWindowCapture(appCtx)) {
                    captureNowOnMain(
                        appCtx = appCtx,
                        allowFollowUp = false,
                        allowActivityFallback = false
                    )
                }
            }
        }
    }

    fun cancelPending() {
        mainHandler.post {
            pendingCaptureRunnable?.let { mainHandler.removeCallbacks(it) }
            pendingFollowUpRunnable?.let { mainHandler.removeCallbacks(it) }
            pendingCaptureRunnable = null
            pendingFollowUpRunnable = null
            removeOverlaySafely()
        }
    }

    private fun canAttemptBackgroundWindowCapture(context: Context): Boolean {
        val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        if (pm != null && !pm.isInteractive) return false
        val km = context.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        if (km != null && km.isKeyguardLocked) return false
        return true
    }

    private fun captureNowOnMain(
        appCtx: Context,
        allowFollowUp: Boolean,
        allowActivityFallback: Boolean
    ) {
        val prefs = SyncPrefs(appCtx)
        if (!prefs.isEnabled || !prefs.isConfigured) return
        if (!canAttemptBackgroundWindowCapture(appCtx)) return

        // Tier 1：零窗口直读
        if (tryDirectReadAndDispatch(appCtx, isManual = false)) {
            return
        }

        val onAllTiersDone: (Boolean) -> Unit = { captured ->
            if (!captured && allowFollowUp) {
                scheduleFollowUp(appCtx, allowActivityFallback)
            }
        }

        // Tier 2：无障碍特权 1×1 透明焦点微窗
        val axService = ClipboardAccessibilityService.currentInstance()
        if (axService != null) {
            mountTransientFocusOverlay(
                hostContext = axService,
                windowType = WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY
            ) { capturedByAx ->
                if (capturedByAx) {
                    onAllTiersDone(true)
                } else {
                    tryTier3AndTier4(appCtx, allowActivityFallback, onAllTiersDone)
                }
            }
            return
        }

        tryTier3AndTier4(appCtx, allowActivityFallback, onAllTiersDone)
    }

    private fun tryTier3AndTier4(
        appCtx: Context,
        allowActivityFallback: Boolean,
        onDone: (Boolean) -> Unit
    ) {
        // Tier 3：悬浮窗特权 1×1 透明焦点微窗（在 Android 13–16 屏蔽无障碍焦点的机型上仍可可靠获焦）
        if (Settings.canDrawOverlays(appCtx)) {
            val overlayType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            } else {
                @Suppress("DEPRECATION")
                WindowManager.LayoutParams.TYPE_PHONE
            }
            mountTransientFocusOverlay(
                hostContext = appCtx,
                windowType = overlayType
            ) { capturedByOverlay ->
                if (capturedByOverlay) {
                    onDone(true)
                } else if (allowActivityFallback) {
                    onDone(tryTier4ActivityFallback(appCtx))
                } else {
                    onDone(false)
                }
            }
            return
        }

        // Tier 4：1 帧无动画透明 Activity 兜底（仅明确复制动作触发且受 1.5s 冷却保护）
        if (allowActivityFallback) {
            onDone(tryTier4ActivityFallback(appCtx))
        } else {
            onDone(false)
        }
    }

    private fun tryTier4ActivityFallback(appCtx: Context): Boolean {
        val canLaunchFromBg = Settings.canDrawOverlays(appCtx) || ClipboardAccessibilityService.isConnected
        if (!canLaunchFromBg) return false
        val now = System.currentTimeMillis()
        if ((now - lastActivityFallbackAtMs) < ACTIVITY_FALLBACK_COOLDOWN_MS) return false
        lastActivityFallbackAtMs = now
        val intent = Intent(appCtx, ClipboardCaptureActivity::class.java)
            .addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_NO_ANIMATION or
                    Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
            )
            .putExtra(ClipboardCaptureActivity.EXTRA_FORCE, false)
            .putExtra(ClipboardCaptureActivity.EXTRA_SILENT, true)
        return runCatching {
            appCtx.startActivity(intent)
            true
        }.getOrDefault(false)
    }

    private fun scheduleFollowUp(appCtx: Context, allowActivityFallback: Boolean) {
        pendingFollowUpRunnable?.let { mainHandler.removeCallbacks(it) }
        val followUp = Runnable {
            pendingFollowUpRunnable = null
            if (!canAttemptBackgroundWindowCapture(appCtx)) return@Runnable
            captureNowOnMain(
                appCtx = appCtx,
                allowFollowUp = false,
                allowActivityFallback = allowActivityFallback
            )
        }
        pendingFollowUpRunnable = followUp
        mainHandler.postDelayed(followUp, FOLLOW_UP_DELAY_MS)
    }

    /**
     * 尝试探测当前剪贴板并异步提交同步队列：
     * - `Available`：读到新内容并提交后台推送，返回 `true`（停止升档）；
     * - `Unchanged`：通过 `primaryClipDescription.timestamp` 零副作用确认未变化，返回 `true`（直接短路，停止升档且绝不弹系统粘贴提示）；
     * - `UnavailableOrEmpty`：无焦点权限或为空，返回 `false`（允许按策略继续升档）。
     */
    private fun tryDirectReadAndDispatch(appCtx: Context, isManual: Boolean): Boolean {
        return when (
            val probed = ClipboardBridge.probeClipboardLightweight(
                context = appCtx,
                skipOwnFileProvider = !isManual,
                allowTimestampShortCircuit = !isManual
            )
        ) {
            is ClipboardBridge.ClipProbeResult.Available -> {
                dispatchPayloadOffMain(appCtx, probed.payload, isManual = isManual)
                true
            }

            ClipboardBridge.ClipProbeResult.Unchanged -> true
            ClipboardBridge.ClipProbeResult.UnavailableOrEmpty -> false
        }
    }

    /**
     * 主线程瞬时拿取图片 FD（如为图片）后立刻交由后台线程完成去重、压缩、推送与离线重试队列落盘。
     */
    fun dispatchPayloadOffMain(
        context: Context,
        payload: ClipboardBridge.LocalClipboardPayload,
        isManual: Boolean,
        onResult: ((SyncEngine.PushStatus) -> Unit)? = null
    ) {
        val appCtx = context.applicationContext
        val openedFd: ParcelFileDescriptor? = if (payload is ClipboardBridge.LocalClipboardPayload.ImageUri) {
            ClipboardBridge.openClipboardImageFd(appCtx, payload.uri)
        } else {
            null
        }
        captureIo.execute {
            val status = when (payload) {
                is ClipboardBridge.LocalClipboardPayload.Text ->
                    SyncController.pushTextSync(
                        appCtx,
                        text = payload.value,
                        isManual = isManual,
                        fromClipboard = true,
                        clipTs = payload.clipTimestamp
                    )

                is ClipboardBridge.LocalClipboardPayload.ImageUri -> {
                    val (stagedFile, digest) = ClipboardBridge.stageImageUriAndComputeDigest(
                        appCtx,
                        payload.uri,
                        precomputedDigest = payload.digest,
                        openedFd = openedFd
                    )
                    val targetUri = stagedFile?.let { Uri.fromFile(it) } ?: payload.uri
                    try {
                        SyncController.pushImageSync(
                            appCtx,
                            uri = targetUri,
                            isManual = isManual,
                            fromClipboard = true,
                            clipTs = payload.clipTimestamp,
                            digest = digest
                        )
                    } finally {
                        stagedFile?.let { runCatching { it.delete() } }
                    }
                }
            }
            onResult?.invoke(status)
        }
    }

    private fun mountTransientFocusOverlay(
        hostContext: Context,
        windowType: Int,
        onDone: (Boolean) -> Unit
    ) {
        removeOverlaySafely()
        val wm = hostContext.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        if (wm == null) {
            onDone(false)
            return
        }

        val appCtx = hostContext.applicationContext
        var finished = false
        var timeoutRunnable: Runnable? = null

        val view = object : View(hostContext) {
            override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
                super.onWindowFocusChanged(hasWindowFocus)
                if (!hasWindowFocus || finished) return
                finished = true
                timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                val captured = runCatching { tryDirectReadAndDispatch(appCtx, isManual = false) }.getOrDefault(false)
                removeOverlaySafely(this)
                onDone(captured)
            }
        }.apply {
            alpha = 0f
            isFocusable = true
            isFocusableInTouchMode = true
        }

        // 不带 FLAG_NOT_FOCUSABLE 且移除 FLAG_ALT_FOCUSABLE_IM，确保窗口在无软键盘场景下也能真实拿到焦点读剪贴板
        val lp = WindowManager.LayoutParams(
            1,
            1,
            windowType,
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = 0
            y = 0
            windowAnimations = 0
        }

        val added = runCatching {
            wm.addView(view, lp)
            view.requestFocus()
            activeOverlayView = view
            activeOverlayWm = wm
            true
        }.getOrDefault(false)

        if (!added) {
            onDone(false)
            return
        }

        val timeoutTask = Runnable {
            if (finished) return@Runnable
            finished = true
            val captured = runCatching { tryDirectReadAndDispatch(appCtx, isManual = false) }.getOrDefault(false)
            removeOverlaySafely(view)
            onDone(captured)
        }
        timeoutRunnable = timeoutTask
        mainHandler.postDelayed(timeoutTask, OVERLAY_TIMEOUT_MS)
    }

    private fun removeOverlaySafely(target: View? = activeOverlayView) {
        val v = target ?: return
        val wm = activeOverlayWm
        if (activeOverlayView === v) {
            activeOverlayView = null
            activeOverlayWm = null
        }
        if (wm != null) {
            runCatching { wm.removeViewImmediate(v) }.onFailure {
                runCatching { wm.removeView(v) }
            }
        }
    }
}
