package com.anshot.sync

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files

class PendingOutboxTest {

    private lateinit var tempDir: File
    private lateinit var jsonFile: File
    private lateinit var imgDir: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("anshot-outbox-test").toFile()
        jsonFile = File(tempDir, "sync_outbox.json")
        imgDir = File(tempDir, "outbox_images")
        PendingOutbox.resetMemoryOnlyForTesting()
        PendingOutbox.attachStorage(jsonFile, imgDir, forceReload = true)
    }

    @After
    fun tearDown() {
        PendingOutbox.clear()
        PendingOutbox.resetMemoryOnlyForTesting()
        tempDir.deleteRecursively()
    }

    @Test
    fun `文本与图片离线入队持久化，模拟进程重启后完整恢复且同指纹自动去重`() {
        val dText = SyncDeduplicator.textDigest("离线复制的验证码 9527")
        PendingOutbox.enqueueText(id = "txt-1", text = "离线复制的验证码 9527", digest = dText, createdAtMs = System.currentTimeMillis())
        // 相同指纹再次入队应合并覆盖而不堆积两条
        PendingOutbox.enqueueText(id = "txt-2", text = "离线复制的验证码 9527", digest = dText, createdAtMs = System.currentTimeMillis())

        val imgBytes = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 1, 2, 3, 4)
        val dImg = SyncDeduplicator.imageBytesDigest(imgBytes)
        val imgEntry = PendingOutbox.enqueueImage(
            id = "img-1",
            compressedBytes = imgBytes,
            imageMime = "image/jpeg",
            width = 100,
            height = 100,
            digest = dImg
        )
        assertNotNull(imgEntry)
        assertEquals(2, PendingOutbox.size())

        // 模拟进程被杀重启后重挂载
        PendingOutbox.resetMemoryOnlyForTesting()
        PendingOutbox.attachStorage(jsonFile, imgDir, forceReload = true)

        val restored = PendingOutbox.snapshot()
        assertEquals(2, restored.size)
        assertEquals("txt-2", restored[0].id)
        assertEquals("离线复制的验证码 9527", restored[0].textContent)
        assertEquals("img-1", restored[1].id)
        assertTrue(File(restored[1].imagePath!!).isFile)
    }

    @Test
    fun `超出 20 条上限自动淘汰最旧条目，达到最大重试次数自动移除防死循环`() {
        val now = System.currentTimeMillis()
        for (i in 1..25) {
            PendingOutbox.enqueueText(
                id = "id-$i",
                text = "msg-$i",
                digest = "dig-$i",
                createdAtMs = now + i
            )
        }
        val list = PendingOutbox.snapshot()
        assertEquals(PendingOutbox.MAX_ITEMS, list.size)
        assertEquals("id-6", list.first().id)
        assertEquals("id-25", list.last().id)

        // 单条连续失败 12 次自动移除
        repeat(PendingOutbox.MAX_ATTEMPTS) {
            PendingOutbox.recordAttemptFailure("id-6")
        }
        assertFalse(PendingOutbox.snapshot().any { it.id == "id-6" })
    }
}
