package com.anshot.sync

import org.json.JSONObject
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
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

    fun normalizeServerUrl(raw: String): String {
        var s = raw.trim()
        if (s.isEmpty()) return ""
        if (!s.contains("://")) s = "http://$s"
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
