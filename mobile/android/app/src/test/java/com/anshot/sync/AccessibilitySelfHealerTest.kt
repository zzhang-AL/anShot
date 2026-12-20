package com.anshot.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AccessibilitySelfHealerTest {

    private val full = "com.anshot.sync/com.anshot.sync.ClipboardAccessibilityService"
    private val short = "com.anshot.sync/.ClipboardAccessibilityService"

    @Test
    fun `兼容全路径与简写格式检测并安全增删，不破坏 GKD 等其他无障碍服务`() {
        val other1 = "li.songe.gkd/.service.A11yService"
        val other2 = "com.example.reader/.ScreenReader"

        assertTrue(AccessibilitySelfHealer.containsComponentInEnabledList("$other1:$short:$other2", full, short))
        assertTrue(AccessibilitySelfHealer.containsComponentInEnabledList(full, full, short))
        assertFalse(AccessibilitySelfHealer.containsComponentInEnabledList("$other1:$other2", full, short))

        val removed = AccessibilitySelfHealer.removeComponentFromEnabledList("$other1:$short:$other2:$full", full, short)
        assertEquals("$other1:$other2", removed)

        val appended = AccessibilitySelfHealer.appendComponentToEnabledList(removed, full, short)
        assertEquals("$other1:$other2:$full", appended)

        // 空列表追加不产生前导冒号
        assertEquals(full, AccessibilitySelfHealer.appendComponentToEnabledList("", full, short))
    }

    @Test
    fun `厂商 ROM 识别覆盖主流国产与国际品牌`() {
        assertEquals(BackgroundHealthChecker.OemFamily.XIAOMI, BackgroundHealthChecker.detectOemFamily("Xiaomi", "Redmi"))
        assertEquals(BackgroundHealthChecker.OemFamily.OPPO_COLOROS, BackgroundHealthChecker.detectOemFamily("OnePlus", "OnePlus"))
        assertEquals(BackgroundHealthChecker.OemFamily.OPPO_COLOROS, BackgroundHealthChecker.detectOemFamily("OPPO", "realme"))
        assertEquals(BackgroundHealthChecker.OemFamily.VIVO_ORIGINOS, BackgroundHealthChecker.detectOemFamily("vivo", "iQOO"))
        assertEquals(BackgroundHealthChecker.OemFamily.HUAWEI_HONOR, BackgroundHealthChecker.detectOemFamily("HONOR", "HONOR"))
        assertEquals(BackgroundHealthChecker.OemFamily.SAMSUNG, BackgroundHealthChecker.detectOemFamily("samsung", "samsung"))
        assertEquals(BackgroundHealthChecker.OemFamily.GENERIC, BackgroundHealthChecker.detectOemFamily("Google", "Pixel"))
    }
}
