package com.anshot.sync

import android.app.Activity
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.widget.Toast
import java.io.File

/**
 * 透明无感瞬时捕获剪贴板窗口（独立极轻 :capture 进程，零 AppCompat/Material 依赖）：
 * Android 10+ 仅允许拥有窗口焦点的进程读取系统剪贴板；
 * 本 Activity 透明悬浮 1 帧读取剪贴板并通过 SyncBridgeClient 交给 :sync 后台进程加密上传，随后立即销毁并退出临时进程，零内存残留。
 */
class ClipboardCaptureActivity : Activity() {

    private var handled = false
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || handled) return
        handled = true

        val delay = intent.getLongExtra("delay_ms", 0L).coerceIn(0L, 400L)
        val force = intent.getBooleanExtra("force", false)
        mainHandler.postDelayed({
            val payload = ClipboardBridge.readRawClipboard(this, skipOwnFileProvider = !force)
            if (payload == null) {
                if (force) Toast.makeText(this, "剪贴板无新内容", Toast.LENGTH_SHORT).show()
                finishQuietly()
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
                        // 剪贴板图片 content:// 临时权限绑定在读取进程，先转存至共享 cacheDir 再交给 :sync 进程上传，避免跨进程 SecurityException
                        val stagedFile = stageImageUriForSyncProcess(appCtx, payload.uri)
                        val targetUri = stagedFile?.let { Uri.fromFile(it) } ?: payload.uri
                        try {
                            SyncBridgeClient.pushImageSync(
                                appCtx,
                                uri = targetUri,
                                isManual = force,
                                fromClipboard = true,
                                clipTs = payload.clipTimestamp,
                                digest = payload.digest
                            )
                        } finally {
                            stagedFile?.let { runCatching { it.delete() } }
                        }
                    }
                }
                mainHandler.post {
                    if (force) {
                        val msg = when (status) {
                            SyncEngine.PushStatus.SENT ->
                                if (payload is ClipboardBridge.LocalClipboardPayload.ImageUri) "已同步剪贴板图片到 Mac" else "已同步剪贴板到 Mac"
                            SyncEngine.PushStatus.DUPLICATE -> "剪贴板内容已同步"
                            SyncEngine.PushStatus.OFFLINE -> "尚未连接 Mac"
                            SyncEngine.PushStatus.FAILED -> "同步失败，请检查网络"
                        }
                        Toast.makeText(appCtx, msg, Toast.LENGTH_SHORT).show()
                    }
                    // 后台上传已交由 :sync 完成，500ms 后彻底回收 :capture 临时进程，实现后台零残留
                    mainHandler.postDelayed({
                        Process.killProcess(Process.myPid())
                    }, if (force) 1800L else 400L)
                }
            }.start()
            finishQuietly()
        }, delay)
    }

    private fun stageImageUriForSyncProcess(context: android.content.Context, uri: Uri): File? = runCatching {
        if (uri.scheme == "file") return@runCatching null
        val dir = File(context.cacheDir, "clip_stage").apply { mkdirs() }
        val tmp = File(dir, "clip_${System.currentTimeMillis()}.bin")
        context.contentResolver.openInputStream(uri)?.use { input ->
            tmp.outputStream().use { output -> input.copyTo(output) }
        } ?: return@runCatching null
        if (tmp.length() > 0L) tmp else {
            tmp.delete()
            null
        }
    }.getOrNull()

    private fun finishQuietly() {
        finish()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }
}
