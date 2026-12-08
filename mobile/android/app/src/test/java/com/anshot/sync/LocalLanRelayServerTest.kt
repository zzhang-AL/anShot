package com.anshot.sync

import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/**
 * Android 内置局域网主机（LocalLanRelayServer）真实 Socket + OkHttp 端到端集成测试：
 * 验证在无 Mac、无外部服务器时，两台手机与 iPhone 快捷指令的加密互通、图片 Blob 中转与 `/pair` 静态托管。
 */
class LocalLanRelayServerTest {

    @Test
    fun endToEndEncryptedWsBlobAndIosShortcutRelay() {
        val tmpDir = Files.createTempDirectory("anshot-lan-relay-test").toFile()
        val passphrase = AnShotCrypto.generateStrongPassphrase()
        val keys = AnShotCrypto.deriveKeys(passphrase)

        val server = LocalLanRelayServer(
            blobRootDir = tmpDir,
            webAssetReader = { rel ->
                when (rel) {
                    "pair.html" -> "<html><body>anShot 同步引导</body></html>".toByteArray(StandardCharsets.UTF_8)
                    "shortcuts/anShot-Sync.shortcut" -> "SHORTCUT-BYTES".toByteArray(StandardCharsets.UTF_8)
                    else -> null
                }
            },
            deviceIdProvider = { "android-host-self-01" }
        )
        val port = server.start(preferredPort = 0, roomId = keys.roomID, authToken = keys.authToken)
        assertTrue("应成功监听可用端口", port > 0)
        assertTrue(server.isRunning)

        val client = OkHttpClient.Builder()
            .connectTimeout(5, TimeUnit.SECONDS)
            .readTimeout(5, TimeUnit.SECONDS)
            .build()
        val baseUrl = "http://127.0.0.1:$port"

        try {
            // 1. /healthz + /pair + /shortcuts/anShot-Sync.shortcut (GET & HEAD) + /api/v1/shortcuts/profile
            client.newCall(Request.Builder().url("$baseUrl/healthz?room=${keys.roomID}&nonce=testnonce1234").build()).execute().use { resp ->
                assertEquals(200, resp.code)
                val obj = JSONObject(resp.body!!.string())
                assertTrue(obj.getBoolean("ok"))
                assertTrue(obj.getBoolean("roomActive"))
                assertEquals("android-host-self-01", obj.getString("deviceId"))
            }
            client.newCall(Request.Builder().url("$baseUrl/pair").build()).execute().use { resp ->
                assertEquals(200, resp.code)
                assertTrue(resp.body!!.string().contains("anShot"))
            }
            client.newCall(Request.Builder().url("$baseUrl/shortcuts/anShot-Sync.shortcut").build()).execute().use { resp ->
                assertEquals(200, resp.code)
                assertEquals("application/x-apple-shortcut", resp.header("Content-Type"))
                assertTrue(resp.header("Content-Disposition").orEmpty().contains("attachment;"))
                assertEquals("no-store", resp.header("Cache-Control"))
                assertEquals("SHORTCUT-BYTES", resp.body!!.string())
            }
            client.newCall(Request.Builder().url("$baseUrl/shortcuts/anShot-Sync.shortcut").head().build()).execute().use { resp ->
                assertEquals(200, resp.code)
                assertTrue(resp.header("Content-Disposition").orEmpty().contains("attachment;"))
                assertEquals("SHORTCUT-BYTES".length.toString(), resp.header("Content-Length"))
            }
            client.newCall(Request.Builder().url("$baseUrl/api/v1/shortcuts/profile").build()).execute().use { resp ->
                assertEquals(200, resp.code)
                val obj = JSONObject(resp.body!!.string())
                assertEquals("androidLan", obj.getString("mode"))
                assertEquals(false, obj.getBoolean("dynamicShortcuts"))
            }

            // 2. 两台手机通过真实 WebSocket 接入并端到端加密实时互传
            val helloLatchA = CountDownLatch(1)
            val helloLatchB = CountDownLatch(1)
            val eventLatchB = CountDownLatch(1)
            val shortcutEventLatchB = CountDownLatch(1)
            val peersSeen = AtomicInteger(0)
            val decryptedTextRef = AtomicReference<String>("")
            val shortcutTextRef = AtomicReference<String>("")

            val wsUrlA = "ws://127.0.0.1:$port/ws?room=${keys.roomID}&token=${keys.authToken}&deviceId=phone-a&deviceName=Pixel&platform=android"
            val wsUrlB = "ws://127.0.0.1:$port/ws?room=${keys.roomID}&token=${keys.authToken}&deviceId=phone-b&deviceName=Xiaomi&platform=android"

            val wsA = client.newWebSocket(Request.Builder().url(wsUrlA).build(), object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, text: String) {
                    val obj = JSONObject(text)
                    if (obj.optString("type") == "hello") helloLatchA.countDown()
                }
            })
            assertTrue("客户端 A 握手超时", helloLatchA.await(5, TimeUnit.SECONDS))

            val wsB = client.newWebSocket(Request.Builder().url(wsUrlB).build(), object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, text: String) {
                    val obj = JSONObject(text)
                    when (obj.optString("type")) {
                        "hello" -> {
                            peersSeen.set(obj.optInt("peers", 0))
                            helloLatchB.countDown()
                        }
                        "event" -> {
                            val item = obj.optJSONObject("item") ?: return
                            val encrypted = item.optBoolean("encrypted", true)
                            val payloadRaw = item.optString("payload", "")
                            val plainStr = if (encrypted) {
                                AnShotCrypto.decryptStringBase64(payloadRaw, keys.aesKeyBytes)
                            } else {
                                payloadRaw
                            }
                            val pObj = JSONObject(plainStr)
                            val txt = pObj.optString("textContent", "")
                            if (encrypted) {
                                decryptedTextRef.set(txt)
                                eventLatchB.countDown()
                            } else {
                                shortcutTextRef.set(txt)
                                shortcutEventLatchB.countDown()
                            }
                        }
                    }
                }
            })
            assertTrue("客户端 B 握手超时", helloLatchB.await(5, TimeUnit.SECONDS))
            assertEquals(2, peersSeen.get())

            // 客户端 A 加密推送一条文本
            val innerPayload = JSONObject()
                .put("v", 1)
                .put("id", "msg-1")
                .put("kind", "text")
                .put("title", "来自手机 A 的剪贴板")
                .put("textContent", "无 Mac 双手机实时同步测试 2026")
                .put("sourceAppName", "Pixel")
                .toString()
            val cipherB64 = AnShotCrypto.encryptStringBase64(innerPayload, keys.aesKeyBytes)
            val pushMsg = JSONObject()
                .put("type", "push")
                .put(
                    "item",
                    JSONObject()
                        .put("id", "msg-1")
                        .put("op", "upsert")
                        .put("encrypted", true)
                        .put("payload", cipherB64)
                )
            assertTrue(wsA.send(pushMsg.toString()))
            assertTrue("客户端 B 应实时收到手机 A 的加密剪贴板", eventLatchB.await(5, TimeUnit.SECONDS))
            assertEquals("无 Mac 双手机实时同步测试 2026", decryptedTextRef.get())

            // 3. 图片加密 Blob 上传与下载一致性
            val fakeCipherBytes = byteArrayOf(1, 2, 3, 4, 5, 99, 100, 127, -1, -2)
            client.newCall(
                Request.Builder()
                    .url("$baseUrl/api/v1/blobs/blob-demo-1")
                    .put(fakeCipherBytes.toRequestBody("application/octet-stream".toMediaType()))
                    .header("X-Sync-Room", keys.roomID)
                    .header("Authorization", "Bearer ${keys.authToken}")
                    .build()
            ).execute().use { resp ->
                assertEquals(200, resp.code)
            }
            client.newCall(
                Request.Builder()
                    .url("$baseUrl/api/v1/blobs/blob-demo-1")
                    .header("X-Sync-Room", keys.roomID)
                    .header("Authorization", "Bearer ${keys.authToken}")
                    .build()
            ).execute().use { resp ->
                assertEquals(200, resp.code)
                assertArrayEquals(fakeCipherBytes, resp.body!!.bytes())
            }

            // 4. iPhone 快捷指令无 Mac 双向智能同步（先拉 Android 最新，再推送 iPhone 新内容广播至 Android）
            client.newCall(
                Request.Builder()
                    .url("$baseUrl/api/v1/shortcuts/latest")
                    .put("Android 刚复制的文本".toRequestBody("text/plain; charset=utf-8".toMediaType()))
                    .header("X-Sync-Room", keys.roomID)
                    .header("Authorization", "Bearer ${keys.authToken}")
                    .build()
            ).execute().use { resp ->
                assertEquals(204, resp.code)
            }

            client.newCall(
                Request.Builder()
                    .url("$baseUrl/api/v1/shortcuts/sync")
                    .post("".toRequestBody("text/plain; charset=utf-8".toMediaType()))
                    .header("X-Sync-Room", keys.roomID)
                    .header("Authorization", "Bearer ${keys.authToken}")
                    .build()
            ).execute().use { resp ->
                assertEquals(200, resp.code)
                assertEquals("pulled", resp.header("X-AnShot-Action"))
                assertEquals("Android 刚复制的文本", resp.body!!.string())
            }

            client.newCall(
                Request.Builder()
                    .url("$baseUrl/api/v1/shortcuts/sync")
                    .post("""{"text":"来自 iPhone 快捷指令的新文本"}""".toRequestBody("application/json; charset=utf-8".toMediaType()))
                    .header("X-Sync-Room", keys.roomID)
                    .header("Authorization", "Bearer ${keys.authToken}")
                    .build()
            ).execute().use { resp ->
                assertEquals(200, resp.code)
                assertEquals("pushed", resp.header("X-AnShot-Action"))
                assertEquals("__ANSHOT_SYNCED__", resp.body!!.string())
            }
            assertTrue("客户端 B 应实时收到 iPhone 快捷指令推送的文本", shortcutEventLatchB.await(5, TimeUnit.SECONDS))
            assertEquals("来自 iPhone 快捷指令的新文本", shortcutTextRef.get())

            wsA.close(1000, "done")
            wsB.close(1000, "done")
        } finally {
            server.stop()
            client.dispatcher.executorService.shutdownNow()
            client.connectionPool.evictAll()
            tmpDir.deleteRecursively()
        }
        assertTrue(!server.isRunning)
    }

    @Test
    fun manifestReconcileAndDeleteTombstoneProtection() {
        val tmpDir = Files.createTempDirectory("anshot-lan-manifest-test").toFile()
        val server = LocalLanRelayServer(
            blobRootDir = tmpDir,
            webAssetReader = { null },
            nsdContext = null,
            deviceNameProvider = { "TestPhone" },
            deviceIdProvider = { "android-host-1" }
        )
        val keys = AnShotCrypto.deriveKeys("manifest-reconcile-passphrase-2026")
        val port = server.start(preferredPort = 0, roomId = keys.roomID, authToken = keys.authToken)
        assertTrue(port > 0)

        val client = OkHttpClient.Builder()
            .connectTimeout(3, TimeUnit.SECONDS)
            .readTimeout(5, TimeUnit.SECONDS)
            .build()

        try {
            // 1) 在本机中继写入 2 条记录并删除其中 1 条，然后尝试用更旧时间戳复活已删条目（应被拒绝）
            val sharedUuidUpper = "550E8400-E29B-41D4-A716-446655440000"
            assertTrue(
                server.publishLocalEnvelope(
                    keys.roomID,
                    keys.authToken,
                    JSONObject()
                        .put("id", sharedUuidUpper)
                        .put("op", "upsert")
                        .put("encrypted", false)
                        .put("payload", "v1")
                        .put("createdAt", 1000L)
                )
            )
            assertTrue(
                server.publishLocalEnvelope(
                    keys.roomID,
                    keys.authToken,
                    JSONObject()
                        .put("id", "server-only-item")
                        .put("op", "upsert")
                        .put("encrypted", false)
                        .put("payload", "server-fresh")
                        .put("createdAt", 2000L)
                )
            )
            assertTrue(
                server.publishLocalEnvelope(
                    keys.roomID,
                    keys.authToken,
                    JSONObject()
                        .put("id", "deleted-item")
                        .put("op", "delete")
                        .put("encrypted", false)
                        .put("payload", "")
                        .put("createdAt", 2500L)
                )
            )
            // 尝试以较旧时间戳和更高时间戳复活 deleted-item：粘性删除墓碑必须一律拦截
            assertTrue(
                server.publishLocalEnvelope(
                    keys.roomID,
                    keys.authToken,
                    JSONObject()
                        .put("id", "deleted-item")
                        .put("op", "upsert")
                        .put("encrypted", false)
                        .put("payload", "zombie-old")
                        .put("createdAt", 2400L)
                )
            )
            assertTrue(
                server.publishLocalEnvelope(
                    keys.roomID,
                    keys.authToken,
                    JSONObject()
                        .put("id", "deleted-item")
                        .put("op", "upsert")
                        .put("encrypted", false)
                        .put("payload", "zombie-newer")
                        .put("createdAt", 9999L)
                )
            )

            // 2) 通过真实 WebSocket 发送 manifest（包含小写 UUID 验证大小写无关匹配 + 客户端独有条目）
            val helloLatch = CountDownLatch(1)
            val reconcileLatch = CountDownLatch(1)
            val reconcileMsgRef = AtomicReference<JSONObject>()
            val wsUrl = "ws://127.0.0.1:$port/ws?room=${keys.roomID}&token=${keys.authToken}&since=999&deviceId=peer-b&platform=android"
            val ws = client.newWebSocket(
                Request.Builder().url(wsUrl).build(),
                object : WebSocketListener() {
                    override fun onMessage(webSocket: WebSocket, text: String) {
                        val obj = JSONObject(text)
                        when (obj.optString("type")) {
                            "hello" -> helloLatch.countDown()
                            "reconcile" -> {
                                reconcileMsgRef.set(obj)
                                reconcileLatch.countDown()
                            }
                        }
                    }
                }
            )
            assertTrue(helloLatch.await(5, TimeUnit.SECONDS))

            val manifestMsg = JSONObject()
                .put("type", "manifest")
                .put(
                    "manifest",
                    org.json.JSONArray()
                        .put(
                            JSONObject()
                                .put("id", sharedUuidUpper.lowercase())
                                .put("updatedAt", 1000L)
                                .put("op", "upsert")
                        )
                        .put(
                            JSONObject()
                                .put("id", "deleted-item")
                                .put("updatedAt", 9999L)
                                .put("op", "upsert")
                        )
                        .put(
                            JSONObject()
                                .put("id", "client-orphan-delete")
                                .put("updatedAt", 3500L)
                                .put("op", "delete")
                        )
                        .put(
                            JSONObject()
                                .put("id", "client-only-item")
                                .put("updatedAt", 3000L)
                                .put("op", "upsert")
                        )
                )
            assertTrue(ws.send(manifestMsg.toString()))
            assertTrue("应收到 reconcile 响应", reconcileLatch.await(5, TimeUnit.SECONDS))

            val resp = reconcileMsgRef.get()!!
            val items = resp.getJSONArray("items")
            val returnedById = HashMap<String, JSONObject>()
            for (i in 0 until items.length()) {
                val it = items.getJSONObject(i)
                returnedById[it.getString("id")] = it
            }
            // sharedUuidUpper 大小写无关匹配且时间戳一致，不应重复下发
            assertTrue("已同步条目不应重复下发", !returnedById.containsKey(sharedUuidUpper))
            assertTrue("应补发客户端缺失的 server-only-item", returnedById.containsKey("server-only-item"))
            assertEquals("delete", returnedById["deleted-item"]?.optString("op"))

            val missingIds = resp.getJSONArray("missingIds")
            assertEquals(1, missingIds.length())
            assertEquals("client-only-item", missingIds.getString(0))

            ws.close(1000, "done")
        } finally {
            server.stop()
            client.dispatcher.executorService.shutdownNow()
            client.connectionPool.evictAll()
            tmpDir.deleteRecursively()
        }
    }

    @Test
    fun roomSwitchClosesOldRoomAndSyncRepositoryCaseInsensitiveUuid() {
        val tmpDir = Files.createTempDirectory("anshot-lan-room-switch-test").toFile()
        val server = LocalLanRelayServer(
            blobRootDir = tmpDir,
            webAssetReader = { null },
            nsdContext = null,
            deviceNameProvider = { "TestPhone" },
            deviceIdProvider = { "android-host-switch" }
        )
        val keysA = AnShotCrypto.deriveKeys("room-switch-pass-alpha-2026")
        val keysB = AnShotCrypto.deriveKeys("room-switch-pass-beta-2026")
        val port = server.start(preferredPort = 0, roomId = keysA.roomID, authToken = keysA.authToken)
        assertTrue(port > 0)

        val client = OkHttpClient.Builder()
            .connectTimeout(3, TimeUnit.SECONDS)
            .readTimeout(5, TimeUnit.SECONDS)
            .build()
        val baseUrl = "http://127.0.0.1:$port"

        try {
            val helloA = CountDownLatch(1)
            val closedA = CountDownLatch(1)
            val wsA = client.newWebSocket(
                Request.Builder().url("ws://127.0.0.1:$port/ws?room=${keysA.roomID}&token=${keysA.authToken}&deviceId=old-peer&platform=android").build(),
                object : WebSocketListener() {
                    override fun onMessage(webSocket: WebSocket, text: String) {
                        if (JSONObject(text).optString("type") == "hello") helloA.countDown()
                    }
                    override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                        closedA.countDown()
                    }
                    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                        closedA.countDown()
                    }
                    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                        closedA.countDown()
                    }
                }
            )
            assertTrue("旧房间客户端应完成握手", helloA.await(5, TimeUnit.SECONDS))

            client.newCall(Request.Builder().url("$baseUrl/healthz?room=${keysA.roomID}").build()).execute().use { resp ->
                assertEquals(200, resp.code)
                assertTrue(JSONObject(resp.body!!.string()).getBoolean("roomActive"))
            }

            // 切换到新房间 B：必须强制关闭旧房间 A 的客户端并令旧房间 roomActive 变为 false
            val samePort = server.start(preferredPort = port, roomId = keysB.roomID, authToken = keysB.authToken)
            assertEquals(port, samePort)
            assertTrue("切换房间后旧房间 WS 客户端应被强制关闭", closedA.await(5, TimeUnit.SECONDS))

            client.newCall(Request.Builder().url("$baseUrl/healthz?room=${keysA.roomID}").build()).execute().use { resp ->
                assertEquals(200, resp.code)
                assertFalse("旧房间不得继续上报 roomActive=true", JSONObject(resp.body!!.string()).getBoolean("roomActive"))
            }
            client.newCall(Request.Builder().url("$baseUrl/healthz?room=${keysB.roomID}").build()).execute().use { resp ->
                assertEquals(200, resp.code)
                assertTrue("新房间应立即上报 roomActive=true", JSONObject(resp.body!!.string()).getBoolean("roomActive"))
            }
            wsA.cancel()

            // 验证 SyncRepository 大小写无关 UUID 查询与删除（防止 Mac 大写 UUID 与 Android 小写 UUID 错位）
            SyncRepository.clear()
            val upperUuid = "550E8400-E29B-41D4-A716-446655440099"
            SyncRepository.upsert(
                SyncedItem(
                    id = upperUuid,
                    seq = 1L,
                    kind = "text",
                    title = "UUID Test",
                    textContent = "Case-insensitive UUID check",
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
            assertNotNull("小写 UUID 应能命中大写存储条目", SyncRepository.findById(upperUuid.lowercase()))
            SyncRepository.remove(upperUuid.lowercase())
            assertNull("小写 UUID 删除后原大写条目应被移除", SyncRepository.findById(upperUuid))
        } finally {
            SyncRepository.clear()
            server.stop()
            client.dispatcher.executorService.shutdownNow()
            client.connectionPool.evictAll()
            tmpDir.deleteRecursively()
        }
    }
}
