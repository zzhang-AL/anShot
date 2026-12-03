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

class SyncRepositoryPersistenceTest {

    private lateinit var tempDir: File
    private lateinit var historyFile: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("anshot-sync-repo-test").toFile()
        historyFile = File(tempDir, "sync_history.json")
        SyncRepository.resetMemoryOnlyForTesting()
    }

    @After
    fun tearDown() {
        SyncRepository.resetMemoryOnlyForTesting()
        tempDir.deleteRecursively()
    }

    @Test
    fun `写入记录并落盘后，模拟覆盖更新重启进程能完整恢复文字、置顶与有效图片`() {
        val validImg = File(tempDir, "img_valid.jpg").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) }
        val missingImgPath = File(tempDir, "img_gone.jpg").absolutePath

        SyncRepository.attachStorage(historyFile)
        SyncRepository.upsert(
            SyncedItem(
                id = "text-1",
                seq = 12L,
                kind = "text",
                title = "更新前剪贴板记录",
                textContent = "这段文字在覆盖安装更新后绝不能丢失",
                sourceAppName = "MacBook Pro",
                colorHex = "",
                blobId = "",
                imageMime = "",
                localImagePath = null,
                isPinned = true,
                isFavorite = true,
                createdAtMs = 1_700_000_001_000L,
                lastUsedAtMs = 1_700_000_002_000L
            )
        )
        SyncRepository.upsert(
            SyncedItem(
                id = "img-ok",
                seq = 13L,
                kind = "image",
                title = "有效截图",
                textContent = "",
                sourceAppName = "MacBook Pro",
                colorHex = "",
                blobId = "blob-ok",
                imageMime = "image/jpeg",
                localImagePath = validImg.absolutePath,
                isPinned = false,
                isFavorite = false,
                createdAtMs = 1_700_000_003_000L,
                lastUsedAtMs = 1_700_000_003_000L,
                contentDigest = "img-digest-ok"
            )
        )
        SyncRepository.upsert(
            SyncedItem(
                id = "img-missing",
                seq = 14L,
                kind = "image",
                title = "已失效图片",
                textContent = "",
                sourceAppName = "MacBook Pro",
                colorHex = "",
                blobId = "blob-missing",
                imageMime = "image/jpeg",
                localImagePath = missingImgPath,
                isPinned = false,
                isFavorite = false,
                createdAtMs = 1_700_000_004_000L,
                lastUsedAtMs = 1_700_000_004_000L
            )
        )
        SyncRepository.flushPersistenceNow()
        assertTrue(historyFile.isFile && historyFile.length() > 0L)

        // 模拟应用覆盖升级：进程内存彻底清零，随后新进程冷启动重新挂载同一 sync_history.json
        SyncRepository.resetMemoryOnlyForTesting()
        assertTrue(SyncRepository.isEmpty())

        SyncRepository.attachStorage(historyFile)
        val restored = SyncRepository.snapshot()
        assertEquals(3, restored.size)
        // 置顶条目排第一
        assertEquals("text-1", restored[0].id)
        assertEquals("这段文字在覆盖安装更新后绝不能丢失", restored[0].textContent)
        assertTrue(restored[0].isPinned && restored[0].isFavorite)

        val restoredValidImg = SyncRepository.findById("img-ok")!!
        assertEquals(validImg.absolutePath, restoredValidImg.localImagePath)
        assertEquals("img-digest-ok", restoredValidImg.contentDigest)

        // 失效路径自动清洗为 null，避免渲染损坏
        val restoredMissingImg = SyncRepository.findById("img-missing")!!
        assertNull(restoredMissingImg.localImagePath)
    }

    @Test
    fun `解除配对调用 clear 时同时删除持久化文件`() {
        SyncRepository.attachStorage(historyFile)
        SyncRepository.upsert(
            SyncedItem(
                id = "temp-1",
                seq = 1L,
                kind = "text",
                title = "临时记录",
                textContent = "解除配对后应彻底清空",
                sourceAppName = "Mac",
                colorHex = "",
                blobId = "",
                imageMime = "",
                localImagePath = null,
                isPinned = false,
                isFavorite = false,
                createdAtMs = 1000L,
                lastUsedAtMs = 1000L
            )
        )
        SyncRepository.flushPersistenceNow()
        assertTrue(historyFile.exists())

        SyncRepository.clear()
        assertTrue(SyncRepository.isEmpty())
        assertFalse(historyFile.exists())
    }
}
