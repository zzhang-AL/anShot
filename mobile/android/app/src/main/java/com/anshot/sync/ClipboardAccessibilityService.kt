package com.anshot.sync

import android.accessibilityservice.AccessibilityService
import android.graphics.PixelFormat
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * 全应用后台剪贴板自动接管无障碍服务（运行于极轻 :sync 常驻后台进程）：
 *
 * 彻底解决 Android 10~17 / ColorOS 后台无法自动同步手机复制内容的三大难题：
 * 1. 四路复制行为感知：
 *    - Android 13+ / ColorOS 系统剪贴板预览卡片弹出（TYPE_WINDOW_STATE_CHANGED）；
 *    - 精准识别点击「复制 / Copy / 剪切 / 拷贝 / 分享链接」按钮（含检查被点击节点的直接子节点文字，最多 12 节点，不扫整屏隐私）；
 *    - App Toast / 系统播报「已复制 / Copied / 剪贴板」；
 *    - 长按消息 / 选字后 6 秒内的菜单点击兜底（专治微信自绘气泡菜单、WebView/小程序节点文案为空的复制按钮）。
 * 2. 零弹窗、不被 ColorOS BAL 拦截的同进程 1×1px 全透明 TYPE_ACCESSIBILITY_OVERLAY 瞬时获焦读取：
 *    - 优先尝试直接读取剪贴板（零窗口）；
 *    - 若受 Android 10+ 后台剪贴板焦点限制，直接在 :sync 进程内挂载 1×1px 全透明无障碍特权覆盖层（无需额外悬浮窗权限、
 *      不被后台启动 Activity 限制拦截、不拦截触摸、不收起软键盘），获焦瞬间（~15ms）读完剪贴板立刻移除，
 *      同进程内直传 SyncRuntime（连剪贴板图片 content:// URI 也 100% 拥有临时读取权限，告别跨进程 SecurityException）。
 */
class ClipboardAccessibilityService : AccessibilityService() {

    private val prefs by lazy { SyncPrefs(applicationContext) }
    private val mainHandler = Handler(Looper.getMainLooper())
    private var lastTriggerAtMs = 0L
    private var lastSelectionOrLongClickAtMs = 0L
    private var pendingCaptureRunnable: Runnable? = null
    private var pendingFollowUpRunnable: Runnable? = null
    private var activeOverlayView: View? = null

    override fun onServiceConnected() {
        super.onServiceConnected()
        // 活跃无障碍服务进程天然受系统保活，静默拉起同步引擎
        SyncRuntime.startIfNeeded(applicationContext)
    }

    override fun onDestroy() {
        pendingCaptureRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingFollowUpRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingCaptureRunnable = null
        pendingFollowUpRunnable = null
        removeOverlaySafely()
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        val pkg = event.packageName?.toString().orEmpty()
        if (pkg == packageName) return

        val type = event.eventType
        if (type != AccessibilityEvent.TYPE_VIEW_CLICKED &&
            type != AccessibilityEvent.TYPE_VIEW_LONG_CLICKED &&
            type != AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED &&
            type != AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED &&
            type != AccessibilityEvent.TYPE_ANNOUNCEMENT &&
            type != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED
        ) return

        if (!prefs.isEnabled || !prefs.isConfigured) return
        val now = System.currentTimeMillis()

        // 1) 记录长按或文本选区活跃（排除普通打字光标移动 fromIndex == toIndex）
        if (type == AccessibilityEvent.TYPE_VIEW_LONG_CLICKED) {
            lastSelectionOrLongClickAtMs = now
            return
        }
        if (type == AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED) {
            if (event.fromIndex >= 0 && event.toIndex >= 0 && event.fromIndex != event.toIndex) {
                lastSelectionOrLongClickAtMs = now
            }
            return
        }

        val eventText = collectEventText(event)
        val className = event.className?.toString().orEmpty().lowercase()
        val pkgLower = pkg.lowercase()

        var highConfidence = false
        var triggerCapture = false
        var delayMs = 170L

        when (type) {
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> {
                // 通道 A：Android 13+ / ColorOS 任何 App 复制后弹出的 SystemUI 剪贴板预览卡片 / 弹窗
                val isSystemClipboardUi =
                    (pkgLower.contains("systemui") && (className.contains("clip") || containsCopiedKeyword(eventText))) ||
                        pkgLower.contains("clipboard") ||
                        className.contains("clipboardoverlay") ||
                        className.contains("clipboard") ||
                        containsCopiedKeyword(eventText)
                if (isSystemClipboardUi) {
                    highConfidence = true
                    triggerCapture = true
                    delayMs = 90L
                } else if (now - lastSelectionOrLongClickAtMs in 1L..5500L &&
                    (className.contains("popup") || className.contains("menu") || className.contains("dialog"))
                ) {
                    // 长按菜单或选字菜单切换
                    triggerCapture = true
                    delayMs = 220L
                }
            }

            AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED,
            AccessibilityEvent.TYPE_ANNOUNCEMENT -> {
                if (containsCopiedKeyword(eventText)) {
                    highConfidence = true
                    triggerCapture = true
                    delayMs = 110L
                }
            }

            AccessibilityEvent.TYPE_VIEW_CLICKED -> {
                val clickMatched = containsCopyActionKeyword(eventText) || inspectSourceNodeForCopy(event)
                if (clickMatched) {
                    highConfidence = true
                    triggerCapture = true
                    delayMs = 180L
                    lastSelectionOrLongClickAtMs = 0L
                } else if (now - lastSelectionOrLongClickAtMs in 1L..6000L) {
                    // 通道 D：长按消息或选字后 6 秒内紧接点击（专治微信长按自绘气泡菜单、WebView/小程序无障碍文案为空的复制按钮）
                    triggerCapture = true
                    delayMs = 220L
                    lastSelectionOrLongClickAtMs = 0L
                }
            }
        }

        if (!triggerCapture) return
        val minInterval = if (highConfidence) 420L else 850L
        if (now - lastTriggerAtMs < minInterval) return
        lastTriggerAtMs = now

        scheduleClipboardCapture(delayMs = delayMs, allowFollowUp = highConfidence)
    }

    private fun scheduleClipboardCapture(delayMs: Long, allowFollowUp: Boolean) {
        pendingCaptureRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingFollowUpRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingFollowUpRunnable = null

        val task = Runnable {
            captureClipboardInSyncProcess(allowFollowUp = allowFollowUp)
        }
        pendingCaptureRunnable = task
        mainHandler.postDelayed(task, delayMs)
    }

    /**
     * 在 :sync 进程内直接捕获剪贴板并推送：
     * 1) 优先直读（零窗口）；
     * 2) 若受系统后台剪贴板权限拦截返回空，瞬时挂载 1×1px 全透明 TYPE_ACCESSIBILITY_OVERLAY 获焦读取并在 ~15ms 内销毁。
     */
    private fun captureClipboardInSyncProcess(allowFollowUp: Boolean) {
        if (!prefs.isEnabled || !prefs.isConfigured) return

        // 1) 先尝试零窗口直读
        val directPushed = tryReadAndPushNow()
        if (directPushed) return

        // 2) 使用无障碍特权 1×1px 全透明微窗口瞬时获焦读取（不受 ColorOS 后台弹窗拦截，不收起软键盘）
        mountTransientFocusOverlay { pushed ->
            if (!pushed && allowFollowUp) {
                // 部分 App（如淘宝/抖音/小红书复制分享链接）需先异步调接口再写入剪贴板，520ms 后补探测一次
                val followUp = Runnable {
                    if (!tryReadAndPushNow()) {
                        mountTransientFocusOverlay(onDone = {})
                    }
                }
                pendingFollowUpRunnable = followUp
                mainHandler.postDelayed(followUp, 520L)
            }
        }
    }

    private fun tryReadAndPushNow(): Boolean {
        val appCtx = applicationContext
        val payload = ClipboardBridge.readLocalClipboardForPush(appCtx, forceIgnoreDedup = false) ?: return false
        SyncRuntime.startIfNeeded(appCtx)
        return when (payload) {
            is ClipboardBridge.LocalClipboardPayload.Text -> {
                SyncRuntime.pushText(appCtx, payload.value, isManual = false)
                true
            }

            is ClipboardBridge.LocalClipboardPayload.ImageUri -> {
                SyncRuntime.pushImage(appCtx, payload.uri, isManual = false, rawClipboardDigest = payload.digest)
                true
            }
        }
    }

    private fun mountTransientFocusOverlay(onDone: (Boolean) -> Unit) {
        removeOverlaySafely()
        val wm = getSystemService(WINDOW_SERVICE) as? WindowManager
        if (wm == null) {
            onDone(false)
            return
        }

        var finished = false
        var fallbackRunnable: Runnable? = null

        val view = object : View(this) {
            override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
                super.onWindowFocusChanged(hasWindowFocus)
                if (!hasWindowFocus || finished) return
                finished = true
                fallbackRunnable?.let { mainHandler.removeCallbacks(it) }
                val pushed = runCatching { tryReadAndPushNow() }.getOrDefault(false)
                removeOverlaySafely(this)
                onDone(pushed)
            }
        }.apply {
            alpha = 0f
            isFocusable = true
            isFocusableInTouchMode = true
        }

        val lp = WindowManager.LayoutParams(
            1,
            1,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = 0
            y = 0
            windowAnimations = 0
        }

        val added = runCatching {
            wm.addView(view, lp)
            activeOverlayView = view
            true
        }.getOrDefault(false)

        if (!added) {
            onDone(false)
            return
        }

        // 兜底超时：无论系统是否分发焦点，320ms 后强制读一次并立即移除，绝不残留任何窗口
        val timeoutTask = Runnable {
            if (finished) return@Runnable
            finished = true
            val pushed = runCatching { tryReadAndPushNow() }.getOrDefault(false)
            removeOverlaySafely(view)
            onDone(pushed)
        }
        fallbackRunnable = timeoutTask
        mainHandler.postDelayed(timeoutTask, 320L)
    }

    private fun removeOverlaySafely(target: View? = activeOverlayView) {
        val v = target ?: return
        if (activeOverlayView === v) {
            activeOverlayView = null
        }
        val wm = getSystemService(WINDOW_SERVICE) as? WindowManager ?: return
        runCatching { wm.removeViewImmediate(v) }.onFailure {
            runCatching { wm.removeView(v) }
        }
    }

    private fun collectEventText(event: AccessibilityEvent): String = buildString {
        event.text?.forEach {
            if (it != null) append(it).append(' ')
        }
        event.contentDescription?.let { append(it) }
    }.lowercase()

    /**
     * 仅检查刚被点击的目标节点及其极少直接子节点（上限 12 节点）是否写着「复制/Copy」，不遍历整屏内容。
     */
    private fun inspectSourceNodeForCopy(event: AccessibilityEvent): Boolean {
        val root = runCatching { event.source }.getOrNull() ?: return false
        var checked = 0
        fun checkNode(node: AccessibilityNodeInfo?, depth: Int): Boolean {
            if (node == null || checked >= 12) return false
            checked++
            val label = buildString {
                node.text?.let { append(it).append(' ') }
                node.contentDescription?.let { append(it) }
            }.lowercase()
            if (label.isNotEmpty() && containsCopyActionKeyword(label)) return true
            if (depth >= 2) return false
            val childCount = minOf(node.childCount, 6)
            for (i in 0 until childCount) {
                val child = runCatching { node.getChild(i) }.getOrNull()
                if (child != null) {
                    val matched = checkNode(child, depth + 1)
                    if (matched) return true
                }
            }
            return false
        }

        val selfOrChild = checkNode(root, 0)
        if (selfOrChild) return true
        // 部分自定义菜单按钮点击落在图标 ImageView 上，文字在同级兄弟 TextView 中，检查直接父节点即可命中
        val parent = runCatching { root.parent }.getOrNull()
        return if (parent != null) checkNode(parent, 1) else false
    }

    private fun containsCopyActionKeyword(text: String): Boolean {
        if (text.isEmpty()) return false
        return text.contains("复制") ||
            text.contains("拷贝") ||
            text.contains("剪切") ||
            text.contains("copy") ||
            text.contains("cut") ||
            text.contains("口令")
    }

    private fun containsCopiedKeyword(text: String): Boolean {
        if (text.isEmpty()) return false
        return text.contains("已复制") ||
            text.contains("复制成功") ||
            text.contains("已拷贝") ||
            text.contains("copied") ||
            text.contains("剪贴板") ||
            text.contains("clipboard") ||
            text.contains("链接已") ||
            text.contains("口令已")
    }

    override fun onInterrupt() {
        removeOverlaySafely()
    }
}
