package com.anshot.sync

import org.json.JSONObject
import java.net.Inet6Address
import java.net.InetAddress
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * 跨端端到端加密与配对码解析（HKDF-SHA256 + AES-256-GCM）。
 *
 * 与 macOS CryptoKit（ShelfSyncCrypto.swift）及服务端 PWA（crypto.js）100% 字节级互通：
 * - Salt = UTF-8("anShot-sync-v1-salt")
 * - roomID = hex(HKDF(passphrase, salt, "room", 16))
 * - authToken = hex(HKDF(passphrase, salt, "auth", 32))
 * - aesKey = HKDF(passphrase, salt, "e2ee-aes256gcm", 32)
 * - 密文格式 = nonce(12) || ciphertext || tag(16)
 */
object AnShotCrypto {

    private val SALT = "anShot-sync-v1-salt".toByteArray(StandardCharsets.UTF_8)
    private val PASSPHRASE_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789".toCharArray()
    private val secureRandom = SecureRandom()

    data class DerivedKeys(
        val roomID: String,
        val authToken: String,
        val aesKeyBytes: ByteArray
    )

    data class PairingConfig(
        val serverUrl: String,
        val passphrase: String,
        val accessKey: String,
        val fallbackUrl: String = "",
        val fallbackAccessKey: String = ""
    )

    /** 移动端向外分享配对二维码时的目标模式描述。 */
    data class SharePairingBundle(
        val title: String,
        val subtitle: String,
        val smartUrl: String,
        val appPairingUrl: String,
        val primaryUrl: String,
        val fallbackUrl: String,
        val shortcutConfigJson: String,
        val requiresMacLan: Boolean
    )

    /**
     * 生成与 macOS `ShelfSyncCrypto.generateStrongPassphrase()` 完全同源的高强度易读口令（5 组 4 字符，100+ bit 熵）。
     */
    fun generateStrongPassphrase(): String {
        val sb = StringBuilder(24)
        for (g in 0 until 5) {
            if (g > 0) sb.append('-')
            for (c in 0 until 4) {
                sb.append(PASSPHRASE_ALPHABET[secureRandom.nextInt(PASSPHRASE_ALPHABET.size)])
            }
        }
        return sb.toString()
    }

    /**
     * 将同步配置编码为与 macOS / Web `pair.html` 100% 互通的 Base64URL JSON 参数。
     */
    fun encodePairingPayload(
        serverUrl: String,
        passphrase: String,
        accessKey: String = "",
        fallbackUrl: String = "",
        fallbackAccessKey: String = ""
    ): String? {
        val normPrimary = normalizeServerUrl(serverUrl)
        val trimmedPass = passphrase.trim()
        if (normPrimary.isEmpty() || trimmedPass.isEmpty()) return null
        val obj = JSONObject()
        obj.put("u", normPrimary)
        obj.put("p", trimmedPass)
        val trimmedKey = accessKey.trim()
        if (trimmedKey.isNotEmpty()) {
            obj.put("k", trimmedKey)
        }
        val normFallback = normalizeServerUrl(fallbackUrl)
        if (normFallback.isNotEmpty() && normFallback != normPrimary) {
            obj.put("f", normFallback)
            val trimmedFbKey = fallbackAccessKey.trim()
            if (trimmedFbKey.isNotEmpty()) {
                obj.put("fk", trimmedFbKey)
            }
        }
        val bytes = obj.toString().toByteArray(StandardCharsets.UTF_8)
        return Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    }

    /** 构造原生客户端直达配对码：`anshot-sync://pair?s=<base64url>`。 */
    fun appPairingUrl(
        serverUrl: String,
        passphrase: String,
        accessKey: String = "",
        fallbackUrl: String = "",
        fallbackAccessKey: String = ""
    ): String? {
        val s = encodePairingPayload(serverUrl, passphrase, accessKey, fallbackUrl, fallbackAccessKey) ?: return null
        return "anshot-sync://pair?s=$s"
    }

    /** 构造通用智能扫码引导链接：`<serverUrl>/pair#s=<base64url>`（Android/iPhone 系统相机扫码均可用）。 */
    fun smartPairingUrl(
        serverUrl: String,
        passphrase: String,
        accessKey: String = "",
        fallbackUrl: String = "",
        fallbackAccessKey: String = ""
    ): String? {
        val normPrimary = normalizeServerUrl(serverUrl)
        val s = encodePairingPayload(normPrimary, passphrase, accessKey, fallbackUrl, fallbackAccessKey) ?: return null
        return "$normPrimary/pair#s=$s"
    }

    /** 构造 iOS 快捷指令可直接粘贴的配置 JSON（与 `pair.html` 一致）。 */
    fun buildShortcutConfigJson(
        serverUrl: String,
        passphrase: String,
        accessKey: String = ""
    ): String? {
        val normUrl = normalizeServerUrl(serverUrl)
        val trimmedPass = passphrase.trim()
        if (normUrl.isEmpty() || trimmedPass.isEmpty()) return null
        val keys = deriveKeys(trimmedPass)
        return JSONObject()
            .put("url", normUrl)
            .put("room", keys.roomID)
            .put("token", keys.authToken)
            .put("key", accessKey.trim())
            .toString()
    }

    /**
     * 按当前运行模式生成可供另一台手机 / iPhone / Mac 扫码的分享方案列表：
     * - 开启「本机局域网主机」时优先输出本机 Wi-Fi / 热点局域网地址（可附带自部署兜底）；
     * - 未开本机主机但同时存在私网主地址 + 跨网兜底地址时，默认将「跨网自部署（无需 Mac）」排在首位。
     */
    fun resolveSharePairingBundles(
        passphrase: String,
        serverUrl: String,
        accessKey: String,
        fallbackServerUrl: String,
        fallbackAccessKey: String,
        localHostEnabled: Boolean,
        localHostLanUrl: String
    ): List<SharePairingBundle> {
        val trimmedPass = passphrase.trim()
        if (trimmedPass.isEmpty()) return emptyList()
        val normPrimary = normalizeServerUrl(serverUrl)
        val normFallback = normalizeServerUrl(fallbackServerUrl)
        val normLocalHost = normalizeServerUrl(localHostLanUrl)

        val bundles = ArrayList<SharePairingBundle>(2)

        if (localHostEnabled && normLocalHost.isNotEmpty()) {
            // 若用户原本还配置了外部自部署地址，则自动作为跨网兜底一并打包
            val externalFallback = when {
                normFallback.isNotEmpty() && normFallback != normLocalHost && !isLoopbackUrl(normFallback) -> normFallback
                normPrimary.isNotEmpty() && normPrimary != normLocalHost && !isPrivateLanOrLoopback(normPrimary) -> normPrimary
                else -> ""
            }
            val externalFallbackKey = when (externalFallback) {
                normFallback -> fallbackAccessKey
                normPrimary -> accessKey
                else -> ""
            }
            val smart = smartPairingUrl(normLocalHost, trimmedPass, "", externalFallback, externalFallbackKey)
            val app = appPairingUrl(normLocalHost, trimmedPass, "", externalFallback, externalFallbackKey)
            val scTarget = if (externalFallback.isNotEmpty()) externalFallback else normLocalHost
            val scKey = if (externalFallback.isNotEmpty()) externalFallbackKey else ""
            val scJson = buildShortcutConfigJson(scTarget, trimmedPass, scKey).orEmpty()
            if (smart != null && app != null) {
                bundles.add(
                    SharePairingBundle(
                        title = if (externalFallback.isNotEmpty()) "本机局域网主机 + 跨网兜底" else "本机局域网主机（免服务器）",
                        subtitle = "同一 Wi-Fi 或手机热点下，Android / iPhone / Mac 扫码直连本机同步剪贴板",
                        smartUrl = smart,
                        appPairingUrl = app,
                        primaryUrl = normLocalHost,
                        fallbackUrl = externalFallback,
                        shortcutConfigJson = scJson,
                        requiresMacLan = false
                    )
                )
            }
        }

        val hasStandaloneFallback = normFallback.isNotEmpty() && !isPrivateLanOrLoopback(normFallback)
        val primaryIsPrivate = normPrimary.isNotEmpty() && isPrivateLanOrLoopback(normPrimary)

        if (hasStandaloneFallback && primaryIsPrivate && !localHostEnabled) {
            // 默认优先分享纯跨网自部署地址：不使用 Mac 时另一台手机/iPhone 扫码 100% 可打开 /pair 并直连
            val smartStandalone = smartPairingUrl(normFallback, trimmedPass, fallbackAccessKey)
            val appStandalone = appPairingUrl(normFallback, trimmedPass, fallbackAccessKey)
            val scStandalone = buildShortcutConfigJson(normFallback, trimmedPass, fallbackAccessKey).orEmpty()
            if (smartStandalone != null && appStandalone != null) {
                bundles.add(
                    SharePairingBundle(
                        title = "跨网 / 自部署（无需 Mac）",
                        subtitle = "通过自部署或跨网地址直连，Mac 关机时手机与 iPhone 依然随时同步",
                        smartUrl = smartStandalone,
                        appPairingUrl = appStandalone,
                        primaryUrl = normFallback,
                        fallbackUrl = "",
                        shortcutConfigJson = scStandalone,
                        requiresMacLan = false
                    )
                )
            }
        }

        if (normPrimary.isNotEmpty() && !isLoopbackUrl(normPrimary)) {
            val effFallback = if (normFallback.isNotEmpty() && normFallback != normPrimary && !isLoopbackUrl(normFallback)) normFallback else ""
            val effFallbackKey = if (effFallback.isNotEmpty()) fallbackAccessKey else ""
            val smart = smartPairingUrl(normPrimary, trimmedPass, accessKey, effFallback, effFallbackKey)
            val app = appPairingUrl(normPrimary, trimmedPass, accessKey, effFallback, effFallbackKey)
            val scTarget = if (effFallback.isNotEmpty()) effFallback else normPrimary
            val scKey = if (effFallback.isNotEmpty()) effFallbackKey else accessKey
            val scJson = buildShortcutConfigJson(scTarget, trimmedPass, scKey).orEmpty()
            if (smart != null && app != null && bundles.none { it.smartUrl == smart }) {
                val isDual = effFallback.isNotEmpty()
                val title = when {
                    isDual -> "完整双通道（原局域网 + 兜底）"
                    primaryIsPrivate -> "当前局域网同步房间"
                    else -> "自部署服务器同步房间"
                }
                val subtitle = when {
                    isDual -> "同 Wi-Fi 优先局域网，外出自动切兜底通道"
                    primaryIsPrivate -> "当前连接指向局域网主机，需与该主机在同一 Wi-Fi 下扫码"
                    else -> "任意 Wi-Fi / 5G 网络下，Android / iPhone / Mac 扫码即可加入同一剪贴板"
                }
                bundles.add(
                    SharePairingBundle(
                        title = title,
                        subtitle = subtitle,
                        smartUrl = smart,
                        appPairingUrl = app,
                        primaryUrl = normPrimary,
                        fallbackUrl = effFallback,
                        shortcutConfigJson = scJson,
                        requiresMacLan = primaryIsPrivate && !localHostEnabled && effFallback.isEmpty()
                    )
                )
            }
        }

        return bundles
    }

    private fun isLoopbackUrl(url: String): Boolean {
        val rawHost = runCatching { URI(normalizeServerUrl(url)).host?.lowercase() }.getOrNull() ?: return false
        val host = rawHost.removePrefix("[").removeSuffix("]")
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private fun isPrivateLanOrLoopback(url: String): Boolean {
        val rawHost = runCatching { URI(normalizeServerUrl(url)).host?.lowercase() }.getOrNull() ?: return false
        val host = rawHost.removePrefix("[").removeSuffix("]").substringBefore('%')
        if (host == "127.0.0.1" || host == "localhost" || host == "::1" || host.endsWith(".local")) return true
        if (host.startsWith("192.168.") || host.startsWith("10.")) return true
        if (host.startsWith("172.")) {
            val second = host.split('.').getOrNull(1)?.toIntOrNull() ?: return false
            return second in 16..31
        }
        // IPv6 链路本地 fe80::/10 与 ULA fc00::/7 归为内网；2000::/3 全球单播归为公网跨网地址
        if (host.contains(':')) {
            return host.startsWith("fe80:") || host.startsWith("fc") || host.startsWith("fd")
        }
        return false
    }

    fun deriveKeys(passphrase: String): DerivedKeys {
        val ikm = passphrase.toByteArray(StandardCharsets.UTF_8)
        val roomBytes = hkdfSha256(ikm, SALT, "room".toByteArray(StandardCharsets.UTF_8), 16)
        val authBytes = hkdfSha256(ikm, SALT, "auth".toByteArray(StandardCharsets.UTF_8), 32)
        val aesBytes = hkdfSha256(ikm, SALT, "e2ee-aes256gcm".toByteArray(StandardCharsets.UTF_8), 32)
        return DerivedKeys(
            roomID = toHex(roomBytes),
            authToken = toHex(authBytes),
            aesKeyBytes = aesBytes
        )
    }

    fun encrypt(plaintext: ByteArray, aesKeyBytes: ByteArray, nonceOverride: ByteArray? = null): ByteArray {
        val nonce = nonceOverride ?: ByteArray(12).also { secureRandom.nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(aesKeyBytes, "AES"), GCMParameterSpec(128, nonce))
        val ctAndTag = cipher.doFinal(plaintext)
        return ByteArray(12 + ctAndTag.size).apply {
            System.arraycopy(nonce, 0, this, 0, 12)
            System.arraycopy(ctAndTag, 0, this, 12, ctAndTag.size)
        }
    }

    fun decrypt(combined: ByteArray, aesKeyBytes: ByteArray): ByteArray {
        require(combined.size >= 28) { "密文长度无效" }
        val nonce = combined.copyOfRange(0, 12)
        val ctAndTag = combined.copyOfRange(12, combined.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(aesKeyBytes, "AES"), GCMParameterSpec(128, nonce))
        return cipher.doFinal(ctAndTag)
    }

    fun encryptStringBase64(plainUtf8: String, aesKeyBytes: ByteArray): String {
        val combined = encrypt(plainUtf8.toByteArray(StandardCharsets.UTF_8), aesKeyBytes)
        return Base64.getEncoder().encodeToString(combined)
    }

    fun decryptStringBase64(base64Combined: String, aesKeyBytes: ByteArray): String {
        val combined = Base64.getDecoder().decode(base64Combined)
        val plain = decrypt(combined, aesKeyBytes)
        return String(plain, StandardCharsets.UTF_8)
    }

    /**
     * 解析来自 macOS 二维码的配对串：
     * - 首选原生协议：`anshot-sync://pair?s=<base64url(JSON)>`
     * - 兼容历史链接：`http(s)://<host>/m/#s=<base64url(JSON)>`
     */
    fun parsePairingString(raw: String): PairingConfig? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        val sParam = extractSParam(trimmed) ?: return null
        return try {
            val jsonBytes = base64UrlDecode(sParam)
            val obj = JSONObject(String(jsonBytes, StandardCharsets.UTF_8))
            val url = normalizeServerUrl(obj.optString("u", ""))
            val pass = obj.optString("p", "").trim()
            val key = obj.optString("k", "").trim()
            val rawFallback = normalizeServerUrl(obj.optString("f", ""))
            val fallbackUrl = if (rawFallback.isNotEmpty() && rawFallback != url) rawFallback else ""
            val fallbackKey = if (fallbackUrl.isNotEmpty()) obj.optString("fk", "").trim() else ""
            if (url.isEmpty() || pass.isEmpty()) return null
            PairingConfig(
                serverUrl = url,
                passphrase = pass,
                accessKey = key,
                fallbackUrl = fallbackUrl,
                fallbackAccessKey = fallbackKey
            )
        } catch (_: Throwable) {
            null
        }
    }

    /**
     * 计算局域网 `/healthz` 无泄露发现挑战证明：`HMAC-SHA256(authToken, "anshot-discover:<roomID>:<nonce>")`。
     */
    fun computeDiscoveryProof(roomID: String, authToken: String, nonce: String): String {
        val msg = "anshot-discover:$roomID:$nonce".toByteArray(StandardCharsets.UTF_8)
        val mac = hmacSha256(authToken.toByteArray(StandardCharsets.UTF_8), msg)
        return toHex(mac)
    }

    /** 常量时间字符串比对，防时序侧信道。 */
    fun constantTimeEquals(a: String, b: String): Boolean {
        val ab = a.toByteArray(StandardCharsets.UTF_8)
        val bb = b.toByteArray(StandardCharsets.UTF_8)
        return MessageDigest.isEqual(ab, bb)
    }

    /** 严格校验不带方括号和端口的裸 IPv6 地址字面量（纯本地语法校验，绝不触发网络 DNS 解析）。 */
    fun isValidBareIPv6Literal(raw: String): Boolean {
        val trimmed = raw.trim()
        if (trimmed.length !in 2..64) return false
        if (trimmed.contains('[') || trimmed.contains(']') || trimmed.contains('/') || trimmed.contains(' ')) {
            return false
        }
        val noScope = trimmed.substringBefore('%')
        if (noScope.count { it == ':' } < 2 || noScope.contains(":::")) return false
        if (!BARE_IPV6_PATTERN.matches(noScope)) return false
        return runCatching { InetAddress.getByName(noScope) is Inet6Address }.getOrDefault(false)
    }

    private val BARE_IPV6_PATTERN = Regex("""^[0-9a-fA-F:]+(\.[0-9]{1,3}){0,3}$""")

    fun normalizeServerUrl(raw: String): String {
        var s = raw.trim()
        if (s.isEmpty()) return ""
        while (s.endsWith("/")) s = s.dropLast(1)
        if (s.isEmpty()) return ""
        if (!s.contains("://")) {
            s = if (isValidBareIPv6Literal(s)) {
                val clean = s.substringBefore('%')
                "http://[$clean]"
            } else {
                "http://$s"
            }
        }
        while (s.endsWith("/")) s = s.dropLast(1)
        return s
    }

    private fun extractSParam(input: String): String? {
        // 兼容直接 URI 解析
        try {
            val uri = URI(input)
            val candidates = listOfNotNull(uri.rawQuery, uri.rawFragment)
            for (part in candidates) {
                for (pair in part.split("&")) {
                    val idx = pair.indexOf('=')
                    if (idx > 0 && pair.substring(0, idx) == "s") {
                        return URLDecoder.decode(pair.substring(idx + 1), "UTF-8")
                    }
                }
            }
        } catch (_: Throwable) {
        }
        val regex = Regex("""[?#&]s=([A-Za-z0-9\-_]+)""")
        return regex.find(input)?.groupValues?.getOrNull(1)
    }

    private fun base64UrlDecode(b64url: String): ByteArray {
        var s = b64url.replace('-', '+').replace('_', '/')
        while (s.length % 4 != 0) s += "="
        return Base64.getDecoder().decode(s)
    }

    private fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data)
    }

    private fun hkdfSha256(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
        val prk = hmacSha256(salt, ikm)
        val out = ByteArray(length)
        var prev = ByteArray(0)
        var offset = 0
        var counter = 1
        while (offset < length) {
            val input = ByteArray(prev.size + info.size + 1)
            System.arraycopy(prev, 0, input, 0, prev.size)
            System.arraycopy(info, 0, input, prev.size, info.size)
            input[prev.size + info.size] = counter.toByte()
            prev = hmacSha256(prk, input)
            val take = minOf(prev.size, length - offset)
            System.arraycopy(prev, 0, out, offset, take)
            offset += take
            counter++
        }
        return out
    }

    private fun toHex(bytes: ByteArray): String {
        val sb = StringBuilder(bytes.size * 2)
        for (b in bytes) {
            sb.append(String.format("%02x", b.toInt() and 0xFF))
        }
        return sb.toString()
    }
}
