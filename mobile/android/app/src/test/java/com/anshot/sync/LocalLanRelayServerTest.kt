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
            }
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
            // 1. /healthz + /pair + /api/v1/shortcuts/profile
            client.newCall(Request.Builder().url("$baseUrl/healthz?room=${keys.roomID}").build()).execute().use { resp ->
                assertEquals(200, resp.code)
                val obj = JSONObject(resp.body!!.string())
                assertTrue(obj.getBoolean("ok"))
                assertTrue(obj.getBoolean("roomActive"))
            }
            client.newCall(Request.Builder().url("$baseUrl/pair").build()).execute().use { resp ->
                assertEquals(200, resp.code)
                assertTrue(resp.body!!.string().contains("anShot"))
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
}
