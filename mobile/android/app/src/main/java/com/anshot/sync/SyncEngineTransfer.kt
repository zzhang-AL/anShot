package com.anshot.sync

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.net.Uri
import okhttp3.ConnectionPool
import okhttp3.Dispatcher
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.URI
import java.net.URLEncoder
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean


/**
 * SyncEngine 数据平面扩展：本地文本/图片推送、入站信封解密应用、Blob 传输、Manifest 差集对账与 EXIF 图片压缩。
 */

private val LINK_REGEX = Regex("""^https?://\S+$""", RegexOption.IGNORE_CASE)
private val HEX_COLOR_REGEX = Regex("""^#([0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$""")
private val RGB_COLOR_REGEX = Regex(
    """^rgba?\(\s*\d{1,3}%?\s*,\s*\d{1,3}%?\s*,\s*\d{1,3}%?(\s*,\s*[\d.]+%?)?\s*\)$""",
    RegexOption.IGNORE_CASE
)
private val WHITESPACE_REGEX = Regex("""\s+""")
private val SAFE_FILENAME_ID_REGEX = Regex("""[^a-zA-Z0-9_-]""")

private data class PreparedTextEnvelope(
    val kind: String,
    val title: String,
    val isColor: Boolean,
    val envelope: JSONObject
)

private fun SyncEngine.buildEncryptedTextEnvelope(
    id: String,
    text: String,
    digest: String,
    createdAtMs: Long,
    keys: AnShotCrypto.DerivedKeys
): PreparedTextEnvelope {
    val isLink = LINK_REGEX.matches(text)
    val isHexColor = HEX_COLOR_REGEX.matches(text)
    val isRgbColor = !isHexColor && RGB_COLOR_REGEX.matches(text)
    val isColor = isHexColor || isRgbColor
    val kind = when {
        isLink -> "link"
        isColor -> "color"
        else -> "text"
    }
    val title = text.replace(WHITESPACE_REGEX, " ").take(80)
    val payload = JSONObject()
        .put("v", 1)
        .put("id", id)
        .put("kind", kind)
        .put("title", title)
        .put("textContent", text)
        .put("sourceAppName", prefs.deviceName)
        .put("colorHex", if (isHexColor) text.uppercase(Locale.ROOT) else "")
        .put("contentHash", digest)
        .put("isPinned", false)
        .put("isFavorite", false)
        .put("createdAtMs", createdAtMs)
        .put("lastUsedAtMs", createdAtMs)
    val encryptedPayload = AnShotCrypto.encryptStringBase64(payload.toString(), keys.aesKeyBytes)
    val env = JSONObject()
        .put("id", id)
        .put("room", keys.roomID)
        .put("originDeviceId", prefs.deviceId)
        .put("originDeviceName", prefs.deviceName)
        .put("platform", "android")
        .put("op", "upsert")
        .put("encrypted", true)
        .put("payload", encryptedPayload)
        .put("createdAt", createdAtMs)
    return PreparedTextEnvelope(kind = kind, title = title, isColor = isColor, envelope = env)
}

internal fun SyncEngine.handleLocalRelayInboundEnvelope(env: JSONObject, senderDeviceId: String = "") {
    val keys = activeKeys ?: return
    if (!running) return
    ioExecutor.execute {
        if (!running) return@execute
        val applied = applyRemoteEnvelope(
            env = env,
            allowAutoWriteClipboard = prefs.autoWriteClipboard,
            fromFallback = false,
            fromLocalRelay = true
        )
        // 已去重/过期的信封严禁继续转发，彻底杜绝局域网多节点回环广播风暴
        if (!applied) return@execute
        val originId = env.optString("originDeviceId", "")
        if (originId == prefs.deviceId) return@execute
        val blobId = env.optString("blobId", "").trim()
        val localBlob = if (blobId.isNotEmpty()) {
            SyncRuntime.getLocalRelayServer()?.readLocalBlob(keys.roomID, blobId)
        } else {
            null
        }
        val outPeerId = outboundPeerDeviceId
        val currentWs = ws
        val baseUrl = activeBaseUrl()
        val skipPrimaryPeer = outPeerId.isNotEmpty() && (originId == outPeerId || senderDeviceId == outPeerId)
        if (currentWs != null && wsOpened && !serverLanFailoverActive && baseUrl.isNotEmpty() && !skipPrimaryPeer) {
            runCatching {
                if (blobId.isNotEmpty() && localBlob != null && localBlob.isNotEmpty()) {
                    uploadBlobToUrl(baseUrl, activeAccessKey(), keys, blobId, localBlob)
                }
                currentWs.send(JSONObject().put("type", "push").put("item", env).toString())
            }
        }
        forwardEnvelopeToExtraLanPeers(
            env = env,
            keys = keys,
            encryptedBlob = localBlob,
            blobId = blobId,
            excludeBaseUrl = null,
            excludeOriginDeviceId = originId,
            excludeSenderDeviceId = senderDeviceId
        )
    }
}


fun SyncEngine.pushLocalText(
    rawText: String,
    isManual: Boolean = false,
    onResult: ((SyncEngine.PushStatus) -> Unit)? = null
): SyncDeduplicator.OutgoingDecision {
    val text = SyncDeduplicator.normalizeText(rawText)
    if (text.isEmpty()) {
        onResult?.invoke(SyncEngine.PushStatus.DUPLICATE)
        return SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE
    }
    if (!prefs.isEnabled || !prefs.isConfigured) {
        onResult?.invoke(SyncEngine.PushStatus.OFFLINE)
        return SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE
    }

    val digest = SyncDeduplicator.textDigest(text)
    val decision = SyncDeduplicator.checkAndReserveOutgoing(
        digest = digest,
        isManual = isManual,
        existingLatestDigest = SyncRepository.latestContentDigest()
    )
    if (decision == SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE) {
        onResult?.invoke(SyncEngine.PushStatus.DUPLICATE)
        return decision
    }

    ioExecutor.execute {
        val keys = activeKeys ?: runCatching { AnShotCrypto.deriveKeys(prefs.passphrase) }.getOrNull()
        val id = SyncRepository.findIdByContentDigest(digest) ?: UUID.randomUUID().toString()
        val now = System.currentTimeMillis()
        val isLink = LINK_REGEX.matches(text)
        val isHexColor = HEX_COLOR_REGEX.matches(text)
        val isRgbColor = !isHexColor && RGB_COLOR_REGEX.matches(text)
        val isColor = isHexColor || isRgbColor
        val kind = when {
            isLink -> "link"
            isColor -> "color"
            else -> "text"
        }
        val title = text.replace(WHITESPACE_REGEX, " ").take(80)

        val sent = if (running && keys != null) {
            runCatching {
                val prepared = buildEncryptedTextEnvelope(id, text, digest, now, keys)
                recentDeletedAtMs.remove(id.trim().lowercase(Locale.ROOT))
                recordSyncedTimestamp(id, now)
                if (!transmitEnvelope(prepared.envelope, keys)) {
                    return@runCatching false
                }
                if (prefs.allowShortcutLatestSync) {
                    publishShortcutLatestSnapshot(
                        keys = keys,
                        contentType = "text/plain; charset=utf-8",
                        body = text.toByteArray(Charsets.UTF_8)
                    )
                }
                true
            }.getOrDefault(false)
        } else {
            false
        }

        SyncRepository.upsert(
            SyncedItem(
                id = id,
                seq = prefs.lastSeq + 1,
                kind = kind,
                title = title,
                textContent = text,
                sourceAppName = prefs.deviceName,
                colorHex = if (isColor) text else "",
                blobId = "",
                imageMime = "",
                localImagePath = null,
                isPinned = false,
                isFavorite = false,
                createdAtMs = now,
                lastUsedAtMs = now,
                contentDigest = digest
            )
        )

        if (sent) {
            PendingOutbox.remove(id)
            onResult?.invoke(SyncEngine.PushStatus.SENT)
        } else {
            // 网络瞬断 / 休眠刚唤醒 / 重连中：落盘至离线待发队列，连网瞬间自动补发，绝不静默丢弃用户刚复制的内容
            PendingOutbox.enqueueText(id = id, text = text, digest = digest, createdAtMs = now)
            SyncController.notifyStateChanged()
            onDeviceAwake()
            onResult?.invoke(SyncEngine.PushStatus.QUEUED)
        }
    }
    return SyncDeduplicator.OutgoingDecision.ALLOW_NEW
}

fun SyncEngine.pushLocalImageUri(
    uri: Uri,
    isManual: Boolean = false,
    rawClipboardDigest: String = "",
    onResult: ((SyncEngine.PushStatus) -> Unit)? = null
) {
    if (!prefs.isEnabled || !prefs.isConfigured || !prefs.syncImages) {
        onResult?.invoke(SyncEngine.PushStatus.OFFLINE)
        return
    }

    ioExecutor.execute {
        var reservedDigest: String? = null
        val status = runCatching {
            val compressed = compressImageUri(uri) ?: return@runCatching SyncEngine.PushStatus.FAILED
            val digest = SyncDeduplicator.imageBytesDigest(compressed.bytes)
            val rawSha256 = SyncDeduplicator.rawBytesSha256(compressed.bytes)
            val decision = SyncDeduplicator.checkAndReserveOutgoing(
                digest = digest,
                isManual = isManual,
                existingLatestDigest = SyncRepository.latestContentDigest(),
                rawClipboardDigest = rawClipboardDigest
            )
            if (decision == SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE) {
                return@runCatching SyncEngine.PushStatus.DUPLICATE
            }
            reservedDigest = digest

            val id = SyncRepository.findIdByContentDigest(digest)
                ?: (if (rawClipboardDigest.isNotEmpty()) SyncRepository.findIdByContentDigest(rawClipboardDigest) else null)
                ?: UUID.randomUUID().toString()
            val now = System.currentTimeMillis()
            val keys = activeKeys ?: runCatching { AnShotCrypto.deriveKeys(prefs.passphrase) }.getOrNull()
            val sent = if (running && keys != null) {
                transmitCompressedImageItem(
                    id = id,
                    compressedBytes = compressed.bytes,
                    imageMime = "image/jpeg",
                    width = compressed.width,
                    height = compressed.height,
                    digest = digest,
                    rawSha256 = rawSha256,
                    secondaryDigest = rawClipboardDigest,
                    createdAtMs = now,
                    keys = keys
                )
            } else {
                false
            }
            if (sent) {
                PendingOutbox.remove(id)
                SyncEngine.PushStatus.SENT
            } else {
                val queued = PendingOutbox.enqueueImage(
                    id = id,
                    compressedBytes = compressed.bytes,
                    imageMime = "image/jpeg",
                    width = compressed.width,
                    height = compressed.height,
                    digest = digest,
                    secondaryDigest = rawClipboardDigest,
                    createdAtMs = now
                )
                if (queued != null) {
                    val localFile = File(imageCacheDir, "pending_${id.replace(SAFE_FILENAME_ID_REGEX, "_")}.jpg")
                    runCatching { localFile.writeBytes(compressed.bytes) }
                    SyncRepository.upsert(
                        SyncedItem(
                            id = id,
                            seq = prefs.lastSeq + 1,
                            kind = "image",
                            title = "图片 ${compressed.width}×${compressed.height}",
                            textContent = "",
                            sourceAppName = prefs.deviceName,
                            colorHex = "",
                            blobId = "",
                            imageMime = "image/jpeg",
                            localImagePath = localFile.takeIf { it.isFile }?.absolutePath,
                            isPinned = false,
                            isFavorite = false,
                            createdAtMs = now,
                            lastUsedAtMs = now,
                            contentDigest = digest,
                            secondaryDigest = rawClipboardDigest
                        )
                    )
                    SyncController.notifyStateChanged()
                    onDeviceAwake()
                    SyncEngine.PushStatus.QUEUED
                } else {
                    SyncEngine.PushStatus.FAILED
                }
            }
        }.getOrDefault(SyncEngine.PushStatus.FAILED)

        if (status == SyncEngine.PushStatus.FAILED && reservedDigest != null) {
            SyncDeduplicator.rollbackOutgoing(reservedDigest!!, rawClipboardDigest)
        }
        onResult?.invoke(status)
    }
}

internal fun SyncEngine.transmitCompressedImageItem(
    id: String,
    compressedBytes: ByteArray,
    imageMime: String,
    width: Int,
    height: Int,
    digest: String,
    rawSha256: String,
    secondaryDigest: String,
    createdAtMs: Long,
    keys: AnShotCrypto.DerivedKeys
): Boolean {
    val encryptedBlob = AnShotCrypto.encrypt(compressedBytes, keys.aesKeyBytes)
    val blobId = "and-${UUID.randomUUID().toString().replace("-", "").take(20)}"
    val localBlobOk = if (hasLocalRelayRunning()) {
        SyncRuntime.getLocalRelayServer()?.saveLocalBlob(keys.roomID, keys.authToken, blobId, encryptedBlob) == true
    } else {
        false
    }
    val baseUrl = activeBaseUrl()
    val outboundBlobOk = if (baseUrl.isNotEmpty() && !serverLanFailoverActive) {
        uploadBlobToUrl(baseUrl, activeAccessKey(), keys, blobId, encryptedBlob)
    } else {
        false
    }
    var meshBlobOk = false
    if (extraLanPeers.isNotEmpty()) {
        for (peer in extraLanPeers.values) {
            if (peer.opened && uploadBlobToUrl(peer.baseUrl, "", keys, blobId, encryptedBlob)) {
                meshBlobOk = true
            }
        }
    }
    if (!outboundBlobOk && !localBlobOk && !meshBlobOk) return false

    val localFile = File(imageCacheDir, "$blobId.jpg")
    localFile.writeBytes(compressedBytes)

    val payload = JSONObject()
        .put("v", 1)
        .put("id", id)
        .put("kind", "image")
        .put("title", "图片 ${width}×${height}")
        .put("sourceAppName", prefs.deviceName)
        .put("imageMime", imageMime.ifEmpty { "image/jpeg" })
        .put("pixelWidth", width)
        .put("pixelHeight", height)
        .put("blobId", blobId)
        .put("contentHash", rawSha256)
        .put("isPinned", false)
        .put("isFavorite", false)
        .put("createdAtMs", createdAtMs)
        .put("lastUsedAtMs", createdAtMs)

    val encryptedPayload = AnShotCrypto.encryptStringBase64(payload.toString(), keys.aesKeyBytes)
    val env = JSONObject()
        .put("id", id)
        .put("room", keys.roomID)
        .put("originDeviceId", prefs.deviceId)
        .put("originDeviceName", prefs.deviceName)
        .put("platform", "android")
        .put("op", "upsert")
        .put("encrypted", true)
        .put("payload", encryptedPayload)
        .put("blobId", blobId)
        .put("blobSize", encryptedBlob.size)
        .put("contentType", imageMime.ifEmpty { "image/jpeg" })
        .put("createdAt", createdAtMs)

    recentDeletedAtMs.remove(id.trim().lowercase(Locale.ROOT))
    recordSyncedTimestamp(id, createdAtMs)
    if (!transmitEnvelope(env, keys)) {
        return false
    }
    if (outboundBlobOk && isServerCentricMode() && !serverLanFailoverActive &&
        LanDiscoveryHelper.isWifiTransportActive(appContext)
    ) {
        discoveryExecutor.execute {
            if (running && !serverLanFailoverActive) {
                prepushBlobToSameSubnetPeers(keys, blobId, encryptedBlob)
            }
        }
    }
    if (prefs.allowShortcutLatestSync) {
        publishShortcutLatestSnapshot(
            keys = keys,
            contentType = imageMime.ifEmpty { "image/jpeg" },
            body = compressedBytes
        )
    }
    SyncRepository.upsert(
        SyncedItem(
            id = id,
            seq = prefs.lastSeq + 1,
            kind = "image",
            title = "图片 ${width}×${height}",
            textContent = "",
            sourceAppName = prefs.deviceName,
            colorHex = "",
            blobId = blobId,
            imageMime = imageMime.ifEmpty { "image/jpeg" },
            localImagePath = localFile.absolutePath,
            isPinned = false,
            isFavorite = false,
            createdAtMs = createdAtMs,
            lastUsedAtMs = createdAtMs,
            contentDigest = digest,
            secondaryDigest = secondaryDigest
        )
    )
    return true
}

/**
 * 连接就绪 / 亮屏唤醒后自动按序重放离线待发队列（单并发防重放风暴）。
 */
internal fun SyncEngine.flushPendingOutboxAsync() {
    val keys = activeKeys ?: return
    if (!running || PendingOutbox.size() <= 0) return
    val canDeliver = wsOpened || hasLocalRelayRunning() || extraLanPeers.values.any { it.opened }
    if (!canDeliver) return
    if (!outboxFlushing.compareAndSet(false, true)) return

    ioExecutor.execute {
        try {
            val pending = PendingOutbox.snapshot()
            for (entry in pending) {
                if (!running) break
                val delivered = when (entry.kind) {
                    "image" -> {
                        val file = entry.imagePath?.let { File(it) }?.takeIf { it.isFile }
                        if (file == null) {
                            PendingOutbox.remove(entry.id)
                            true
                        } else {
                            val bytes = runCatching { file.readBytes() }.getOrNull()
                            if (bytes == null || bytes.isEmpty()) {
                                PendingOutbox.remove(entry.id)
                                true
                            } else {
                                val rawSha = SyncDeduplicator.rawBytesSha256(bytes)
                                transmitCompressedImageItem(
                                    id = entry.id,
                                    compressedBytes = bytes,
                                    imageMime = entry.imageMime,
                                    width = entry.pixelWidth,
                                    height = entry.pixelHeight,
                                    digest = entry.digest,
                                    rawSha256 = rawSha,
                                    secondaryDigest = entry.secondaryDigest,
                                    createdAtMs = entry.createdAtMs,
                                    keys = keys
                                )
                            }
                        }
                    }

                    else -> {
                        val text = entry.textContent
                        if (text.isBlank()) {
                            PendingOutbox.remove(entry.id)
                            true
                        } else {
                            val prepared = buildEncryptedTextEnvelope(
                                id = entry.id,
                                text = text,
                                digest = entry.digest,
                                createdAtMs = entry.createdAtMs,
                                keys = keys
                            )
                            recentDeletedAtMs.remove(entry.id.trim().lowercase(Locale.ROOT))
                            recordSyncedTimestamp(entry.id, entry.createdAtMs)
                            val ok = transmitEnvelope(prepared.envelope, keys)
                            if (ok && prefs.allowShortcutLatestSync) {
                                publishShortcutLatestSnapshot(
                                    keys = keys,
                                    contentType = "text/plain; charset=utf-8",
                                    body = text.toByteArray(Charsets.UTF_8)
                                )
                            }
                            ok
                        }
                    }
                }
                if (delivered) {
                    PendingOutbox.remove(entry.id)
                } else {
                    PendingOutbox.recordAttemptFailure(entry.id)
                    break
                }
            }
            SyncController.notifyStateChanged()
        } finally {
            outboxFlushing.set(false)
        }
    }
}

fun SyncEngine.deleteItem(itemId: String) {
    if (itemId.isBlank()) return
    SyncRepository.remove(itemId)
    val now = System.currentTimeMillis()
    recordDeletedTombstone(itemId, now)
    val keys = activeKeys ?: return
    ioExecutor.execute {
        val delEnv = JSONObject()
            .put("id", itemId)
            .put("room", keys.roomID)
            .put("originDeviceId", prefs.deviceId)
            .put("originDeviceName", prefs.deviceName)
            .put("platform", "android")
            .put("op", "delete")
            .put("encrypted", false)
            .put("payload", "")
            .put("createdAt", now)
        if (hasLocalRelayRunning()) {
            runCatching {
                SyncRuntime.getLocalRelayServer()?.publishLocalEnvelope(keys.roomID, keys.authToken, delEnv)
            }
        }
        forwardEnvelopeToExtraLanPeers(delEnv, keys, null, "", null, prefs.deviceId)
        val baseUrl = activeBaseUrl()
        if (baseUrl.isNotEmpty() && !serverLanFailoverActive) {
            runCatching {
                val req = Request.Builder()
                    .url("$baseUrl/api/v1/items/$itemId")
                    .delete()
                    .applyAuthHeaders(keys, activeAccessKey())
                    .build()
                httpClientForUrl(baseUrl).newCall(req).execute().close()
            }
        }
    }
}

/** 批量删除：无论是否在线均先统一移除本地记录，在线时再逐条通知远端与本地对等节点删除。 */
fun SyncEngine.deleteItems(itemIds: List<String>) {
    val cleanIds = itemIds.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
    if (cleanIds.isEmpty()) return
    SyncRepository.removeAll(cleanIds)
    val now = System.currentTimeMillis()
    cleanIds.forEach { recordDeletedTombstone(it, now) }
    val keys = activeKeys ?: return
    ioExecutor.execute {
        val relay = if (hasLocalRelayRunning()) SyncRuntime.getLocalRelayServer() else null
        val baseUrl = activeBaseUrl()
        for (itemId in cleanIds) {
            val delEnv = JSONObject()
                .put("id", itemId)
                .put("room", keys.roomID)
                .put("originDeviceId", prefs.deviceId)
                .put("originDeviceName", prefs.deviceName)
                .put("platform", "android")
                .put("op", "delete")
                .put("encrypted", false)
                .put("payload", "")
                .put("createdAt", now)
            if (relay != null) {
                runCatching {
                    relay.publishLocalEnvelope(keys.roomID, keys.authToken, delEnv)
                }
            }
            forwardEnvelopeToExtraLanPeers(delEnv, keys, null, "", null, prefs.deviceId)
            if (baseUrl.isNotEmpty() && !serverLanFailoverActive) {
                runCatching {
                    val req = Request.Builder()
                        .url("$baseUrl/api/v1/items/$itemId")
                        .delete()
                        .applyAuthHeaders(keys, activeAccessKey())
                        .build()
                    httpClientForUrl(baseUrl).newCall(req).execute().close()
                }
            }
        }
    }
}

/**
 * 切换条目置顶收藏状态，并加密同步回 Mac 暂存坞。
 */
fun SyncEngine.togglePinFavorite(item: SyncedItem): SyncedItem {
    val nextPinned = !(item.isPinned || item.isFavorite)
    val now = System.currentTimeMillis()
    val updated = item.copy(
        isPinned = nextPinned,
        isFavorite = nextPinned,
        lastUsedAtMs = now
    )
    SyncRepository.upsert(updated)

    val keys = activeKeys
    if (running && keys != null) {
        ioExecutor.execute {
            runCatching {
                val payload = JSONObject()
                    .put("v", 1)
                    .put("id", updated.id)
                    .put("kind", updated.kind)
                    .put("title", updated.title)
                    .put("textContent", updated.textContent)
                    .put("sourceAppName", updated.sourceAppName)
                    .put("colorHex", updated.colorHex)
                    .put("imageMime", updated.imageMime)
                    .put("blobId", updated.blobId)
                    .put("isPinned", updated.isPinned)
                    .put("isFavorite", updated.isFavorite)
                    .put("createdAtMs", updated.createdAtMs)
                    .put("lastUsedAtMs", updated.lastUsedAtMs)
                val encryptedPayload = AnShotCrypto.encryptStringBase64(payload.toString(), keys.aesKeyBytes)
                val env = JSONObject()
                    .put("id", updated.id)
                    .put("room", keys.roomID)
                    .put("originDeviceId", prefs.deviceId)
                    .put("originDeviceName", prefs.deviceName)
                    .put("platform", "android")
                    .put("op", "upsert")
                    .put("encrypted", true)
                    .put("payload", encryptedPayload)
                    .put("createdAt", now)
                if (updated.blobId.isNotEmpty()) {
                    env.put("blobId", updated.blobId)
                    env.put("contentType", updated.imageMime.ifEmpty { "image/jpeg" })
                }
                recentDeletedAtMs.remove(updated.id.trim().lowercase(Locale.ROOT))
                recordSyncedTimestamp(updated.id, now)
                transmitEnvelope(env, keys)
            }
        }
    }
    return updated
}


internal fun SyncEngine.handleInboundMessage(raw: String, fromFallback: Boolean) {
    val msg = runCatching { JSONObject(raw) }.getOrNull() ?: return
    val msgType = msg.optString("type")
    val peers = msg.optInt("peers", outboundReportedPeers)
    if (peers > 0) outboundReportedPeers = peers
    if (isServerCentricMode() && !fromFallback && (msgType == "hello" || msgType == "presence")) {
        // 中心服务器 hello/presence 必须全量刷新 peerLanEndpoints（缺省或空数组时立即清空旧 LAN IP）
        updatePeerLanEndpointsFromMessage(msg)
    }

    when (msgType) {
        "hello", "snapshot" -> {
            if (msgType == "hello") {
                val hostDevId = msg.optString("hostDeviceId", "").trim()
                val dupLocalInbound = isDecentralizedLanMode() &&
                    hostDevId.isNotEmpty() &&
                    (SyncRuntime.getLocalRelayServer()?.connectedPeerDeviceIds()?.contains(hostDevId) == true)
                if (hostDevId.isNotEmpty() && (hostDevId == prefs.deviceId || dupLocalInbound)) {
                    // 防止自连自身或与已入站节点互连成环
                    currentWsClosed?.set(true)
                    ws?.close(1000, "self-or-dup")
                    ws = null
                    wsOpened = false
                    outboundPeerDeviceId = ""
                    outboundReportedPeers = 1
                    publishDecentralizedOrConnectedStatus()
                    return
                }
                if (hostDevId.isNotEmpty()) {
                    outboundPeerDeviceId = hostDevId
                }
                if (isServerCentricMode() && !fromFallback && serverLanFailoverActive) {
                    // 公网中心服务器已恢复！先退出局域网兜底网格与按需中继，下面通过 Manifest 对账把离线数据自动补齐到服务器
                    exitServerLanFailover()
                }
                learnLanRoutesFromMessage(msg, fromFallback)
                // 握手完成后立即发送纯长连接 ping 测算真实 RTT，并发起无游标 Manifest 差集对账
                sendJson(JSONObject().put("type", "ping").put("ts", System.currentTimeMillis()))
                ws?.let { sendManifest(it) }
            }
            currentPeers = computeTotalPeers()
            val items = msg.optJSONArray("items") ?: JSONArray()
            SyncRepository.runBatch {
                for (i in 0 until items.length()) {
                    items.optJSONObject(i)?.let {
                        applyRemoteEnvelope(it, allowAutoWriteClipboard = false, fromFallback = fromFallback)
                    }
                }
            }
            SyncRepository.latestContentDigest()?.let { topDigest ->
                SyncDeduplicator.syncLatestKnownDigest(topDigest)
            }
            val seq = msg.optLong("seq", 0L)
            prefs.updateLastSeqFor(fromFallback, seq)
            publishConnectedStatus(fromFallback)
            flushPendingOutboxAsync()
        }

        "reconcile" -> {
            currentPeers = computeTotalPeers()
            val items = msg.optJSONArray("items") ?: JSONArray()
            SyncRepository.runBatch {
                for (i in 0 until items.length()) {
                    items.optJSONObject(i)?.let {
                        applyRemoteEnvelope(it, allowAutoWriteClipboard = false, fromFallback = fromFallback)
                    }
                }
            }
            val missing = msg.optJSONArray("missingIds")
            val curWs = ws
            if (missing != null && missing.length() > 0 && curWs != null && wsOpened) {
                handleReconcileMissingIds(
                    missingIds = missing,
                    targetWs = curWs,
                    targetBaseUrl = activeBaseUrl(fromFallback),
                    targetAccessKey = activeAccessKey(fromFallback)
                )
            }
            val seq = msg.optLong("seq", 0L)
            prefs.updateLastSeqFor(fromFallback, seq)
            publishConnectedStatus(fromFallback)
        }

        "event" -> {
            currentPeers = computeTotalPeers()
            msg.optJSONObject("item")?.let {
                applyRemoteEnvelope(it, allowAutoWriteClipboard = prefs.autoWriteClipboard, fromFallback = fromFallback)
            }
            val seq = msg.optLong("seq", 0L)
            prefs.updateLastSeqFor(fromFallback, seq)
            publishConnectedStatus(fromFallback)
        }

        "ack" -> {
            val seq = msg.optLong("seq", 0L)
            prefs.updateLastSeqFor(fromFallback, seq)
        }

        "pong" -> {
            currentPeers = computeTotalPeers()
            val ts = msg.optLong("ts", 0L)
            if (ts > 0L) currentRttMs = maxOf(1L, System.currentTimeMillis() - ts)
            publishConnectedStatus(fromFallback)
        }

        "presence" -> {
            currentPeers = computeTotalPeers()
            learnLanRoutesFromMessage(msg, fromFallback)
            publishConnectedStatus(fromFallback)
        }
    }
}


internal fun SyncEngine.applyRemoteEnvelope(
    env: JSONObject,
    allowAutoWriteClipboard: Boolean,
    fromFallback: Boolean,
    fromLocalRelay: Boolean = false,
    sourceBaseUrlOverride: String? = null
): Boolean {
    val keys = activeKeys ?: return false
    val id = env.optString("id", "").trim()
    if (id.isEmpty()) return false
    val canonId = id.lowercase(Locale.ROOT)
    val seq = env.optLong("seq", 0L)
    if (!fromLocalRelay && sourceBaseUrlOverride == null) {
        prefs.updateLastSeqFor(fromFallback, seq)
    }

    // 严防自回环：实时推送跳过本机发出的事件；
    // 但历史追平阶段（hello/snapshot，allowAutoWriteClipboard=false）若本地尚未收录该条目，允许恢复展示手机曾发出的旧记录。
    val originDeviceId = env.optString("originDeviceId", "")
    val isFromSelf = originDeviceId == prefs.deviceId
    if (isFromSelf && (allowAutoWriteClipboard || SyncRepository.findById(id) != null)) return false

    val op = env.optString("op", "upsert")
    if (op == "delete") {
        val deleteKey = "$canonId#delete"
        synchronized(seenSet) {
            if (!seenSet.add(deleteKey)) return false
            seenKeys.addLast(deleteKey)
            if (seenKeys.size > 256) seenSet.remove(seenKeys.removeFirst())
        }
        val delTs = env.optLong("createdAt", System.currentTimeMillis()).takeIf { it > 0L } ?: System.currentTimeMillis()
        recordDeletedTombstone(id, delTs)
        SyncRepository.remove(id)
        if (!fromLocalRelay && hasLocalRelayRunning()) {
            SyncRuntime.getLocalRelayServer()?.publishLocalEnvelope(keys.roomID, keys.authToken, env)
        }
        if (!fromLocalRelay) {
            forwardEnvelopeToExtraLanPeers(env, keys, null, "", sourceBaseUrlOverride, originDeviceId)
        }
        return true
    }

    val encrypted = env.optBoolean("encrypted", true)
    val rawPayload = env.optString("payload", "")
    if (rawPayload.isEmpty()) return false

    val payloadJsonStr = runCatching {
        if (encrypted) AnShotCrypto.decryptStringBase64(rawPayload, keys.aesKeyBytes) else rawPayload
    }.getOrNull() ?: return false

    val data = runCatching { JSONObject(payloadJsonStr) }.getOrNull() ?: return false
    val now = System.currentTimeMillis()
    val createdAt = data.optLong("createdAtMs", env.optLong("createdAt", now))
    val lastUsedAt = data.optLong("lastUsedAtMs", createdAt)
    val envTs = maxOf(env.optLong("createdAt", 0L), lastUsedAt, createdAt)

    // 粘性墓碑防复活：重连 hello/snapshot 若带回本地已删除条目的旧 upsert，严格拦截并保留墓碑待 reconcile 回补
    if (recentDeletedAtMs.containsKey(canonId)) {
        return false
    }
    val existingById = SyncRepository.findById(id)
    if (existingById != null && envTs < maxOf(existingById.lastUsedAtMs, existingById.createdAtMs)) {
        return false
    }

    // 跨通道语义内容指纹去重（对解密后明文 JSON 做摘要，ID 归一化小写）：
    // 同毫秒内修改置顶/收藏不会撞车；同一事件从局域网多节点与备用通道到达 100% 精准去重。
    val payloadDigest = SyncDeduplicator.textDigest(payloadJsonStr)
    val dedupKey = "$canonId#$op#$payloadDigest"
    synchronized(seenSet) {
        if (!seenSet.add(dedupKey)) return false
        seenKeys.addLast(dedupKey)
        if (seenKeys.size > 256) seenSet.remove(seenKeys.removeFirst())
    }

    val kind = data.optString("kind", if (env.optString("blobId", "").isNotEmpty()) "image" else "text")
    val text = data.optString("textContent", "")
    val title = data.optString("title", "").ifEmpty { text.take(80) }
    val source = data.optString("sourceAppName", env.optString("originDeviceName", "远端设备"))
    val blobId = data.optString("blobId", env.optString("blobId", ""))
    val imageMime = data.optString("imageMime", env.optString("contentType", "image/jpeg"))
    recordSyncedTimestamp(id, envTs)

    val textDigest = if (kind != "image" && text.isNotEmpty()) SyncDeduplicator.textDigest(text) else ""
    if (textDigest.isNotEmpty()) {
        SyncDeduplicator.recordRemoteContent(textDigest, isLatest = allowAutoWriteClipboard)
    }
    val remoteContentHash = data.optString("contentHash", "")
    val isOnlyPinFavUpdate = existingById != null &&
        existingById.kind == kind &&
        (existingById.textContent == text && existingById.blobId == blobId) &&
        (existingById.isPinned != data.optBoolean("isPinned", false) ||
            existingById.isFavorite != data.optBoolean("isFavorite", false))
    val shouldAutoWrite = allowAutoWriteClipboard && !isOnlyPinFavUpdate

    val item = SyncedItem(
        id = existingById?.id ?: id,
        seq = seq,
        kind = kind,
        title = title,
        textContent = text,
        sourceAppName = source,
        colorHex = data.optString("colorHex", ""),
        blobId = blobId,
        imageMime = imageMime,
        localImagePath = null,
        isPinned = data.optBoolean("isPinned", false),
        isFavorite = data.optBoolean("isFavorite", false),
        createdAtMs = createdAt,
        lastUsedAtMs = lastUsedAt,
        contentDigest = textDigest,
        secondaryDigest = if (kind == "image" && remoteContentHash.isNotEmpty()) "raw:$remoteContentHash" else ""
    )
    SyncRepository.upsert(item)

    // 去中心化镜像：收到对等节点发来的文本或删除时同步广播给连入本机的其他局域网节点（含 Web / iPhone）及其他多节点网格
    if (!fromLocalRelay && kind != "image") {
        if (hasLocalRelayRunning()) {
            SyncRuntime.getLocalRelayServer()?.let { relay ->
                relay.publishLocalEnvelope(keys.roomID, keys.authToken, env)
                if (prefs.allowShortcutLatestSync && text.isNotEmpty()) {
                    relay.updateShortcutLatest(keys.roomID, keys.authToken, "text/plain; charset=utf-8", text.toByteArray(Charsets.UTF_8))
                }
            }
        }
        if (extraLanPeers.isNotEmpty()) {
            forwardEnvelopeToExtraLanPeers(env, keys, null, "", sourceBaseUrlOverride, originDeviceId)
        }
    }

    if (kind == "image" && blobId.isNotEmpty() && prefs.syncImages) {
        val existingImageFile = existingById?.localImagePath?.let { File(it) }?.takeIf { it.exists() }
        if (existingImageFile != null && existingById.blobId == blobId) {
            if (shouldAutoWrite) {
                ClipboardBridge.writeRemoteImage(appContext, existingImageFile, existingById.contentDigest)
            }
        } else if (fromLocalRelay) {
            loadLocalRelayBlobAsync(item.id, blobId, encrypted, imageMime, keys, shouldAutoWrite, remoteContentHash)
        } else {
            downloadBlobAsync(
                itemId = item.id,
                blobId = blobId,
                encrypted = encrypted,
                mime = imageMime,
                keys = keys,
                autoWriteClipboard = shouldAutoWrite,
                fromFallback = fromFallback,
                remoteContentHash = remoteContentHash,
                mirrorEnvelopeToLocalRelay = if (hasLocalRelayRunning()) env else null,
                originDeviceId = originDeviceId,
                sourceBaseUrlOverride = sourceBaseUrlOverride,
                mirrorEnvelopeToExtraPeers = if (extraLanPeers.isNotEmpty()) env else null
            )
        }
    } else if (shouldAutoWrite && text.isNotEmpty()) {
        // 收到 Mac/其他端实时推送的文本，立刻写入 Android 系统剪贴板，切回任意 App 直接粘贴！
        ClipboardBridge.writeRemoteText(appContext, text)
    }
    return true
}

internal fun SyncEngine.loadLocalRelayBlobAsync(
    itemId: String,
    blobId: String,
    encrypted: Boolean,
    mime: String,
    keys: AnShotCrypto.DerivedKeys,
    autoWriteClipboard: Boolean,
    remoteContentHash: String = ""
) {
    ioExecutor.execute {
        runCatching {
            val raw = SyncRuntime.getLocalRelayServer()?.readLocalBlob(keys.roomID, blobId) ?: return@execute
            val plain = if (encrypted) AnShotCrypto.decrypt(raw, keys.aesKeyBytes) else raw
            val ext = if (mime.contains("png", true)) "png" else "jpg"
            val outFile = File(imageCacheDir, "$blobId.$ext")
            outFile.writeBytes(plain)
            val imgDigest = SyncDeduplicator.imageBytesDigest(plain)
            val secondary = if (remoteContentHash.isNotEmpty()) "raw:$remoteContentHash" else ""
            SyncDeduplicator.recordRemoteContent(imgDigest, isLatest = autoWriteClipboard)
            SyncRepository.attachLocalImage(itemId, outFile.absolutePath, imgDigest, secondary)
            if (autoWriteClipboard) {
                ClipboardBridge.writeRemoteImage(appContext, outFile, imgDigest)
            }
        }
    }
}

internal fun SyncEngine.downloadBlobAsync(
    itemId: String,
    blobId: String,
    encrypted: Boolean,
    mime: String,
    keys: AnShotCrypto.DerivedKeys,
    autoWriteClipboard: Boolean,
    fromFallback: Boolean,
    remoteContentHash: String = "",
    mirrorEnvelopeToLocalRelay: JSONObject? = null,
    originDeviceId: String = "",
    sourceBaseUrlOverride: String? = null,
    mirrorEnvelopeToExtraPeers: JSONObject? = null
) {
    val baseUrl = sourceBaseUrlOverride ?: activeBaseUrl(fromFallback)
    if (baseUrl.isEmpty()) return
    val key = if (sourceBaseUrlOverride != null) "" else activeAccessKey(fromFallback)
    discoveryExecutor.execute {
        runCatching {
            var raw: ByteArray? = null
            // 数据面同 Wi-Fi 大图直拉加速：必须先过 /healthz HMAC roomProof + deviceId 验签才发带凭据直拉请求，严防跨同名子网泄露 authToken
            if (sourceBaseUrlOverride == null && isServerCentricMode() && originDeviceId.isNotEmpty() &&
                LanDiscoveryHelper.isWifiTransportActive(appContext)
            ) {
                val localWifiIp = LanDiscoveryHelper.detectLocalWifiIPv4()
                val candidateLanUrls = peerLanEndpointsByDeviceId[originDeviceId].orEmpty()
                    .filter { LanDiscoveryHelper.isSamePrivateSubnet(LanDiscoveryHelper.extractHost(it), localWifiIp) }
                    .take(2)
                for (lanUrl in candidateLanUrls) {
                    if (!verifyPeerLanRoomProof(lanUrl, originDeviceId, keys)) continue
                    val fastBytes = downloadRawBlobFastLan(lanUrl, keys, blobId)
                    if (fastBytes != null && fastBytes.isNotEmpty()) {
                        raw = fastBytes
                        break
                    }
                }
            }
            if (raw == null) {
                val req = Request.Builder()
                    .url("$baseUrl/api/v1/blobs/$blobId")
                    .applyAuthHeaders(keys, key)
                    .build()
                httpClientForUrl(baseUrl).newCall(req).execute().use { resp ->
                    if (resp.isSuccessful) {
                        raw = resp.body?.bytes()
                    }
                }
            }
            val finalRaw = raw ?: return@execute
            val plain = if (encrypted) AnShotCrypto.decrypt(finalRaw, keys.aesKeyBytes) else finalRaw
            val ext = if (mime.contains("png", true)) "png" else "jpg"
            val outFile = File(imageCacheDir, "$blobId.$ext")
            outFile.writeBytes(plain)
            val imgDigest = SyncDeduplicator.imageBytesDigest(plain)
            val secondary = if (remoteContentHash.isNotEmpty()) "raw:$remoteContentHash" else ""
            SyncDeduplicator.recordRemoteContent(imgDigest, isLatest = autoWriteClipboard)
            SyncRepository.attachLocalImage(itemId, outFile.absolutePath, imgDigest, secondary)
            if (mirrorEnvelopeToLocalRelay != null && hasLocalRelayRunning()) {
                SyncRuntime.getLocalRelayServer()?.let { relay ->
                    relay.saveLocalBlob(keys.roomID, keys.authToken, blobId, finalRaw)
                    relay.publishLocalEnvelope(keys.roomID, keys.authToken, mirrorEnvelopeToLocalRelay)
                    if (prefs.allowShortcutLatestSync) {
                        relay.updateShortcutLatest(keys.roomID, keys.authToken, mime.ifEmpty { "image/jpeg" }, plain)
                    }
                }
            }
            if (mirrorEnvelopeToExtraPeers != null && extraLanPeers.isNotEmpty()) {
                forwardEnvelopeToExtraLanPeers(
                    env = mirrorEnvelopeToExtraPeers,
                    keys = keys,
                    encryptedBlob = finalRaw,
                    blobId = blobId,
                    excludeBaseUrl = sourceBaseUrlOverride,
                    excludeOriginDeviceId = originDeviceId
                )
            }
            if (autoWriteClipboard) {
                ClipboardBridge.writeRemoteImage(appContext, outFile, imgDigest)
            }
        }
    }
}

internal fun SyncEngine.transmitEnvelope(env: JSONObject, keys: AnShotCrypto.DerivedKeys): Boolean {
    val localOk = if (hasLocalRelayRunning()) {
        SyncRuntime.getLocalRelayServer()?.publishLocalEnvelope(keys.roomID, keys.authToken, env) == true
    } else {
        false
    }
    var extraOk = false
    if (extraLanPeers.isNotEmpty()) {
        val pushText = JSONObject().put("type", "push").put("item", env).toString()
        for (peer in extraLanPeers.values) {
            val pws = peer.ws
            if (peer.opened && pws != null && pws.send(pushText)) {
                extraOk = true
            }
        }
    }
    val currentWs = ws
    val staleThresholdMs = if (isScreenInteractive) {
        SyncEngine.STALE_SOCKET_INTERACTIVE_MS
    } else {
        SyncEngine.STALE_SOCKET_IDLE_MS
    }
    val socketFresh = wsOpened &&
        (lastInboundAtMs == 0L || (System.currentTimeMillis() - lastInboundAtMs) < staleThresholdMs)
    if (currentWs != null && socketFresh &&
        currentWs.send(JSONObject().put("type", "push").put("item", env).toString())
    ) {
        return true
    }
    if (wsOpened && !socketFresh) {
        // 疑似休眠后的半开僵尸长连接：本次直走 HTTP POST 确认真实送达，同时异步触发 4s 探活自愈
        onDeviceAwake()
    }
    if (serverLanFailoverActive) {
        return localOk || extraOk
    }
    val baseUrl = activeBaseUrl()
    val outboundOk = if (baseUrl.isNotEmpty()) {
        val req = Request.Builder()
            .url("$baseUrl/api/v1/items")
            .post(env.toString().toRequestBody("application/json; charset=utf-8".toMediaType()))
            .applyAuthHeaders(keys, activeAccessKey())
            .build()
        runCatching { httpClientForUrl(baseUrl).newCall(req).execute().use { it.isSuccessful } }.getOrDefault(false)
    } else {
        false
    }
    return outboundOk || localOk || extraOk
}

// ── Manifest 差集对账 / 同 Wi-Fi 大图竞速 / 多节点局域网网格 & 自动断网兜底 ──

internal fun SyncEngine.recordDeletedTombstone(itemId: String, timestampMs: Long) {
    val clean = itemId.trim()
    if (clean.isEmpty()) return
    val canon = clean.lowercase(Locale.ROOT)
    val prevTs = recentDeletedAtMs[canon]?.second ?: 0L
    recentDeletedAtMs[canon] = clean to maxOf(prevTs, timestampMs)
    recordSyncedTimestamp(clean, timestampMs)
    if (recentDeletedAtMs.size > 128) {
        val oldest = recentDeletedAtMs.entries.sortedBy { it.value.second }.take(recentDeletedAtMs.size - 96)
        for ((k, _) in oldest) recentDeletedAtMs.remove(k)
    }
}

internal fun SyncEngine.recordSyncedTimestamp(itemId: String, timestampMs: Long) {
    val canon = itemId.trim().lowercase(Locale.ROOT)
    if (canon.isEmpty() || timestampMs <= 0L) return
    val prev = syncedTimestampById[canon] ?: 0L
    if (timestampMs > prev) {
        syncedTimestampById[canon] = timestampMs
    }
    if (syncedTimestampById.size > 256) {
        val keepKeys = HashSet<String>(recentDeletedAtMs.keys)
        SyncRepository.snapshot().forEach { keepKeys.add(it.id.trim().lowercase(Locale.ROOT)) }
        keepKeys.add(canon)
        val removable = syncedTimestampById.entries
            .filter { it.key !in keepKeys }
            .sortedBy { it.value }
        for ((k, _) in removable.take(maxOf(0, syncedTimestampById.size - 192))) {
            syncedTimestampById.remove(k)
        }
    }
}

internal fun SyncEngine.buildLocalManifestJsonArray(): JSONArray {
    val arr = JSONArray()
    val activeCanonIds = HashSet<String>()
    val items = SyncRepository.snapshot().take(64)
    for (item in items) {
        if (item.kind == "image" && !prefs.syncImages) continue
        activeCanonIds.add(item.id.trim().lowercase(Locale.ROOT))
    }
    // 删除墓碑按时间倒序前置（最多 32 条），防止被活跃条目挤出 64 条回补上限
    val sortedTombstones = recentDeletedAtMs.entries
        .filter { it.key !in activeCanonIds }
        .sortedByDescending { it.value.second }
        .take(32)
    for ((_, pair) in sortedTombstones) {
        arr.put(
            JSONObject()
                .put("id", pair.first)
                .put("updatedAt", pair.second)
                .put("op", "delete")
        )
    }
    for (item in items) {
        if (item.kind == "image" && !prefs.syncImages) continue
        val canon = item.id.trim().lowercase(Locale.ROOT)
        val ts = maxOf(item.lastUsedAtMs, item.createdAtMs, syncedTimestampById[canon] ?: 0L)
        arr.put(
            JSONObject()
                .put("id", item.id)
                .put("updatedAt", ts)
                .put("op", "upsert")
        )
    }
    return arr
}

internal fun SyncEngine.sendManifest(targetWs: WebSocket) {
    val msg = JSONObject()
        .put("type", "manifest")
        .put("manifest", buildLocalManifestJsonArray())
    targetWs.send(msg.toString())
}

internal fun SyncEngine.handleReconcileMissingIds(
    missingIds: JSONArray,
    targetWs: WebSocket,
    targetBaseUrl: String,
    targetAccessKey: String
) {
    val keys = activeKeys ?: return
    val wanted = ArrayList<String>(minOf(missingIds.length(), 64))
    for (i in 0 until minOf(missingIds.length(), 64)) {
        val id = missingIds.optString(i, "").trim()
        if (id.isNotEmpty()) wanted.add(id)
    }
    if (wanted.isEmpty()) return
    discoveryExecutor.execute {
        if (!running) return@execute
        val byCanonId = HashMap<String, SyncedItem>()
        for (item in SyncRepository.snapshot()) {
            byCanonId[item.id.trim().lowercase(Locale.ROOT)] = item
        }
        var uploadedImages = 0
        for (rawId in wanted) {
            if (!running) break
            val canonId = rawId.lowercase(Locale.ROOT)
            val item = byCanonId[canonId]
            if (item != null) {
                val ts = maxOf(item.lastUsedAtMs, item.createdAtMs, syncedTimestampById[canonId] ?: 0L)
                if (item.kind == "image") {
                    if (!prefs.syncImages || uploadedImages >= 4 || targetBaseUrl.isEmpty()) continue
                    val imgFile = item.localImagePath?.let { File(it) }?.takeIf { it.isFile && it.length() > 0L } ?: continue
                    val plainBytes = runCatching { imgFile.readBytes() }.getOrNull() ?: continue
                    val encBlob = runCatching { AnShotCrypto.encrypt(plainBytes, keys.aesKeyBytes) }.getOrNull() ?: continue
                    val blobId = item.blobId.ifEmpty { "and-${UUID.randomUUID().toString().replace("-", "").take(20)}" }
                    if (!uploadBlobToUrl(targetBaseUrl, targetAccessKey, keys, blobId, encBlob)) continue
                    uploadedImages++
                    val rawSha256 = SyncDeduplicator.rawBytesSha256(plainBytes)
                    val payload = JSONObject()
                        .put("v", 1)
                        .put("id", item.id)
                        .put("kind", "image")
                        .put("title", item.title.ifEmpty { "图片" })
                        .put("sourceAppName", item.sourceAppName.ifEmpty { prefs.deviceName })
                        .put("imageMime", item.imageMime.ifEmpty { "image/jpeg" })
                        .put("blobId", blobId)
                        .put("contentHash", rawSha256)
                        .put("isPinned", item.isPinned)
                        .put("isFavorite", item.isFavorite)
                        .put("createdAtMs", item.createdAtMs)
                        .put("lastUsedAtMs", ts)
                    val encPayload = runCatching { AnShotCrypto.encryptStringBase64(payload.toString(), keys.aesKeyBytes) }.getOrNull() ?: continue
                    val env = JSONObject()
                        .put("id", item.id)
                        .put("room", keys.roomID)
                        .put("originDeviceId", prefs.deviceId)
                        .put("originDeviceName", prefs.deviceName)
                        .put("platform", "android")
                        .put("op", "upsert")
                        .put("encrypted", true)
                        .put("payload", encPayload)
                        .put("blobId", blobId)
                        .put("blobSize", encBlob.size)
                        .put("contentType", item.imageMime.ifEmpty { "image/jpeg" })
                        .put("createdAt", ts)
                    targetWs.send(JSONObject().put("type", "push").put("item", env).toString())
                } else {
                    val payload = JSONObject()
                        .put("v", 1)
                        .put("id", item.id)
                        .put("kind", item.kind)
                        .put("title", item.title)
                        .put("textContent", item.textContent)
                        .put("sourceAppName", item.sourceAppName.ifEmpty { prefs.deviceName })
                        .put("colorHex", item.colorHex)
                        .put("contentHash", item.contentDigest)
                        .put("isPinned", item.isPinned)
                        .put("isFavorite", item.isFavorite)
                        .put("createdAtMs", item.createdAtMs)
                        .put("lastUsedAtMs", ts)
                    val encPayload = runCatching { AnShotCrypto.encryptStringBase64(payload.toString(), keys.aesKeyBytes) }.getOrNull() ?: continue
                    val env = JSONObject()
                        .put("id", item.id)
                        .put("room", keys.roomID)
                        .put("originDeviceId", prefs.deviceId)
                        .put("originDeviceName", prefs.deviceName)
                        .put("platform", "android")
                        .put("op", "upsert")
                        .put("encrypted", true)
                        .put("payload", encPayload)
                        .put("createdAt", ts)
                    targetWs.send(JSONObject().put("type", "push").put("item", env).toString())
                }
            } else {
                val delPair = recentDeletedAtMs[canonId]
                if (delPair != null) {
                    val env = JSONObject()
                        .put("id", delPair.first)
                        .put("room", keys.roomID)
                        .put("originDeviceId", prefs.deviceId)
                        .put("originDeviceName", prefs.deviceName)
                        .put("platform", "android")
                        .put("op", "delete")
                        .put("encrypted", false)
                        .put("payload", "")
                        .put("createdAt", delPair.second)
                    targetWs.send(JSONObject().put("type", "push").put("item", env).toString())
                }
            }
        }
    }
}


internal fun SyncEngine.uploadBlobToUrl(
    baseUrl: String,
    accessKey: String,
    keys: AnShotCrypto.DerivedKeys,
    blobId: String,
    encryptedBlob: ByteArray,
    fastLanTimeout: Boolean = false
): Boolean {
    val req = Request.Builder()
        .url("$baseUrl/api/v1/blobs/$blobId")
        .put(encryptedBlob.toRequestBody("application/octet-stream".toMediaType()))
        .applyAuthHeaders(keys, accessKey)
        .build()
    val effectiveClient = if (fastLanTimeout) {
        fastLanClientForUrl(baseUrl)
    } else {
        httpClientForUrl(baseUrl)
    }
    return runCatching { effectiveClient.newCall(req).execute().use { it.isSuccessful } }.getOrDefault(false)
}

internal fun SyncEngine.downloadRawBlobFastLan(
    lanBaseUrl: String,
    keys: AnShotCrypto.DerivedKeys,
    blobId: String
): ByteArray? {
    val req = Request.Builder()
        .url("$lanBaseUrl/api/v1/blobs/$blobId")
        .applyAuthHeaders(keys, "")
        .build()
    val fastClient = fastLanClientForUrl(lanBaseUrl)
    return runCatching {
        fastClient.newCall(req).execute().use { resp ->
            if (resp.isSuccessful) resp.body?.bytes() else null
        }
    }.getOrNull()
}

internal fun SyncEngine.prepushBlobToSameSubnetPeers(
    keys: AnShotCrypto.DerivedKeys,
    blobId: String,
    encryptedBlob: ByteArray
) {
    val localWifiIp = LanDiscoveryHelper.detectLocalWifiIPv4() ?: return
    val targets = ArrayList<Pair<String, String>>()
    for ((devId, urls) in peerLanEndpointsByDeviceId) {
        val sameSubnet = urls.firstOrNull {
            LanDiscoveryHelper.isSamePrivateSubnet(LanDiscoveryHelper.extractHost(it), localWifiIp)
        }
        if (sameSubnet != null && targets.none { it.second == sameSubnet }) {
            targets.add(devId to sameSubnet)
            if (targets.size >= 2) break
        }
    }
    for ((devId, lanUrl) in targets) {
        if (!verifyPeerLanRoomProof(lanUrl, devId, keys)) continue
        uploadBlobToUrl(lanUrl, "", keys, blobId, encryptedBlob, fastLanTimeout = true)
    }
}


/**
 * 同步更新服务端/本机中继的快捷指令最新快照（仅驻留内存最新 1 条），
 * 使得不使用 Mac 时，iPhone 通过官方「anShot 同步」快捷指令也能直接拉取 Android 刚复制的文本与图片。
 */
internal fun SyncEngine.publishShortcutLatestSnapshot(
    keys: AnShotCrypto.DerivedKeys,
    contentType: String,
    body: ByteArray
) {
    if (body.isEmpty()) return
    if (hasLocalRelayRunning()) {
        SyncRuntime.getLocalRelayServer()?.updateShortcutLatest(keys.roomID, keys.authToken, contentType, body)
    }
    // 服务器断网自动兜底或未建立主连接时跳过向不可达中心服务器同步 PUT，避免阻塞 5s 拖垮推送回调
    if (serverLanFailoverActive || !wsOpened) return
    val base = activeBaseUrl()
    if (base.isEmpty()) return
    discoveryExecutor.execute {
        runCatching {
            val req = Request.Builder()
                .url("$base/api/v1/shortcuts/latest")
                .put(body.toRequestBody(contentType.toMediaType()))
                .applyAuthHeaders(keys, activeAccessKey())
                .build()
            httpClientForUrl(base).newCall(req).execute().close()
        }
    }
}


internal data class CompressedImage(val bytes: ByteArray, val width: Int, val height: Int)

internal fun SyncEngine.compressImageUri(uri: Uri): CompressedImage? {
    val boundsOpts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    appContext.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, boundsOpts) }
    val srcW = boundsOpts.outWidth
    val srcH = boundsOpts.outHeight
    if (srcW <= 0 || srcH <= 0) return null

    val exifOrientation = runCatching {
        appContext.contentResolver.openInputStream(uri)?.use { input ->
            ExifInterface(input).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        } ?: ExifInterface.ORIENTATION_NORMAL
    }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)

    var sample = 1
    while (maxOf(srcW / sample, srcH / sample) > 1600) sample *= 2
    val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sample }
    val decoded = appContext.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, decodeOpts) }
        ?: return null

    val upright = applyExifOrientation(decoded, exifOrientation)
    return try {
        val baos = ByteArrayOutputStream(64 * 1024)
        upright.compress(Bitmap.CompressFormat.JPEG, 84, baos)
        CompressedImage(baos.toByteArray(), upright.width, upright.height)
    } finally {
        if (upright !== decoded) decoded.recycle()
        upright.recycle()
    }
}

internal fun SyncEngine.applyExifOrientation(src: Bitmap, orientation: Int): Bitmap {
    val matrix = Matrix()
    when (orientation) {
        ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
        ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
        ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
        ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
        ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
        ExifInterface.ORIENTATION_TRANSPOSE -> {
            matrix.postRotate(90f)
            matrix.postScale(-1f, 1f)
        }
        ExifInterface.ORIENTATION_TRANSVERSE -> {
            matrix.postRotate(270f)
            matrix.postScale(-1f, 1f)
        }
        else -> return src
    }
    return runCatching {
        Bitmap.createBitmap(src, 0, 0, src.width, src.height, matrix, true)
    }.getOrDefault(src)
}
