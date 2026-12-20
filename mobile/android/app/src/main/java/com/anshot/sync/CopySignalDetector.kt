package com.anshot.sync

import java.util.Locale

/**
 * 纯 Kotlin 后台复制意图检测器（零 Android Framework 依赖，完整可单测）：
 *
 * 综合五路信号在后台高精度捕获用户复制动作：
 * - A. Android 13–16 / 厂商 SystemUI 剪贴板预览浮窗与窗口变化（TYPE_WINDOWS_CHANGED / TYPE_WINDOW_STATE_CHANGED）；
 * - B. 点击「复制 / 拷贝 / 剪切 / Copy」按钮（同时检查事件文案、节点子树文案及 viewIdResourceName，覆盖纯图标复制按钮）；
 * - C. 系统 Toast / 播报「已复制 / 复制成功 / Copied」；
 * - D. 长按消息或文本选区后 12 秒内的点击与菜单关闭兜底（覆盖微信自绘菜单、WebView/小程序无文案按钮）；
 * - E. 切换应用时的节流静默补采（仅走无闪屏通道，覆盖 Flutter / WebView / 游戏等无无障碍点击事件的场景）。
 */
internal class CopySignalDetector(
    private val ownPackageName: String = ""
) {

    companion object {
        // 与 AccessibilityEvent 常量值对齐，保持纯 Kotlin 可在 JVM 单测中直接复用
        const val EVENT_VIEW_CLICKED = 1
        const val EVENT_VIEW_LONG_CLICKED = 2
        const val EVENT_WINDOW_STATE_CHANGED = 32
        const val EVENT_NOTIFICATION_STATE_CHANGED = 64
        const val EVENT_VIEW_TEXT_SELECTION_CHANGED = 8192
        const val EVENT_ANNOUNCEMENT = 16384
        const val EVENT_WINDOWS_CHANGED = 4194304

        private const val SELECTION_FOLLOWUP_WINDOW_MS = 12_000L
        private const val HIGH_MIN_INTERVAL_MS = 400L
        private const val MEDIUM_MIN_INTERVAL_MS = 800L
        private const val APP_SWITCH_MIN_INTERVAL_MS = 2_500L

        private val COPY_ACTION_KEYWORDS = listOf(
            "复制", "拷贝", "剪切", "口令", "copy", "cut", "share link", "copy link", "copy code"
        )

        private val COPIED_FEEDBACK_KEYWORDS = listOf(
            "已复制", "复制成功", "已拷贝", "已剪切", "已复制到剪贴板",
            "copied", "clipboard", "剪贴板", "链接已", "口令已"
        )

        private val CLIPBOARD_WINDOW_MARKERS = listOf(
            "clipboardoverlay", "clipboard", "clip_board",
            "oplus.clipboard", "miui.clipboard", "vivo.clipboard",
            "samsung.clipboard", "hwclipboard", "honor.clipboard"
        )

        private val COPY_VIEW_ID_TOKENS = listOf(
            "copy", "clip", "cut"
        )

        private val IME_PACKAGE_PREFIXES = listOf(
            "com.android.inputmethod",
            "com.google.android.inputmethod",
            "com.sohu.inputmethod",
            "com.baidu.input",
            "com.iflytek.inputmethod",
            "com.tencent.wetype",
            "com.touchtype.swiftkey"
        )

        private val IGNORED_SWITCH_PACKAGE_PREFIXES = listOf("com.android.systemui") + IME_PACKAGE_PREFIXES

        private val DECISION_NONE = Decision(SignalStrength.NONE)

        fun isImePackage(packageName: String): Boolean {
            if (packageName.isEmpty()) return false
            val lower = packageName.lowercase(Locale.ROOT)
            return IME_PACKAGE_PREFIXES.any { lower.startsWith(it) }
        }

        fun containsCopyActionKeyword(raw: String): Boolean {
            if (raw.isBlank()) return false
            val text = raw.lowercase(Locale.ROOT)
            return COPY_ACTION_KEYWORDS.any { text.contains(it) }
        }

        fun containsCopiedKeyword(raw: String): Boolean {
            if (raw.isBlank()) return false
            val text = raw.lowercase(Locale.ROOT)
            return COPIED_FEEDBACK_KEYWORDS.any { text.contains(it) }
        }

        fun matchesCopyViewId(viewIdResourceName: String): Boolean {
            if (viewIdResourceName.isBlank()) return false
            val entry = viewIdResourceName.substringAfterLast('/').lowercase(Locale.ROOT)
            if (entry.isEmpty()) return false
            // 排除版权/copyright 或无关复合词，仅匹配独立分词或明确前缀后缀
            if (entry.contains("copyright")) return false
            val parts = entry.split('_', '-', '.', ':')
            return parts.any { part -> COPY_VIEW_ID_TOKENS.any { token -> part == token || part.startsWith(token) || part.endsWith(token) } }
        }

        fun isSystemClipboardUi(packageName: String, className: String, eventText: String, windowTitles: List<String> = emptyList()): Boolean {
            val pkg = packageName.lowercase(Locale.ROOT)
            val cls = className.lowercase(Locale.ROOT)
            if (CLIPBOARD_WINDOW_MARKERS.any { pkg.contains(it) || cls.contains(it) }) return true
            if (pkg.contains("systemui") && (cls.contains("clip") || containsCopiedKeyword(eventText))) return true
            if (containsCopiedKeyword(eventText)) return true
            for (title in windowTitles) {
                val lower = title.lowercase(Locale.ROOT)
                if (CLIPBOARD_WINDOW_MARKERS.any { lower.contains(it) } || containsCopiedKeyword(lower)) {
                    return true
                }
            }
            return false
        }
    }

    enum class SignalStrength {
        NONE,
        APP_SWITCH_PROBE,
        MEDIUM,
        HIGH
    }

    data class SignalInput(
        val eventType: Int,
        val packageName: String,
        val className: String = "",
        val eventText: String = "",
        val sourceNodeMatchedCopy: Boolean = false,
        val sourceViewIdName: String = "",
        val windowTitles: List<String> = emptyList(),
        val selectionNonEmpty: Boolean = false,
        val allowAppSwitchProbe: Boolean = true,
        val nowMs: Long = System.currentTimeMillis()
    )

    data class Decision(
        val strength: SignalStrength,
        val delayMs: Long = 0L,
        val allowFollowUp: Boolean = false,
        val allowActivityFallback: Boolean = false
    ) {
        val shouldCapture: Boolean get() = strength != SignalStrength.NONE
    }

    private var lastTriggerAtMs: Long = 0L
    private var lastAppSwitchProbeAtMs: Long = 0L
    private var lastSelectionOrLongClickAtMs: Long = 0L
    private var lastForegroundPackage: String = ""

    fun reset() {
        lastTriggerAtMs = 0L
        lastAppSwitchProbeAtMs = 0L
        lastSelectionOrLongClickAtMs = 0L
        lastForegroundPackage = ""
    }

    fun evaluate(input: SignalInput): Decision {
        val pkg = input.packageName.trim()
        if (ownPackageName.isNotEmpty() && pkg == ownPackageName) {
            return DECISION_NONE
        }
        val now = input.nowMs

        if (input.eventType == EVENT_VIEW_LONG_CLICKED) {
            lastSelectionOrLongClickAtMs = now
            return DECISION_NONE
        }
        if (input.eventType == EVENT_VIEW_TEXT_SELECTION_CHANGED) {
            if (input.selectionNonEmpty) {
                lastSelectionOrLongClickAtMs = now
            }
            return DECISION_NONE
        }

        val inSelectionWindow = lastSelectionOrLongClickAtMs > 0L &&
            (now - lastSelectionOrLongClickAtMs) in 1L..SELECTION_FOLLOWUP_WINDOW_MS

        var strength = SignalStrength.NONE
        var delayMs = 150L
        var allowFollowUp = false
        var allowActivityFallback = false

        when (input.eventType) {
            EVENT_WINDOWS_CHANGED -> {
                if (isSystemClipboardUi(pkg, input.className, input.eventText, input.windowTitles)) {
                    strength = SignalStrength.HIGH
                    delayMs = 80L
                    allowFollowUp = true
                    allowActivityFallback = true
                } else if (inSelectionWindow) {
                    strength = SignalStrength.MEDIUM
                    delayMs = 180L
                    allowActivityFallback = true
                }
            }

            EVENT_WINDOW_STATE_CHANGED -> {
                val clsLower = input.className.lowercase(Locale.ROOT)
                val pkgLower = pkg.lowercase(Locale.ROOT)
                if (isSystemClipboardUi(pkg, input.className, input.eventText, input.windowTitles)) {
                    strength = SignalStrength.HIGH
                    delayMs = 85L
                    allowFollowUp = true
                    allowActivityFallback = true
                } else if (inSelectionWindow &&
                    (clsLower.contains("popup") || clsLower.contains("menu") || clsLower.contains("dialog"))
                ) {
                    strength = SignalStrength.MEDIUM
                    delayMs = 190L
                    allowActivityFallback = true
                } else if (input.allowAppSwitchProbe &&
                    pkg.isNotEmpty() &&
                    !IGNORED_SWITCH_PACKAGE_PREFIXES.any { pkgLower.startsWith(it) } &&
                    lastForegroundPackage.isNotEmpty() &&
                    pkg != lastForegroundPackage
                ) {
                    lastForegroundPackage = pkg
                    if ((now - lastAppSwitchProbeAtMs) >= APP_SWITCH_MIN_INTERVAL_MS &&
                        (now - lastTriggerAtMs) >= MEDIUM_MIN_INTERVAL_MS
                    ) {
                        lastAppSwitchProbeAtMs = now
                        lastTriggerAtMs = now
                        return Decision(
                            strength = SignalStrength.APP_SWITCH_PROBE,
                            delayMs = 200L,
                            allowFollowUp = false,
                            allowActivityFallback = false
                        )
                    }
                    return DECISION_NONE
                }
                if (pkg.isNotEmpty() && !IGNORED_SWITCH_PACKAGE_PREFIXES.any { pkgLower.startsWith(it) }) {
                    lastForegroundPackage = pkg
                }
            }

            EVENT_NOTIFICATION_STATE_CHANGED,
            EVENT_ANNOUNCEMENT -> {
                if (containsCopiedKeyword(input.eventText)) {
                    strength = SignalStrength.HIGH
                    delayMs = 100L
                    allowFollowUp = true
                    allowActivityFallback = true
                }
            }

            EVENT_VIEW_CLICKED -> {
                val clickMatched = containsCopyActionKeyword(input.eventText) ||
                    input.sourceNodeMatchedCopy ||
                    matchesCopyViewId(input.sourceViewIdName)
                if (clickMatched) {
                    strength = SignalStrength.HIGH
                    delayMs = 160L
                    allowFollowUp = true
                    allowActivityFallback = true
                    lastSelectionOrLongClickAtMs = 0L
                } else if (inSelectionWindow) {
                    strength = SignalStrength.MEDIUM
                    delayMs = 200L
                    allowFollowUp = false
                    allowActivityFallback = true
                    lastSelectionOrLongClickAtMs = 0L
                }
            }
        }

        if (strength == SignalStrength.NONE) return DECISION_NONE
        val minInterval = if (strength == SignalStrength.HIGH) HIGH_MIN_INTERVAL_MS else MEDIUM_MIN_INTERVAL_MS
        if (lastTriggerAtMs > 0L && (now - lastTriggerAtMs) < minInterval) {
            return DECISION_NONE
        }
        lastTriggerAtMs = now
        return Decision(
            strength = strength,
            delayMs = delayMs,
            allowFollowUp = allowFollowUp,
            allowActivityFallback = allowActivityFallback
        )
    }
}
