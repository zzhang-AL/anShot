package com.anshot.sync

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * 锁定「批量删除 / 清空本机记录」的可观察行为：内存、落盘文件与本地缓存图片三者必须同时清理。
 */
class SyncRepositoryBatchDeleteTest {

    private lateinit var tempDir: File
    private lateinit var historyFile: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("anshot-sync-batch-test").toFile()
        historyFile = File(tempDir, "sync_history.json")
        SyncRepository.resetMemoryOnlyForTesting()
        SyncRepository.attachStorage(historyFile)
    }

    @After
    fun tearDown() {
        SyncRepository.resetMemoryOnlyForTesting()
        tempDir.deleteRecursively()
    }

    private fun textItem(id: String, seq: Long) = SyncedItem(
        id = id,
        seq = seq,
        kind = "text",
        title = "记录 $id",
        textContent = "内容 $id",
        sourceAppName = "Mac",
        colorHex = "",
        blobId = "",
        imageMime = "",
        localImagePath = null,
        isPinned = false,
        isFavorite = false,
        createdAtMs = 1_000L + seq,
        lastUsedAtMs = 1_000L + seq
    )

    private fun imageItem(id: String, seq: Long, file: File) = SyncedItem(
        id = id,
        seq = seq,
        kind = "image",
        title = "图片 $id",
        textContent = "",
        sourceAppName = "Mac",
        colorHex = "",
        blobId = "blob-$id",
        imageMime = "image/jpeg",
        localImagePath = file.absolutePath,
        isPinned = false,
        isFavorite = false,
        createdAtMs = 2_000L + seq,
        lastUsedAtMs = 2_000L + seq
    )

    @Test
    fun `逐条删除后内存与落盘同步移除，被删图片缓存文件一并删除`() {
        val keepImg = File(tempDir, "keep.jpg").apply { writeBytes(byteArrayOf(1, 2, 3)) }
        val dropImg = File(tempDir, "drop.jpg").apply { writeBytes(byteArrayOf(4, 5, 6)) }

        SyncRepository.upsert(textItem("t1", 1L))
        SyncRepository.upsert(textItem("t2", 2L))
        SyncRepository.upsert(imageItem("i1", 3L, keepImg))
        SyncRepository.upsert(imageItem("i2", 4L, dropImg))
        SyncRepository.flushPersistenceNow()

        // 批量删除在 Provider 侧就是逐条 remove（远端 DELETE 由 SyncEngine 逐条发出）
        listOf("t1", "i2").forEach { SyncRepository.remove(it) }
        SyncRepository.flushPersistenceNow()

        assertEquals(2, SyncRepository.snapshot().size)
        assertNull(SyncRepository.findById("t1"))
        assertNull(SyncRepository.findById("i2"))
        assertFalse(dropImg.exists())
        assertTrue(keepImg.exists())

        // 落盘内容也必须已经不含被删条目
        SyncRepository.resetMemoryOnlyForTesting()
        SyncRepository.attachStorage(historyFile)
        val restoredIds = SyncRepository.snapshot().map { it.id }.toSet()
        assertEquals(setOf("t2", "i1"), restoredIds)
    }

    @Test
    fun `清空本机记录后内存、落盘文件与全部图片缓存同时清干净`() {
        val imgA = File(tempDir, "a.jpg").apply { writeBytes(byteArrayOf(1)) }
        val imgB = File(tempDir, "b.jpg").apply { writeBytes(byteArrayOf(2)) }
        SyncRepository.upsert(textItem("t1", 1L))
        SyncRepository.upsert(imageItem("i1", 2L, imgA))
        SyncRepository.upsert(imageItem("i2", 3L, imgB))
        SyncRepository.flushPersistenceNow()
        assertTrue(historyFile.exists())

        SyncRepository.clear()

        assertTrue(SyncRepository.isEmpty())
        assertFalse(historyFile.exists())
        assertFalse(imgA.exists())
        assertFalse(imgB.exists())
    }

    @Test
    fun `删除不存在的 id 不应影响其余记录`() {
        SyncRepository.upsert(textItem("t1", 1L))
        SyncRepository.remove("not-exist")
        assertEquals(1, SyncRepository.snapshot().size)
        assertEquals("t1", SyncRepository.snapshot().first().id)
    }

    @Test
    fun `批量 removeAll 单次通知监听并同步清理落盘与缓存图片`() {
        val keepImg = File(tempDir, "batch-keep.jpg").apply { writeBytes(byteArrayOf(7, 8)) }
        val dropImgA = File(tempDir, "batch-drop-a.jpg").apply { writeBytes(byteArrayOf(9, 10)) }
        val dropImgB = File(tempDir, "batch-drop-b.jpg").apply { writeBytes(byteArrayOf(11, 12)) }

        SyncRepository.upsert(textItem("t1", 1L))
        SyncRepository.upsert(imageItem("i1", 2L, keepImg))
        SyncRepository.upsert(imageItem("i2", 3L, dropImgA))
        SyncRepository.upsert(imageItem("i3", 4L, dropImgB))
        SyncRepository.flushPersistenceNow()

        var notifyCount = 0
        val listener: () -> Unit = { notifyCount++ }
        SyncRepository.addListener(listener)
        try {
            val removed = SyncRepository.removeAll(listOf("t1", "i2", "i3", "non-exist", ""))
            assertEquals(3, removed)
            assertEquals(1, notifyCount)
        } finally {
            SyncRepository.removeListener(listener)
        }

        SyncRepository.flushPersistenceNow()
        assertEquals(listOf("i1"), SyncRepository.snapshot().map { it.id })
        assertTrue(keepImg.exists())
        assertFalse(dropImgA.exists())
        assertFalse(dropImgB.exists())

        SyncRepository.resetMemoryOnlyForTesting()
        SyncRepository.attachStorage(historyFile)
        assertEquals(listOf("i1"), SyncRepository.snapshot().map { it.id })
    }

    @Test
    fun `状态无变化不重复广播且条目版本仅在列表变更时递增`() {
        val v0 = SyncRepository.itemsVersion
        val sameStatus = SyncStatus(connected = true, label = "已连接", peers = 2, rttMs = 5L, state = SyncState.CONNECTED)
        SyncRepository.updateStatus(sameStatus)

        var notifyCount = 0
        val listener: () -> Unit = { notifyCount++ }
        SyncRepository.addListener(listener)
        try {
            // 重复写入相同状态不应触发监听广播，也不应改变 itemsVersion
            SyncRepository.updateStatus(sameStatus.copy())
            assertEquals(0, notifyCount)
            assertEquals(v0, SyncRepository.itemsVersion)

            // 状态改变触发通知但列表版本仍不变（供跨进程 IPC 跳过全量 JSON 序列化）
            SyncRepository.updateStatus(sameStatus.copy(rttMs = 6L))
            assertEquals(1, notifyCount)
            assertEquals(v0, SyncRepository.itemsVersion)

            // 增删条目递增 itemsVersion
            SyncRepository.upsert(textItem("v-item", 1L))
            val v1 = SyncRepository.itemsVersion
            assertTrue(v1 > v0)
            SyncRepository.remove("v-item")
            assertTrue(SyncRepository.itemsVersion > v1)
        } finally {
            SyncRepository.removeListener(listener)
        }
    }
}
