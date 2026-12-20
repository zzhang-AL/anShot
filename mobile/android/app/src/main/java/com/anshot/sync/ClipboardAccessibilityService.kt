package com.anshot.sync

import android.accessibilityservice.AccessibilityService
import android.os.Build
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import java.lang.ref.WeakReference

/**
 * 全应用后台剪贴板自动接管无障碍服务（单进程轻量常驻）：
 *
 * - 信号检测逻辑完全收口至纯 Kotlin `CopySignalDetector`（五路信号：SystemUI 剪贴板浮窗、复制按钮文案+ViewId、
 *   Toast/播报、12 秒长按/选区菜单兜底、应用切换节流补采）；
 * - 剪贴板读取与推送完全交由 `BackgroundClipboardCaptureCoordinator` 四级逐层升级捕获，零主线程大图 I/O；
 * - 实时维护 `isConnected` 与 `currentInstance()` 供体检中心识别「开关亮着但已被系统杀死的僵尸无障碍」状态。
 */
class ClipboardAccessibilityService : AccessibilityService() {

    companion object {
        @Volatile
        var isConnected: Boolean = false
            private set

        @Volatile
        private var instanceRef: WeakReference<ClipboardAccessibilityService>? = null

        private const val MAX_INSPECT_NODES = 6
        private const val MAX_INSPECT_CHILDREN = 4
        private const val MAX_EVENT_TEXT_FOR_NODE_INSPECT = 24

        fun currentInstance(): ClipboardAccessibilityService? = instanceRef?.get()
    }

    private val prefs by lazy { SyncPrefs(applicationContext) }
    private val detector by lazy { CopySignalDetector(ownPackageName = packageName) }

    override fun onServiceConnected() {
        super.onServiceConnected()
        isConnected = true
        instanceRef = WeakReference(this)
        detector.reset()
        val appCtx = applicationContext
        if (prefs.isEnabled && prefs.isConfigured) {
            SyncWatchdog.ensureScheduled(appCtx)
            SyncRuntime.startIfNeeded(appCtx)
        }
        SyncController.notifyStateChanged()
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        markDisconnected()
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        markDisconnected()
        BackgroundClipboardCaptureCoordinator.cancelPending()
        super.onDestroy()
    }

    private fun markDisconnected() {
        isConnected = false
        if (instanceRef?.get() === this) {
            instanceRef = null
        }
        SyncController.notifyStateChanged()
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
            type != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
            type != AccessibilityEvent.TYPE_WINDOWS_CHANGED
        ) return

        if (!prefs.isEnabled || !prefs.isConfigured) return

        // API 28+ 过滤纯窗口位置/尺寸/动画重排事件，仅关注新浮窗出现、焦点切换或标题变化，砍掉 90%+ 无效 windows IPC
        if (type == AccessibilityEvent.TYPE_WINDOWS_CHANGED && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val changes = event.windowChanges
            val relevantMask = AccessibilityEvent.WINDOWS_CHANGE_ADDED or
                AccessibilityEvent.WINDOWS_CHANGE_ACTIVE or
                AccessibilityEvent.WINDOWS_CHANGE_TITLE
            if (changes != 0 && (changes and relevantMask) == 0) return
        }

        // 长按与选区变化无需读取事件文本与节点树，零额外分配直接记录时间窗
        if (type == AccessibilityEvent.TYPE_VIEW_LONG_CLICKED ||
            type == AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED
        ) {
            val selectionNonEmpty = type == AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED &&
                event.fromIndex >= 0 &&
                event.toIndex >= 0 &&
                event.fromIndex != event.toIndex
            detector.evaluate(
                CopySignalDetector.SignalInput(
                    eventType = type,
                    packageName = pkg,
                    selectionNonEmpty = selectionNonEmpty,
                    nowMs = System.currentTimeMillis()
                )
            )
            return
        }

        val eventText = collectEventText(event)
        var sourceMatchedCopy = false
        var sourceViewId = ""
        // 仅当事件文本尚未命中复制关键词、非输入法按键且文本较短（排除长正文/标题点击）时，才轻量检查节点 viewId/子文案
        if (type == AccessibilityEvent.TYPE_VIEW_CLICKED &&
            !CopySignalDetector.containsCopyActionKeyword(eventText) &&
            !CopySignalDetector.isImePackage(pkg) &&
            eventText.length <= MAX_EVENT_TEXT_FOR_NODE_INSPECT
        ) {
            val inspected = inspectSourceNodeForCopy(event)
            sourceMatchedCopy = inspected.first
            sourceViewId = inspected.second
        }

        val windowTitles = if (type == AccessibilityEvent.TYPE_WINDOWS_CHANGED) {
            collectInteractiveWindowHints()
        } else {
            emptyList()
        }

        val decision = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = type,
                packageName = pkg,
                className = event.className?.toString().orEmpty(),
                eventText = eventText,
                sourceNodeMatchedCopy = sourceMatchedCopy,
                sourceViewIdName = sourceViewId,
                windowTitles = windowTitles,
                selectionNonEmpty = false,
                allowAppSwitchProbe = prefs.autoCaptureOnAppSwitch,
                nowMs = System.currentTimeMillis()
            )
        )
        if (!decision.shouldCapture) return

        BackgroundClipboardCaptureCoordinator.scheduleCapture(
            context = applicationContext,
            delayMs = decision.delayMs,
            allowFollowUp = decision.allowFollowUp,
            allowActivityFallback = decision.allowActivityFallback
        )
    }

    private fun collectEventText(event: AccessibilityEvent): String {
        val texts = event.text
        val desc = event.contentDescription
        if (texts.isEmpty() && desc.isNullOrEmpty()) return ""
        return buildString {
            for (i in 0 until texts.size) {
                val item = texts[i]
                if (!item.isNullOrEmpty()) append(item).append(' ')
            }
            if (!desc.isNullOrEmpty()) append(desc)
        }
    }

    /**
     * 轻量读取当前交互窗口的标题与系统浮窗特征（最多 8 个窗口，不遍历任何应用正文节点）。
     */
    private fun collectInteractiveWindowHints(): List<String> {
        val list = runCatching { windows }.getOrNull() ?: return emptyList()
        if (list.isEmpty()) return emptyList()
        val limit = minOf(list.size, 8)
        val out = ArrayList<String>(limit)
        for (i in 0 until limit) {
            val title = list[i].title?.toString()
            if (!title.isNullOrBlank()) out.add(title)
        }
        return out
    }

    @Suppress("DEPRECATION")
    private fun recycleNodeCompat(node: AccessibilityNodeInfo?) {
        if (node != null && Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            runCatching { node.recycle() }
        }
    }

    /**
     * 极轻量检查刚被点击的目标节点及其极少直接子节点（上限 6 节点、深度 ≤ 1）是否含复制文案或 copy/clip viewId；
     * 并在 Android 8–13 上严格 recycle 所有跨进程节点，杜绝无障碍节点池泄漏与每点击多次 Binder IPC。
     */
    private fun inspectSourceNodeForCopy(event: AccessibilityEvent): Pair<Boolean, String> {
        val root = runCatching { event.source }.getOrNull() ?: return false to ""
        var capturedViewId = ""
        var checked = 0

        fun matchesSingleNode(node: AccessibilityNodeInfo): Boolean {
            checked++
            val vid = node.viewIdResourceName.orEmpty()
            if (vid.isNotEmpty() && capturedViewId.isEmpty()) {
                capturedViewId = vid
            }
            if (CopySignalDetector.matchesCopyViewId(vid)) return true
            val text = node.text?.toString().orEmpty()
            if (text.isNotEmpty() && CopySignalDetector.containsCopyActionKeyword(text)) return true
            val desc = node.contentDescription?.toString().orEmpty()
            if (desc.isNotEmpty() && CopySignalDetector.containsCopyActionKeyword(desc)) return true
            return false
        }

        fun checkNodeShallow(node: AccessibilityNodeInfo, inspectChildren: Boolean): Boolean {
            if (checked >= MAX_INSPECT_NODES) return false
            if (matchesSingleNode(node)) return true
            if (!inspectChildren) return false
            val childCount = minOf(node.childCount, MAX_INSPECT_CHILDREN)
            for (i in 0 until childCount) {
                if (checked >= MAX_INSPECT_NODES) break
                val child = runCatching { node.getChild(i) }.getOrNull() ?: continue
                try {
                    if (matchesSingleNode(child)) return true
                } finally {
                    recycleNodeCompat(child)
                }
            }
            return false
        }

        return try {
            if (checkNodeShallow(root, inspectChildren = true)) {
                true to capturedViewId
            } else {
                // 仅当自身既无文案又无 viewId（典型纯图标 ImageView 包在容器里）时，才向上回看直接父节点
                val rootHasIdentity = !root.text.isNullOrEmpty() ||
                    !root.contentDescription.isNullOrEmpty() ||
                    capturedViewId.isNotEmpty()
                if (rootHasIdentity || checked >= MAX_INSPECT_NODES) {
                    false to capturedViewId
                } else {
                    val parent = runCatching { root.parent }.getOrNull()
                    if (parent != null) {
                        try {
                            checkNodeShallow(parent, inspectChildren = false) to capturedViewId
                        } finally {
                            recycleNodeCompat(parent)
                        }
                    } else {
                        false to capturedViewId
                    }
                }
            }
        } finally {
            recycleNodeCompat(root)
        }
    }

    override fun onInterrupt() {
        BackgroundClipboardCaptureCoordinator.cancelPending()
    }
}
