package com.anshot.sync

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.core.content.FileProvider
import java.io.File

/**
 * Android 系统剪贴板双向接管桥接器（基于 SyncDeduplicator 永久指纹防重与防自回环）。
 *
 * 1. 收到远端 Mac/iOS 复制的内容后，立刻写入系统剪贴板并永久登记内容指纹，绝不再因几秒后超时而被反向推回 Mac；
 * 2. 自动读取系统剪贴板时按真实内容指纹 + 系统剪贴板时间戳双重判定，未真正复制新内容时永不重复推送。
 */
object ClipboardBridge {

    private val mainHandler = Handler(Looper.getMainLooper())

    sealed class LocalClipboardPayload {
        data class Text(val value: String, val digest: String, val clipTimestamp: Long = 0L) : LocalClipboardPayload()
        data class ImageUri(val uri: Uri, val digest: String, val clipTimestamp: Long = 0L) : LocalClipboardPayload()
    }

    /**
     * 跨进程无状态读取当前系统剪贴板原始内容与时间戳（由 :sync 进程统一进行全局去重判定，杜绝多进程去重分裂）。
     */
    fun readRawClipboard(context: Context, skipOwnFileProvider: Boolean = true): LocalClipboardPayload? {
        val appCtx = context.applicationContext
        val cm = appCtx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = runCatching { cm.primaryClip }.getOrNull() ?: return null
        if (clip.itemCount <= 0) return null
        val item = clip.getItemAt(0)
        val clipTs = runCatching { clip.description?.timestamp ?: 0L }.getOrDefault(0L)

        val uri = item.uri
        if (uri != null) {
            val mime = runCatching { appCtx.contentResolver.getType(uri) }.getOrNull() ?: ""
            if (mime.startsWith("image/")) {
                if (skipOwnFileProvider && uri.authority == "${appCtx.packageName}.fileprovider") {
                    return null
                }
                val bytes = runCatching {
                    appCtx.contentResolver.openInputStream(uri)?.use { it.readBytes() }
                }.getOrNull()
                val digest = if (bytes != null && bytes.isNotEmpty()) {
                    SyncDeduplicator.imageBytesDigest(bytes)
                } else {
                    SyncDeduplicator.textDigest("uri:$uri")
                }
                return LocalClipboardPayload.ImageUri(uri, digest, clipTs)
            }
        }

        val text = item.coerceToText(appCtx)?.toString()?.trim().orEmpty()
        if (text.isEmpty()) return null
        return LocalClipboardPayload.Text(text, SyncDeduplicator.textDigest(text), clipTs)
    }

    fun writeRemoteText(context: Context, text: String) {
        val normalized = SyncDeduplicator.normalizeText(text)
        if (normalized.isEmpty()) return
        val digest = SyncDeduplicator.textDigest(normalized)
        SyncDeduplicator.markRemoteWrittenToClipboard(digest)

        mainHandler.post {
            runCatching {
                val cm = context.applicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                cm.setPrimaryClip(ClipData.newPlainText("anShot Sync", text))
            }
        }
    }

    fun writeRemoteImage(context: Context, imageFile: File, precomputedDigest: String? = null) {
        if (!imageFile.exists()) return
        val digest = precomputedDigest?.takeIf { it.isNotEmpty() }
            ?: runCatching { SyncDeduplicator.imageBytesDigest(imageFile.readBytes()) }.getOrDefault("")
        if (digest.isNotEmpty()) {
            SyncDeduplicator.markRemoteWrittenToClipboard(digest)
        }

        mainHandler.post {
            runCatching {
                val appCtx = context.applicationContext
                val uri = FileProvider.getUriForFile(appCtx, "${appCtx.packageName}.fileprovider", imageFile)
                val cm = appCtx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                cm.setPrimaryClip(ClipData.newUri(appCtx.contentResolver, "anShot Image", uri))
            }
        }
    }

    /**
     * 读取当前系统剪贴板供推送给其他端。
     *
     * @param forceManual 为 true 时（用户手动点「发送剪贴板」或控制中心快捷磁贴）允许读取当前剪贴板并交给发送引擎做内容去重；
     *                    为 false 时（自动监听/切回前台）严格检查系统剪贴板是否发生了真实新变化，未变则直接返回 null。
     */
    fun readLocalClipboardForPush(context: Context, forceIgnoreDedup: Boolean = false): LocalClipboardPayload? {
        val appCtx = context.applicationContext
        val cm = appCtx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = runCatching { cm.primaryClip }.getOrNull() ?: return null
        if (clip.itemCount <= 0) return null
        val item = clip.getItemAt(0)
        val clipTs = runCatching { clip.description?.timestamp ?: 0L }.getOrDefault(0L)

        // 1) 优先检测图片 URI
        val uri = item.uri
        if (uri != null) {
            val mime = runCatching { appCtx.contentResolver.getType(uri) }.getOrNull() ?: ""
            if (mime.startsWith("image/")) {
                // 跳过自身 FileProvider 写进剪贴板的远端图片
                if (uri.authority == "${appCtx.packageName}.fileprovider" && !forceIgnoreDedup) {
                    return null
                }
                val bytes = runCatching {
                    appCtx.contentResolver.openInputStream(uri)?.use { it.readBytes() }
                }.getOrNull()
                val digest = if (bytes != null && bytes.isNotEmpty()) {
                    SyncDeduplicator.imageBytesDigest(bytes)
                } else {
                    SyncDeduplicator.textDigest("uri:$uri")
                }
                if (!forceIgnoreDedup && !SyncDeduplicator.shouldAutoPushClipboard(digest, clipTs)) {
                    return null
                }
                return LocalClipboardPayload.ImageUri(uri, digest)
            }
        }

        // 2) 文本内容
        val text = item.coerceToText(appCtx)?.toString()?.trim().orEmpty()
        if (text.isEmpty()) return null
        val digest = SyncDeduplicator.textDigest(text)
        if (!forceIgnoreDedup && !SyncDeduplicator.shouldAutoPushClipboard(digest, clipTs)) {
            return null
        }
        return LocalClipboardPayload.Text(text, digest)
    }
}
