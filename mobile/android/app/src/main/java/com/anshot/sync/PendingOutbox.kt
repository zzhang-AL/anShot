package com.anshot.sync

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.CopyOnWriteArrayList

/**
 * 有界持久化离线待发队列（最多 20 条，TTL 24 小时，原子落盘）：
 *
 * 彻底解决「后台复制瞬间网络抖动 / 休眠唤醒中 / WebSocket 正在重连」导致剪贴板内容永久丢失的问题：
 * - 任何因断网或重连未能即时送达的文本/图片自动入队持久化（图片另存独立小图，不受系统临时 URI 失效影响）；
 * - WebSocket 恢复、网络切换或亮屏唤醒的瞬间自动按时间顺序重放补发，送达即清理；
 * - 严格按容量（20 条）、TTL（24h）与单条最大重试次数（12 次）淘汰，永不无限膨胀。
 */
object PendingOutbox {

    const val MAX_ITEMS = 20
    const val TTL_MS = 24L * 60L * 60L * 1_000L
    const val MAX_ATTEMPTS = 12
    private const val SCHEMA_VERSION = 1
    private val SAFE_ID_REGEX = Regex("[^a-zA-Z0-9_-]")

    data class Entry(
        val id: String,
        val kind: String, // "text" | "image"
        val textContent: String = "",
        val imagePath: String? = null,
        val imageMime: String = "",
        val pixelWidth: Int = 0,
        val pixelHeight: Int = 0,
        val digest: String,
        val secondaryDigest: String = "",
        val createdAtMs: Long,
        val attemptCount: Int = 0
    )

    private val lock = Any()
    private val entries = ArrayList<Entry>()
    private val listeners = CopyOnWriteArrayList<() -> Unit>()

    @Volatile
    private var storageFile: File? = null

    @Volatile
    private var imageDir: File? = null

    fun addListener(listener: () -> Unit) {
        listeners.addIfAbsent(listener)
    }

    fun removeListener(listener: () -> Unit) {
        listeners.remove(listener)
    }

    fun attachStorage(file: File, outboxImageDir: File, forceReload: Boolean = false) {
        val changed: Boolean
        synchronized(lock) {
            val same = storageFile?.absolutePath == file.absolutePath &&
                imageDir?.absolutePath == outboxImageDir.absolutePath
            if (same && !forceReload) return
            storageFile = file
            imageDir = outboxImageDir.apply { mkdirs() }
            changed = loadFromDiskLocked(file)
            pruneExpiredLocked(System.currentTimeMillis())
        }
        if (changed) notifyListeners()
    }

    /** 纯内存 O(1) 统计有效待发条目数（绝不做磁盘 File.isFile stat，避免热路径 I/O）。 */
    fun size(): Int = synchronized(lock) {
        if (entries.isEmpty()) return 0
        val now = System.currentTimeMillis()
        var alive = 0
        for (i in 0 until entries.size) {
            if ((now - entries[i].createdAtMs) <= TTL_MS) alive++
        }
        alive
    }

    fun activeImagePaths(): Set<String> = synchronized(lock) {
        val out = HashSet<String>(entries.size)
        for (i in 0 until entries.size) {
            entries[i].imagePath?.let { out.add(it) }
        }
        out
    }

    fun snapshot(nowMs: Long = System.currentTimeMillis()): List<Entry> = synchronized(lock) {
        val pruned = pruneExpiredLocked(nowMs)
        if (pruned) persistLocked()
        entries.toList()
    }

    fun enqueueText(
        id: String,
        text: String,
        digest: String,
        createdAtMs: Long = System.currentTimeMillis()
    ): Entry {
        val entry = Entry(
            id = id,
            kind = "text",
            textContent = text,
            digest = digest,
            createdAtMs = createdAtMs
        )
        enqueueInternal(entry)
        return entry
    }

    fun enqueueImage(
        id: String,
        compressedBytes: ByteArray,
        imageMime: String,
        width: Int,
        height: Int,
        digest: String,
        secondaryDigest: String = "",
        createdAtMs: Long = System.currentTimeMillis()
    ): Entry? {
        if (compressedBytes.isEmpty()) return null
        val dir = synchronized(lock) { imageDir }
        val savedPath = if (dir != null) {
            runCatching {
                dir.mkdirs()
                val ext = if (imageMime.contains("png", true)) "png" else "jpg"
                val target = File(dir, "outbox_${id.replace(SAFE_ID_REGEX, "_")}.$ext")
                writeBytesAtomically(target, compressedBytes)
                target.absolutePath
            }.getOrNull()
        } else {
            null
        } ?: return null

        val entry = Entry(
            id = id,
            kind = "image",
            imagePath = savedPath,
            imageMime = imageMime.ifEmpty { "image/jpeg" },
            pixelWidth = width,
            pixelHeight = height,
            digest = digest,
            secondaryDigest = secondaryDigest,
            createdAtMs = createdAtMs
        )
        enqueueInternal(entry)
        return entry
    }

    private fun enqueueInternal(entry: Entry) {
        synchronized(lock) {
            pruneExpiredLocked(entry.createdAtMs)
            // 按内容指纹或条目 ID 去重，避免离线反复触发堆积多份相同条目
            val iter = entries.iterator()
            while (iter.hasNext()) {
                val old = iter.next()
                if (old.id == entry.id || (entry.digest.isNotEmpty() && old.digest == entry.digest)) {
                    if (old.imagePath != null && old.imagePath != entry.imagePath) {
                        runCatching { File(old.imagePath).delete() }
                    }
                    iter.remove()
                }
            }
            entries.add(entry)
            while (entries.size > MAX_ITEMS) {
                val evicted = entries.removeAt(0)
                evicted.imagePath?.let { runCatching { File(it).delete() } }
            }
            persistLocked()
        }
        notifyListeners()
    }

    fun remove(id: String): Boolean {
        val removed: Boolean
        synchronized(lock) {
            val idx = entries.indexOfFirst { it.id == id }
            if (idx < 0) return false
            val old = entries.removeAt(idx)
            old.imagePath?.let { runCatching { File(it).delete() } }
            persistLocked()
            removed = true
        }
        if (removed) notifyListeners()
        return removed
    }

    /** 记录一次发送失败；达到最大重试上限时自动丢弃，避免坏数据永久卡住队列。 */
    fun recordAttemptFailure(id: String): Boolean {
        var changed = false
        synchronized(lock) {
            val idx = entries.indexOfFirst { it.id == id }
            if (idx < 0) return false
            val cur = entries[idx]
            val nextAttempts = cur.attemptCount + 1
            if (nextAttempts >= MAX_ATTEMPTS) {
                entries.removeAt(idx)
                cur.imagePath?.let { runCatching { File(it).delete() } }
            } else {
                entries[idx] = cur.copy(attemptCount = nextAttempts)
            }
            persistLocked()
            changed = true
        }
        if (changed) notifyListeners()
        return changed
    }

    fun clear() {
        val fileToDelete: File?
        val dirToClean: File?
        synchronized(lock) {
            entries.forEach { it.imagePath?.let { p -> runCatching { File(p).delete() } } }
            entries.clear()
            fileToDelete = storageFile
            dirToClean = imageDir
        }
        fileToDelete?.let { f ->
            runCatching { f.delete() }
            runCatching { File(f.parentFile, "${f.name}.tmp").delete() }
        }
        dirToClean?.listFiles()?.forEach { runCatching { it.delete() } }
        notifyListeners()
    }

    internal fun resetMemoryOnlyForTesting() {
        synchronized(lock) {
            entries.clear()
            storageFile = null
            imageDir = null
        }
    }

    private fun pruneExpiredLocked(nowMs: Long): Boolean {
        var mutated = false
        val iter = entries.iterator()
        while (iter.hasNext()) {
            val e = iter.next()
            val expired = (nowMs - e.createdAtMs) > TTL_MS
            val missingImage = e.kind == "image" && (e.imagePath.isNullOrEmpty() || !File(e.imagePath).isFile)
            if (expired || missingImage) {
                e.imagePath?.let { runCatching { File(it).delete() } }
                iter.remove()
                mutated = true
            }
        }
        return mutated
    }

    private fun persistLocked() {
        val target = storageFile ?: return
        val arr = JSONArray()
        for (e in entries) {
            arr.put(
                JSONObject()
                    .put("id", e.id)
                    .put("kind", e.kind)
                    .put("textContent", e.textContent)
                    .put("imagePath", e.imagePath ?: "")
                    .put("imageMime", e.imageMime)
                    .put("pixelWidth", e.pixelWidth)
                    .put("pixelHeight", e.pixelHeight)
                    .put("digest", e.digest)
                    .put("secondaryDigest", e.secondaryDigest)
                    .put("createdAtMs", e.createdAtMs)
                    .put("attemptCount", e.attemptCount)
            )
        }
        val payload = JSONObject()
            .put("v", SCHEMA_VERSION)
            .put("items", arr)
            .toString()
        runCatching { writeBytesAtomically(target, payload.toByteArray(Charsets.UTF_8)) }
    }

    private fun loadFromDiskLocked(file: File): Boolean {
        if (!file.isFile || file.length() <= 0L) return false
        val loaded = runCatching {
            val root = JSONObject(file.readText(Charsets.UTF_8))
            val arr = root.optJSONArray("items") ?: return@runCatching emptyList<Entry>()
            val out = ArrayList<Entry>(minOf(arr.length(), MAX_ITEMS))
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val id = obj.optString("id", "").trim()
                val digest = obj.optString("digest", "").trim()
                if (id.isEmpty() || digest.isEmpty()) continue
                val kind = obj.optString("kind", "text")
                val imgPath = obj.optString("imagePath", "").takeIf { it.isNotEmpty() }
                if (kind == "image" && (imgPath == null || !File(imgPath).isFile)) continue
                out.add(
                    Entry(
                        id = id,
                        kind = kind,
                        textContent = obj.optString("textContent", ""),
                        imagePath = imgPath,
                        imageMime = obj.optString("imageMime", ""),
                        pixelWidth = obj.optInt("pixelWidth", 0),
                        pixelHeight = obj.optInt("pixelHeight", 0),
                        digest = digest,
                        secondaryDigest = obj.optString("secondaryDigest", ""),
                        createdAtMs = obj.optLong("createdAtMs", System.currentTimeMillis()),
                        attemptCount = obj.optInt("attemptCount", 0)
                    )
                )
            }
            out
        }.getOrDefault(emptyList())
        if (loaded.isEmpty()) return false
        var added = false
        for (e in loaded.take(MAX_ITEMS)) {
            if (entries.none { it.id == e.id }) {
                entries.add(e)
                added = true
            }
        }
        return added
    }

    private fun writeBytesAtomically(target: File, bytes: ByteArray) {
        target.parentFile?.mkdirs()
        val tmp = File(target.parentFile, "${target.name}.tmp")
        FileOutputStream(tmp).use { fos ->
            fos.write(bytes)
            fos.fd.sync()
        }
        if (!tmp.renameTo(target)) {
            tmp.copyTo(target, overwrite = true)
            tmp.delete()
        }
    }

    private fun notifyListeners() {
        listeners.forEach { runCatching { it.invoke() } }
    }
}
