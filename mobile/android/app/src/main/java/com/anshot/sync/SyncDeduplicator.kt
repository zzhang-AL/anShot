package com.anshot.sync

import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest

/**
 * Android 端发送与剪贴板双向严格去重器（纯 Kotlin 逻辑，零外部依赖，可完整单测）。
 *
 * 彻底解决三大重复/回环问题：
 * 1. 旧版 2.5s/3.5s 短时间窗过期后，同一剪贴板内容被反复推送；
 * 2. 收到 Mac 远端内容写入手机剪贴板后，过几秒切回 App 被误判为新复制又反向推回 Mac；
 * 3. 用户多次点击发送相同文字或重复选取同一张图片，导致两端出现多条完全相同的重复卡片。
 */
object SyncDeduplicator {

    enum class OutgoingDecision {
        /** 全新内容，正常发送新条目 */
        ALLOW_NEW,
        /** 内容与最新已同步条目完全一致（或短时防连点），直接跳过不发送 */
        SKIP_DUPLICATE
    }

    /** 轻量可持久化快照，防止 :sync 后台进程被系统回收重启后忘记上次剪贴板指纹引发回环重推。 */
    data class PersistedState(
        val lastClipboardDigest: String = "",
        val lastClipboardTimestampMs: Long = 0L,
        val lastRemoteWrittenDigest: String = "",
        val lastRemoteWrittenAtMs: Long = 0L,
        val latestKnownDigest: String = ""
    )

    interface StatePersistence {
        fun load(): PersistedState
        fun save(state: PersistedState)
    }

    private val lock = Any()
    private var persistence: StatePersistence? = null
    private var lastPersistedState: PersistedState? = null

    /** 最近一次系统剪贴板已被处理（已推或已写远端）的指纹与剪贴板时间戳 */
    private var lastClipboardDigest: String = ""
    private var lastClipboardTimestampMs: Long = 0L

    /** 最近一次由本客户端自动写入系统剪贴板的远端指纹与时间（仅防自动回环，不再永久封杀历史出现过的内容） */
    private var lastRemoteWrittenDigest: String = ""
    private var lastRemoteWrittenAtMs: Long = 0L

    /** 最近一次已发送的内容指纹与时间（同时保存压缩后与原始剪贴板指纹，防止原图/压缩图指纹错位反复重推） */
    private var lastSentDigest: String = ""
    private var lastSentRawDigest: String = ""
    private var lastSentAtMs: Long = 0L

    /** 当前房间顶部最新一条内容的指纹（无论是远端还是本机发出） */
    private var latestKnownDigest: String = ""

    /** 挂载持久化存储并恢复上次状态（仅在有新持久化器时加载，避免覆盖进程内更新状态）。 */
    fun attachPersistence(store: StatePersistence?) {
        synchronized(lock) {
            persistence = store
            if (store == null) {
                lastPersistedState = null
                return
            }
            if (lastClipboardDigest.isEmpty() && latestKnownDigest.isEmpty() && lastRemoteWrittenDigest.isEmpty()) {
                val restored = runCatching { store.load() }.getOrNull()
                if (restored != null) {
                    lastClipboardDigest = restored.lastClipboardDigest
                    lastClipboardTimestampMs = restored.lastClipboardTimestampMs
                    lastRemoteWrittenDigest = restored.lastRemoteWrittenDigest
                    lastRemoteWrittenAtMs = restored.lastRemoteWrittenAtMs
                    latestKnownDigest = restored.latestKnownDigest
                    lastPersistedState = restored
                }
            }
        }
    }

    private fun persistLocked() {
        val store = persistence ?: return
        val snapshot = PersistedState(
            lastClipboardDigest = lastClipboardDigest,
            lastClipboardTimestampMs = lastClipboardTimestampMs,
            lastRemoteWrittenDigest = lastRemoteWrittenDigest,
            lastRemoteWrittenAtMs = lastRemoteWrittenAtMs,
            latestKnownDigest = latestKnownDigest
        )
        if (snapshot == lastPersistedState) return
        lastPersistedState = snapshot
        runCatching { store.save(snapshot) }
    }

    fun normalizeText(raw: String): String =
        raw.replace("\r\n", "\n").replace("\r", "\n").trim()

    fun textDigest(rawText: String): String =
        sha256("text:" + normalizeText(rawText).toByteArray(Charsets.UTF_8).decodeToString())

    fun imageBytesDigest(bytes: ByteArray): String =
        sha256Bytes("img:", bytes)

    /**
     * 流式计算图片字节指纹（与 `imageBytesDigest` 字节级 100% 等价），可选同步拷贝到输出流，
     * 彻底避免把 5~15MB 原图整张读入 Java 堆或重复读盘两遍。
     */
    fun imageStreamDigest(input: InputStream, copyTo: OutputStream? = null): String {
        val md = MessageDigest.getInstance("SHA-256")
        md.update("img:".toByteArray(Charsets.UTF_8))
        val buf = ByteArray(32 * 1024)
        var total = 0L
        while (true) {
            val n = input.read(buf)
            if (n <= 0) break
            md.update(buf, 0, n)
            copyTo?.write(buf, 0, n)
            total += n
        }
        if (total <= 0L) return ""
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    /** 计算纯字节 SHA-256（小写 hex，与 macOS `ShelfClipboardItem.imageContentHash` 格式一致）。 */
    fun rawBytesSha256(bytes: ByteArray): String {
        val md = MessageDigest.getInstance("SHA-256")
        return md.digest(bytes).joinToString("") { "%02x".format(it) }
    }

    fun recordRemoteContent(digest: String, isLatest: Boolean = true) {
        if (digest.isEmpty()) return
        synchronized(lock) {
            // 仅将实时最新到达的远端条目记为 latestKnownDigest；绝不把历史拉取的 32 条旧记录塞入永久封杀黑名单，
            // 避免用户在手机上重新复制近期出现过的内容时被静默误拦！
            if (isLatest) {
                latestKnownDigest = digest
                persistLocked()
            }
        }
    }

    /**
     * 在 `hello` / `snapshot` 批量历史追平完成后调用：仅同步当前房间顶部最新 1 条的指纹，
     * 防止进程重启重连后把手机剪贴板里刚与顶部一致的旧内容反向推回 Mac。
     */
    fun syncLatestKnownDigest(topDigest: String) {
        if (topDigest.isEmpty()) return
        synchronized(lock) {
            latestKnownDigest = topDigest
            persistLocked()
        }
    }

    /**
     * 仅基于系统剪贴板时间戳做零副作用短路判断：
     * Android 12+ 可在不调用 `cm.primaryClip`（不触发系统「粘贴了剪贴板内容」提示、零正文 Binder 拷贝）的前提下，
     * 先比对 `primaryClipDescription.timestamp`，时间戳未变化则立即跳过。
     */
    fun isClipboardTimestampUnchanged(clipTimestampMs: Long): Boolean {
        if (clipTimestampMs <= 0L) return false
        synchronized(lock) {
            return lastClipboardTimestampMs > 0L && clipTimestampMs == lastClipboardTimestampMs
        }
    }

    /** 记录已知且无需再推送的系统剪贴板时间戳（例如刚写入远端内容或跳过自身 FileProvider 图片后）。 */
    fun recordClipboardTimestamp(clipTimestampMs: Long) {
        if (clipTimestampMs <= 0L) return
        synchronized(lock) {
            if (lastClipboardTimestampMs != clipTimestampMs) {
                lastClipboardTimestampMs = clipTimestampMs
                persistLocked()
            }
        }
    }

    /**
     * 收到远端内容并写入手机系统剪贴板前调用：同步锁定剪贴板指纹，彻底阻断回环推回 Mac。
     */
    fun markRemoteWrittenToClipboard(digest: String, nowMs: Long = System.currentTimeMillis()) {
        if (digest.isEmpty()) return
        synchronized(lock) {
            lastClipboardDigest = digest
            latestKnownDigest = digest
            lastRemoteWrittenDigest = digest
            lastRemoteWrittenAtMs = nowMs
            persistLocked()
        }
    }

    /**
     * 自动监听场景（系统剪贴板回调 / 无障碍自动捕获 / 从外部 App 切回前台）判定是否应自动推送。
     * 无时间窗口过期漏洞：只要剪贴板内容未变成真正的新内容，永不重复推送；
     * 一旦用户在手机上复制了新内容（哪怕它曾在更早的 Mac 历史里出现过），立刻放行自动同步。
     */
    fun shouldAutoPushClipboard(digest: String, clipTimestampMs: Long = 0L): Boolean {
        if (digest.isEmpty()) return false
        synchronized(lock) {
            // 若剪贴板指纹与上次已处理剪贴板或刚发出的原图指纹完全一致，直接忽略（永不因超时或压缩差异再次触发）
            if (digest == lastClipboardDigest || (lastSentRawDigest.isNotEmpty() && digest == lastSentRawDigest)) {
                if (clipTimestampMs > 0L) lastClipboardTimestampMs = clipTimestampMs
                persistLocked()
                return false
            }
            // 若剪贴板时间戳完全没变（极少数 ROM 重读旧 clip），忽略
            if (clipTimestampMs > 0L && clipTimestampMs == lastClipboardTimestampMs && digest == latestKnownDigest) {
                return false
            }
            // 若该内容正是当前最新一条远端内容或刚刚自动写入剪贴板的远端内容，拒绝反向推回 Mac
            if (digest == latestKnownDigest || digest == lastRemoteWrittenDigest) {
                lastClipboardDigest = digest
                if (clipTimestampMs > 0L) lastClipboardTimestampMs = clipTimestampMs
                persistLocked()
                return false
            }
            lastClipboardDigest = digest
            if (clipTimestampMs > 0L) lastClipboardTimestampMs = clipTimestampMs
            // 用户已在手机上复制了全新内容，解除上一条远端自动写入的回环锁
            lastRemoteWrittenDigest = ""
            persistLocked()
            return true
        }
    }

    /**
     * 发送引擎出口去重（同时保护自动推送与手动点击发送/选图/分享）。
     *
     * @param digest 内容指纹（文本规范化 SHA-256 或压缩后图片字节 SHA-256）
     * @param isManual 是否为用户主动点击发送/选图
     * @param existingLatestDigest 仓库当前顶部最新条目的内容指纹（若有）
     * @param nowMs 当前时间戳（便于测试注入）
     * @param rawClipboardDigest 可选原始剪贴板图片指纹（防止压缩后 digest 覆盖原图剪贴板指纹造成反复推送）
     */
    fun checkAndReserveOutgoing(
        digest: String,
        isManual: Boolean,
        existingLatestDigest: String? = null,
        nowMs: Long = System.currentTimeMillis(),
        rawClipboardDigest: String = ""
    ): OutgoingDecision {
        if (digest.isEmpty()) return OutgoingDecision.SKIP_DUPLICATE
        synchronized(lock) {
            val topDigest = existingLatestDigest?.takeIf { it.isNotEmpty() } ?: latestKnownDigest
            // 1) 与当前最顶部最新一条完全相同：无论自动还是手动都无需再发重复条目
            if (digest == topDigest || (rawClipboardDigest.isNotEmpty() && rawClipboardDigest == topDigest)) {
                return OutgoingDecision.SKIP_DUPLICATE
            }
            // 2) 与上一条刚发出的内容完全相同（防止并发/连点重复发送）
            val sameAsLastSent = (digest == lastSentDigest) ||
                (rawClipboardDigest.isNotEmpty() && rawClipboardDigest == lastSentRawDigest)
            if (sameAsLastSent && (nowMs - lastSentAtMs) < 15_000L) {
                return OutgoingDecision.SKIP_DUPLICATE
            }
            // 3) 自动推送场景下，若命中刚刚写入本机剪贴板的远端内容则严禁回环重推
            val matchesRemote = (digest == lastRemoteWrittenDigest) ||
                (rawClipboardDigest.isNotEmpty() && rawClipboardDigest == lastRemoteWrittenDigest)
            if (!isManual && matchesRemote && (nowMs - lastRemoteWrittenAtMs) < 30_000L) {
                return OutgoingDecision.SKIP_DUPLICATE
            }
            lastSentDigest = digest
            lastSentRawDigest = rawClipboardDigest
            lastSentAtMs = nowMs
            latestKnownDigest = digest
            // 图片压缩上传时，lastClipboardDigest 必须保留原始剪贴板字节指纹，避免下次读取同一剪贴板图误判为新图！
            lastClipboardDigest = if (rawClipboardDigest.isNotEmpty()) rawClipboardDigest else digest
            lastRemoteWrittenDigest = ""
            persistLocked()
            return OutgoingDecision.ALLOW_NEW
        }
    }

    /**
     * 当网络发送失败时回滚已预占的去重指纹，确保用户恢复网络后重试不会被误判为重复。
     */
    fun rollbackOutgoing(digest: String, rawClipboardDigest: String = "") {
        if (digest.isEmpty() && rawClipboardDigest.isEmpty()) return
        synchronized(lock) {
            if (digest.isNotEmpty() && lastSentDigest == digest) {
                lastSentDigest = ""
                lastSentAtMs = 0L
            }
            if (rawClipboardDigest.isNotEmpty() && lastSentRawDigest == rawClipboardDigest) {
                lastSentRawDigest = ""
            }
            if (digest.isNotEmpty() && latestKnownDigest == digest) {
                latestKnownDigest = ""
            }
            if ((digest.isNotEmpty() && lastClipboardDigest == digest) ||
                (rawClipboardDigest.isNotEmpty() && lastClipboardDigest == rawClipboardDigest)
            ) {
                lastClipboardDigest = ""
                lastClipboardTimestampMs = 0L
            }
            persistLocked()
        }
    }

    /**
     * 清除配对或单元测试时重置内存与持久化状态。
     */
    fun reset() {
        synchronized(lock) {
            lastClipboardDigest = ""
            lastClipboardTimestampMs = 0L
            lastRemoteWrittenDigest = ""
            lastRemoteWrittenAtMs = 0L
            lastSentDigest = ""
            lastSentRawDigest = ""
            lastSentAtMs = 0L
            latestKnownDigest = ""
            persistLocked()
        }
    }

    private fun sha256(text: String): String {
        val md = MessageDigest.getInstance("SHA-256")
        return md.digest(text.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
    }

    private fun sha256Bytes(prefix: String, data: ByteArray): String {
        val md = MessageDigest.getInstance("SHA-256")
        md.update(prefix.toByteArray(Charsets.UTF_8))
        md.update(data)
        return md.digest().joinToString("") { "%02x".format(it) }
    }
}
