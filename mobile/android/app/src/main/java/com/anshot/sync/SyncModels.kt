package com.anshot.sync

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.util.Locale
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit

data class SyncedItem(
    val id: String,
    val seq: Long,
    val kind: String, // text | link | color | note | image
    val title: String,
    val textContent: String,
    val sourceAppName: String,
    val colorHex: String,
    val blobId: String,
    val imageMime: String,
    val localImagePath: String?,
    val isPinned: Boolean,
    val isFavorite: Boolean,
    val createdAtMs: Long,
    val lastUsedAtMs: Long,
    val contentDigest: String = "",
    val secondaryDigest: String = ""
)

/** 连接状态机：UI 层据此取词，不再解析 label 字符串。 */
enum class SyncState { IDLE, PAUSED, CONNECTING, SEARCHING, SWITCHING, RECONNECTING, CONNECTED, ERROR }

/** 最近一次失败原因（仅网络/鉴权类；无错误为 NONE）。 */
enum class SyncErrorCode { NONE, AUTH_403, NETWORK, CLOSED }

/** 当前实际使用的通道。 */
enum class SyncChannel { UNKNOWN, LAN, FALLBACK_SELF_HOSTED, TAILSCALE, LOCAL_HOST }

data class SyncStatus(
    val connected: Boolean,
    val label: String = "",
    val peers: Int = 1,
    val rttMs: Long? = null,
    val state: SyncState = SyncState.IDLE,
    val errorCode: SyncErrorCode = SyncErrorCode.NONE,
    val retryInSec: Long = 0L,
    val channel: SyncChannel = SyncChannel.UNKNOWN
)

/**
 * 极轻量有界同步历史仓库（最多保留 50 条最新条目，原子持久化至本机私有 filesDir，
 * 覆盖更新/重启进程秒级恢复；淘汰时自动删旧缓存图片，严控内存与磁盘占用）。
 */
object SyncRepository {

    const val MAX_ITEMS = 50
    private const val STORAGE_SCHEMA_VERSION = 1
    private val lock = Any()
    private val itemsMap = LinkedHashMap<String, SyncedItem>()
    private var cachedSortedSnapshot: List<SyncedItem>? = null
    private val listeners = CopyOnWriteArrayList<() -> Unit>()
    private var activeBatchDepth: Int = 0
    private var batchMutated: Boolean = false

    /** 合并批量写入（如 hello/reconcile 历史追平），仅在最外层批次结束时触发一次持久化与监听通知。 */
    fun <T> runBatch(block: () -> T): T {
        synchronized(lock) { activeBatchDepth += 1 }
        try {
            return block()
        } finally {
            var shouldNotify = false
            synchronized(lock) {
                activeBatchDepth = maxOf(0, activeBatchDepth - 1)
                if (activeBatchDepth == 0 && batchMutated) {
                    batchMutated = false
                    schedulePersistLocked()
                    shouldNotify = true
                }
            }
            if (shouldNotify) {
                notifyAllListeners()
            }
        }
    }

    @Volatile
    var itemsVersion: Long = 1L
        private set

    private fun markItemsMutatedLocked() {
        cachedSortedSnapshot = null
        itemsVersion += 1L
    }

    @Volatile
    private var storageFile: File? = null
    private var persistFuture: ScheduledFuture<*>? = null
    private val persistScheduler = ScheduledThreadPoolExecutor(1) { r ->
        Thread(r, "anshot-history-persist").apply { isDaemon = true }
    }.apply {
        setKeepAliveTime(15L, TimeUnit.SECONDS)
        allowCoreThreadTimeOut(true)
        removeOnCancelPolicy = true
    }

    @Volatile
    var status: SyncStatus = SyncStatus(false, "未连接")
        private set

    /**
     * 挂载本地持久化文件（仅限 `:sync` 进程调用）；挂载后立即从磁盘恢复历史，
     * 避免覆盖升级或后台进程重启后剪贴板记录清空。
     */
    fun attachStorage(file: File, forceReload: Boolean = false) {
        val changed: Boolean
        synchronized(lock) {
            val sameFile = storageFile?.absolutePath == file.absolutePath
            if (sameFile && !forceReload) return
            storageFile = file
            changed = loadFromDiskLocked(file)
        }
        if (changed) {
            notifyAllListeners()
        }
    }

    fun isEmpty(): Boolean = synchronized(lock) { itemsMap.isEmpty() }

    /** 仅用于单元测试模拟进程重启：清空内存与挂载指针，但保留磁盘持久化文件以便重读验证。 */
    internal fun resetMemoryOnlyForTesting() {
        synchronized(lock) {
            persistFuture?.cancel(false)
            persistFuture = null
            itemsMap.clear()
            markItemsMutatedLocked()
            storageFile = null
        }
    }

    /** 立即同步落盘当前快照（主要用于测试或退出前确保数据不丢）。 */
    fun flushPersistenceNow() {
        val file: File
        val payload: String
        synchronized(lock) {
            persistFuture?.cancel(false)
            persistFuture = null
            file = storageFile ?: return
            payload = serializeLocked()
        }
        writeAtomically(file, payload)
    }

    private fun schedulePersistLocked() {
        val file = storageFile ?: return
        persistFuture?.cancel(false)
        persistFuture = persistScheduler.schedule({
            val payload = synchronized(lock) {
                if (storageFile?.absolutePath != file.absolutePath) return@schedule
                persistFuture = null
                serializeLocked()
            }
            writeAtomically(file, payload)
        }, 250L, TimeUnit.MILLISECONDS)
    }

    private fun serializeLocked(): String {
        val sorted = itemsMap.values.sortedWith(
            compareByDescending<SyncedItem> { it.isPinned }
                .thenByDescending { it.lastUsedAtMs }
                .thenByDescending { it.seq }
        )
        val arr = JSONArray()
        for (item in sorted) {
            arr.put(
                JSONObject()
                    .put("id", item.id)
                    .put("seq", item.seq)
                    .put("kind", item.kind)
                    .put("title", item.title)
                    .put("textContent", item.textContent)
                    .put("sourceAppName", item.sourceAppName)
                    .put("colorHex", item.colorHex)
                    .put("blobId", item.blobId)
                    .put("imageMime", item.imageMime)
                    .put("localImagePath", item.localImagePath ?: "")
                    .put("isPinned", item.isPinned)
                    .put("isFavorite", item.isFavorite)
                    .put("createdAtMs", item.createdAtMs)
                    .put("lastUsedAtMs", item.lastUsedAtMs)
                    .put("contentDigest", item.contentDigest)
                    .put("secondaryDigest", item.secondaryDigest)
            )
        }
        return JSONObject()
            .put("v", STORAGE_SCHEMA_VERSION)
            .put("items", arr)
            .toString()
    }

    private fun loadFromDiskLocked(file: File): Boolean {
        if (!file.isFile || file.length() <= 0L) return false
        val loaded = runCatching {
            val root = JSONObject(file.readText(Charsets.UTF_8))
            val arr = root.optJSONArray("items") ?: return@runCatching emptyList<SyncedItem>()
            val out = ArrayList<SyncedItem>(minOf(arr.length(), MAX_ITEMS))
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val id = obj.optString("id", "").trim()
                if (id.isEmpty()) continue
                val rawPath = obj.optString("localImagePath", "").takeIf { it.isNotEmpty() }
                val validPath = rawPath?.takeIf { File(it).isFile }
                out.add(
                    SyncedItem(
                        id = id,
                        seq = obj.optLong("seq", 0L),
                        kind = obj.optString("kind", "text"),
                        title = obj.optString("title", ""),
                        textContent = obj.optString("textContent", ""),
                        sourceAppName = obj.optString("sourceAppName", ""),
                        colorHex = obj.optString("colorHex", ""),
                        blobId = obj.optString("blobId", ""),
                        imageMime = obj.optString("imageMime", ""),
                        localImagePath = validPath,
                        isPinned = obj.optBoolean("isPinned", false),
                        isFavorite = obj.optBoolean("isFavorite", false),
                        createdAtMs = obj.optLong("createdAtMs", 0L),
                        lastUsedAtMs = obj.optLong("lastUsedAtMs", 0L),
                        contentDigest = obj.optString("contentDigest", ""),
                        secondaryDigest = obj.optString("secondaryDigest", "")
                    )
                )
            }
            out
        }.getOrDefault(emptyList())
        if (loaded.isEmpty()) return false
        var added = false
        for (item in loaded.take(MAX_ITEMS)) {
            val key = canonKey(item.id)
            if (!itemsMap.containsKey(key)) {
                itemsMap[key] = item
                added = true
            }
        }
        if (added) {
            markItemsMutatedLocked()
        }
        return added
    }

    private fun writeAtomically(target: File, jsonText: String) {
        runCatching {
            target.parentFile?.mkdirs()
            val tmp = File(target.parentFile, "${target.name}.tmp")
            FileOutputStream(tmp).use { fos ->
                fos.write(jsonText.toByteArray(Charsets.UTF_8))
                fos.fd.sync()
            }
            if (!tmp.renameTo(target)) {
                tmp.copyTo(target, overwrite = true)
                tmp.delete()
            }
        }
    }

    fun addListener(listener: () -> Unit) {
        listeners.addIfAbsent(listener)
    }

    fun removeListener(listener: () -> Unit) {
        listeners.remove(listener)
    }

    fun updateStatus(newStatus: SyncStatus) {
        if (status == newStatus) return
        status = newStatus
        notifyAllListeners()
    }

    fun snapshot(): List<SyncedItem> = synchronized(lock) {
        cachedSortedSnapshot?.let { return it }
        itemsMap.values.sortedWith(
            compareByDescending<SyncedItem> { it.isPinned }
                .thenByDescending { it.lastUsedAtMs }
                .thenByDescending { it.seq }
        ).also { cachedSortedSnapshot = it }
    }

    fun latestContentDigest(): String? = synchronized(lock) {
        snapshot().firstOrNull()?.let { top ->
            top.contentDigest.takeIf { it.isNotEmpty() }
                ?: if (top.kind != "image" && top.textContent.isNotEmpty()) {
                    SyncDeduplicator.textDigest(top.textContent)
                } else {
                    null
                }
        }
    }

    fun findIdByContentDigest(digest: String): String? {
        if (digest.isEmpty()) return null
        return synchronized(lock) {
            itemsMap.values.firstOrNull { item ->
                val d = item.contentDigest.ifEmpty {
                    if (item.kind != "image" && item.textContent.isNotEmpty()) SyncDeduplicator.textDigest(item.textContent) else ""
                }
                d == digest || (item.secondaryDigest.isNotEmpty() && item.secondaryDigest == digest)
            }?.id
        }
    }

    private fun canonKey(id: String): String = id.trim().lowercase(Locale.ROOT)

    fun findById(id: String): SyncedItem? = synchronized(lock) { itemsMap[canonKey(id)] }

    fun upsert(item: SyncedItem) {
        synchronized(lock) {
            val key = canonKey(item.id)
            val prev = itemsMap[key]
            val resolvedDigest = item.contentDigest.ifEmpty {
                prev?.contentDigest?.takeIf { it.isNotEmpty() }
                    ?: if (item.kind != "image" && item.textContent.isNotEmpty()) SyncDeduplicator.textDigest(item.textContent) else ""
            }
            val resolvedSecondary = item.secondaryDigest.ifEmpty { prev?.secondaryDigest.orEmpty() }
            val merged = item.copy(
                localImagePath = item.localImagePath ?: prev?.localImagePath,
                contentDigest = resolvedDigest,
                secondaryDigest = resolvedSecondary
            )
            // 同 ID 条目被正式图片替换（如 pending_*.jpg -> <blobId>.jpg）时立即清理旧图，避免孤儿文件滞留磁盘
            if (prev?.localImagePath != null &&
                merged.localImagePath != null &&
                prev.localImagePath != merged.localImagePath
            ) {
                runCatching { File(prev.localImagePath).delete() }
            }
            // 同内容去重：若仓库中已有不同 ID 但内容完全一致的旧条目，先移除旧重复项再写入最新状态
            if (resolvedDigest.isNotEmpty() || resolvedSecondary.isNotEmpty()) {
                val dupKeys = itemsMap.entries
                    .filter { (existingKey, existing) ->
                        existingKey != key && (
                            (resolvedDigest.isNotEmpty() && (existing.contentDigest == resolvedDigest || existing.secondaryDigest == resolvedDigest)) ||
                                (resolvedSecondary.isNotEmpty() && (existing.contentDigest == resolvedSecondary || existing.secondaryDigest == resolvedSecondary))
                            )
                    }
                    .map { it.key }
                for (dupKey in dupKeys) {
                    val old = itemsMap.remove(dupKey)
                    if (old != null && old.localImagePath != merged.localImagePath) {
                        old.localImagePath?.let { runCatching { File(it).delete() } }
                    }
                }
            }
            itemsMap[key] = merged
            markItemsMutatedLocked()
            if (itemsMap.size > MAX_ITEMS) {
                val sorted = snapshot()
                val keepKeys = sorted.take(MAX_ITEMS).map { canonKey(it.id) }.toSet()
                val iter = itemsMap.entries.iterator()
                var evicted = false
                while (iter.hasNext()) {
                    val entry = iter.next()
                    if (entry.key !in keepKeys) {
                        entry.value.localImagePath?.let { runCatching { File(it).delete() } }
                        iter.remove()
                        evicted = true
                    }
                }
                if (evicted) {
                    markItemsMutatedLocked()
                }
            }
            val shouldNotify: Boolean
            if (activeBatchDepth > 0) {
                batchMutated = true
                shouldNotify = false
            } else {
                schedulePersistLocked()
                shouldNotify = true
            }
            shouldNotify
        }.let { notifyNow ->
            if (notifyNow) notifyAllListeners()
        }
    }

    fun attachLocalImage(itemId: String, localPath: String, contentDigest: String = "", secondaryDigest: String = "") {
        synchronized(lock) {
            val key = canonKey(itemId)
            val cur = itemsMap[key] ?: return
            val resolvedDigest = contentDigest.ifEmpty { cur.contentDigest }
            val resolvedSecondary = secondaryDigest.ifEmpty { cur.secondaryDigest }
            val updated = cur.copy(
                localImagePath = localPath,
                contentDigest = resolvedDigest,
                secondaryDigest = resolvedSecondary
            )
            // 图片下载完成后补齐真实字节指纹，一并合并清理仓库里内容完全一致的旧重复图片条目
            if (resolvedDigest.isNotEmpty() || resolvedSecondary.isNotEmpty()) {
                val dupKeys = itemsMap.entries
                    .filter { (existingKey, existing) ->
                        existingKey != key && (
                            (resolvedDigest.isNotEmpty() && (existing.contentDigest == resolvedDigest || existing.secondaryDigest == resolvedDigest)) ||
                                (resolvedSecondary.isNotEmpty() && (existing.contentDigest == resolvedSecondary || existing.secondaryDigest == resolvedSecondary))
                            )
                    }
                    .map { it.key }
                for (dupKey in dupKeys) {
                    val old = itemsMap.remove(dupKey)
                    if (old != null && old.localImagePath != localPath) {
                        old.localImagePath?.let { runCatching { File(it).delete() } }
                    }
                }
            }
            itemsMap[key] = updated
            markItemsMutatedLocked()
            val shouldNotify: Boolean
            if (activeBatchDepth > 0) {
                batchMutated = true
                shouldNotify = false
            } else {
                schedulePersistLocked()
                shouldNotify = true
            }
            shouldNotify
        }.let { notifyNow ->
            if (notifyNow) notifyAllListeners()
        }
    }

    fun remove(id: String) {
        val removedAny: Boolean
        synchronized(lock) {
            val removed = itemsMap.remove(canonKey(id))
            removed?.localImagePath?.let { runCatching { File(it).delete() } }
            removedAny = removed != null
            if (removedAny) {
                markItemsMutatedLocked()
                schedulePersistLocked()
            }
        }
        if (removedAny) {
            notifyAllListeners()
        }
    }

    /** 批量移除指定条目：单次加锁、统一清理图片缓存并只触发一次落盘与通知，避免多选删除产生广播风暴。 */
    fun removeAll(ids: Collection<String>): Int {
        if (ids.isEmpty()) return 0
        var removedCount = 0
        synchronized(lock) {
            for (id in ids) {
                if (id.isBlank()) continue
                val removed = itemsMap.remove(canonKey(id)) ?: continue
                removed.localImagePath?.let { runCatching { File(it).delete() } }
                removedCount++
            }
            if (removedCount > 0) {
                markItemsMutatedLocked()
                schedulePersistLocked()
            }
        }
        if (removedCount > 0) {
            notifyAllListeners()
        }
        return removedCount
    }

    fun activeImagePaths(): Set<String> = synchronized(lock) {
        itemsMap.values.mapNotNull { it.localImagePath }.toSet()
    }

    fun clear() {
        val fileToDelete: File?
        synchronized(lock) {
            persistFuture?.cancel(false)
            persistFuture = null
            itemsMap.values.forEach { it.localImagePath?.let { p -> runCatching { File(p).delete() } } }
            itemsMap.clear()
            markItemsMutatedLocked()
            fileToDelete = storageFile
        }
        fileToDelete?.let { f ->
            runCatching { f.delete() }
            runCatching { File(f.parentFile, "${f.name}.tmp").delete() }
        }
        SyncDeduplicator.reset()
        notifyAllListeners()
    }

    private fun notifyAllListeners() {
        listeners.forEach { runCatching { it.invoke() } }
    }
}
