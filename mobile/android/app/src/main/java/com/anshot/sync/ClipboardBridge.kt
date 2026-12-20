package com.anshot.sync

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileInputStream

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
     * 轻量剪贴板探针结果：
     * - [Unchanged]：通过 `primaryClipDescription.timestamp` 零副作用确认剪贴板未变（未调用 `primaryClip`，零粘贴提示、零正文拷贝）；
     * - [Available]：检测到新内容并轻量解析完成；
     * - [UnavailableOrEmpty]：剪贴板为空或当前无焦点读取权限（需要升档获取焦点）。
     */
    sealed class ClipProbeResult {
        data class Available(val payload: LocalClipboardPayload) : ClipProbeResult()
        data object Unchanged : ClipProbeResult()
        data object UnavailableOrEmpty : ClipProbeResult()
    }

    /**
     * 带时间戳零副作用短路的剪贴板探针（主线程安全）：
     * Android 12–16 上先检查 `primaryClipDescription.timestamp`，内容未变时绝不触发 `primaryClip`
     * 既省去大文本 Binder 拷贝，也彻底杜绝切应用补采时频繁弹出「anShot 同步 粘贴了剪贴板内容」系统提示。
     */
    fun probeClipboardLightweight(
        context: Context,
        skipOwnFileProvider: Boolean = true,
        allowTimestampShortCircuit: Boolean = true
    ): ClipProbeResult {
        val appCtx = context.applicationContext
        val cm = appCtx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val desc = runCatching { cm.primaryClipDescription }.getOrNull() ?: return ClipProbeResult.UnavailableOrEmpty
        val descTs = runCatching { desc.timestamp }.getOrDefault(0L)
        if (allowTimestampShortCircuit && descTs > 0L && SyncDeduplicator.isClipboardTimestampUnchanged(descTs)) {
            return ClipProbeResult.Unchanged
        }
        val clip = runCatching { cm.primaryClip }.getOrNull() ?: return ClipProbeResult.UnavailableOrEmpty
        if (clip.itemCount <= 0) return ClipProbeResult.UnavailableOrEmpty
        val item = clip.getItemAt(0)
        val clipTs = runCatching { clip.description?.timestamp ?: descTs }.getOrDefault(descTs)

        val uri = item.uri
        if (uri != null) {
            val mime = runCatching { appCtx.contentResolver.getType(uri) }.getOrNull() ?: ""
            if (mime.startsWith("image/")) {
                if (skipOwnFileProvider && uri.authority == "${appCtx.packageName}.fileprovider") {
                    if (clipTs > 0L) SyncDeduplicator.recordClipboardTimestamp(clipTs)
                    return ClipProbeResult.Unchanged
                }
                return ClipProbeResult.Available(LocalClipboardPayload.ImageUri(uri, digest = "", clipTimestamp = clipTs))
            }
        }

        val text = item.coerceToText(appCtx)?.toString()?.trim().orEmpty()
        if (text.isEmpty()) return ClipProbeResult.UnavailableOrEmpty
        return ClipProbeResult.Available(LocalClipboardPayload.Text(text, SyncDeduplicator.textDigest(text), clipTs))
    }

    /**
     * 轻量读取当前系统剪贴板（主线程安全）：仅解析文本或图片 Uri 与时间戳，
     * 绝不在主线程全量读取大图字节流进堆；图片暂存与流式 SHA-256 交由后台单次流完成。
     */
    fun readRawClipboardLightweight(
        context: Context,
        skipOwnFileProvider: Boolean = true,
        allowTimestampShortCircuit: Boolean = false
    ): LocalClipboardPayload? {
        return when (val probed = probeClipboardLightweight(context, skipOwnFileProvider, allowTimestampShortCircuit)) {
            is ClipProbeResult.Available -> probed.payload
            ClipProbeResult.Unchanged, ClipProbeResult.UnavailableOrEmpty -> null
        }
    }

    /**
     * 在当前窗口仍拥有剪贴板焦点的瞬间（~1ms，零字节读取）获取图片 URI 的内核文件描述符，
     * 使得瞬时焦点窗口可立刻销毁，随后在后台线程从该 FD 流式拷贝并算 SHA-256，彻底根治跨帧 URI 权限失效。
     */
    fun openClipboardImageFd(context: Context, uri: Uri): ParcelFileDescriptor? {
        if (uri.scheme == "file") return null
        return runCatching {
            context.applicationContext.contentResolver.openFileDescriptor(uri, "r")
        }.getOrNull()
    }

    /**
     * 后台单次流完成图片暂存与 SHA-256 计算：
     * - 优先消费已在焦内打开的 `ParcelFileDescriptor`（零 URI 权限过期风险）；
     * - 对于 `content://` 临时权限 Uri，单次 32KB 流边拷贝到共享 `cacheDir/clip_stage` 边算指纹（零整图 ByteArray 堆分配）；
     * - 对于 `file://` 本地文件，直接流式计算指纹不重复拷贝。
     */
    fun stageImageUriAndComputeDigest(
        context: Context,
        uri: Uri,
        precomputedDigest: String = "",
        openedFd: ParcelFileDescriptor? = null
    ): Pair<File?, String> {
        val appCtx = context.applicationContext
        if (uri.scheme == "file" && openedFd == null) {
            val digest = precomputedDigest.takeIf { it.isNotEmpty() } ?: runCatching {
                val path = uri.path
                if (!path.isNullOrEmpty()) {
                    File(path).inputStream().use { SyncDeduplicator.imageStreamDigest(it) }
                } else {
                    ""
                }
            }.getOrDefault("").ifEmpty { SyncDeduplicator.textDigest("uri:$uri") }
            return null to digest
        }
        val stagedDir = File(appCtx.cacheDir, "clip_stage").apply { mkdirs() }
        val tmp = File(stagedDir, "clip_${System.currentTimeMillis()}_${System.nanoTime() and 0xFFFF}.bin")
        val streamedDigest = runCatching {
            if (openedFd != null) {
                openedFd.use { pfd ->
                    FileInputStream(pfd.fileDescriptor).use { input ->
                        tmp.outputStream().use { output ->
                            SyncDeduplicator.imageStreamDigest(input, copyTo = output)
                        }
                    }
                }
            } else {
                appCtx.contentResolver.openInputStream(uri)?.use { input ->
                    tmp.outputStream().use { output ->
                        SyncDeduplicator.imageStreamDigest(input, copyTo = output)
                    }
                }.orEmpty()
            }
        }.getOrDefault("")
        val stagedFile = if (tmp.exists() && tmp.length() > 0L) {
            tmp
        } else {
            runCatching { tmp.delete() }
            null
        }
        val finalDigest = precomputedDigest.takeIf { it.isNotEmpty() }
            ?: streamedDigest.takeIf { it.isNotEmpty() }
            ?: SyncDeduplicator.textDigest("uri:$uri")
        return stagedFile to finalDigest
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
                val digest = runCatching {
                    appCtx.contentResolver.openInputStream(uri)?.use { SyncDeduplicator.imageStreamDigest(it) }.orEmpty()
                }.getOrDefault("").ifEmpty { SyncDeduplicator.textDigest("uri:$uri") }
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
                val writtenTs = runCatching { cm.primaryClipDescription?.timestamp ?: 0L }.getOrDefault(0L)
                if (writtenTs > 0L) SyncDeduplicator.recordClipboardTimestamp(writtenTs)
            }
        }
    }

    fun writeRemoteImage(context: Context, imageFile: File, precomputedDigest: String? = null) {
        if (!imageFile.exists()) return
        val digest = precomputedDigest?.takeIf { it.isNotEmpty() }
            ?: runCatching { imageFile.inputStream().use { SyncDeduplicator.imageStreamDigest(it) } }.getOrDefault("")
        if (digest.isNotEmpty()) {
            SyncDeduplicator.markRemoteWrittenToClipboard(digest)
        }

        mainHandler.post {
            runCatching {
                val appCtx = context.applicationContext
                val uri = FileProvider.getUriForFile(appCtx, "${appCtx.packageName}.fileprovider", imageFile)
                val cm = appCtx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                cm.setPrimaryClip(ClipData.newUri(appCtx.contentResolver, "anShot Image", uri))
                val writtenTs = runCatching { cm.primaryClipDescription?.timestamp ?: 0L }.getOrDefault(0L)
                if (writtenTs > 0L) SyncDeduplicator.recordClipboardTimestamp(writtenTs)
            }
        }
    }
}
