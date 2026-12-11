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
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.widget.Toast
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

        private const val STOP_CONFIRM_WINDOW_MS = 5_000L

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

    private val mainHandler = Handler(Looper.getMainLooper())
    private var resetStopArmRunnable: Runnable? = null
    @Volatile
    private var lastNotifiedText: String? = null

    private val statusListener: () -> Unit = {
        if (SyncPrefs(this).keepAliveNotification && !isStopArmed()) {
            updateNotification(resolveStatusNotificationText())
        }
    }

    /** 「暂停同步」两段确认：第一次点击只武装，5 秒内再点一次才真正暂停（避免通知栏误触直接关掉同步）。 */
    @Volatile
    private var stopArmedAtMs: Long = 0L

    private fun isStopArmed(): Boolean =
        stopArmedAtMs != 0L && SystemClock.elapsedRealtime() - stopArmedAtMs <= STOP_CONFIRM_WINDOW_MS

    private fun resolveStatusNotificationText(): String {
        val prefs = SyncPrefs(this)
        val pres = StatusPresenter.present(SyncRepository.status, prefs.isEnabled, prefs.isConfigured)
        return StatusPresenter.resolve(this, pres.title)
    }

    private fun clearStopArmTimer() {
        resetStopArmRunnable?.let { mainHandler.removeCallbacks(it) }
        resetStopArmRunnable = null
    }

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
        SyncRepository.addListener(statusListener)
        val initialText = resolveStatusNotificationText()
        lastNotifiedText = initialText
        startForegroundWithType(buildNotification(initialText))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP_KEEPER -> {
                clearStopArmTimer()
                stopArmedAtMs = 0L
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_STOP_ALL -> {
                if (!isStopArmed()) {
                    stopArmedAtMs = SystemClock.elapsedRealtime()
                    updateNotification(getString(R.string.notification_pause_confirm))
                    clearStopArmTimer()
                    val task = Runnable {
                        if (stopArmedAtMs != 0L) {
                            stopArmedAtMs = 0L
                            if (SyncPrefs(this).keepAliveNotification) {
                                updateNotification(resolveStatusNotificationText())
                            }
                        }
                    }
                    resetStopArmRunnable = task
                    mainHandler.postDelayed(task, STOP_CONFIRM_WINDOW_MS + 100L)
                    return START_STICKY
                }
                clearStopArmTimer()
                stopArmedAtMs = 0L
                SyncPrefs(this).isEnabled = false
                SyncRuntime.stop(this)
                SyncBridgeProvider.notifyStateChanged(this)
                Toast.makeText(this, R.string.notification_paused, Toast.LENGTH_SHORT).show()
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
        clearStopArmTimer()
        SyncRepository.removeListener(statusListener)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onTimeout(startId: Int, fgsType: Int) {
        // Android 15+ (targetSdk 36) 对 dataSync 前台服务施加 6h/24h 配额，超时必须立即自停防 RemoteServiceException 崩溃
        clearStopArmTimer()
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf(startId)
    }

    private fun startForegroundWithType(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun updateNotification(statusText: String) {
        // 通知正文未变时跳过重建 Notification 与 3 个 PendingIntent 及跨进程 NotificationManager IPC
        if (statusText == lastNotifiedText) return
        lastNotifiedText = statusText
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIFICATION_ID, buildNotification(statusText))
    }

    private fun ensureChannel() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        // 清理旧版 IMPORTANCE_LOW 渠道，彻底不留状态栏图标残留
        runCatching { nm.deleteNotificationChannel("anshot_sync_channel") }
        if (nm.getNotificationChannel(CHANNEL_ID) != null) return
        val ch = NotificationChannel(CHANNEL_ID, getString(R.string.notification_channel_name), NotificationManager.IMPORTANCE_MIN).apply {
            description = getString(R.string.notification_channel_desc)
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
            .setContentTitle(getString(R.string.app_name))
            .setContentText(statusText)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .setSilent(true)
            .setContentIntent(openIntent)
            .addAction(0, getString(R.string.notification_action_sync_clip), sendClipIntent)
            .addAction(0, getString(R.string.notification_action_pause), stopIntent)
            .build()
    }
}
