package com.anshot.sync

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.UserManager

/**
 * 重启 / 覆盖升级自恢复接收器：
 * 手机重启、解锁或覆盖安装新版本后自动检测已保存配对，静默恢复常驻保活与实时同步，无需手动打开 App。
 */
class SyncBootReceiver : BroadcastReceiver() {

    companion object {
        private val SUPPORTED_ACTIONS = setOf(
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_LOCKED_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON",
            "com.htc.intent.action.QUICKBOOT_POWERON"
        )
    }

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action !in SUPPORTED_ACTIONS) return
        val appCtx = context.applicationContext
        // Direct Boot 解锁前无法读取凭据加密区 SharedPreferences，等待正式 BOOT_COMPLETED 再恢复
        val um = appCtx.getSystemService(Context.USER_SERVICE) as? UserManager
        if (um != null && !um.isUserUnlocked) return

        val prefs = SyncPrefs(appCtx)
        if (prefs.isEnabled && prefs.isConfigured) {
            SyncWatchdog.ensureScheduled(appCtx)
            SyncRuntime.startIfNeeded(appCtx)
            AccessibilitySelfHealer.tryAutoHealIfNeeded(appCtx, force = true)
        }
    }
}
