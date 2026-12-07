package com.anshot.sync

import android.app.Activity
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.widget.Toast
import java.util.concurrent.atomic.AtomicInteger

/**
 * 透明无感瞬时捕获剪贴板窗口（独立极轻 :capture 进程，零 AppCompat/Material 依赖）：
 * Android 10+ 仅允许拥有窗口焦点的进程读取系统剪贴板；
 * 本 Activity 透明悬浮 1 帧读取剪贴板并通过 SyncBridgeClient 交给 :sync 后台进程加密上传，随后立即销毁并退出临时进程，零内存残留。
 */
class ClipboardCaptureActivity : Activity() {

    companion object {
        private val activeActivityCount = AtomicInteger(0)
        private val processHandler = Handler(Looper.getMainLooper())
    }

    private var handled = false
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        activeActivityCount.incrementAndGet()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        activeActivityCount.decrementAndGet()
        super.onDestroy()
    }

    private fun scheduleProcessExitIfIdle(delayMs: Long) {
        processHandler.postDelayed({
            if (activeActivityCount.get() <= 0) {
                Process.killProcess(Process.myPid())
            }
        }, delayMs)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || handled) return
        handled = true

        val delay = intent.getLongExtra("delay_ms", 0L).coerceIn(0L, 400L)
        val force = intent.getBooleanExtra("force", false)
        mainHandler.postDelayed({
            // 主线程只轻量读取 primaryClip，大图流暂存与 SHA-256 全部放入后台单次流完成
            val payload = ClipboardBridge.readRawClipboardLightweight(this, skipOwnFileProvider = !force)
            if (payload == null) {
                if (force) Toast.makeText(this, getString(R.string.capture_clip_empty), Toast.LENGTH_SHORT).show()
                finishQuietly()
                scheduleProcessExitIfIdle(if (force) 1600L else 300L)
                return@postDelayed
            }
            val appCtx = applicationContext
            Thread {
                val status = when (payload) {
                    is ClipboardBridge.LocalClipboardPayload.Text ->
                        SyncBridgeClient.pushTextSync(
                            appCtx,
                            text = payload.value,
                            isManual = force,
                            fromClipboard = true,
                            clipTs = payload.clipTimestamp
                        )

                    is ClipboardBridge.LocalClipboardPayload.ImageUri -> {
                        // 剪贴板图片 content:// 临时权限绑定在读取进程，单次 32KB 流边转存至共享 cacheDir 边算 SHA-256
                        val (stagedFile, digest) = ClipboardBridge.stageImageUriAndComputeDigest(appCtx, payload.uri, payload.digest)
                        val targetUri = stagedFile?.let { Uri.fromFile(it) } ?: payload.uri
                        try {
                            SyncBridgeClient.pushImageSync(
                                appCtx,
                                uri = targetUri,
                                isManual = force,
                                fromClipboard = true,
                                clipTs = payload.clipTimestamp,
                                digest = digest
                            )
                        } finally {
                            stagedFile?.let { runCatching { it.delete() } }
                        }
                    }
                }
                processHandler.post {
                    if (force) {
                        val msg = when (status) {
                            SyncEngine.PushStatus.SENT ->
                                if (payload is ClipboardBridge.LocalClipboardPayload.ImageUri) {
                                    appCtx.getString(R.string.capture_clip_image_sent)
                                } else {
                                    appCtx.getString(R.string.capture_clip_text_sent)
                                }
                            SyncEngine.PushStatus.DUPLICATE -> appCtx.getString(R.string.capture_clip_duplicate)
                            SyncEngine.PushStatus.OFFLINE -> appCtx.getString(R.string.capture_clip_offline)
                            SyncEngine.PushStatus.FAILED -> appCtx.getString(R.string.capture_clip_failed)
                        }
                        Toast.makeText(appCtx, msg, Toast.LENGTH_SHORT).show()
                    }
                    // 后台上传已交由 :sync 完成，确认无新实例后彻底回收 :capture 临时进程，实现后台零残留
                    scheduleProcessExitIfIdle(if (force) 1800L else 400L)
                }
            }.start()
            finishQuietly()
        }, delay)
    }

    private fun finishQuietly() {
        finish()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }
}
