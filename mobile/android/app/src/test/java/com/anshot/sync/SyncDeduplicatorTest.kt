package com.anshot.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class SyncDeduplicatorTest {

    @Before
    fun setUp() {
        SyncDeduplicator.reset()
        SyncRepository.clear()
    }

    @Test
    fun `相同文本与空白差异文本自动去重，不因超过数秒而再次推送`() {
        val d1 = SyncDeduplicator.textDigest("hello world")
        val d2 = SyncDeduplicator.textDigest("  hello world \r\n ")
        assertEquals(d1, d2)

        assertTrue(SyncDeduplicator.shouldAutoPushClipboard(d1, clipTimestampMs = 1000L))
        // 相同时间戳必须零副作用短路，新时间戳立刻放行探查
        assertTrue(SyncDeduplicator.isClipboardTimestampUnchanged(1000L))
        assertFalse(SyncDeduplicator.isClipboardTimestampUnchanged(2000L))
        assertFalse(SyncDeduplicator.isClipboardTimestampUnchanged(0L))

        // 即使过了很久再次读取相同剪贴板，也必须永久拦截
        assertFalse(SyncDeduplicator.shouldAutoPushClipboard(d2, clipTimestampMs = 1000L))
        assertFalse(SyncDeduplicator.shouldAutoPushClipboard(d2, clipTimestampMs = 99999L))

        // 发送失败回滚后时间戳锁必须一并解除，允许后续重试
        SyncDeduplicator.rollbackOutgoing(d1)
        assertFalse(SyncDeduplicator.isClipboardTimestampUnchanged(99999L))
        SyncDeduplicator.recordClipboardTimestamp(88888L)
        assertTrue(SyncDeduplicator.isClipboardTimestampUnchanged(88888L))
    }

    @Test
    fun `收到远端写入手机剪贴板的内容绝不反向推回 Mac`() {
        val remoteDigest = SyncDeduplicator.textDigest("来自 Mac 的验证码 123456")
        SyncDeduplicator.markRemoteWrittenToClipboard(remoteDigest)

        assertFalse(SyncDeduplicator.shouldAutoPushClipboard(remoteDigest, clipTimestampMs = 5000L))
        assertEquals(
            SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE,
            SyncDeduplicator.checkAndReserveOutgoing(remoteDigest, isManual = false)
        )
    }

    @Test
    fun `手动连续发送相同文本或相同图片字节必须去重`() {
        val imgDigest = SyncDeduplicator.imageBytesDigest(byteArrayOf(1, 2, 3, 4, 5))
        assertEquals(
            SyncDeduplicator.OutgoingDecision.ALLOW_NEW,
            SyncDeduplicator.checkAndReserveOutgoing(imgDigest, isManual = true, nowMs = 10_000L)
        )
        // 再次发同一张图片被去重拦截
        assertEquals(
            SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE,
            SyncDeduplicator.checkAndReserveOutgoing(imgDigest, isManual = true, nowMs = 12_000L)
        )
        // 哪怕过了 1 小时，只要仍是顶部最新条目，也不重复发送
        assertEquals(
            SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE,
            SyncDeduplicator.checkAndReserveOutgoing(imgDigest, isManual = true, existingLatestDigest = imgDigest, nowMs = 3_700_000L)
        )
    }

    @Test
    fun `仓库 upsert 同内容条目自动合并去重`() {
        val digest = SyncDeduplicator.textDigest("去重测试正文")
        SyncRepository.upsert(
            SyncedItem(
                id = "id-1", seq = 1, kind = "text", title = "去重测试正文",
                textContent = "去重测试正文", sourceAppName = "OPPO", colorHex = "",
                blobId = "", imageMime = "", localImagePath = null,
                isPinned = false, isFavorite = false, createdAtMs = 1000L, lastUsedAtMs = 1000L,
                contentDigest = digest
            )
        )
        SyncRepository.upsert(
            SyncedItem(
                id = "id-2", seq = 2, kind = "text", title = "去重测试正文",
                textContent = "去重测试正文", sourceAppName = "OPPO", colorHex = "",
                blobId = "", imageMime = "", localImagePath = null,
                isPinned = false, isFavorite = false, createdAtMs = 2000L, lastUsedAtMs = 2000L,
                contentDigest = digest
            )
        )
        val snap = SyncRepository.snapshot()
        assertEquals(1, snap.size)
        assertEquals("id-2", snap.first().id)
    }

    @Test
    fun `网络发送失败回滚去重后允许重新发送`() {
        val d = SyncDeduplicator.textDigest("断网重试文本")
        assertEquals(
            SyncDeduplicator.OutgoingDecision.ALLOW_NEW,
            SyncDeduplicator.checkAndReserveOutgoing(d, isManual = true, nowMs = 1000L)
        )
        SyncDeduplicator.rollbackOutgoing(d)
        assertEquals(
            SyncDeduplicator.OutgoingDecision.ALLOW_NEW,
            SyncDeduplicator.checkAndReserveOutgoing(d, isManual = true, nowMs = 1500L)
        )
    }

    @Test
    fun `远端历史回放不封杀手机主动重新复制，且新内容后允许再次复制旧内容回传`() {
        val oldMacDigest = SyncDeduplicator.textDigest("Mac 昨天的验证码 889900")
        // 模拟连接初始化 snapshot 回放历史（isLatest=false）
        SyncDeduplicator.recordRemoteContent(oldMacDigest, isLatest = false)
        assertTrue(
            "历史记录不应阻止用户在手机上重新复制并自动同步",
            SyncDeduplicator.shouldAutoPushClipboard(oldMacDigest, clipTimestampMs = 10_000L)
        )

        // 模拟 Mac 实时推了一条新内容并写入本机剪贴板（防回环）
        val liveRemote = SyncDeduplicator.textDigest("Mac 刚发的链接 https://example.com")
        SyncDeduplicator.markRemoteWrittenToClipboard(liveRemote, nowMs = 20_000L)
        assertFalse(SyncDeduplicator.shouldAutoPushClipboard(liveRemote, clipTimestampMs = 20_100L))

        // 用户在手机上复制了新内容，自动同步放行并解除上一条远端回环锁
        val phoneNew = SyncDeduplicator.textDigest("手机新复制的备忘")
        assertTrue(SyncDeduplicator.shouldAutoPushClipboard(phoneNew, clipTimestampMs = 25_000L))
        assertEquals(
            SyncDeduplicator.OutgoingDecision.ALLOW_NEW,
            SyncDeduplicator.checkAndReserveOutgoing(phoneNew, isManual = false, nowMs = 25_000L)
        )

        // 之后用户又在手机上重新复制了那条旧链接，必须允许同步回 Mac
        assertTrue(SyncDeduplicator.shouldAutoPushClipboard(liveRemote, clipTimestampMs = 30_000L))
        assertEquals(
            SyncDeduplicator.OutgoingDecision.ALLOW_NEW,
            SyncDeduplicator.checkAndReserveOutgoing(liveRemote, isManual = false, nowMs = 30_000L)
        )
    }

    @Test
    fun `局域网私有地址与公网地址识别准确`() {
        assertTrue(LanDiscoveryHelper.isPrivateLanUrl("http://192.168.31.36:8788"))
        assertTrue(LanDiscoveryHelper.isPrivateLanUrl("http://10.0.0.12:8787"))
        assertTrue(LanDiscoveryHelper.isPrivateLanUrl("http://172.16.5.9:8789"))
        assertTrue(LanDiscoveryHelper.isPrivateLanUrl("http://macbook.local:8787"))
        assertFalse(LanDiscoveryHelper.isPrivateLanUrl("https://sync.example.com"))
        assertFalse(LanDiscoveryHelper.isPrivateLanUrl("http://172.32.0.1:8787"))
        assertFalse(LanDiscoveryHelper.isPrivateLanUrl("http://100.88.12.34:8787"))
        assertEquals("192.168.31.36", LanDiscoveryHelper.extractHost("http://192.168.31.36:8788"))
        assertEquals(8788, LanDiscoveryHelper.extractPort("http://192.168.31.36:8788"))

        // Tailscale 虚拟内网地址（100.64.0.0/10 与 .ts.net）精准识别，且不误判代理 Fake-IP 或普通局域网
        assertTrue(LanDiscoveryHelper.isTailscaleUrl("http://100.64.0.1:8787"))
        assertTrue(LanDiscoveryHelper.isTailscaleUrl("http://100.127.255.254:8787"))
        assertTrue(LanDiscoveryHelper.isTailscaleUrl("https://macbook.tail1234.ts.net"))
        assertFalse(LanDiscoveryHelper.isTailscaleUrl("http://100.63.255.255:8787"))
        assertFalse(LanDiscoveryHelper.isTailscaleUrl("http://100.128.0.1:8787"))
        assertFalse(LanDiscoveryHelper.isTailscaleUrl("http://198.18.0.1:8787"))
        assertFalse(LanDiscoveryHelper.isTailscaleUrl("http://192.168.31.36:8787"))
    }

    @Test
    fun `原始剪贴板图片指纹与压缩图指纹并存去重，不因压缩覆盖引发反复重推`() {
        val rawClipDigest = SyncDeduplicator.imageBytesDigest(byteArrayOf(10, 20, 30, 40))
        val compressedDigest = SyncDeduplicator.imageBytesDigest(byteArrayOf(99, 88, 77))

        assertTrue(SyncDeduplicator.shouldAutoPushClipboard(rawClipDigest, clipTimestampMs = 1000L))
        assertEquals(
            SyncDeduplicator.OutgoingDecision.ALLOW_NEW,
            SyncDeduplicator.checkAndReserveOutgoing(
                digest = compressedDigest,
                isManual = false,
                nowMs = 1000L,
                rawClipboardDigest = rawClipDigest
            )
        )

        // 即使之后 Mac 同步来其他内容刷新了 latestKnownDigest，手机剪贴板仍停留在原图时也不得再次触发自动推送
        val macNewText = SyncDeduplicator.textDigest("Mac 新复制内容")
        SyncDeduplicator.recordRemoteContent(macNewText, isLatest = true)
        assertFalse(
            "压缩图发送不得覆写原始剪贴板图片指纹，避免下次读到同一原图反复回推",
            SyncDeduplicator.shouldAutoPushClipboard(rawClipDigest, clipTimestampMs = 1000L)
        )
    }

    @Test
    fun `去重状态持久化后模拟进程重启仍能拦截旧剪贴板内容回环`() {
        var persisted = SyncDeduplicator.PersistedState()
        val fakeStore = object : SyncDeduplicator.StatePersistence {
            override fun load(): SyncDeduplicator.PersistedState = persisted
            override fun save(state: SyncDeduplicator.PersistedState) {
                persisted = state
            }
        }

        SyncDeduplicator.attachPersistence(fakeStore)
        val macDigest = SyncDeduplicator.textDigest("Mac 同步来的文本")
        SyncDeduplicator.markRemoteWrittenToClipboard(macDigest, nowMs = 50_000L)

        // 模拟 :sync 进程被系统杀掉后冷启动：先解除持久化再清空内存，再重新挂载持久化恢复状态
        SyncDeduplicator.attachPersistence(null)
        SyncDeduplicator.reset()
        SyncDeduplicator.attachPersistence(fakeStore)

        assertFalse(
            "进程重启恢复持久化指纹后，仍必须拦截系统剪贴板里的同一条旧远端文本",
            SyncDeduplicator.shouldAutoPushClipboard(macDigest, clipTimestampMs = 50_000L)
        )
        SyncDeduplicator.attachPersistence(null)
    }

    @Test
    fun `图片下载补齐字节指纹后自动合并仓库中的同图重复项`() {
        val imgDigest = SyncDeduplicator.imageBytesDigest(byteArrayOf(7, 8, 9, 10))
        SyncRepository.upsert(
            SyncedItem(
                id = "img-old", seq = 1, kind = "image", title = "图片 1",
                textContent = "", sourceAppName = "Mac", colorHex = "",
                blobId = "b1", imageMime = "image/jpeg", localImagePath = "/tmp/old.jpg",
                isPinned = false, isFavorite = false, createdAtMs = 1000L, lastUsedAtMs = 1000L,
                contentDigest = imgDigest
            )
        )
        SyncRepository.upsert(
            SyncedItem(
                id = "img-new", seq = 2, kind = "image", title = "图片 2",
                textContent = "", sourceAppName = "Mac", colorHex = "",
                blobId = "b2", imageMime = "image/jpeg", localImagePath = null,
                isPinned = false, isFavorite = false, createdAtMs = 2000L, lastUsedAtMs = 2000L,
                contentDigest = ""
            )
        )
        SyncRepository.attachLocalImage("img-new", "/tmp/new.jpg", imgDigest)
        val snap = SyncRepository.snapshot()
        assertEquals(1, snap.size)
        assertEquals("img-new", snap.first().id)
    }

    @Test
    fun `流式图片指纹应与整字节指纹完全一致且同步写出完整字节`() {
        val sample = ByteArray(100_000) { idx -> ((idx * 31 + 7) and 0xFF).toByte() }
        val expected = SyncDeduplicator.imageBytesDigest(sample)
        val copied = java.io.ByteArrayOutputStream()
        val streamed = SyncDeduplicator.imageStreamDigest(java.io.ByteArrayInputStream(sample), copyTo = copied)
        assertEquals(expected, streamed)
        assertTrue(sample.contentEquals(copied.toByteArray()))
        assertEquals("", SyncDeduplicator.imageStreamDigest(java.io.ByteArrayInputStream(ByteArray(0))))
    }

    @Test
    fun `去重器脏写保护：重复命中未变更状态时不触发冗余持久化写入`() {
        var saveCount = 0
        var saved = SyncDeduplicator.PersistedState()
        val countingStore = object : SyncDeduplicator.StatePersistence {
            override fun load(): SyncDeduplicator.PersistedState = saved
            override fun save(state: SyncDeduplicator.PersistedState) {
                saved = state
                saveCount++
            }
        }
        SyncDeduplicator.attachPersistence(countingStore)
        try {
            val d = SyncDeduplicator.textDigest("重复剪贴板文本")
            assertTrue(SyncDeduplicator.shouldAutoPushClipboard(d, clipTimestampMs = 12345L))
            val writesAfterFirst = saveCount
            assertTrue(writesAfterFirst >= 1)

            // 连续重复命中完全相同的指纹与时间戳，不应再次落盘
            repeat(10) {
                assertFalse(SyncDeduplicator.shouldAutoPushClipboard(d, clipTimestampMs = 12345L))
                SyncDeduplicator.recordClipboardTimestamp(12345L)
            }
            assertEquals(writesAfterFirst, saveCount)
        } finally {
            SyncDeduplicator.attachPersistence(null)
        }
    }
}
