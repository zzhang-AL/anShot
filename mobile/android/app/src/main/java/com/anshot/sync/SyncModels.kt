package com.anshot.sync

import java.io.File
import java.util.concurrent.CopyOnWriteArrayList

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
    val contentDigest: String = ""
)

data class SyncStatus(
    val connected: Boolean,
    val label: String,
    val peers: Int = 1,
    val rttMs: Long? = null
)

/**
 * 极轻量内存有界同步历史仓库（最多保留 50 条最新条目，淘汰时自动删旧缓存图片，严控内存占用）。
 */
object SyncRepository {

    private const val MAX_ITEMS = 50
    private val lock = Any()
    private val itemsMap = LinkedHashMap<String, SyncedItem>()
    private val listeners = CopyOnWriteArrayList<() -> Unit>()

    @Volatile
    var status: SyncStatus = SyncStatus(false, "未连接")
        private set

    fun addListener(listener: () -> Unit) {
        listeners.addIfAbsent(listener)
    }

    fun removeListener(listener: () -> Unit) {
        listeners.remove(listener)
    }

    fun updateStatus(newStatus: SyncStatus) {
        status = newStatus
        notifyAllListeners()
    }

    fun snapshot(): List<SyncedItem> = synchronized(lock) {
        itemsMap.values.sortedWith(
            compareByDescending<SyncedItem> { it.isPinned }
                .thenByDescending { it.lastUsedAtMs }
                .thenByDescending { it.seq }
        )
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
                d == digest
            }?.id
        }
    }

    fun upsert(item: SyncedItem) {
        synchronized(lock) {
            val prev = itemsMap[item.id]
            val resolvedDigest = item.contentDigest.ifEmpty {
                prev?.contentDigest?.takeIf { it.isNotEmpty() }
                    ?: if (item.kind != "image" && item.textContent.isNotEmpty()) SyncDeduplicator.textDigest(item.textContent) else ""
            }
            val merged = item.copy(
                localImagePath = item.localImagePath ?: prev?.localImagePath,
                contentDigest = resolvedDigest
            )
            // 同内容去重：若仓库中已有不同 ID 但内容完全一致的旧条目，先移除旧重复项再写入最新状态
            if (resolvedDigest.isNotEmpty()) {
                val dupIds = itemsMap.values
                    .filter { it.id != merged.id && it.contentDigest == resolvedDigest }
                    .map { it.id }
                for (dupId in dupIds) {
                    val old = itemsMap.remove(dupId)
                    if (old != null && old.localImagePath != merged.localImagePath) {
                        old.localImagePath?.let { runCatching { File(it).delete() } }
                    }
                }
            }
            itemsMap[merged.id] = merged
            if (itemsMap.size > MAX_ITEMS) {
                val sorted = snapshot()
                val keepIds = sorted.take(MAX_ITEMS).map { it.id }.toSet()
                val iter = itemsMap.entries.iterator()
                while (iter.hasNext()) {
                    val entry = iter.next()
                    if (entry.key !in keepIds) {
                        entry.value.localImagePath?.let { runCatching { File(it).delete() } }
                        iter.remove()
                    }
                }
            }
        }
        notifyAllListeners()
    }

    fun attachLocalImage(itemId: String, localPath: String, contentDigest: String = "") {
        synchronized(lock) {
            val cur = itemsMap[itemId] ?: return
            itemsMap[itemId] = cur.copy(
                localImagePath = localPath,
                contentDigest = contentDigest.ifEmpty { cur.contentDigest }
            )
        }
        notifyAllListeners()
    }

    fun remove(id: String) {
        synchronized(lock) {
            val removed = itemsMap.remove(id)
            removed?.localImagePath?.let { runCatching { File(it).delete() } }
        }
        notifyAllListeners()
    }

    fun activeImagePaths(): Set<String> = synchronized(lock) {
        itemsMap.values.mapNotNull { it.localImagePath }.toSet()
    }

    fun clear() {
        synchronized(lock) {
            itemsMap.values.forEach { it.localImagePath?.let { p -> runCatching { File(p).delete() } } }
            itemsMap.clear()
        }
        SyncDeduplicator.reset()
        notifyAllListeners()
    }

    private fun notifyAllListeners() {
        listeners.forEach { runCatching { it.invoke() } }
    }
}
