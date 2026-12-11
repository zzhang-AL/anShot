package com.anshot.sync

import android.app.Activity
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.Toast

/**
 * 透明无感瞬时捕获剪贴板窗口（单进程轻量 Activity，零 AppCompat/Material 依赖）：
 * Android 10+ 仅允许拥有窗口焦点的窗口读取系统剪贴板；
 * 本 Activity 透明悬浮 1 帧读取剪贴板并在同进程内直接交由 SyncController 加密上传，随后立即关闭销毁。
 */
class ClipboardCaptureActivity : Activity() {

    private var handled = false
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        super.onDestroy()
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
                return@postDelayed
            }
            val appCtx = applicationContext
            Thread {
                val status = when (payload) {
                    is ClipboardBridge.LocalClipboardPayload.Text ->
                        SyncController.pushTextSync(
                            appCtx,
                            text = payload.value,
                            isManual = force,
                            fromClipboard = true,
                            clipTs = payload.clipTimestamp
                        )

                    is ClipboardBridge.LocalClipboardPayload.ImageUri -> {
                        val (stagedFile, digest) = ClipboardBridge.stageImageUriAndComputeDigest(appCtx, payload.uri, payload.digest)
                        val targetUri = stagedFile?.let { Uri.fromFile(it) } ?: payload.uri
                        try {
                            SyncController.pushImageSync(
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
                if (force) {
                    Handler(Looper.getMainLooper()).post {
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
