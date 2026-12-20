package com.anshot.sync

import android.app.Activity
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.Toast

/**
 * 透明无感瞬时捕获剪贴板窗口（单进程轻量 Activity，零 AppCompat/Material 依赖）：
 * Android 10–16 仅允许拥有窗口焦点的窗口读取系统剪贴板；
 * 本 Activity 透明悬浮 1 帧读取剪贴板并立即抢占图片 FD，随后交由 `BackgroundClipboardCaptureCoordinator`
 * 后台流式哈希并加密推送，窗口在同帧内立刻销毁，零动画零闪屏。
 */
class ClipboardCaptureActivity : Activity() {

    companion object {
        const val EXTRA_FORCE = "force"
        const val EXTRA_SILENT = "silent"
        const val EXTRA_DELAY_MS = "delay_ms"
    }

    private var handled = false
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
        // 兜底防滞留：极少数 ROM 未分发焦点时 500ms 后自动自毁，绝不留下透明遮罩
        mainHandler.postDelayed({
            if (!handled && !isFinishing) {
                handled = true
                finishQuietly()
            }
        }, 500L)
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || handled) return
        handled = true

        val delay = intent.getLongExtra(EXTRA_DELAY_MS, 0L).coerceIn(0L, 400L)
        val force = intent.getBooleanExtra(EXTRA_FORCE, false)
        val silent = intent.getBooleanExtra(EXTRA_SILENT, !force)
        mainHandler.postDelayed({
            val payload = ClipboardBridge.readRawClipboardLightweight(
                this,
                skipOwnFileProvider = !force,
                allowTimestampShortCircuit = !force
            )
            if (payload == null) {
                if (force && !silent) {
                    Toast.makeText(this, getString(R.string.capture_clip_empty), Toast.LENGTH_SHORT).show()
                }
                finishQuietly()
                return@postDelayed
            }
            val appCtx = applicationContext
            BackgroundClipboardCaptureCoordinator.dispatchPayloadOffMain(
                context = appCtx,
                payload = payload,
                isManual = force
            ) { status ->
                if (force && !silent) {
                    Handler(Looper.getMainLooper()).post {
                        val msg = when (status) {
                            SyncEngine.PushStatus.SENT ->
                                if (payload is ClipboardBridge.LocalClipboardPayload.ImageUri) {
                                    appCtx.getString(R.string.capture_clip_image_sent)
                                } else {
                                    appCtx.getString(R.string.capture_clip_text_sent)
                                }
                            SyncEngine.PushStatus.QUEUED -> appCtx.getString(R.string.capture_clip_queued)
                            SyncEngine.PushStatus.DUPLICATE -> appCtx.getString(R.string.capture_clip_duplicate)
                            SyncEngine.PushStatus.OFFLINE -> appCtx.getString(R.string.capture_clip_offline)
                            SyncEngine.PushStatus.FAILED -> appCtx.getString(R.string.capture_clip_failed)
                        }
                        Toast.makeText(appCtx, msg, Toast.LENGTH_SHORT).show()
                    }
                }
            }
            finishQuietly()
        }, delay)
    }

    private fun finishQuietly() {
        finish()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }
}
