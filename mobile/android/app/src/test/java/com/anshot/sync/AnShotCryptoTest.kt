package com.anshot.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.json.JSONObject
import java.nio.charset.StandardCharsets
import java.util.Base64

/**
 * 跨端端到端加密向量测试：断言 Android JVM 输出与 macOS CryptoKit / OpenSSL / JS 逐字节一致。
 */
class AnShotCryptoTest {

    @Test
    fun crossPlatformVectorExactMatch() {
        val passphrase = "anShot-demo-口令-2026!"
        val keys = AnShotCrypto.deriveKeys(passphrase)

        assertEquals("d8da41e948ad8d8bcde6fc08907c4620", keys.roomID)
        assertEquals("4165a009eae37d727f3ca59af5382cbb6c7500f56a7a93aa46f334facaef0f7d", keys.authToken)

        val expectedPlain = "你好 anShot 跨端加密同步测试 🚀 1234567890 abcdefghijklmnopqrstuvwxyz"
        val crossPlatformCipherB64 =
            "AQIDBAUGBwgJCgsMfw/eCrmlqmfosPIX4Gk0eYYT8MJhHHLmnQODsZzOGTVS4jj2B3sOcQtgq1SJjClCJCx2Hh0HG81eFDRI+DeNn1vbem/rrnbAO7SE39MLHzDPe3CUq5CvaTmKwQdwD9oNig=="

        val decrypted = AnShotCrypto.decryptStringBase64(crossPlatformCipherB64, keys.aesKeyBytes)
        assertEquals(expectedPlain, decrypted)

        val fixedNonce = byteArrayOf(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12)
        val encrypted = AnShotCrypto.encrypt(
            expectedPlain.toByteArray(StandardCharsets.UTF_8),
            keys.aesKeyBytes,
            fixedNonce
        )
        assertEquals(crossPlatformCipherB64, Base64.getEncoder().encodeToString(encrypted))

        // 篡改密文必须抛异常
        val tampered = encrypted.copyOf()
        tampered[15] = (tampered[15].toInt() xor 0xFF).toByte()
        try {
            AnShotCrypto.decrypt(tampered, keys.aesKeyBytes)
            fail("篡改密文应拒绝解密")
        } catch (_: Throwable) {
            // expected
        }
    }

    @Test
    fun parseNativeSchemeAndLegacyPairingUri() {
        val json = """{"k":"my-key","p":"abcd-efgh-2345","u":"http://192.168.1.25:8788"}"""
        val s = Base64.getUrlEncoder().withoutPadding().encodeToString(json.toByteArray(StandardCharsets.UTF_8))

        val nativeCfg = AnShotCrypto.parsePairingString("anshot-sync://pair?s=$s")
        assertNotNull(nativeCfg)
        assertEquals("http://192.168.1.25:8788", nativeCfg!!.serverUrl)
        assertEquals("abcd-efgh-2345", nativeCfg.passphrase)
        assertEquals("my-key", nativeCfg.accessKey)

        val legacyCfg = AnShotCrypto.parsePairingString("http://192.168.1.25:8788/m/#s=$s")
        assertNotNull(legacyCfg)
        assertEquals("http://192.168.1.25:8788", legacyCfg!!.serverUrl)
        assertEquals("", legacyCfg.fallbackUrl)
        assertEquals("", legacyCfg.fallbackAccessKey)
    }

    @Test
    fun parseDualChannelFallbackPairingUri() {
        val selfHostedJson = """{"f":"https://sync.example.com/","fk":"fb-secret","p":"abcd-efgh-2345","u":"http://192.168.31.20:8787"}"""
        val s1 = Base64.getUrlEncoder().withoutPadding().encodeToString(selfHostedJson.toByteArray(StandardCharsets.UTF_8))
        val cfg1 = AnShotCrypto.parsePairingString("anshot-sync://pair?s=$s1")
        assertNotNull(cfg1)
        assertEquals("http://192.168.31.20:8787", cfg1!!.serverUrl)
        assertEquals("https://sync.example.com", cfg1.fallbackUrl)
        assertEquals("fb-secret", cfg1.fallbackAccessKey)
        assertEquals("", cfg1.accessKey)

        val tailscaleJson = """{"f":"http://100.88.12.34:8787","p":"abcd-efgh-2345","u":"http://192.168.31.20:8787"}"""
        val s2 = Base64.getUrlEncoder().withoutPadding().encodeToString(tailscaleJson.toByteArray(StandardCharsets.UTF_8))
        val cfg2 = AnShotCrypto.parsePairingString("http://192.168.31.20:8787/pair#s=$s2")
        assertNotNull(cfg2)
        assertEquals("http://192.168.31.20:8787", cfg2!!.serverUrl)
        assertEquals("http://100.88.12.34:8787", cfg2.fallbackUrl)
        assertEquals("", cfg2.fallbackAccessKey)
    }

    @Test
    fun generatePassphraseAndRoundTripPairingUrls() {
        val p1 = AnShotCrypto.generateStrongPassphrase()
        val p2 = AnShotCrypto.generateStrongPassphrase()
        val pattern = Regex("""^[a-hj-km-np-z2-9]{4}(-[a-hj-km-np-z2-9]{4}){4}$""")
        assertTrue("口令格式应为 5 组 4 位易读字符: $p1", pattern.matches(p1))
        assertTrue("口令格式应为 5 组 4 位易读字符: $p2", pattern.matches(p2))
        assertNotEquals(p1, p2)

        val smart = AnShotCrypto.smartPairingUrl(
            serverUrl = "https://sync.example.com/",
            passphrase = p1,
            accessKey = "sec-1",
            fallbackUrl = "http://100.88.1.2:8787/",
            fallbackAccessKey = "fb-2"
        )
        assertNotNull(smart)
        assertTrue(smart!!.startsWith("https://sync.example.com/pair#s="))

        val parsedSmart = AnShotCrypto.parsePairingString(smart)
        assertNotNull(parsedSmart)
        assertEquals("https://sync.example.com", parsedSmart!!.serverUrl)
        assertEquals(p1, parsedSmart.passphrase)
        assertEquals("sec-1", parsedSmart.accessKey)
        assertEquals("http://100.88.1.2:8787", parsedSmart.fallbackUrl)
        assertEquals("fb-2", parsedSmart.fallbackAccessKey)

        val appUrl = AnShotCrypto.appPairingUrl("http://192.168.1.88:8787", p1)
        assertNotNull(appUrl)
        assertTrue(appUrl!!.startsWith("anshot-sync://pair?s="))
        val parsedApp = AnShotCrypto.parsePairingString(appUrl)
        assertNotNull(parsedApp)
        assertEquals("http://192.168.1.88:8787", parsedApp!!.serverUrl)
        assertEquals(p1, parsedApp.passphrase)

        val scJson = AnShotCrypto.buildShortcutConfigJson("https://sync.example.com/", p1, "sec-1")
        assertNotNull(scJson)
        val scObj = JSONObject(scJson!!)
        val keys = AnShotCrypto.deriveKeys(p1)
        assertEquals("https://sync.example.com", scObj.getString("url"))
        assertEquals(keys.roomID, scObj.getString("room"))
        assertEquals(keys.authToken, scObj.getString("token"))
        assertEquals("sec-1", scObj.getString("key"))
    }

    @Test
    fun resolveShareBundlesPrioritizesServerCenterAndDecentralizedLan() {
        // 场景 A：存在公网自部署服务器（无论在主地址还是兜底地址）→ 首位必须是服务器中心，二维码宿主为公网域名（5G/外网可直扫）
        val dualBundles = AnShotCrypto.resolveSharePairingBundles(
            passphrase = "abcd-efgh-2345-6789-mnpq",
            serverUrl = "http://192.168.31.10:8787",
            accessKey = "",
            fallbackServerUrl = "https://sync.example.com",
            fallbackAccessKey = "ak-99",
            localHostEnabled = false,
            localHostLanUrl = ""
        )
        assertEquals(2, dualBundles.size)
        assertFalse(dualBundles[0].requiresMacLan)
        assertTrue(dualBundles[0].smartUrl.startsWith("https://sync.example.com/pair#s="))
        assertEquals("https://sync.example.com", dualBundles[0].primaryUrl)
        assertEquals("http://192.168.31.10:8787", dualBundles[0].fallbackUrl)
        assertTrue(dualBundles[1].smartUrl.startsWith("http://192.168.31.10:8787/pair#s="))

        // 场景 B：有公网服务器且即使本地也有局域网地址 → 仍以服务器为中心排首位，局域网纯直连放次位可选
        val serverPlusLocal = AnShotCrypto.resolveSharePairingBundles(
            passphrase = "abcd-efgh-2345-6789-mnpq",
            serverUrl = "https://sync.example.com",
            accessKey = "ak-99",
            fallbackServerUrl = "",
            fallbackAccessKey = "",
            localHostEnabled = true,
            localHostLanUrl = "http://192.168.31.66:8787"
        )
        assertEquals(2, serverPlusLocal.size)
        assertFalse(serverPlusLocal[0].requiresMacLan)
        assertEquals("https://sync.example.com", serverPlusLocal[0].primaryUrl)
        assertTrue(serverPlusLocal[0].smartUrl.startsWith("https://sync.example.com/pair#s="))
        assertEquals("http://192.168.31.66:8787", serverPlusLocal[1].primaryUrl)

        // 场景 C：纯局域网无公网服务器 → 去中心化对等模式，优先分享本机局域网对等节点（无需依赖 Mac 常开）
        val decentralizedLan = AnShotCrypto.resolveSharePairingBundles(
            passphrase = "abcd-efgh-2345-6789-mnpq",
            serverUrl = "http://192.168.31.10:8787",
            accessKey = "",
            fallbackServerUrl = "",
            fallbackAccessKey = "",
            localHostEnabled = false,
            localHostLanUrl = "http://192.168.31.66:8787"
        )
        assertEquals(2, decentralizedLan.size)
        assertFalse(decentralizedLan[0].requiresMacLan)
        assertEquals("http://192.168.31.66:8787", decentralizedLan[0].primaryUrl)
        assertTrue(decentralizedLan[0].smartUrl.startsWith("http://192.168.31.66:8787/pair#s="))
        assertEquals("http://192.168.31.10:8787", decentralizedLan[1].primaryUrl)

        // 场景 D：无本机局域网地址且仅连远端局域网节点 → 明确标记 requiresMacLan=true 提醒用户
        val macOnlyBundles = AnShotCrypto.resolveSharePairingBundles(
            passphrase = "abcd-efgh-2345-6789-mnpq",
            serverUrl = "http://192.168.31.10:8787",
            accessKey = "",
            fallbackServerUrl = "",
            fallbackAccessKey = "",
            localHostEnabled = false,
            localHostLanUrl = ""
        )
        assertEquals(1, macOnlyBundles.size)
        assertTrue(macOnlyBundles[0].requiresMacLan)

        // 场景 E：smartPairingUrl 即使主参数为局域网、兜底为公网域名，也必须自动选用公网域名作为 /pair 宿主
        val publicHosted = AnShotCrypto.smartPairingUrl(
            serverUrl = "http://192.168.31.10:8787",
            passphrase = "abcd-efgh-2345-6789-mnpq",
            fallbackUrl = "https://sync.example.com",
            fallbackAccessKey = "ak-99"
        )
        assertNotNull(publicHosted)
        assertTrue(publicHosted!!.startsWith("https://sync.example.com/pair#s="))
    }
}
