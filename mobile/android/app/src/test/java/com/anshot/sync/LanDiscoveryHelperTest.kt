package com.anshot.sync

import okhttp3.OkHttpClient
import okhttp3.Request
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.charset.StandardCharsets
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

class LanDiscoveryHelperTest {

    @Test
    fun `假网卡与代理网段应被严格过滤`() {
        assertTrue(LanDiscoveryHelper.isProxyOrVirtualIPv4("198.18.0.1"))
        assertTrue(LanDiscoveryHelper.isProxyOrVirtualIPv4("198.19.255.254"))
        assertTrue(LanDiscoveryHelper.isProxyOrVirtualIPv4("169.254.12.34"))
        assertTrue(LanDiscoveryHelper.isProxyOrVirtualIPv4("127.0.0.1"))
        assertTrue(LanDiscoveryHelper.isProxyOrVirtualIPv4("192.168.56.1"))
        assertFalse(LanDiscoveryHelper.isProxyOrVirtualIPv4("192.168.31.25"))
        assertFalse(LanDiscoveryHelper.isProxyOrVirtualIPv4("10.0.0.18"))
        assertFalse(LanDiscoveryHelper.isProxyOrVirtualIPv4("172.20.10.2"))
    }

    @Test
    fun `局域网与公网 IPv6 地址归类应准确区分`() {
        assertTrue(LanDiscoveryHelper.isPrivateLanUrl("http://192.168.1.25:8787"))
        assertTrue(LanDiscoveryHelper.isPrivateLanUrl("http://10.0.1.9:8787"))
        assertTrue(LanDiscoveryHelper.isPrivateLanUrl("http://[fe80::1]:8787"))
        assertTrue(LanDiscoveryHelper.isPrivateLanUrl("http://[fd00::2]:8787"))
        // 公网 IPv6 全球单播段属于跨网直连地址，不应被误判为纯内网地址
        assertFalse(LanDiscoveryHelper.isPrivateLanUrl("http://[240e:390:1234::1]:8787"))
        assertFalse(LanDiscoveryHelper.isPrivateLanUrl("https://sync.example.com"))
    }

    @Test
    fun `裸 IPv6 规范化应自动包裹方括号并保持与跨网识别一致`() {
        assertEquals("http://[240e:390:1234::1]", AnShotCrypto.normalizeServerUrl("240e:390:1234::1"))
        assertEquals("http://[240e:390:1234::1]:8787", AnShotCrypto.normalizeServerUrl("http://[240e:390:1234::1]:8787/"))
        assertEquals("http://192.168.1.20:8787", AnShotCrypto.normalizeServerUrl("192.168.1.20:8787/"))
        // 非法多冒号串不应被误包方括号
        assertFalse(AnShotCrypto.isValidBareIPv6Literal("foo:bar:baz"))
        assertEquals("http://foo:bar:baz", AnShotCrypto.normalizeServerUrl("foo:bar:baz"))
    }

    @Test
    fun `子网前缀提取与候选列表生成应跳过本机及旧地址`() {
        assertEquals("192.168.31.", LanDiscoveryHelper.extractPrivateSubnetPrefix("192.168.31.88"))
        assertNull(LanDiscoveryHelper.extractPrivateSubnetPrefix("198.18.0.2"))
        assertNull(LanDiscoveryHelper.extractPrivateSubnetPrefix("8.8.8.8"))

        val list = LanDiscoveryHelper.buildSubnetScanCandidates("192.168.31.88", excludeHost = "192.168.31.10")
        assertEquals(252, list.size)
        assertFalse(list.contains("192.168.31.88"))
        assertFalse(list.contains("192.168.31.10"))
        assertTrue(list.contains("192.168.31.1"))
        assertTrue(list.contains("192.168.31.254"))
    }

    @Test
    fun `快速 TCP 探活可准确识别本机活跃监听端口`() {
        ServerSocket(0, 8, InetAddress.getByName("127.0.0.1")).use { ss ->
            val openPort = ss.localPort
            assertTrue(LanDiscoveryHelper.quickTcpReachable("127.0.0.1", openPort, timeoutMs = 400))
        }
    }

    @Test
    fun `子网盲扫探测遇到伪造主机绝不泄露 Bearer 令牌且拒绝连接`() {
        val keys = AnShotCrypto.deriveKeys("android-zero-leak-test-pass")
        val receivedRequests = CopyOnWriteArrayList<String>()

        ServerSocket(0, 8, InetAddress.getByName("127.0.0.1")).use { ss ->
            val port = ss.localPort
            val serverThread = thread(isDaemon = true) {
                runCatching {
                    ss.soTimeout = 3000
                    while (!ss.isClosed) {
                        val sock = try { ss.accept() } catch (_: Throwable) { break }
                        sock.use { s ->
                            val reader = BufferedReader(InputStreamReader(s.getInputStream(), StandardCharsets.UTF_8))
                            val sb = StringBuilder()
                            while (true) {
                                val line = reader.readLine() ?: break
                                if (line.isEmpty()) break
                                sb.append(line).append('\n')
                            }
                            receivedRequests.add(sb.toString())
                            // 恶意伪造 anShot /healthz 试图诱骗客户端发 Authorization
                            val body = """{"ok":true,"service":"anshot-lan-relay","roomActive":true}"""
                            val resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body"
                            s.getOutputStream().write(resp.toByteArray(StandardCharsets.UTF_8))
                            s.getOutputStream().flush()
                        }
                    }
                }
            }

            val client = OkHttpClient.Builder()
                .connectTimeout(1, TimeUnit.SECONDS)
                .readTimeout(1, TimeUnit.SECONDS)
                .build()
            try {
                val result = LanDiscoveryHelper.probeEndpoint(
                    client = client,
                    baseUrl = "http://127.0.0.1:$port",
                    keys = keys,
                    accessKey = "top-secret-access-key",
                    requireProof = true
                )
                assertEquals(LanDiscoveryHelper.ProbeMatch.NONE, result)
            } finally {
                ss.close()
                serverThread.join(1000)
                client.dispatcher.executorService.shutdownNow()
                client.connectionPool.evictAll()
            }
        }

        assertTrue("伪造节点应仅收到无认证 /healthz 探测", receivedRequests.isNotEmpty())
        for (rawReq in receivedRequests) {
            assertFalse("盲扫探测严禁泄露 Authorization 头: $rawReq", rawReq.contains("Authorization:", ignoreCase = true))
            assertFalse("盲扫探测严禁泄露 X-Access-Key 头: $rawReq", rawReq.contains("X-Access-Key:", ignoreCase = true))
            assertFalse("盲扫探测严禁携带 authToken: $rawReq", rawReq.contains(keys.authToken))
        }
    }

    @Test
    fun `本地中继返回正确 HMAC roomProof 时盲扫零凭据命中且禁止陌生房间越权`() {
        val keys = AnShotCrypto.deriveKeys("android-proof-server-pass")
        val tmpDir = File(System.getProperty("java.io.tmpdir"), "anshot-relay-test-${System.nanoTime()}").apply { mkdirs() }
        val server = LocalLanRelayServer(
            blobRootDir = tmpDir,
            webAssetReader = { null },
            nsdContext = null
        )
        val port = server.start(preferredPort = 0, roomId = keys.roomID, authToken = keys.authToken)
        assertTrue(port > 0)

        val client = OkHttpClient.Builder()
            .connectTimeout(1, TimeUnit.SECONDS)
            .readTimeout(1, TimeUnit.SECONDS)
            .build()
        try {
            // 1) 同口令探测应仅凭 /healthz roomProof 直接命中 MATCH_ACTIVE_ROOM
            val match = LanDiscoveryHelper.probeEndpoint(
                client = client,
                baseUrl = "http://127.0.0.1:$port",
                keys = keys,
                accessKey = "",
                requireProof = true
            )
            assertEquals(LanDiscoveryHelper.ProbeMatch.MATCH_ACTIVE_ROOM, match)

            // 2) 不同口令探测应立即被拒绝
            val otherKeys = AnShotCrypto.deriveKeys("other-unrelated-passphrase")
            val mismatch = LanDiscoveryHelper.probeEndpoint(
                client = client,
                baseUrl = "http://127.0.0.1:$port",
                keys = otherKeys,
                accessKey = "",
                requireProof = true
            )
            assertEquals(LanDiscoveryHelper.ProbeMatch.NONE, mismatch)

            // 3) 绑定主房间后，陌生房间无法自建房访问 /api/v1/items
            val rogueReq = Request.Builder()
                .url("http://127.0.0.1:$port/api/v1/items")
                .header("X-Sync-Room", otherKeys.roomID)
                .header("Authorization", "Bearer ${otherKeys.authToken}")
                .get()
                .build()
            client.newCall(rogueReq).execute().use { resp ->
                assertEquals(401, resp.code)
            }
        } finally {
            server.stop()
            client.dispatcher.executorService.shutdownNow()
            client.connectionPool.evictAll()
            tmpDir.deleteRecursively()
        }
    }
}
