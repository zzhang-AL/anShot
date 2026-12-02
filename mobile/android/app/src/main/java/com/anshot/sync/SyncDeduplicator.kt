package com.anshot.sync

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

    private val lock = Any()

    /** 最近一次系统剪贴板已被处理（已推或已写远端）的指纹与剪贴板时间戳 */
    private var lastClipboardDigest: String = ""
    private var lastClipboardTimestampMs: Long = 0L

    /** 最近一次由本客户端自动写入系统剪贴板的远端指纹与时间（仅防自动回环，不再永久封杀历史出现过的内容） */
    private var lastRemoteWrittenDigest: String = ""
    private var lastRemoteWrittenAtMs: Long = 0L

    /** 最近一次已发送的内容指纹与时间（防止手抖连点或并发通道双发） */
    private var lastSentDigest: String = ""
    private var lastSentAtMs: Long = 0L

    /** 当前房间顶部最新一条内容的指纹（无论是远端还是本机发出） */
    private var latestKnownDigest: String = ""

    fun normalizeText(raw: String): String =
        raw.replace("\r\n", "\n").trim()

    fun textDigest(rawText: String): String =
        sha256("text:" + normalizeText(rawText).toByteArray(Charsets.UTF_8).decodeToString())

    fun imageBytesDigest(bytes: ByteArray): String =
        sha256Bytes("img:", bytes)

    fun recordRemoteContent(digest: String, isLatest: Boolean = true) {
        if (digest.isEmpty()) return
        synchronized(lock) {
            // 仅将实时最新到达的远端条目记为 latestKnownDigest；绝不把历史拉取的 32 条旧记录塞入永久封杀黑名单，
            // 避免用户在手机上重新复制近期出现过的内容时被静默误拦！
            if (isLatest) {
                latestKnownDigest = digest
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
            // 若剪贴板指纹与上次已处理剪贴板完全一致，直接忽略（永不因超时再次触发）
            if (digest == lastClipboardDigest) {
                if (clipTimestampMs > 0L) lastClipboardTimestampMs = clipTimestampMs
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
                return false
            }
            lastClipboardDigest = digest
            if (clipTimestampMs > 0L) lastClipboardTimestampMs = clipTimestampMs
            // 用户已在手机上复制了全新内容，解除上一条远端自动写入的回环锁
            lastRemoteWrittenDigest = ""
            return true
        }
    }

    /**
     * 发送引擎出口去重（同时保护自动推送与手动点击发送/选图/分享）。
     *
     * @param digest 内容指纹（文本规范化 SHA-256 或图片字节 SHA-256）
     * @param isManual 是否为用户主动点击发送/选图
     * @param existingLatestDigest 仓库当前顶部最新条目的内容指纹（若有）
     * @param nowMs 当前时间戳（便于测试注入）
     */
    fun checkAndReserveOutgoing(
        digest: String,
        isManual: Boolean,
        existingLatestDigest: String? = null,
        nowMs: Long = System.currentTimeMillis()
    ): OutgoingDecision {
        if (digest.isEmpty()) return OutgoingDecision.SKIP_DUPLICATE
        synchronized(lock) {
            val topDigest = existingLatestDigest?.takeIf { it.isNotEmpty() } ?: latestKnownDigest
            // 1) 与当前最顶部最新一条完全相同：无论自动还是手动都无需再发重复条目
            if (digest == topDigest) {
                return OutgoingDecision.SKIP_DUPLICATE
            }
            // 2) 与上一条刚发出的内容完全相同（防止并发/连点重复发送）
            if (digest == lastSentDigest && (nowMs - lastSentAtMs) < 15_000L) {
                return OutgoingDecision.SKIP_DUPLICATE
            }
            // 3) 自动推送场景下，若命中刚刚写入本机剪贴板的远端内容则严禁回环重推
            if (!isManual && digest == lastRemoteWrittenDigest && (nowMs - lastRemoteWrittenAtMs) < 30_000L) {
                return OutgoingDecision.SKIP_DUPLICATE
            }
            lastSentDigest = digest
            lastSentAtMs = nowMs
            latestKnownDigest = digest
            lastClipboardDigest = digest
            lastRemoteWrittenDigest = ""
            return OutgoingDecision.ALLOW_NEW
        }
    }

    /**
     * 当网络发送失败时回滚已预占的去重指纹，确保用户恢复网络后重试不会被误判为重复。
     */
    fun rollbackOutgoing(digest: String) {
        if (digest.isEmpty()) return
        synchronized(lock) {
            if (lastSentDigest == digest) {
                lastSentDigest = ""
                lastSentAtMs = 0L
            }
            if (latestKnownDigest == digest) {
                latestKnownDigest = ""
            }
            if (lastClipboardDigest == digest) {
                lastClipboardDigest = ""
            }
        }
    }

    /**
     * 清除配对或单元测试时重置内存状态。
     */
    fun reset() {
        synchronized(lock) {
            lastClipboardDigest = ""
            lastClipboardTimestampMs = 0L
            lastRemoteWrittenDigest = ""
            lastRemoteWrittenAtMs = 0L
            lastSentDigest = ""
            lastSentAtMs = 0L
            latestKnownDigest = ""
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
