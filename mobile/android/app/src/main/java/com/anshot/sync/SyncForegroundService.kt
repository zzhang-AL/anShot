package com.anshot.sync

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.widget.Toast
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * 24/7 常驻保活前台服务（默认开启，静默低打扰，无声无震动无横幅）：
 *
 * - 使用 Android 14–16 `specialUse` 前台服务类型，彻底解除 `dataSync` 6 小时/24 小时硬超时与开机启动限制；
 * - 升级为静默 `IMPORTANCE_LOW` 渠道 + `setOngoing(true)`，使进程稳居前台保活优先级，防止系统冻结 WebSocket；
 * - 监听 `onTaskRemoved` 自动调度 `SyncWatchdog` 自愈，多任务划卡后仍可恢复后台同步。
 */
class SyncForegroundService : Service() {

    companion object {
        const val CHANNEL_ID = "anshot_sync_keeper_v3"
        const val NOTIFICATION_ID = 1001

        const val ACTION_START_KEEPER = "com.anshot.sync.ACTION_START_KEEPER"
        const val ACTION_STOP_KEEPER = "com.anshot.sync.ACTION_STOP_KEEPER"
        const val ACTION_STOP_ALL = "com.anshot.sync.ACTION_STOP_ALL"
        const val ACTION_CAPTURE_CLIPBOARD = "com.anshot.sync.ACTION_CAPTURE_CLIPBOARD"

        private const val STOP_CONFIRM_WINDOW_MS = 5_000L

        @Volatile
        var isRunning: Boolean = false
            private set

        fun startNotificationKeeper(context: Context): Boolean {
            val intent = Intent(context, SyncForegroundService::class.java).setAction(ACTION_START_KEEPER)
            return runCatching {
                ContextCompat.startForegroundService(context, intent)
                true
            }.getOrDefault(false)
        }

        fun stopNotificationKeeper(context: Context) {
            val intent = Intent(context, SyncForegroundService::class.java).setAction(ACTION_STOP_KEEPER)
            runCatching { context.stopService(intent) }
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val prefs by lazy { SyncPrefs(applicationContext) }
    private val notificationManager by lazy { getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager }
    private val openPendingIntent by lazy {
        PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
    }
    private val sendClipPendingIntent by lazy {
        PendingIntent.getService(
            this,
            1,
            Intent(this, SyncForegroundService::class.java).setAction(ACTION_CAPTURE_CLIPBOARD),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
    }
    private val stopPendingIntent by lazy {
        PendingIntent.getService(
            this,
            2,
            Intent(this, SyncForegroundService::class.java).setAction(ACTION_STOP_ALL),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
    }
    private var resetStopArmRunnable: Runnable? = null

    @Volatile
    private var lastNotifiedText: String? = null

    private val statusListener: () -> Unit = {
        if (prefs.keepAliveNotification && !isStopArmed()) {
            updateNotification(resolveStatusNotificationText())
        }
    }

    /** 「暂停同步」两段确认：第一次点击只武装，5 秒内再点一次才真正暂停（避免通知栏误触直接关掉同步）。 */
    @Volatile
    private var stopArmedAtMs: Long = 0L

    private fun isStopArmed(): Boolean =
        stopArmedAtMs != 0L && SystemClock.elapsedRealtime() - stopArmedAtMs <= STOP_CONFIRM_WINDOW_MS

    private fun resolveStatusNotificationText(): String {
        // 通知栏仅展示稳定连接态/设备数/待发数，剥离高频抖动的 rttMs，避免每轮心跳唤醒 SystemUI 重绘通知
        val stableStatus = SyncRepository.status.copy(rttMs = null)
        val pres = StatusPresenter.present(stableStatus, prefs.isEnabled, prefs.isConfigured)
        val base = StatusPresenter.resolve(this, pres.title)
        val pending = SyncRuntime.pendingOutboxCount()
        return if (pending > 0) {
            getString(R.string.notification_status_with_pending, base, pending)
        } else {
            base
        }
    }

    private fun clearStopArmTimer() {
        resetStopArmRunnable?.let { mainHandler.removeCallbacks(it) }
        resetStopArmRunnable = null
    }

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        ensureChannel()
        SyncRepository.addListener(statusListener)
        PendingOutbox.addListener(statusListener)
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
                            if (prefs.keepAliveNotification) {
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
                prefs.isEnabled = false
                SyncRuntime.stop(this)
                SyncController.notifyStateChanged()
                Toast.makeText(this, R.string.notification_paused, Toast.LENGTH_SHORT).show()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_CAPTURE_CLIPBOARD -> {
                val cap = Intent(this, ClipboardCaptureActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
                    .putExtra("force", true)
                runCatching { startActivity(cap) }
            }

            else -> {
                if (!prefs.keepAliveNotification || !prefs.isEnabled || !prefs.isConfigured) {
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                    return START_NOT_STICKY
                }
                SyncWatchdog.ensureScheduled(this)
                SyncRuntime.startIfNeeded(this)
                updateNotification(resolveStatusNotificationText())
            }
        }
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        if (prefs.isEnabled && prefs.isConfigured && prefs.keepAliveNotification) {
            SyncWatchdog.scheduleImmediateRecovery(applicationContext)
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        isRunning = false
        clearStopArmTimer()
        SyncRepository.removeListener(statusListener)
        PendingOutbox.removeListener(statusListener)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onTimeout(startId: Int, fgsType: Int) {
        clearStopArmTimer()
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf(startId)
        if (prefs.isEnabled && prefs.isConfigured) {
            SyncWatchdog.scheduleImmediateRecovery(applicationContext, delayMs = 3_000L)
        }
    }

    private fun startForegroundWithType(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun updateNotification(statusText: String) {
        if (statusText == lastNotifiedText) return
        lastNotifiedText = statusText
        notificationManager.notify(NOTIFICATION_ID, buildNotification(statusText))
    }

    private fun ensureChannel() {
        val nm = notificationManager
        runCatching { nm.deleteNotificationChannel("anshot_sync_channel") }
        runCatching { nm.deleteNotificationChannel("anshot_sync_silent_keeper_v2") }
        if (nm.getNotificationChannel(CHANNEL_ID) != null) return
        val ch = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.notification_channel_name),
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = getString(R.string.notification_channel_desc)
            setShowBadge(false)
            setSound(null, null)
            enableLights(false)
            enableVibration(false)
        }
        nm.createNotificationChannel(ch)
    }

    private fun buildNotification(statusText: String): Notification {
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_sync_tile)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(statusText)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setOngoing(true)
            .setSilent(true)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(openPendingIntent)
            .addAction(0, getString(R.string.notification_action_sync_clip), sendClipPendingIntent)
            .addAction(0, getString(R.string.notification_action_pause), stopPendingIntent)
            .build()
    }
}
