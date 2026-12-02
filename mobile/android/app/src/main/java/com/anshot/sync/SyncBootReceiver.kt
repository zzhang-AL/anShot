package com.anshot.sync

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * 极轻量重启/升级自恢复接收器（运行于 :sync 纯后台进程）：
 * 手机重启或覆盖安装新版本后自动检测已保存配对，静默恢复实时同步，无需用户手动打开 App 或重新扫码。
 */
class SyncBootReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED && action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val appCtx = context.applicationContext
        val prefs = SyncPrefs(appCtx)
        if (prefs.isEnabled && prefs.isConfigured) {
            SyncRuntime.startIfNeeded(appCtx)
        }
    }
}
