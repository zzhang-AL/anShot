package com.anshot.sync

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * 可选通知栏保活外壳（默认不启动，绝不在手机状态栏常驻图标）。
 *
 * 所有同步引擎与推送能力均已下沉至零通知的 SyncRuntime；
 * 仅当用户在设置中手动开启「通知栏保活」时，本服务才挂载极低存在感（IMPORTANCE_MIN）通知。
 */
class SyncForegroundService : Service() {

    companion object {
        const val CHANNEL_ID = "anshot_sync_silent_keeper_v2"
        const val NOTIFICATION_ID = 1001

        const val ACTION_START_KEEPER = "com.anshot.sync.ACTION_START_KEEPER"
        const val ACTION_STOP_KEEPER = "com.anshot.sync.ACTION_STOP_KEEPER"
        const val ACTION_STOP_ALL = "com.anshot.sync.ACTION_STOP_ALL"
        const val ACTION_CAPTURE_CLIPBOARD = "com.anshot.sync.ACTION_CAPTURE_CLIPBOARD"

        fun startOrRestart(context: Context) = SyncRuntime.startOrRestart(context)
        fun stop(context: Context) = SyncRuntime.stop(context)
        fun pushText(
            context: Context,
            text: String,
            isManual: Boolean = false,
            onResult: ((SyncEngine.PushStatus) -> Unit)? = null
        ) = SyncRuntime.pushText(context, text, isManual = isManual, onResult = onResult)

        fun pushImage(
            context: Context,
            uri: Uri,
            isManual: Boolean = false,
            onResult: ((SyncEngine.PushStatus) -> Unit)? = null
        ) = SyncRuntime.pushImage(context, uri, isManual = isManual, onResult = onResult)
        fun deleteItem(context: Context, itemId: String) = SyncRuntime.deleteItem(context, itemId)
        fun syncNow(context: Context) = SyncRuntime.syncNow(context)

        fun startNotificationKeeper(context: Context) {
            val intent = Intent(context, SyncForegroundService::class.java).setAction(ACTION_START_KEEPER)
            runCatching { ContextCompat.startForegroundService(context, intent) }
        }

        fun stopNotificationKeeper(context: Context) {
            val intent = Intent(context, SyncForegroundService::class.java).setAction(ACTION_STOP_KEEPER)
            runCatching { context.stopService(intent) }
        }
    }

    private val statusListener: () -> Unit = {
        if (SyncPrefs(this).keepAliveNotification) {
            updateNotification(SyncRepository.status.label)
        }
    }

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
        SyncRepository.addListener(statusListener)
        startForegroundWithType(buildNotification(SyncRepository.status.label))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP_KEEPER -> {
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_STOP_ALL -> {
                SyncPrefs(this).isEnabled = false
                SyncRuntime.stop(this)
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_CAPTURE_CLIPBOARD -> {
                val cap = Intent(this, ClipboardCaptureActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
                    .putExtra("force", true)
                startActivity(cap)
            }

            else -> {
                if (!SyncPrefs(this).keepAliveNotification) {
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                    return START_NOT_STICKY
                }
                SyncRuntime.startIfNeeded(this)
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        SyncRepository.removeListener(statusListener)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun startForegroundWithType(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun updateNotification(statusText: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIFICATION_ID, buildNotification(statusText))
    }

    private fun ensureChannel() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        // 清理旧版 IMPORTANCE_LOW 渠道，彻底不留状态栏图标残留
        runCatching { nm.deleteNotificationChannel("anshot_sync_channel") }
        if (nm.getNotificationChannel(CHANNEL_ID) != null) return
        val ch = NotificationChannel(CHANNEL_ID, "后台保活（静默）", NotificationManager.IMPORTANCE_MIN).apply {
            description = "仅在手动开启「通知栏保活」时使用的静默通道"
            setShowBadge(false)
        }
        nm.createNotificationChannel(ch)
    }

    private fun buildNotification(statusText: String): Notification {
        val openIntent = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val sendClipIntent = PendingIntent.getService(
            this, 1,
            Intent(this, SyncForegroundService::class.java).setAction(ACTION_CAPTURE_CLIPBOARD),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val stopIntent = PendingIntent.getService(
            this, 2,
            Intent(this, SyncForegroundService::class.java).setAction(ACTION_STOP_ALL),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_sync_tile)
            .setContentTitle("anShot 同步")
            .setContentText(statusText)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .setSilent(true)
            .setContentIntent(openIntent)
            .addAction(0, "同步当前剪贴板", sendClipIntent)
            .addAction(0, "停止", stopIntent)
            .build()
    }
}
