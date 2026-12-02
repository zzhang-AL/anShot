package com.anshot.sync

import android.app.ActivityManager
import android.app.Application
import android.content.ComponentCallbacks2
import android.os.Build
import android.os.Process

/**
 * 全局应用入口与按进程隔离的内存管家：
 * - :sync 纯后台进程仅维护轻量同步引擎，绝不触碰任何 UI / Bitmap / RenderThread 类；
 * - 主 UI 进程退到后台第一时间清空缩略图缓存并通知 :sync 进程清理闲置连接。
 */
class AnShotApplication : Application() {

    private val isSyncProcess: Boolean by lazy { currentProcessName().endsWith(":sync") }

    private fun currentProcessName(): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            return getProcessName() ?: packageName
        }
        val pid = Process.myPid()
        val am = getSystemService(ACTIVITY_SERVICE) as? ActivityManager
        return am?.runningAppProcesses?.firstOrNull { it.pid == pid }?.processName ?: packageName
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN) {
            if (isSyncProcess) {
                SyncRuntime.trimBackgroundMemory()
            } else {
                ThumbnailLoader.clearMemory()
            }
        }
    }

    override fun onLowMemory() {
        super.onLowMemory()
        if (isSyncProcess) {
            SyncRuntime.trimBackgroundMemory()
        } else {
            ThumbnailLoader.clearMemory()
        }
    }
}
