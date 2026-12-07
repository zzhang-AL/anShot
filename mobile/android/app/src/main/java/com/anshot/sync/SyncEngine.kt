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
import java.net.URLEncoder
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/**
 * Android 端极低内存 WebSocket 实时加密同步引擎。
 *
 * - 关闭 OkHttp 磁盘/内存缓存，图片加密 Blob 直接流式落盘后释放字节数组；
 * - 收到远端事件瞬间解密并按偏好直接写入手机系统剪贴板；
 * - 本机复制内容毫秒级加密上行推送至 Mac 与其他在线设备。
 */
class SyncEngine(private val appContext: Context) {

    private val prefs = SyncPrefs(appContext)
    // 图片持久化至私有 filesDir/sync_images，避免覆盖升级或系统清理 cacheDir 导致历史图片丢失（仍受 50 条上限淘汰控制）
    private val imageCacheDir = File(appContext.filesDir, "sync_images").apply { mkdirs() }

    init {
        SyncRepository.attachStorage(File(appContext.filesDir, "sync_history.json"))
        SyncDeduplicator.attachPersistence(object : SyncDeduplicator.StatePersistence {
            override fun load(): SyncDeduplicator.PersistedState = prefs.loadDeduplicatorState()
            override fun save(state: SyncDeduplicator.PersistedState) = prefs.saveDeduplicatorState(state)
        })
    }

    // 极精简 OkHttp 配置：单条短保活空闲连接 + 可自动归零的瘦身线程池，最大化压低常驻内存与线程栈
    private val okHttpExecutor = ThreadPoolExecutor(
        0,
        3,
        15L,
        TimeUnit.SECONDS,
        SynchronousQueue()
    )

    private val client = OkHttpClient.Builder()
        .cache(null)
        .connectionPool(ConnectionPool(1, 30, TimeUnit.SECONDS))
        .dispatcher(Dispatcher(okHttpExecutor).apply {
            maxRequests = 4
            maxRequestsPerHost = 2
        })
        .connectTimeout(5, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .pingInterval(25, TimeUnit.SECONDS)
        .build()

    private val lanClientCacheLock = Any()
    private var cachedLanNetwork: android.net.Network? = null
    private var cachedLocalWifiIp: String? = null
    private var cachedLanClient: OkHttpClient? = null
    private var cachedLanRouteAtMs: Long = 0L

    private fun invalidateLanClientCache() {
        synchronized(lanClientCacheLock) {
            cachedLanNetwork = null
            cachedLocalWifiIp = null
            cachedLanClient = null
            cachedLanRouteAtMs = 0L
        }
    }

    /**
     * 为同网段局域网直连按需复用共享线程池与连接池的 Wi-Fi 专用客户端，
     * 既能穿透全局代理（Clash/V2Ray）与双网加速，又不影响异地 VPN 跨网段或公网自部署连接。
     * 内置 5 秒网络拓扑缓存并在网络变化时即时失效，避免每次请求重复枚举内核网卡、发 Binder IPC 与重建 OkHttpClient。
     */
    private fun clientForUrl(baseUrl: String): OkHttpClient {
        if (isLocalHostMode() || !LanDiscoveryHelper.isPrivateLanUrl(baseUrl)) return client
        val host = LanDiscoveryHelper.extractHost(baseUrl) ?: return client
        if (host == "127.0.0.1" || host == "localhost" || host == "::1") return client
        val now = System.currentTimeMillis()
        val (wifiIp, lanClient) = synchronized(lanClientCacheLock) {
            if (now - cachedLanRouteAtMs > 5_000L) {
                val freshWifiIp = LanDiscoveryHelper.detectLocalWifiIPv4()
                val freshNet = if (freshWifiIp != null) LanDiscoveryHelper.findActiveLanNetwork(appContext) else null
                if (freshNet != cachedLanNetwork) {
                    cachedLanNetwork = freshNet
                    cachedLanClient = if (freshNet != null) {
                        runCatching { client.newBuilder().socketFactory(freshNet.socketFactory).build() }.getOrNull()
                    } else {
                        null
                    }
                }
                cachedLocalWifiIp = freshWifiIp
                cachedLanRouteAtMs = now
            }
            cachedLocalWifiIp to cachedLanClient
        }
        if (wifiIp == null || lanClient == null) return client
        return if (LanDiscoveryHelper.isSamePrivateSubnet(host, wifiIp)) lanClient else client
    }

    private val scheduler = ScheduledThreadPoolExecutor(1).apply {
        setKeepAliveTime(30L, TimeUnit.SECONDS)
        allowCoreThreadTimeOut(true)
        removeOnCancelPolicy = true
    }
    private val ioExecutor = ThreadPoolExecutor(
        0,
        1,
        20L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ).apply {
        allowCoreThreadTimeOut(true)
    }

    @Volatile
    private var ws: WebSocket? = null

    @Volatile
    private var wsOpened = false

    @Volatile
    private var lastKnownWifiActive: Boolean? = null

    @Volatile
    private var running = false

    @Volatile
    private var activeKeys: AnShotCrypto.DerivedKeys? = null

    @Volatile
    private var reconnectAttempt = 0

    @Volatile
    private var currentPeers = 1

    @Volatile
    private var currentRttMs: Long? = null

    @Volatile
    private var lanDiscoveryInFlight = false

    @Volatile
    private var lastLanDiscoveryAtMs = 0L

    @Volatile
    private var usingFallback = false

    @Volatile
    private var lanFailbackProbeInFlight = false

    @Volatile
    private var lastLanFailbackProbeAtMs = 0L

    private fun isLocalHostMode(): Boolean =
        prefs.localHostEnabled && SyncRuntime.activeLocalHostPort > 0

    private fun hasFallbackConfigured(): Boolean {
        if (isLocalHostMode()) return false
        return prefs.fallbackServerUrl.isNotBlank() && prefs.fallbackServerUrl != prefs.serverUrl
    }

    private fun activeBaseUrl(useFallbackOverride: Boolean = usingFallback): String {
        if (isLocalHostMode()) {
            return "http://127.0.0.1:${SyncRuntime.activeLocalHostPort}"
        }
        return if (useFallbackOverride && hasFallbackConfigured()) prefs.fallbackServerUrl else prefs.serverUrl
    }

    private fun activeAccessKey(useFallbackOverride: Boolean = usingFallback): String {
        if (isLocalHostMode()) return ""
        return if (useFallbackOverride && hasFallbackConfigured()) prefs.fallbackAccessKey else prefs.accessKey
    }

    private fun activeRouteLabel(useFallbackOverride: Boolean = usingFallback): String {
        if (isLocalHostMode()) return "本机主机"
        if (!hasFallbackConfigured()) {
            return if (LanDiscoveryHelper.isTailscaleUrl(prefs.serverUrl)) "Tailscale" else ""
        }
        return if (useFallbackOverride) {
            if (LanDiscoveryHelper.isTailscaleUrl(prefs.fallbackServerUrl)) "Tailscale兜底" else "自部署兜底"
        } else {
            "局域网"
        }
    }

    /** 当前实际通道的结构化表达（UI 层据此取词，不解析 label）。 */
    private fun activeChannel(useFallbackOverride: Boolean = usingFallback): SyncChannel {
        if (isLocalHostMode()) return SyncChannel.LOCAL_HOST
        if (!hasFallbackConfigured()) {
            return when {
                LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl) -> SyncChannel.LAN
                LanDiscoveryHelper.isTailscaleUrl(prefs.serverUrl) -> SyncChannel.TAILSCALE
                prefs.serverUrl.isNotBlank() -> SyncChannel.FALLBACK_SELF_HOSTED
                else -> SyncChannel.UNKNOWN
            }
        }
        return if (useFallbackOverride) {
            if (LanDiscoveryHelper.isTailscaleUrl(prefs.fallbackServerUrl)) {
                SyncChannel.TAILSCALE
            } else {
                SyncChannel.FALLBACK_SELF_HOSTED
            }
        } else {
            SyncChannel.LAN
        }
    }

    private var heartbeatFuture: ScheduledFuture<*>? = null
    private var reconnectFuture: ScheduledFuture<*>? = null
    private val seenKeys = ArrayDeque<String>()
    private val seenSet = HashSet<String>()

    @Synchronized
    fun start() {
        if (!prefs.isEnabled || !prefs.isConfigured) {
            stop()
            SyncRepository.updateStatus(
                SyncStatus(false, "未配置或未开启", state = SyncState.IDLE)
            )
            return
        }
        stopInternal(resetStatus = false)
        running = true
        reconnectAttempt = 0
        activeKeys = AnShotCrypto.deriveKeys(prefs.passphrase)
        // 若配置了局域网 + 跨网兜底，纯 5G 蜂窝网络下跳过局域网等待直接秒连兜底地址；Wi-Fi 下优先局域网直连。
        usingFallback = hasFallbackConfigured() &&
            LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl) &&
            !LanDiscoveryHelper.isWifiTransportActive(appContext)
        openWebSocket()
    }

    @Synchronized
    fun stop() {
        stopInternal(resetStatus = true)
    }

    /**
     * 后台内存主动收紧：驱逐闲置 HTTP Socket（不影响活跃 WebSocket 长连接）、修剪去重集合并清理磁盘孤儿缓存图。
     */
    fun trimMemory() {
        runCatching { client.connectionPool.evictAll() }
        synchronized(seenSet) {
            while (seenKeys.size > 96) {
                seenSet.remove(seenKeys.removeFirst())
            }
        }
        ioExecutor.execute {
            runCatching { pruneOrphanImageFiles() }
        }
    }

    private fun pruneOrphanImageFiles() {
        val activePaths = SyncRepository.activeImagePaths()
        val files = imageCacheDir.listFiles() ?: return
        val cutoff = System.currentTimeMillis() - 10 * 60_000L
        for (f in files) {
            if (f.absolutePath !in activePaths && f.lastModified() < cutoff) {
                runCatching { f.delete() }
            }
        }
    }

    fun triggerSyncNow() {
        val currentWs = ws
        if (currentWs != null && wsOpened && running) {
            val useFb = usingFallback && hasFallbackConfigured()
            // 若本地仓库为空（如从旧版无持久化版本升级而来），以 since=0 自动拉取房间全量最新历史
            val effectiveSince = if (SyncRepository.isEmpty()) 0L else prefs.lastSeqFor(useFb)
            sendJson(JSONObject().put("type", "sync").put("since", effectiveSince))
            sendJson(JSONObject().put("type", "ping").put("ts", System.currentTimeMillis()))
            if (useFb && LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl) && LanDiscoveryHelper.isWifiTransportActive(appContext)) {
                probeLanFailbackIfNeeded(force = true)
            }
        } else if (running) {
            reconnectAttempt = 0
            // 用户手动点击重连/刷新或回到前台唤醒时，重置局域网发现冷却；
            // 若在 Wi-Fi 下且主地址为局域网，直接多路由并发寻回 Mac，避免卡死在过期旧 IP 的 TCP 超时中。
            lastLanDiscoveryAtMs = 0L
            val primaryIsLan = LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)
            val hasWifi = LanDiscoveryHelper.isWifiTransportActive(appContext)
            if (!isLocalHostMode() && primaryIsLan && hasWifi) {
                if (!lanDiscoveryInFlight) {
                    reconnectFuture?.cancel(false)
                    reconnectFuture = null
                    ws?.cancel()
                    ws = null
                    wsOpened = false
                    usingFallback = false
                    triggerLanAutoDiscoveryAsync(
                        fallbackDelaySec = 2L,
                        reason = "正在重连局域网",
                        fallbackOnMiss = hasFallbackConfigured(),
                        errorCode = SyncErrorCode.NETWORK
                    )
                }
                return
            }
            usingFallback = hasFallbackConfigured() && primaryIsLan && !hasWifi
            openWebSocket()
        }
    }

    fun onNetworkAvailable() = onNetworkChanged()

    fun onNetworkChanged() {
        if (!running) return
        val hasWifi = LanDiscoveryHelper.isWifiTransportActive(appContext)
        onNetworkCapabilitiesChanged(hasWifi, wifiJustConnected = false)
    }

    fun onNetworkCapabilitiesChanged(hasWifi: Boolean, wifiJustConnected: Boolean = false) {
        if (!running) return
        invalidateLanClientCache()
        val previousWifi = lastKnownWifiActive
        lastKnownWifiActive = hasWifi
        val becameWifi = wifiJustConnected || (previousWifi == false && hasWifi)
        val primaryIsLan = LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)
        val hasFallback = hasFallbackConfigured()

        if (ws == null || !wsOpened) {
            // 若已有一条半开握手在跑但并非刚切入 Wi-Fi，避免连续的 onCapabilitiesChanged 回调打断正常握手
            if (ws != null && !wsOpened && !becameWifi) {
                return
            }
            reconnectAttempt = 0
            if (becameWifi) {
                lastLanDiscoveryAtMs = 0L
            }
            if (!isLocalHostMode() && primaryIsLan && hasWifi && (becameWifi || shouldRunLanAutoDiscovery())) {
                if (!lanDiscoveryInFlight) {
                    reconnectFuture?.cancel(false)
                    reconnectFuture = null
                    ws?.cancel()
                    ws = null
                    wsOpened = false
                    usingFallback = false
                    triggerLanAutoDiscoveryAsync(
                        fallbackDelaySec = 2L,
                        reason = "Wi-Fi 已重连",
                        fallbackOnMiss = hasFallback,
                        errorCode = SyncErrorCode.NETWORK
                    )
                }
                return
            }
            if (hasFallback && primaryIsLan) {
                usingFallback = !hasWifi
            }
            openWebSocket()
            return
        }

        if (hasFallback && primaryIsLan) {
            if (!hasWifi && !usingFallback) {
                // 走出 Wi-Fi 切到 5G：立刻切到自部署/Tailscale 兜底，不等 25s 心跳超时。
                usingFallback = true
                reconnectAttempt = 0
                openWebSocket()
            } else if (hasWifi && usingFallback) {
                // 回到 Wi-Fi：后台先探通局域网再静默回切（Make-Before-Break，探不通不打断当前兜底）。
                probeLanFailbackIfNeeded(force = becameWifi)
            }
        }
    }

    enum class PushStatus {
        SENT,
        DUPLICATE,
        OFFLINE,
        FAILED
    }

    fun pushLocalText(
        rawText: String,
        isManual: Boolean = false,
        onResult: ((PushStatus) -> Unit)? = null
    ): SyncDeduplicator.OutgoingDecision {
        val text = SyncDeduplicator.normalizeText(rawText)
        val keys = activeKeys
        if (text.isEmpty() || !running || keys == null) {
            onResult?.invoke(PushStatus.OFFLINE)
            return SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE
        }

        val digest = SyncDeduplicator.textDigest(text)
        val decision = SyncDeduplicator.checkAndReserveOutgoing(
            digest = digest,
            isManual = isManual,
            existingLatestDigest = SyncRepository.latestContentDigest()
        )
        if (decision == SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE) {
            onResult?.invoke(PushStatus.DUPLICATE)
            return decision
        }

        ioExecutor.execute {
            val ok = runCatching {
                // 若历史记录中已存在相同内容，复用原条目 ID 置顶更新，避免两端堆积重复条目
                val id = SyncRepository.findIdByContentDigest(digest) ?: UUID.randomUUID().toString()
                val now = System.currentTimeMillis()
                val isLink = Regex("""^https?://\S+$""", RegexOption.IGNORE_CASE).matches(text)
                val isHexColor = Regex("""^#([0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$""").matches(text)
                val isRgbColor = Regex("""^rgba?\(\s*\d{1,3}%?\s*,\s*\d{1,3}%?\s*,\s*\d{1,3}%?(\s*,\s*[\d.]+%?)?\s*\)$""", RegexOption.IGNORE_CASE).matches(text)
                val isColor = isHexColor || isRgbColor
                val kind = when {
                    isLink -> "link"
                    isColor -> "color"
                    else -> "text"
                }
                val title = text.replace(Regex("""\s+"""), " ").take(80)
                val normalizedColorHex = if (isHexColor) text.uppercase() else ""
                val payload = JSONObject()
                    .put("v", 1)
                    .put("id", id)
                    .put("kind", kind)
                    .put("title", title)
                    .put("textContent", text)
                    .put("sourceAppName", prefs.deviceName)
                    .put("colorHex", normalizedColorHex)
                    .put("contentHash", digest)
                    .put("isPinned", false)
                    .put("isFavorite", false)
                    .put("createdAtMs", now)
                    .put("lastUsedAtMs", now)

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
                    .put("createdAt", now)

                if (!transmitEnvelope(env, keys)) {
                    return@runCatching false
                }
                if (prefs.allowShortcutLatestSync) {
                    publishShortcutLatestSnapshot(
                        keys = keys,
                        contentType = "text/plain; charset=utf-8",
                        body = text.toByteArray(Charsets.UTF_8)
                    )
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
                true
            }.getOrDefault(false)

            if (!ok) {
                SyncDeduplicator.rollbackOutgoing(digest)
                onResult?.invoke(PushStatus.FAILED)
            } else {
                onResult?.invoke(PushStatus.SENT)
            }
        }
        return SyncDeduplicator.OutgoingDecision.ALLOW_NEW
    }

    fun pushLocalImageUri(
        uri: Uri,
        isManual: Boolean = false,
        rawClipboardDigest: String = "",
        onResult: ((PushStatus) -> Unit)? = null
    ) {
        val keys = activeKeys
        if (!running || keys == null || !prefs.syncImages) {
            onResult?.invoke(PushStatus.OFFLINE)
            return
        }

        ioExecutor.execute {
            var reservedDigest: String? = null
            val status = runCatching {
                val compressed = compressImageUri(uri) ?: return@runCatching PushStatus.FAILED
                val digest = SyncDeduplicator.imageBytesDigest(compressed.bytes)
                val rawSha256 = SyncDeduplicator.rawBytesSha256(compressed.bytes)
                val decision = SyncDeduplicator.checkAndReserveOutgoing(
                    digest = digest,
                    isManual = isManual,
                    existingLatestDigest = SyncRepository.latestContentDigest(),
                    rawClipboardDigest = rawClipboardDigest
                )
                if (decision == SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE) {
                    return@runCatching PushStatus.DUPLICATE
                }
                reservedDigest = digest

                val encryptedBlob = AnShotCrypto.encrypt(compressed.bytes, keys.aesKeyBytes)
                val blobId = "and-${UUID.randomUUID().toString().replace("-", "").take(20)}"
                val baseUrl = activeBaseUrl()
                val uploadReq = Request.Builder()
                    .url("$baseUrl/api/v1/blobs/$blobId")
                    .put(encryptedBlob.toRequestBody("application/octet-stream".toMediaType()))
                    .applyAuthHeaders(keys, activeAccessKey())
                    .build()
                val blobOk = clientForUrl(baseUrl).newCall(uploadReq).execute().use { it.isSuccessful }
                if (!blobOk) return@runCatching PushStatus.FAILED

                val localFile = File(imageCacheDir, "$blobId.jpg")
                localFile.writeBytes(compressed.bytes)

                val id = SyncRepository.findIdByContentDigest(digest)
                    ?: (if (rawClipboardDigest.isNotEmpty()) SyncRepository.findIdByContentDigest(rawClipboardDigest) else null)
                    ?: UUID.randomUUID().toString()
                val now = System.currentTimeMillis()
                val payload = JSONObject()
                    .put("v", 1)
                    .put("id", id)
                    .put("kind", "image")
                    .put("title", "图片 ${compressed.width}×${compressed.height}")
                    .put("sourceAppName", prefs.deviceName)
                    .put("imageMime", "image/jpeg")
                    .put("pixelWidth", compressed.width)
                    .put("pixelHeight", compressed.height)
                    .put("blobId", blobId)
                    .put("contentHash", rawSha256)
                    .put("isPinned", false)
                    .put("isFavorite", false)
                    .put("createdAtMs", now)
                    .put("lastUsedAtMs", now)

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
                    .put("contentType", "image/jpeg")
                    .put("createdAt", now)

                if (!transmitEnvelope(env, keys)) {
                    return@runCatching PushStatus.FAILED
                }
                if (prefs.allowShortcutLatestSync) {
                    publishShortcutLatestSnapshot(
                        keys = keys,
                        contentType = "image/jpeg",
                        body = compressed.bytes
                    )
                }
                SyncRepository.upsert(
                    SyncedItem(
                        id = id,
                        seq = prefs.lastSeq + 1,
                        kind = "image",
                        title = "图片 ${compressed.width}×${compressed.height}",
                        textContent = "",
                        sourceAppName = prefs.deviceName,
                        colorHex = "",
                        blobId = blobId,
                        imageMime = "image/jpeg",
                        localImagePath = localFile.absolutePath,
                        isPinned = false,
                        isFavorite = false,
                        createdAtMs = now,
                        lastUsedAtMs = now,
                        contentDigest = digest,
                        secondaryDigest = rawClipboardDigest
                    )
                )
                PushStatus.SENT
            }.getOrDefault(PushStatus.FAILED)

            if (status == PushStatus.FAILED && reservedDigest != null) {
                SyncDeduplicator.rollbackOutgoing(reservedDigest!!, rawClipboardDigest)
            }
            onResult?.invoke(status)
        }
    }

    fun deleteItem(itemId: String) {
        if (itemId.isBlank()) return
        SyncRepository.remove(itemId)
        val keys = activeKeys ?: return
        ioExecutor.execute {
            runCatching {
                val baseUrl = activeBaseUrl()
                val req = Request.Builder()
                    .url("$baseUrl/api/v1/items/$itemId")
                    .delete()
                    .applyAuthHeaders(keys, activeAccessKey())
                    .build()
                clientForUrl(baseUrl).newCall(req).execute().close()
            }
        }
    }

    /** 批量删除：无论是否在线均先统一移除本地记录，在线时再逐条通知远端删除。 */
    fun deleteItems(itemIds: List<String>) {
        val cleanIds = itemIds.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
        if (cleanIds.isEmpty()) return
        SyncRepository.removeAll(cleanIds)
        val keys = activeKeys ?: return
        ioExecutor.execute {
            for (itemId in cleanIds) {
                runCatching {
                    val baseUrl = activeBaseUrl()
                    val req = Request.Builder()
                        .url("$baseUrl/api/v1/items/$itemId")
                        .delete()
                        .applyAuthHeaders(keys, activeAccessKey())
                        .build()
                    clientForUrl(baseUrl).newCall(req).execute().close()
                }
            }
        }
    }

    /**
     * 切换条目置顶收藏状态，并加密同步回 Mac 暂存坞。
     */
    fun togglePinFavorite(item: SyncedItem): SyncedItem {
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
                    transmitEnvelope(env, keys)
                }
            }
        }
        return updated
    }

    private fun stopInternal(resetStatus: Boolean) {
        running = false
        heartbeatFuture?.cancel(false)
        heartbeatFuture = null
        reconnectFuture?.cancel(false)
        reconnectFuture = null
        ws?.close(1000, "stopped")
        ws = null
        wsOpened = false
        activeKeys = null
        invalidateLanClientCache()
        if (resetStatus) {
            SyncRepository.updateStatus(SyncStatus(false, "已停止", state = SyncState.PAUSED))
        }
    }

    @Synchronized
    private fun openWebSocket() {
        if (!running) return
        val keys = activeKeys ?: return
        reconnectFuture?.cancel(false)
        reconnectFuture = null
        heartbeatFuture?.cancel(false)
        heartbeatFuture = null
        ws?.cancel()
        ws = null
        wsOpened = false

        val useFb = usingFallback && hasFallbackConfigured()
        val base = activeBaseUrl(useFb)
        val key = activeAccessKey(useFb)
        // 若本地历史为空（如从无本地缓存的旧版升级或首次入房），强制 since=0 全量追平避免旧游标吞掉历史
        val sinceSeq = if (SyncRepository.isEmpty()) 0L else prefs.lastSeqFor(useFb)
        val routeLabel = activeRouteLabel(useFb)
        val wsBase = when {
            base.startsWith("https://", true) -> "wss://" + base.substring(8)
            base.startsWith("http://", true) -> "ws://" + base.substring(7)
            else -> "ws://$base"
        }
        fun enc(v: String) = URLEncoder.encode(v, "UTF-8")
        val sb = StringBuilder("$wsBase/ws?room=${enc(keys.roomID)}&token=${enc(keys.authToken)}&since=$sinceSeq")
            .append("&deviceId=${enc(prefs.deviceId)}")
            .append("&deviceName=${enc(prefs.deviceName)}")
            .append("&platform=android")
        if (key.isNotEmpty()) {
            sb.append("&accessKey=${enc(key)}")
        }

        val routeSuffix = if (routeLabel.isNotEmpty()) "（$routeLabel）" else ""
        SyncRepository.updateStatus(
            SyncStatus(
                connected = false,
                label = "连接中$routeSuffix…",
                state = SyncState.CONNECTING,
                channel = activeChannel(useFb)
            )
        )
        val request = Request.Builder()
            .url(sb.toString())
            .applyAuthHeaders(keys, key)
            .build()

        ws = clientForUrl(base).newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (webSocket !== ws) return
                wsOpened = true
                reconnectAttempt = 0
                if (!isLocalHostMode() && !useFb && LanDiscoveryHelper.isPrivateLanUrl(base)) {
                    prefs.recordLearnedLanEndpoints(emptyList(), activeUrl = base)
                }
                heartbeatFuture?.cancel(false)
                heartbeatFuture = scheduler.scheduleWithFixedDelay({
                    if (running && ws === webSocket) {
                        sendJson(JSONObject().put("type", "ping").put("ts", System.currentTimeMillis()))
                        // 兜底通道保活期间若回到 Wi-Fi，低频静默探测局域网是否恢复并自动回切
                        if (useFb && LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl) &&
                            LanDiscoveryHelper.isWifiTransportActive(appContext)
                        ) {
                            probeLanFailbackIfNeeded(force = false, minIntervalMs = 45_000L)
                        }
                    }
                }, 25, 25, TimeUnit.SECONDS)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (webSocket !== ws) return
                handleInboundMessage(text, useFb)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (webSocket !== ws) return
                val code = response?.code
                val msg = if (code == 403) "访问密钥错误（403）" else (t.message ?: "连接中断")
                val errorCode = if (code == 403) SyncErrorCode.AUTH_403 else SyncErrorCode.NETWORK
                scheduleReconnect(msg, failedOnFallback = useFb, errorCode = errorCode)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (webSocket !== ws) return
                if (running) {
                    scheduleReconnect("连接已关闭", failedOnFallback = useFb, errorCode = SyncErrorCode.CLOSED)
                }
            }
        })
    }

    private fun scheduleReconnect(
        reason: String,
        failedOnFallback: Boolean,
        errorCode: SyncErrorCode = SyncErrorCode.NETWORK
    ) {
        if (!running) return
        heartbeatFuture?.cancel(false)
        heartbeatFuture = null
        ws = null
        wsOpened = false
        reconnectAttempt++
        val delaySec = minOf(30L, 1L shl minOf(reconnectAttempt - 1, 5))

        if (isLocalHostMode()) {
            val localDelay = minOf(3L, delaySec)
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = false,
                    label = "正在重连本机主机…",
                    state = SyncState.RECONNECTING,
                    errorCode = errorCode,
                    retryInSec = localDelay,
                    channel = SyncChannel.LOCAL_HOST
                )
            )
            reconnectFuture?.cancel(false)
            reconnectFuture = scheduler.schedule({ openWebSocket() }, localDelay, TimeUnit.SECONDS)
            return
        }

        val primaryIsLan = LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)
        val hasFallback = hasFallbackConfigured()
        val hasWifi = LanDiscoveryHelper.isWifiTransportActive(appContext)

        if (!failedOnFallback) {
            // 主通道（局域网）断连：
            // 1) 若当前在 Wi-Fi 下且非 403 鉴权失败（403 说明服务器已可达只是密钥错误），先尝试极速寻回 Mac；
            if (errorCode != SyncErrorCode.AUTH_403 && primaryIsLan && hasWifi && shouldRunLanAutoDiscovery()) {
                triggerLanAutoDiscoveryAsync(delaySec, reason, fallbackOnMiss = hasFallback, errorCode = errorCode)
                return
            }
            // 2) 若已离开 Wi-Fi 或刚扫描过仍不可达，直接无缝切到自部署/Tailscale 兜底秒连！
            if (hasFallback) {
                usingFallback = true
                reconnectAttempt = 0
                SyncRepository.updateStatus(
                    SyncStatus(
                        connected = false,
                        label = "正在切换${activeRouteLabel(true)}…",
                        state = SyncState.SWITCHING,
                        errorCode = SyncErrorCode.NONE,
                        channel = activeChannel(true)
                    )
                )
                openWebSocket()
                return
            }
        } else {
            // 兜底通道断连：如果此时正连着 Wi-Fi 且主地址是局域网，优先探测能否直接回到局域网
            if (primaryIsLan && hasWifi && shouldRunLanAutoDiscovery()) {
                triggerLanAutoDiscoveryAsync(delaySec, reason, fallbackOnMiss = false, errorCode = errorCode)
                return
            }
        }

        // 403 鉴权失败时拉长最小重连间隔，避免状态胶囊每 1~2 秒频繁闪烁让用户点不到「修改密钥」
        val effectiveDelaySec = if (errorCode == SyncErrorCode.AUTH_403) maxOf(8L, delaySec) else delaySec
        val routeLabel = activeRouteLabel(usingFallback)
        val prefix = if (routeLabel.isNotEmpty()) "$routeLabel · " else ""
        SyncRepository.updateStatus(
            SyncStatus(
                connected = false,
                label = "重连中（${effectiveDelaySec}s）· $prefix$reason",
                state = SyncState.RECONNECTING,
                errorCode = errorCode,
                retryInSec = effectiveDelaySec,
                channel = activeChannel(usingFallback)
            )
        )
        reconnectFuture?.cancel(false)
        reconnectFuture = scheduler.schedule({ openWebSocket() }, effectiveDelaySec, TimeUnit.SECONDS)
    }

    private fun shouldRunLanAutoDiscovery(): Boolean {
        if (!running || lanDiscoveryInFlight) return false
        if (!LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)) return false
        val now = System.currentTimeMillis()
        // 避免高频扫描：首次断连立刻搜寻，之后至少间隔 8 秒
        return (now - lastLanDiscoveryAtMs) >= 8_000L
    }

    private fun triggerLanAutoDiscoveryAsync(
        fallbackDelaySec: Long,
        reason: String,
        fallbackOnMiss: Boolean,
        errorCode: SyncErrorCode = SyncErrorCode.NETWORK
    ) {
        val keys = activeKeys ?: return
        lanDiscoveryInFlight = true
        lastLanDiscoveryAtMs = System.currentTimeMillis()
        SyncRepository.updateStatus(
            SyncStatus(
                connected = false,
                label = "正在局域网寻找 Mac…",
                state = SyncState.SEARCHING,
                errorCode = SyncErrorCode.NONE,
                channel = SyncChannel.LAN
            )
        )
        ioExecutor.execute {
            val currentUrl = prefs.serverUrl
            val discovered = runCatching {
                LanDiscoveryHelper.discoverLanServer(
                    context = appContext,
                    currentServerUrl = currentUrl,
                    keys = keys,
                    accessKey = prefs.accessKey,
                    timeoutMs = if (fallbackOnMiss) 2600L else 5500L,
                    learnedLanUrls = prefs.learnedLanUrls,
                    learnedLanHostName = prefs.learnedLanHostName
                )
            }.getOrNull()
            lanDiscoveryInFlight = false
            if (!running) return@execute
            if (!discovered.isNullOrBlank()) {
                if (discovered != prefs.serverUrl) {
                    prefs.serverUrl = discovered
                    SyncBridgeProvider.notifyStateChanged(appContext)
                }
                prefs.recordLearnedLanEndpoints(listOf(discovered), activeUrl = discovered)
                usingFallback = false
                reconnectAttempt = 0
                SyncRepository.updateStatus(
                    SyncStatus(
                        connected = false,
                        label = "已自动找回 Mac，正在连接…",
                        state = SyncState.CONNECTING,
                        channel = SyncChannel.LAN
                    )
                )
                openWebSocket()
            } else if (fallbackOnMiss && hasFallbackConfigured()) {
                usingFallback = true
                reconnectAttempt = 0
                SyncRepository.updateStatus(
                    SyncStatus(
                        connected = false,
                        label = "局域网暂不可达，已切至${activeRouteLabel(true)}…",
                        state = SyncState.SWITCHING,
                        errorCode = SyncErrorCode.NONE,
                        channel = activeChannel(true)
                    )
                )
                openWebSocket()
            } else {
                val effectiveDelaySec = if (errorCode == SyncErrorCode.AUTH_403) maxOf(8L, fallbackDelaySec) else fallbackDelaySec
                SyncRepository.updateStatus(
                    SyncStatus(
                        connected = false,
                        label = "重连中（${effectiveDelaySec}s）· $reason",
                        state = SyncState.RECONNECTING,
                        errorCode = errorCode,
                        retryInSec = effectiveDelaySec,
                        channel = activeChannel(usingFallback)
                    )
                )
                reconnectFuture?.cancel(false)
                reconnectFuture = scheduler.schedule({ openWebSocket() }, effectiveDelaySec, TimeUnit.SECONDS)
            }
        }
    }

    /**
     * Make-Before-Break 自动回切局域网：当前在兜底通道且手机已接入 Wi-Fi 时，
     * 后台静默探测局域网 Mac；只有确认可达后才平滑回切，探不通绝不打断活跃兜底连接。
     */
    private fun probeLanFailbackIfNeeded(force: Boolean, minIntervalMs: Long = 6_000L) {
        if (!running || !usingFallback || !hasFallbackConfigured() || lanFailbackProbeInFlight) return
        if (!LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)) return
        val keys = activeKeys ?: return
        val now = System.currentTimeMillis()
        if (!force && (now - lastLanFailbackProbeAtMs) < minIntervalMs) return

        lanFailbackProbeInFlight = true
        lastLanFailbackProbeAtMs = now
        ioExecutor.execute {
            try {
                val lanUrl = prefs.serverUrl
                var targetLan: String? = null
                if (LanDiscoveryHelper.quickProbeEndpoint(lanUrl, keys, prefs.accessKey, timeoutMs = 1100L, context = appContext)) {
                    targetLan = lanUrl
                } else if (LanDiscoveryHelper.isWifiTransportActive(appContext)) {
                    targetLan = runCatching {
                        LanDiscoveryHelper.discoverLanServer(
                            context = appContext,
                            currentServerUrl = lanUrl,
                            keys = keys,
                            accessKey = prefs.accessKey,
                            timeoutMs = 2600L,
                            learnedLanUrls = prefs.learnedLanUrls,
                            learnedLanHostName = prefs.learnedLanHostName
                        )
                    }.getOrNull()
                }
                if (!running || !usingFallback) return@execute
                if (!targetLan.isNullOrBlank()) {
                    if (targetLan != prefs.serverUrl) {
                        prefs.serverUrl = targetLan
                        SyncBridgeProvider.notifyStateChanged(appContext)
                    }
                    usingFallback = false
                    reconnectAttempt = 0
                    openWebSocket()
                }
            } finally {
                lanFailbackProbeInFlight = false
            }
        }
    }

    private fun handleInboundMessage(raw: String, fromFallback: Boolean) {
        val msg = runCatching { JSONObject(raw) }.getOrNull() ?: return
        val peers = msg.optInt("peers", currentPeers)
        if (peers > 0) currentPeers = peers

        when (msg.optString("type")) {
            "hello", "snapshot" -> {
                if (msg.optString("type") == "hello") {
                    learnLanRoutesFromMessage(msg, fromFallback)
                    // 握手完成后立即发送纯长连接 ping 测算真实 RTT，不掺杂冷握手耗时
                    sendJson(JSONObject().put("type", "ping").put("ts", System.currentTimeMillis()))
                }
                val items = msg.optJSONArray("items") ?: JSONArray()
                for (i in 0 until items.length()) {
                    items.optJSONObject(i)?.let {
                        applyRemoteEnvelope(it, allowAutoWriteClipboard = false, fromFallback = fromFallback)
                    }
                }
                SyncRepository.latestContentDigest()?.let { topDigest ->
                    SyncDeduplicator.syncLatestKnownDigest(topDigest)
                }
                val seq = msg.optLong("seq", 0L)
                prefs.updateLastSeqFor(fromFallback, seq)
                publishConnectedStatus(fromFallback)
            }

            "event" -> {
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
                val ts = msg.optLong("ts", 0L)
                if (ts > 0L) currentRttMs = maxOf(1L, System.currentTimeMillis() - ts)
                publishConnectedStatus(fromFallback)
            }

            "presence" -> {
                learnLanRoutesFromMessage(msg, fromFallback)
                publishConnectedStatus(fromFallback)
            }
        }
    }

    /**
     * 学习服务端通过 `hello`/`presence` 下发的多网卡直连地址与 `.local` 主机名（参考 T3 Code `learnRoutes`）。
     */
    private fun learnLanRoutesFromMessage(msg: JSONObject, fromFallback: Boolean) {
        if (isLocalHostMode() || fromFallback) return
        val arr = msg.optJSONArray("directEndpoints")
        val endpoints = if (arr != null && arr.length() > 0) {
            buildList(arr.length()) {
                for (i in 0 until arr.length()) {
                    val v = arr.optString(i, "").trim()
                    if (v.isNotEmpty()) add(v)
                }
            }
        } else {
            emptyList()
        }
        val hostName = msg.optString("lanHostName", "").trim().takeIf { it.isNotEmpty() }
        val activeUrl = prefs.serverUrl.takeIf { LanDiscoveryHelper.isPrivateLanUrl(it) }
        if (endpoints.isNotEmpty() || hostName != null || activeUrl != null) {
            prefs.recordLearnedLanEndpoints(
                endpoints = endpoints,
                hostName = hostName,
                activeUrl = activeUrl
            )
        }
    }

    private fun publishConnectedStatus(fromFallback: Boolean) {
        if (isLocalHostMode()) {
            val label = if (currentPeers <= 1) {
                "本机主机就绪 · 等待扫码连接"
            } else {
                "本机主机 · ${currentPeers}台在线"
            }
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = true,
                    label = label,
                    peers = currentPeers,
                    rttMs = currentRttMs,
                    state = SyncState.CONNECTED,
                    channel = SyncChannel.LOCAL_HOST
                )
            )
            return
        }
        val rtt = currentRttMs?.let { " · ${it}ms" } ?: ""
        val route = activeRouteLabel(fromFallback)
        val routeTag = if (route.isNotEmpty()) "（$route）" else ""
        SyncRepository.updateStatus(
            SyncStatus(
                connected = true,
                label = "已连接$routeTag · ${currentPeers}台在线$rtt",
                peers = currentPeers,
                rttMs = currentRttMs,
                state = SyncState.CONNECTED,
                channel = activeChannel(fromFallback)
            )
        )
    }

    private fun applyRemoteEnvelope(env: JSONObject, allowAutoWriteClipboard: Boolean, fromFallback: Boolean) {
        val keys = activeKeys ?: return
        val id = env.optString("id", "")
        if (id.isEmpty()) return
        val seq = env.optLong("seq", 0L)
        prefs.updateLastSeqFor(fromFallback, seq)

        // 严防自回环：实时推送跳过本机发出的事件；
        // 但历史追平阶段（hello/snapshot，allowAutoWriteClipboard=false）若本地尚未收录该条目，允许恢复展示手机曾发出的旧记录。
        val isFromSelf = env.optString("originDeviceId", "") == prefs.deviceId
        if (isFromSelf && (allowAutoWriteClipboard || SyncRepository.findById(id) != null)) return

        val op = env.optString("op", "upsert")
        if (op == "delete") {
            val deleteKey = "$id#delete"
            synchronized(seenSet) {
                if (!seenSet.add(deleteKey)) return
                seenKeys.addLast(deleteKey)
                if (seenKeys.size > 256) seenSet.remove(seenKeys.removeFirst())
            }
            SyncRepository.remove(id)
            return
        }

        val encrypted = env.optBoolean("encrypted", true)
        val rawPayload = env.optString("payload", "")
        if (rawPayload.isEmpty()) return

        val payloadJsonStr = runCatching {
            if (encrypted) AnShotCrypto.decryptStringBase64(rawPayload, keys.aesKeyBytes) else rawPayload
        }.getOrNull() ?: return

        // 跨通道语义内容指纹去重（对解密后明文 JSON 做摘要）：
        // 同毫秒内修改置顶/收藏不会撞车；同一事件从局域网与自部署双通道到达 100% 精准去重。
        val payloadDigest = SyncDeduplicator.textDigest(payloadJsonStr)
        val dedupKey = "$id#$op#$payloadDigest"
        synchronized(seenSet) {
            if (!seenSet.add(dedupKey)) return
            seenKeys.addLast(dedupKey)
            if (seenKeys.size > 256) seenSet.remove(seenKeys.removeFirst())
        }

        val data = runCatching { JSONObject(payloadJsonStr) }.getOrNull() ?: return
        val kind = data.optString("kind", if (env.optString("blobId", "").isNotEmpty()) "image" else "text")
        val text = data.optString("textContent", "")
        val title = data.optString("title", "").ifEmpty { text.take(80) }
        val source = data.optString("sourceAppName", env.optString("originDeviceName", "远端设备"))
        val blobId = data.optString("blobId", env.optString("blobId", ""))
        val imageMime = data.optString("imageMime", env.optString("contentType", "image/jpeg"))
        val now = System.currentTimeMillis()
        val createdAt = data.optLong("createdAtMs", env.optLong("createdAt", now))
        val lastUsedAt = data.optLong("lastUsedAtMs", createdAt)

        val textDigest = if (kind != "image" && text.isNotEmpty()) SyncDeduplicator.textDigest(text) else ""
        if (textDigest.isNotEmpty()) {
            SyncDeduplicator.recordRemoteContent(textDigest, isLatest = allowAutoWriteClipboard)
        }
        val remoteContentHash = data.optString("contentHash", "")
        val existingById = SyncRepository.findById(id)
        val isOnlyPinFavUpdate = existingById != null &&
            existingById.kind == kind &&
            (existingById.textContent == text && existingById.blobId == blobId) &&
            (existingById.isPinned != data.optBoolean("isPinned", false) ||
                existingById.isFavorite != data.optBoolean("isFavorite", false))
        val shouldAutoWrite = allowAutoWriteClipboard && !isOnlyPinFavUpdate

        val item = SyncedItem(
            id = id,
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

        if (kind == "image" && blobId.isNotEmpty() && prefs.syncImages) {
            val existingImageFile = existingById?.localImagePath?.let { File(it) }?.takeIf { it.exists() }
            if (existingImageFile != null && existingById.blobId == blobId) {
                if (shouldAutoWrite) {
                    ClipboardBridge.writeRemoteImage(appContext, existingImageFile, existingById.contentDigest)
                }
            } else {
                downloadBlobAsync(id, blobId, encrypted, imageMime, keys, shouldAutoWrite, fromFallback, remoteContentHash)
            }
        } else if (shouldAutoWrite && text.isNotEmpty()) {
            // 收到 Mac/其他端实时推送的文本，立刻写入 Android 系统剪贴板，切回任意 App 直接粘贴！
            ClipboardBridge.writeRemoteText(appContext, text)
        }
    }

    private fun downloadBlobAsync(
        itemId: String,
        blobId: String,
        encrypted: Boolean,
        mime: String,
        keys: AnShotCrypto.DerivedKeys,
        autoWriteClipboard: Boolean,
        fromFallback: Boolean,
        remoteContentHash: String = ""
    ) {
        val baseUrl = activeBaseUrl(fromFallback)
        val key = activeAccessKey(fromFallback)
        ioExecutor.execute {
            runCatching {
                val req = Request.Builder()
                    .url("$baseUrl/api/v1/blobs/$blobId")
                    .applyAuthHeaders(keys, key)
                    .build()
                clientForUrl(baseUrl).newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) return@use
                    val raw = resp.body?.bytes() ?: return@use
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
    }

    private fun transmitEnvelope(env: JSONObject, keys: AnShotCrypto.DerivedKeys): Boolean {
        val currentWs = ws
        if (currentWs != null && currentWs.send(JSONObject().put("type", "push").put("item", env).toString())) {
            return true
        }
        val baseUrl = activeBaseUrl()
        val req = Request.Builder()
            .url("$baseUrl/api/v1/items")
            .post(env.toString().toRequestBody("application/json; charset=utf-8".toMediaType()))
            .applyAuthHeaders(keys, activeAccessKey())
            .build()
        return runCatching { clientForUrl(baseUrl).newCall(req).execute().use { it.isSuccessful } }.getOrDefault(false)
    }

    /**
     * 同步更新服务端/本机中继的快捷指令最新快照（仅驻留内存最新 1 条），
     * 使得不使用 Mac 时，iPhone 通过官方「anShot 同步」快捷指令也能直接拉取 Android 刚复制的文本与图片。
     */
    private fun publishShortcutLatestSnapshot(
        keys: AnShotCrypto.DerivedKeys,
        contentType: String,
        body: ByteArray
    ) {
        if (body.isEmpty()) return
        val base = activeBaseUrl()
        if (base.isEmpty()) return
        runCatching {
            val req = Request.Builder()
                .url("$base/api/v1/shortcuts/latest")
                .put(body.toRequestBody(contentType.toMediaType()))
                .applyAuthHeaders(keys, activeAccessKey())
                .build()
            clientForUrl(base).newCall(req).execute().close()
        }
    }

    private fun sendJson(obj: JSONObject) {
        ws?.send(obj.toString())
    }

    private fun Request.Builder.applyAuthHeaders(
        keys: AnShotCrypto.DerivedKeys,
        accessKeyOverride: String = activeAccessKey()
    ): Request.Builder {
        header("X-Sync-Room", keys.roomID)
        header("Authorization", "Bearer ${keys.authToken}")
        header("X-Device-Id", prefs.deviceId)
        header("X-Device-Name", prefs.deviceName)
        header("X-Platform", "android")
        if (accessKeyOverride.isNotEmpty()) header("X-Access-Key", accessKeyOverride)
        return this
    }

    private data class CompressedImage(val bytes: ByteArray, val width: Int, val height: Int)

    private fun compressImageUri(uri: Uri): CompressedImage? {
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
            val baos = ByteArrayOutputStream()
            upright.compress(Bitmap.CompressFormat.JPEG, 84, baos)
            CompressedImage(baos.toByteArray(), upright.width, upright.height)
        } finally {
            if (upright !== decoded) decoded.recycle()
            upright.recycle()
        }
    }

    private fun applyExifOrientation(src: Bitmap, orientation: Int): Bitmap {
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
}
