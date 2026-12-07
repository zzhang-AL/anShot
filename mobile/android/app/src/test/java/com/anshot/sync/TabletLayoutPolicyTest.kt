package com.anshot.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 锁定平板、折叠屏与多窗口自适应布局策略（WindowLayout 纯函数单元测试）。
 */
class TabletLayoutPolicyTest {

    @Test
    fun `Material 3 窗口宽度分级与列表列数应随宽度准确切换`() {
        assertEquals(WindowLayout.WidthClass.COMPACT, WindowLayout.widthClassOf(360))
        assertEquals(WindowLayout.WidthClass.COMPACT, WindowLayout.widthClassOf(599))
        assertEquals(WindowLayout.WidthClass.MEDIUM, WindowLayout.widthClassOf(600))
        assertEquals(WindowLayout.WidthClass.MEDIUM, WindowLayout.widthClassOf(839))
        assertEquals(WindowLayout.WidthClass.EXPANDED, WindowLayout.widthClassOf(840))
        assertEquals(WindowLayout.WidthClass.EXPANDED, WindowLayout.widthClassOf(1280))

        assertEquals(1, WindowLayout.listSpanCount(411))
        assertEquals(2, WindowLayout.listSpanCount(600))
        assertEquals(2, WindowLayout.listSpanCount(1024))
        assertEquals(3, WindowLayout.listSpanCount(1100))
        assertEquals(3, WindowLayout.listSpanCount(1280))
    }

    @Test
    fun `大屏双栏与扫码侧栏策略应精准区分手机横屏与平板横屏`() {
        // 手机竖屏与手机横屏：不启用双栏；手机横屏高度受限需切扫码侧栏
        assertFalse(WindowLayout.useTwoPaneLayout(widthDp = 411, heightDp = 890))
        assertFalse(WindowLayout.useTwoPaneLayout(widthDp = 890, heightDp = 411))
        assertTrue(WindowLayout.isCompactHeight(411))
        assertTrue(WindowLayout.useScannerSideBar(widthDp = 890, heightDp = 411))

        // 小平板竖屏（600x960）：单栏抽屉、双列卡片、扫码底部居中
        assertFalse(WindowLayout.useTwoPaneLayout(widthDp = 600, heightDp = 960))
        assertFalse(WindowLayout.isCompactHeight(960))
        assertFalse(WindowLayout.useScannerSideBar(widthDp = 600, heightDp = 960))

        // 大平板横屏（1280x800）：双栏引导与双栏设置、不压扁头部、扫码底部居中
        assertTrue(WindowLayout.useTwoPaneLayout(widthDp = 1280, heightDp = 800))
        assertFalse(WindowLayout.isCompactHeight(800))
        assertFalse(WindowLayout.useScannerSideBar(widthDp = 1280, heightDp = 800))
    }

    @Test
    fun `大屏内容限宽与抽屉限宽应在手机端为 null 并在大屏保持舒适边界`() {
        assertNull(WindowLayout.workspaceMaxWidthDp(411))
        assertNull(WindowLayout.composerMaxWidthDp(411))
        assertNull(WindowLayout.sheetMaxWidthDp(411))

        assertEquals(760, WindowLayout.workspaceMaxWidthDp(720))
        assertEquals(960, WindowLayout.workspaceMaxWidthDp(900))
        assertEquals(1140, WindowLayout.workspaceMaxWidthDp(1280))

        assertEquals(680, WindowLayout.composerMaxWidthDp(720))
        assertEquals(780, WindowLayout.composerMaxWidthDp(1280))

        assertEquals(560, WindowLayout.sheetMaxWidthDp(840))
        assertEquals(552, WindowLayout.sheetMaxWidthDp(600))
        assertEquals(880, WindowLayout.twoPaneSettingsMaxWidthDp(1280))
        assertEquals(792, WindowLayout.twoPaneSettingsMaxWidthDp(840))
    }

    @Test
    fun `远端设备形态三分类应准确识别平板且不误伤 ThinkPad 与 IdeaPad`() {
        assertEquals(WindowLayout.DeviceForm.TABLET, WindowLayout.classifyRemoteDevice("iPad Pro 13"))
        assertEquals(WindowLayout.DeviceForm.TABLET, WindowLayout.classifyRemoteDevice("Xiaomi Pad 6S Pro"))
        assertEquals(WindowLayout.DeviceForm.TABLET, WindowLayout.classifyRemoteDevice("HUAWEI MatePad Pro"))
        assertEquals(WindowLayout.DeviceForm.TABLET, WindowLayout.classifyRemoteDevice("Galaxy Tab S9"))
        assertEquals(WindowLayout.DeviceForm.TABLET, WindowLayout.classifyRemoteDevice("OPPO Pad 3"))

        assertEquals(WindowLayout.DeviceForm.PHONE, WindowLayout.classifyRemoteDevice("iPhone 16 Pro"))
        assertEquals(WindowLayout.DeviceForm.PHONE, WindowLayout.classifyRemoteDevice("Xiaomi 15 Ultra"))
        assertEquals(WindowLayout.DeviceForm.PHONE, WindowLayout.classifyRemoteDevice("Pixel 9 Pro"))

        assertEquals(WindowLayout.DeviceForm.DESKTOP, WindowLayout.classifyRemoteDevice("MacBook Pro"))
        assertEquals(WindowLayout.DeviceForm.DESKTOP, WindowLayout.classifyRemoteDevice("ThinkPad X1 Carbon"))
        assertEquals(WindowLayout.DeviceForm.DESKTOP, WindowLayout.classifyRemoteDevice("Lenovo IdeaPad Pro"))
        assertEquals(WindowLayout.DeviceForm.DESKTOP, WindowLayout.classifyRemoteDevice("Notepad++"))
    }
}
