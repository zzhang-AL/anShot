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
    fun resolveShareBundlesPrioritizesStandaloneWithoutMac() {
        // 场景 A：原为 Mac 局域网 + 自部署兜底，未开启本机主机 → 首位默认优先纯自部署（无需 Mac）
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
        assertTrue(dualBundles[1].smartUrl.startsWith("http://192.168.31.10:8787/pair#s="))

        // 场景 B：开启本机局域网主机 + 保留跨网兜底 → 首位以手机本机局域网地址为主、外网为兜底
        val hostBundles = AnShotCrypto.resolveSharePairingBundles(
            passphrase = "abcd-efgh-2345-6789-mnpq",
            serverUrl = "http://192.168.31.10:8787",
            accessKey = "",
            fallbackServerUrl = "https://sync.example.com",
            fallbackAccessKey = "ak-99",
            localHostEnabled = true,
            localHostLanUrl = "http://192.168.31.66:8787"
        )
        assertTrue(hostBundles.isNotEmpty())
        assertFalse(hostBundles[0].requiresMacLan)
        assertEquals("http://192.168.31.66:8787", hostBundles[0].primaryUrl)
        assertEquals("https://sync.example.com", hostBundles[0].fallbackUrl)

        // 场景 C：仅连 Mac 局域网且无兜底、未开本机主机 → 明确标记 requiresMacLan=true 提醒用户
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
    }
}
