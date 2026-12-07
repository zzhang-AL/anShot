package com.anshot.sync

import android.content.Context

/**
 * 纯界面态偏好（仅 UI 进程读写，独立文件避免与 :sync 进程的 SyncPrefs 互相覆盖）：
 * - 关闭「复制后自动同步」引导横幅后不再每次冷启动复现；
 * - 卡片手势提示（点一下复制 / 长按看全文）只提示一次。
 */
internal object UiPrefs {

    private const val FILE = "anshot_ui_prefs"

    private fun sp(context: Context) =
        context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)

    fun isAxBannerDismissed(context: Context): Boolean =
        sp(context).getBoolean("ax_banner_dismissed", false)

    fun setAxBannerDismissed(context: Context, dismissed: Boolean) {
        sp(context).edit().putBoolean("ax_banner_dismissed", dismissed).apply()
    }

    fun isGestureHintShown(context: Context): Boolean =
        sp(context).getBoolean("gesture_hint_shown", false)

    fun setGestureHintShown(context: Context, shown: Boolean) {
        sp(context).edit().putBoolean("gesture_hint_shown", shown).apply()
    }
}
