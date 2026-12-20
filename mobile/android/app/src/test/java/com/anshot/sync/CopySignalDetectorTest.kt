package com.anshot.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CopySignalDetectorTest {

    @Test
    fun `系统剪贴板浮窗出现应触发高置信捕获并允许后续兜底`() {
        val detector = CopySignalDetector(ownPackageName = "com.anshot.sync")
        val d = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_WINDOWS_CHANGED,
                packageName = "com.android.systemui",
                windowTitles = listOf("ClipboardOverlay"),
                nowMs = 10_000L
            )
        )
        assertTrue(d.shouldCapture)
        assertEquals(CopySignalDetector.SignalStrength.HIGH, d.strength)
        assertTrue(d.allowFollowUp)
        assertTrue(d.allowActivityFallback)
    }

    @Test
    fun `纯图标复制按钮通过 viewIdResourceName 识别，但排除 copyright 误判`() {
        assertTrue(CopySignalDetector.matchesCopyViewId("com.demo:id/btn_copy"))
        assertTrue(CopySignalDetector.matchesCopyViewId("com.demo:id/iv_copy_link"))
        assertTrue(CopySignalDetector.matchesCopyViewId("com.demo:id/action_clip"))
        assertFalse(CopySignalDetector.matchesCopyViewId("com.demo:id/tv_copyright"))
        assertFalse(CopySignalDetector.matchesCopyViewId("com.demo:id/btn_submit"))

        val detector = CopySignalDetector(ownPackageName = "com.anshot.sync")
        val d = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_VIEW_CLICKED,
                packageName = "com.tencent.mm",
                sourceViewIdName = "com.tencent.mm:id/btn_copy",
                nowMs = 20_000L
            )
        )
        assertEquals(CopySignalDetector.SignalStrength.HIGH, d.strength)
        assertTrue(d.allowFollowUp)
    }

    @Test
    fun `长按或选字后 12 秒内点击可触发兜底，超过 12 秒自动过期`() {
        val detector = CopySignalDetector(ownPackageName = "com.anshot.sync")
        detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_VIEW_TEXT_SELECTION_CHANGED,
                packageName = "com.tencent.mm",
                selectionNonEmpty = true,
                nowMs = 10_000L
            )
        )
        // 9 秒后点无文案自绘按钮 → 命中 MEDIUM 兜底
        val d1 = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_VIEW_CLICKED,
                packageName = "com.tencent.mm",
                nowMs = 19_000L
            )
        )
        assertEquals(CopySignalDetector.SignalStrength.MEDIUM, d1.strength)
        assertTrue(d1.allowActivityFallback)

        // 重新选字但拖到 13 秒后才点 → 不应误触发
        detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_VIEW_LONG_CLICKED,
                packageName = "com.tencent.mm",
                nowMs = 30_000L
            )
        )
        val d2 = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_VIEW_CLICKED,
                packageName = "com.tencent.mm",
                nowMs = 43_500L
            )
        )
        assertFalse(d2.shouldCapture)
    }

    @Test
    fun `切换应用时触发静默补采且严格不拉起透明 Activity，并尊重关闭开关与节流`() {
        val detector = CopySignalDetector(ownPackageName = "com.anshot.sync")
        // 首次记录前台 App A
        val init = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_WINDOW_STATE_CHANGED,
                packageName = "com.android.chrome",
                nowMs = 10_000L
            )
        )
        assertFalse(init.shouldCapture)

        // 切到 App B → 触发 APP_SWITCH_PROBE 且严禁 Activity 兜底
        val switched = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_WINDOW_STATE_CHANGED,
                packageName = "com.tencent.mm",
                allowAppSwitchProbe = true,
                nowMs = 13_000L
            )
        )
        assertEquals(CopySignalDetector.SignalStrength.APP_SWITCH_PROBE, switched.strength)
        assertFalse(switched.allowActivityFallback)

        // 1 秒内再次切换应被 2.5s 节流拦截
        val throttled = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_WINDOW_STATE_CHANGED,
                packageName = "com.android.chrome",
                allowAppSwitchProbe = true,
                nowMs = 14_000L
            )
        )
        assertFalse(throttled.shouldCapture)

        // 关闭开关时永不触发应用切换补采
        val disabled = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_WINDOW_STATE_CHANGED,
                packageName = "com.tencent.mm",
                allowAppSwitchProbe = false,
                nowMs = 20_000L
            )
        )
        assertFalse(disabled.shouldCapture)
    }

    @Test
    fun `忽略本应用自身所有事件防止自回环`() {
        val detector = CopySignalDetector(ownPackageName = "com.anshot.sync")
        val d = detector.evaluate(
            CopySignalDetector.SignalInput(
                eventType = CopySignalDetector.EVENT_VIEW_CLICKED,
                packageName = "com.anshot.sync",
                eventText = "复制",
                nowMs = 50_000L
            )
        )
        assertFalse(d.shouldCapture)
    }
}
