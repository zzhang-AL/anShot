package com.anshot.sync

import android.content.Context
import android.view.ViewGroup
import androidx.annotation.DrawableRes

/**
 * 平板、折叠屏与多窗口自适应布局策略（遵循 Material 3 Window Size Classes）。
 *
 * 所有断点与决策方法保持纯函数形态，便于纯 JVM 单测锁定，并由 Activity / Sheet / Scanner 统一复用。
 */
internal object WindowLayout {

    enum class WidthClass { COMPACT, MEDIUM, EXPANDED }
    enum class DeviceForm { PHONE, TABLET, DESKTOP }

    /** 按 Material 3 Window Size Class 划分窗口宽度档位（兼容平板横竖屏、折叠屏与分屏小窗）。 */
    fun widthClassOf(widthDp: Int): WidthClass = when {
        widthDp >= 840 -> WidthClass.EXPANDED
        widthDp >= 600 -> WidthClass.MEDIUM
        else -> WidthClass.COMPACT
    }

    /** 是否处于高度受限的紧凑场景（如手机横屏、矮分屏），区别于高度充裕的平板横屏。 */
    fun isCompactHeight(heightDp: Int): Boolean = heightDp in 1..499

    /** 主列表卡片列数：手机单列（<600dp）、中屏/小平板双列（600..1099dp）、大平板横屏三列（>=1100dp）。 */
    fun listSpanCount(widthDp: Int): Int = when {
        widthDp >= 1100 -> 3
        widthDp >= 600 -> 2
        else -> 1
    }

    /** 工作区主体最大内容宽度（dp）；null 表示铺满全宽。 */
    fun workspaceMaxWidthDp(widthDp: Int): Int? = when {
        widthDp >= 1100 -> 1140
        widthDp >= 840 -> 960
        widthDp >= 600 -> 760
        else -> null
    }

    /** 底部快捷输入栏最大宽度（dp）：大屏下收敛为舒适输入宽度，避免横拉过长。 */
    fun composerMaxWidthDp(widthDp: Int): Int? = when {
        widthDp >= 840 -> 780
        widthDp >= 600 -> 680
        else -> null
    }

    /** 是否启用大屏左右双栏布局（Onboarding 双栏引导、设置抽屉 Master-Detail 双栏）。 */
    fun useTwoPaneLayout(widthDp: Int, heightDp: Int): Boolean =
        widthDp >= 840 && heightDp >= 480

    /** 单栏底部抽屉在大屏上的居中限宽（dp）；null 表示铺满全宽。 */
    fun sheetMaxWidthDp(widthDp: Int, preferredMaxDp: Int = 560): Int? =
        if (widthDp >= 600) minOf(preferredMaxDp, (widthDp - 48).coerceAtLeast(360)) else null

    /** 双栏设置抽屉在大屏上的居中限宽（dp）。 */
    fun twoPaneSettingsMaxWidthDp(widthDp: Int): Int =
        minOf(880, (widthDp - 48).coerceAtLeast(640))

    /** 扫码页是否将相册/手动输入切换为右侧竖排（仅矮横屏如手机横屏启用，平板横屏保留底部居中）。 */
    fun useScannerSideBar(widthDp: Int, heightDp: Int): Boolean =
        widthDp > heightDp && heightDp < 540

    /** 判断本机是否为平板级设备（基于 smallestScreenWidthDp >= 600）。 */
    fun isTabletSmallestWidth(smallestWidthDp: Int): Boolean = smallestWidthDp >= 600

    /** 按设备名识别远端设备形态（平板 / 手机 / 电脑），避免把 iPad / 安卓平板误判成手机。 */
    fun classifyRemoteDevice(deviceName: String): DeviceForm {
        val lower = deviceName.trim().lowercase()
        val isLaptopWithPadInName = lower.contains("thinkpad") ||
            lower.contains("ideapad") ||
            lower.contains("notepad")
        val isTablet = !isLaptopWithPadInName && (
            lower.contains("ipad") ||
                lower.contains("tablet") ||
                lower.contains("matepad") ||
                lower.contains("mi pad") ||
                lower.contains("redmi pad") ||
                lower.contains("xiaomi pad") ||
                lower.contains("oppo pad") ||
                lower.contains("vivo pad") ||
                lower.contains("oneplus pad") ||
                lower.contains("honor pad") ||
                lower.contains("galaxy tab") ||
                lower.contains("lenovo tab") ||
                lower.contains("pad ") ||
                lower.endsWith(" pad") ||
                lower.endsWith("pad")
            )
        if (isTablet) return DeviceForm.TABLET

        val isPhone = lower.contains("iphone") ||
            lower.contains("android") ||
            lower.contains("pixel") ||
            lower.contains("xiaomi") ||
            lower.contains("redmi") ||
            lower.contains("huawei") ||
            lower.contains("honor") ||
            lower.contains("oppo") ||
            lower.contains("vivo") ||
            lower.contains("oneplus") ||
            lower.contains("samsung") ||
            lower.contains("realme") ||
            lower.contains("phone")
        return if (isPhone) DeviceForm.PHONE else DeviceForm.DESKTOP
    }

    // ==================== Context 便捷方法 ====================

    fun widthDp(context: Context): Int = context.resources.configuration.screenWidthDp

    fun heightDp(context: Context): Int = context.resources.configuration.screenHeightDp

    fun isTabletDevice(context: Context): Boolean =
        isTabletSmallestWidth(context.resources.configuration.smallestScreenWidthDp)

    fun isCompactHeight(context: Context): Boolean =
        isCompactHeight(heightDp(context))

    fun useTwoPane(context: Context): Boolean =
        useTwoPaneLayout(widthDp(context), heightDp(context))

    fun resolvedPxOrMatch(context: Context, maxWidthDp: Int?): Int =
        if (maxWidthDp != null) {
            minOf(UiKit.dp(context, maxWidthDp), context.resources.displayMetrics.widthPixels)
        } else {
            ViewGroup.LayoutParams.MATCH_PARENT
        }

    @DrawableRes
    fun iconResFor(form: DeviceForm): Int = when (form) {
        DeviceForm.TABLET -> R.drawable.ic_tablet_mini
        DeviceForm.PHONE -> R.drawable.ic_phone_mini
        DeviceForm.DESKTOP -> R.drawable.ic_laptop_mini
    }
}
