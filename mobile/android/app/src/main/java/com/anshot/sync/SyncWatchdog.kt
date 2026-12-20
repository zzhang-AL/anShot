package com.anshot.sync

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Build

/**
 * 极轻量系统 JobScheduler 后台自愈看门狗：
 * - 不引入额外第三方库、不持有常驻 WakeLock；
 * - 每 15 分钟巡检一次后台连接与保活前台服务状态，进程被极度低内存回收或重启后自动恢复；
 * - 当多任务划掉卡片触发 `onTaskRemoved` 时，通过一次性短延迟任务快速自愈。
 */
object SyncWatchdog {

    private const val JOB_ID_PERIODIC = 2041
    private const val JOB_ID_RECOVERY = 2042
    private const val PERIODIC_INTERVAL_MS = 15L * 60_000L
    private const val PERIODIC_FLEX_MS = 5L * 60_000L
    private const val RECOVERY_DELAY_MS = 1_500L

    fun ensureScheduled(context: Context) {
        val appCtx = context.applicationContext
        val prefs = SyncPrefs(appCtx)
        if (!prefs.isEnabled || !prefs.isConfigured) {
            cancel(appCtx)
            return
        }
        val scheduler = appCtx.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
        if (scheduler.getPendingJob(JOB_ID_PERIODIC) != null) return

        val component = ComponentName(appCtx, SyncKeepAliveJobService::class.java)
        val builder = JobInfo.Builder(JOB_ID_PERIODIC, component)
            .setPersisted(true)
            .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
            .setBackoffCriteria(30_000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            builder.setPeriodic(PERIODIC_INTERVAL_MS, PERIODIC_FLEX_MS)
        } else {
            builder.setPeriodic(PERIODIC_INTERVAL_MS)
        }
        runCatching { scheduler.schedule(builder.build()) }
    }

    fun scheduleImmediateRecovery(context: Context, delayMs: Long = RECOVERY_DELAY_MS) {
        val appCtx = context.applicationContext
        val prefs = SyncPrefs(appCtx)
        if (!prefs.isEnabled || !prefs.isConfigured) return
        val scheduler = appCtx.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
        val component = ComponentName(appCtx, SyncKeepAliveJobService::class.java)
        val info = JobInfo.Builder(JOB_ID_RECOVERY, component)
            .setMinimumLatency(delayMs.coerceIn(500L, 15_000L))
            .setOverrideDeadline((delayMs + 5_000L).coerceAtMost(30_000L))
            .setRequiredNetworkType(JobInfo.NETWORK_TYPE_NONE)
            .build()
        runCatching { scheduler.schedule(info) }
    }

    fun cancel(context: Context) {
        val scheduler = context.applicationContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
        runCatching { scheduler.cancel(JOB_ID_PERIODIC) }
        runCatching { scheduler.cancel(JOB_ID_RECOVERY) }
    }
}

class SyncKeepAliveJobService : JobService() {

    override fun onStartJob(params: JobParameters?): Boolean {
        val appCtx = applicationContext
        val prefs = SyncPrefs(appCtx)
        if (!prefs.isEnabled || !prefs.isConfigured) {
            SyncWatchdog.cancel(appCtx)
            return false
        }
        SyncRuntime.startIfNeeded(appCtx)
        SyncRuntime.onDeviceAwake(appCtx, probeClipboard = false)
        if (prefs.keepAliveNotification && !SyncForegroundService.isRunning) {
            SyncForegroundService.startNotificationKeeper(appCtx)
        }
        return false
    }

    override fun onStopJob(params: JobParameters?): Boolean = false
}
