package com.anshot.sync

import android.app.Application
import android.content.ComponentCallbacks2
import android.os.Handler
import android.os.Looper
import java.io.File

/**
 * 单进程应用入口与内存管家：
 * - 进程冷启动第一时间挂载同步历史与离线待发队列持久化文件，按配置静默恢复常驻保活与后台连接；
 * - 应用退后台或系统内存紧张时统一清理缩略图位图、QR 缓存与闲置连接池，彻底消除多进程常驻与 Binder IPC 开销。
 */
class AnShotApplication : Application() {

    override fun onCreate() {
        super.onCreate()
        val appCtx = applicationContext
        SyncRepository.attachStorage(File(appCtx.filesDir, "sync_history.json"))
        PendingOutbox.attachStorage(
            File(appCtx.filesDir, "sync_outbox.json"),
            File(appCtx.filesDir, "outbox_images")
        )
        SyncController.ensureAttached()
        Handler(Looper.getMainLooper()).post {
            val prefs = SyncPrefs(appCtx)
            if (prefs.isEnabled && prefs.isConfigured) {
                SyncWatchdog.ensureScheduled(appCtx)
                SyncRuntime.startIfNeeded(appCtx)
            }
        }
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN) {
            ThumbnailLoader.clearMemory()
            QRCodeGenerator.clearCache()
            SyncRuntime.trimBackgroundMemory()
        }
    }

    override fun onLowMemory() {
        super.onLowMemory()
        ThumbnailLoader.clearMemory()
        QRCodeGenerator.clearCache()
        SyncRuntime.trimBackgroundMemory()
    }
}
