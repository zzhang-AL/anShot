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

    enum class ShareBundleKind {
        SERVER_CENTRIC_WITH_LAN,
        SERVER_CENTRIC,
        LAN_ONLY_UNDER_SERVER,
        TAILSCALE,
        LAN_DECENTRALIZED_WITH_TAILSCALE,
        LAN_DECENTRALIZED,
        CONNECTED_PEER_WITH_FALLBACK,
        CONNECTED_PEER_LAN,
        GENERIC_CHANNEL
    }

    /** 移动端向外分享配对二维码时的目标模式描述。 */
    data class SharePairingBundle(
        val title: String,
        val subtitle: String,
        val smartUrl: String,
        val appPairingUrl: String,
        val primaryUrl: String,
        val fallbackUrl: String,
        val shortcutConfigJson: String,
        val requiresMacLan: Boolean,
        val kind: ShareBundleKind = ShareBundleKind.GENERIC_CHANNEL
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

    /** 构造通用智能扫码引导链接：`<host>/pair#s=<base64url>`（若含公网服务器则始终优先使用公网域名作为页面宿主，确保 5G/外网扫码可直接打开）。 */
    fun smartPairingUrl(
        serverUrl: String,
        passphrase: String,
        accessKey: String = "",
        fallbackUrl: String = "",
        fallbackAccessKey: String = "",
        pageBaseUrl: String = ""
    ): String? {
        val normPrimary = normalizeServerUrl(serverUrl)
        val normFallback = normalizeServerUrl(fallbackUrl)
        val s = encodePairingPayload(normPrimary, passphrase, accessKey, normFallback, fallbackAccessKey) ?: return null
        val explicitHost = normalizeServerUrl(pageBaseUrl)
        val pageHost = when {
            explicitHost.isNotEmpty() -> explicitHost
            isPublicInternetUrl(normPrimary) -> normPrimary
            isPublicInternetUrl(normFallback) -> normFallback
            normFallback.isNotEmpty() && isPrivateLanOrLoopback(normPrimary) && !isPrivateLanOrLoopback(normFallback) -> normFallback
            else -> normPrimary
        }
        return "$pageHost/pair#s=$s"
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
     * 按当前拓扑模式生成可供另一台手机 / iPhone / Mac 扫码的分享方案列表：
     * 1. 有公网自部署服务器 → **服务器为中心**：始终将公网服务器排在首位（`/pair` 宿主为公网域名，5G/跨网与局域网均可直接扫码打开）；
     *    若同时存在局域网地址，则附加为可选局域网加速兜底，并额外提供纯局域网直连切换项；
     * 2. 无公网服务器（纯局域网）→ **去中心化对等**：优先输出本机局域网对等节点地址（无需依赖 Mac 常开），
     *    若配置了 Tailscale 则优先提供跨网入口并保留局域网对等入口。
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

        val bundles = ArrayList<SharePairingBundle>(3)

        val publicEntry: Pair<String, String>? = when {
            isPublicInternetUrl(normPrimary) -> normPrimary to accessKey.trim()
            isPublicInternetUrl(normFallback) -> normFallback to fallbackAccessKey.trim()
            else -> null
        }

        val privateLanCandidate: String = when {
            normLocalHost.isNotEmpty() && !isLoopbackUrl(normLocalHost) -> normLocalHost
            normPrimary.isNotEmpty() && isPrivateLanOrLoopback(normPrimary) && !isLoopbackUrl(normPrimary) -> normPrimary
            normFallback.isNotEmpty() && isPrivateLanOrLoopback(normFallback) && !isLoopbackUrl(normFallback) -> normFallback
            else -> ""
        }

        // 1) 服务器为中心模式：只要配置了公网服务器，首位二维码始终以服务器为中心且宿主为公网域名（支持互联网 + 局域网全网扫码）
        if (publicEntry != null) {
            val (pubUrl, pubKey) = publicEntry
            val optionalLan = privateLanCandidate.takeIf { it.isNotEmpty() && it != pubUrl } ?: ""
            val smartCenter = smartPairingUrl(
                serverUrl = pubUrl,
                passphrase = trimmedPass,
                accessKey = pubKey,
                fallbackUrl = optionalLan,
                fallbackAccessKey = "",
                pageBaseUrl = pubUrl
            )
            val appCenter = appPairingUrl(
                serverUrl = pubUrl,
                passphrase = trimmedPass,
                accessKey = pubKey,
                fallbackUrl = optionalLan,
                fallbackAccessKey = ""
            )
            val scCenter = buildShortcutConfigJson(pubUrl, trimmedPass, pubKey).orEmpty()
            if (smartCenter != null && appCenter != null) {
                bundles.add(
                    SharePairingBundle(
                        title = if (optionalLan.isNotEmpty()) "服务器中心（全网通用 · 含局域网）" else "服务器中心（全网通用）",
                        subtitle = "5G 与 Wi-Fi 下扫码均可直接打开，所有设备以服务器为中心全天候同步",
                        smartUrl = smartCenter,
                        appPairingUrl = appCenter,
                        primaryUrl = pubUrl,
                        fallbackUrl = optionalLan,
                        shortcutConfigJson = scCenter,
                        requiresMacLan = false,
                        kind = if (optionalLan.isNotEmpty()) ShareBundleKind.SERVER_CENTRIC_WITH_LAN else ShareBundleKind.SERVER_CENTRIC
                    )
                )
            }
            if (optionalLan.isNotEmpty()) {
                val smartLan = smartPairingUrl(optionalLan, trimmedPass, "", pubUrl, pubKey, pageBaseUrl = optionalLan)
                val appLan = appPairingUrl(optionalLan, trimmedPass, "", pubUrl, pubKey)
                if (smartLan != null && appLan != null && bundles.none { it.smartUrl == smartLan }) {
                    bundles.add(
                        SharePairingBundle(
                            title = "仅当前局域网直连",
                            subtitle = "仅限同一 Wi-Fi 下使用（外网不可达，建议优先使用上方服务器中心二维码）",
                            smartUrl = smartLan,
                            appPairingUrl = appLan,
                            primaryUrl = optionalLan,
                            fallbackUrl = pubUrl,
                            shortcutConfigJson = scCenter,
                            requiresMacLan = optionalLan != normLocalHost,
                            kind = ShareBundleKind.LAN_ONLY_UNDER_SERVER
                        )
                    )
                }
            }
            return bundles
        }

        // 2) 非公网的外部虚拟专网（如 Tailscale）
        val tailscaleEntry: Pair<String, String>? = when {
            isTailscaleUrl(normPrimary) -> normPrimary to accessKey.trim()
            isTailscaleUrl(normFallback) -> normFallback to fallbackAccessKey.trim()
            else -> null
        }
        if (tailscaleEntry != null && !localHostEnabled) {
            val (tsUrl, tsKey) = tailscaleEntry
            val smartTs = smartPairingUrl(tsUrl, trimmedPass, tsKey, pageBaseUrl = tsUrl)
            val appTs = appPairingUrl(tsUrl, trimmedPass, tsKey)
            val scTs = buildShortcutConfigJson(tsUrl, trimmedPass, tsKey).orEmpty()
            if (smartTs != null && appTs != null) {
                bundles.add(
                    SharePairingBundle(
                        title = "Tailscale 跨网直连",
                        subtitle = "已连入同一 Tailscale 网络的手机与电脑可直接扫码同步",
                        smartUrl = smartTs,
                        appPairingUrl = appTs,
                        primaryUrl = tsUrl,
                        fallbackUrl = "",
                        shortcutConfigJson = scTs,
                        requiresMacLan = false,
                        kind = ShareBundleKind.TAILSCALE
                    )
                )
            }
        }

        // 3) 纯局域网去中心化模式：优先使用本机对等节点地址，任意设备扫码即加入去中心化网状同步
        if (normLocalHost.isNotEmpty() && !isLoopbackUrl(normLocalHost)) {
            val tsFallback = tailscaleEntry?.first?.takeIf { it != normLocalHost }.orEmpty()
            val tsFallbackKey = if (tsFallback.isNotEmpty()) tailscaleEntry?.second.orEmpty() else ""
            val smartLocal = smartPairingUrl(
                serverUrl = normLocalHost,
                passphrase = trimmedPass,
                accessKey = "",
                fallbackUrl = tsFallback,
                fallbackAccessKey = tsFallbackKey,
                pageBaseUrl = normLocalHost
            )
            val appLocal = appPairingUrl(normLocalHost, trimmedPass, "", tsFallback, tsFallbackKey)
            val scTarget = if (tsFallback.isNotEmpty()) tsFallback else normLocalHost
            val scKey = if (tsFallback.isNotEmpty()) tsFallbackKey else ""
            val scJson = buildShortcutConfigJson(scTarget, trimmedPass, scKey).orEmpty()
            if (smartLocal != null && appLocal != null && bundles.none { it.smartUrl == smartLocal }) {
                bundles.add(
                    SharePairingBundle(
                        title = if (tsFallback.isNotEmpty()) "局域网去中心化 + Tailscale" else "局域网去中心化直连（免服务器）",
                        subtitle = "同一 Wi-Fi 或热点下，Android / iPhone / Mac 扫码即可对等互通，无单点依赖",
                        smartUrl = smartLocal,
                        appPairingUrl = appLocal,
                        primaryUrl = normLocalHost,
                        fallbackUrl = tsFallback,
                        shortcutConfigJson = scJson,
                        requiresMacLan = false,
                        kind = if (tsFallback.isNotEmpty()) ShareBundleKind.LAN_DECENTRALIZED_WITH_TAILSCALE else ShareBundleKind.LAN_DECENTRALIZED
                    )
                )
            }
        }

        // 4) 兜底：若存在已记录的其他局域网对等节点（如 Mac），作为补充或唯一入口
        if (normPrimary.isNotEmpty() && !isLoopbackUrl(normPrimary) && normPrimary != normLocalHost) {
            val effFallback = if (normFallback.isNotEmpty() && normFallback != normPrimary && !isLoopbackUrl(normFallback)) normFallback else ""
            val effFallbackKey = if (effFallback.isNotEmpty()) fallbackAccessKey.trim() else ""
            val smart = smartPairingUrl(normPrimary, trimmedPass, accessKey, effFallback, effFallbackKey)
            val app = appPairingUrl(normPrimary, trimmedPass, accessKey, effFallback, effFallbackKey)
            val scTarget = if (effFallback.isNotEmpty()) effFallback else normPrimary
            val scKey = if (effFallback.isNotEmpty()) effFallbackKey else accessKey
            val scJson = buildShortcutConfigJson(scTarget, trimmedPass, scKey).orEmpty()
            if (smart != null && app != null && bundles.none { it.smartUrl == smart }) {
                val primaryIsPrivate = isPrivateLanOrLoopback(normPrimary)
                val title = when {
                    effFallback.isNotEmpty() -> "经由已连局域网节点 + 备用通道"
                    primaryIsPrivate -> "经由已连局域网节点"
                    else -> "当前同步通道"
                }
                val subtitle = when {
                    effFallback.isNotEmpty() -> "同 Wi-Fi 优先局域网对等直连，外出自动切换备用地址"
                    primaryIsPrivate -> "通过当前已连上的局域网设备加入同一房间"
                    else -> "扫码即可加入同一同步房间"
                }
                val kind = when {
                    effFallback.isNotEmpty() -> ShareBundleKind.CONNECTED_PEER_WITH_FALLBACK
                    primaryIsPrivate -> ShareBundleKind.CONNECTED_PEER_LAN
                    else -> ShareBundleKind.GENERIC_CHANNEL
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
                        requiresMacLan = primaryIsPrivate && normLocalHost.isEmpty() && effFallback.isEmpty(),
                        kind = kind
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

    fun isTailscaleUrl(url: String): Boolean {
        val rawHost = runCatching { URI(normalizeServerUrl(url)).host?.lowercase() }.getOrNull() ?: return false
        val host = rawHost.removePrefix("[").removeSuffix("]").substringBefore('%')
        if (host.endsWith(".ts.net")) return true
        val parts = host.split('.')
        if (parts.size == 4) {
            val first = parts[0].toIntOrNull() ?: return false
            val second = parts[1].toIntOrNull() ?: return false
            val third = parts[2].toIntOrNull() ?: return false
            val fourth = parts[3].toIntOrNull() ?: return false
            return first == 100 && second in 64..127 && third in 0..255 && fourth in 0..255
        }
        return false
    }

    fun isPrivateLanOrLoopback(url: String): Boolean {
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

    /** 判断 URL 是否为公网互联网可达地址（非私网局域网、非回环且非 Tailscale 虚拟内网）。 */
    fun isPublicInternetUrl(url: String): Boolean {
        val norm = normalizeServerUrl(url)
        if (norm.isEmpty()) return false
        val host = runCatching { URI(norm).host?.lowercase() }.getOrNull() ?: return false
        if (host.isBlank()) return false
        return !isPrivateLanOrLoopback(norm) && !isTailscaleUrl(norm)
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
