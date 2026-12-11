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

    // 极精简 OkHttp 配置：空闲线程 15 秒自动归零，支持服务器主连 + 多节点局域网对等网 + 同 Wi-Fi 大图直拉并发
    private val okHttpExecutor = ThreadPoolExecutor(
        0,
        8,
        15L,
        TimeUnit.SECONDS,
        SynchronousQueue()
    )

    private val client = OkHttpClient.Builder()
        .cache(null)
        .connectionPool(ConnectionPool(4, 30, TimeUnit.SECONDS))
        .dispatcher(Dispatcher(okHttpExecutor).apply {
            maxRequests = 12
            maxRequestsPerHost = 4
        })
        .connectTimeout(5, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .pingInterval(25, TimeUnit.SECONDS)
        .build()

    private val defaultHttpClient: OkHttpClient = client.newBuilder()
        .readTimeout(15, TimeUnit.SECONDS)
        .writeTimeout(15, TimeUnit.SECONDS)
        .callTimeout(20, TimeUnit.SECONDS)
        .pingInterval(0, TimeUnit.MILLISECONDS)
        .build()

    private val lanClientCacheLock = Any()
    private var cachedLanNetwork: android.net.Network? = null
    private var cachedLocalWifiIp: String? = null
    private var cachedLanClient: OkHttpClient? = null
    private var cachedLanHttpClient: OkHttpClient? = null
    private var cachedLanRouteAtMs: Long = 0L

    private fun invalidateLanClientCache() {
        synchronized(lanClientCacheLock) {
            cachedLanNetwork = null
            cachedLocalWifiIp = null
            cachedLanClient = null
            cachedLanHttpClient = null
            cachedLanRouteAtMs = 0L
        }
    }

    /**
     * 为同网段局域网直连按需复用共享线程池与连接池的 Wi-Fi 专用客户端，
     * 既能穿透全局代理（Clash/V2Ray）与双网加速，又不影响异地 VPN 跨网段或公网自部署连接。
     * 内置 5 秒网络拓扑缓存并在网络变化时即时失效，避免每次请求重复枚举内核网卡、发 Binder IPC 与重建 OkHttpClient。
     */
    private fun clientForUrl(baseUrl: String): OkHttpClient {
        if (!LanDiscoveryHelper.isPrivateLanUrl(baseUrl)) return client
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
                    cachedLanHttpClient = cachedLanClient?.let {
                        it.newBuilder()
                            .readTimeout(15, TimeUnit.SECONDS)
                            .writeTimeout(15, TimeUnit.SECONDS)
                            .callTimeout(20, TimeUnit.SECONDS)
                            .pingInterval(0, TimeUnit.MILLISECONDS)
                            .build()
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

    private fun httpClientForUrl(baseUrl: String): OkHttpClient {
        val base = clientForUrl(baseUrl)
        if (base === client) return defaultHttpClient
        synchronized(lanClientCacheLock) {
            val cached = cachedLanHttpClient
            if (cached != null && base === cachedLanClient) return cached
        }
        return base.newBuilder()
            .readTimeout(15, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .callTimeout(20, TimeUnit.SECONDS)
            .pingInterval(0, TimeUnit.MILLISECONDS)
            .build()
    }

    private val scheduler = ScheduledThreadPoolExecutor(1).apply {
        setKeepAliveTime(30L, TimeUnit.SECONDS)
        allowCoreThreadTimeOut(true)
        removeOnCancelPolicy = true
    }
    /** 轻量推收执行器（文本推送、入站中继转发、删除），不被局域网扫描或大图下载阻塞。 */
    private val ioExecutor = ThreadPoolExecutor(
        2,
        2,
        20L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ).apply {
        allowCoreThreadTimeOut(true)
    }
    /** 独立发现/下载/对账执行器（局域网发现、大图直拉竞速、Manifest 图片回补）。 */
    private val discoveryExecutor = ThreadPoolExecutor(
        2,
        2,
        15L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ).apply {
        allowCoreThreadTimeOut(true)
    }

    @Volatile
    private var ws: WebSocket? = null

    @Volatile
    private var currentWsClosed: AtomicBoolean? = null

    @Volatile
    private var wsOpened = false

    @Volatile
    private var lastActiveRoomId: String = ""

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

    @Volatile
    private var outboundPeerDeviceId: String = ""

    @Volatile
    private var outboundReportedPeers: Int = 1

    /** 服务器中心模式下，公网服务器暂不可达且处于 Wi-Fi 时自动激活的局域网兜底状态。 */
    @Volatile
    private var serverLanFailoverActive = false

    private class LanPeerConn(
        val baseUrl: String,
        val closed: AtomicBoolean = AtomicBoolean(false),
        @Volatile var ws: WebSocket? = null,
        @Volatile var opened: Boolean = false,
        @Volatile var peerDeviceId: String = "",
        @Volatile var rttMs: Long? = null
    )

    private val lanMeshLock = Any()

    /** 多节点去中心化局域网出站连接池（纯局域网副连 + 服务器断网自动兜底网格，上限 4 台不同对等设备）。 */
    private val extraLanPeers = ConcurrentHashMap<String, LanPeerConn>()
    private val extraPeerMaxCount = 4

    /** 服务器通过 `hello`/`presence` 下发的同房间其他设备私有局域网端点（用于同 Wi-Fi 大图直拉加速与断网秒切）。 */
    private val peerLanEndpointsByDeviceId = ConcurrentHashMap<String, List<String>>()

    /** 已通过 `/healthz` HMAC `roomProof` + `deviceId` 零泄露验签的局域网直拉端点缓存（TTL 90s，网络切换即清空）。 */
    private val verifiedPeerLanEndpoints = ConcurrentHashMap<String, Pair<Long, Boolean>>()

    /** 本地最近删除墓碑与已同步时间戳（按 lowercase 规范键存储，用于无游标 Manifest 对账，防大小写失配与墓碑复活）。 */
    private val recentDeletedAtMs = ConcurrentHashMap<String, Pair<String, Long>>()
    private val syncedTimestampById = ConcurrentHashMap<String, Long>()

    private fun isDecentralizedLanMode(): Boolean = prefs.isDecentralizedLanMode()

    private fun isServerCentricMode(): Boolean =
        !prefs.localHostEnabled && AnShotCrypto.isPublicInternetUrl(prefs.serverUrl)

    private fun hasLocalRelayRunning(): Boolean =
        (isDecentralizedLanMode() || serverLanFailoverActive) && SyncRuntime.getLocalRelayServer()?.isRunning == true

    private fun isSelfTargetUrl(url: String): Boolean {
        if (!hasLocalRelayRunning()) return false
        val norm = AnShotCrypto.normalizeServerUrl(url)
        if (norm.isEmpty()) return false
        val port = LanDiscoveryHelper.extractPort(norm)
        if (port != SyncRuntime.activeLocalHostPort || port <= 0) return false
        val host = LanDiscoveryHelper.extractHost(norm)?.lowercase()?.removePrefix("[")?.removeSuffix("]") ?: return false
        if (host == "127.0.0.1" || host == "localhost" || host == "::1") return true
        return LocalLanRelayServer.detectLocalLanAddresses().any { it.ipAddress == host }
    }

    private fun hasFallbackConfigured(): Boolean {
        val fb = prefs.fallbackServerUrl
        return fb.isNotBlank() && fb != prefs.serverUrl && !isSelfTargetUrl(fb)
    }

    private fun activeBaseUrl(useFallbackOverride: Boolean = usingFallback): String {
        if (useFallbackOverride && hasFallbackConfigured()) return prefs.fallbackServerUrl
        val primary = prefs.serverUrl
        if (primary.isNotBlank() && !isSelfTargetUrl(primary)) {
            if (prefs.localHostEnabled && !LanDiscoveryHelper.isPrivateLanUrl(primary)) {
                return ""
            }
            return primary
        }
        return ""
    }

    private fun activeAccessKey(useFallbackOverride: Boolean = usingFallback): String {
        return if (useFallbackOverride && hasFallbackConfigured()) prefs.fallbackAccessKey else prefs.accessKey
    }

    private fun activeRouteLabel(useFallbackOverride: Boolean = usingFallback): String {
        if (isServerCentricMode()) {
            return if (useFallbackOverride && hasFallbackConfigured()) {
                if (LanDiscoveryHelper.isPrivateLanUrl(prefs.fallbackServerUrl)) "局域网备用" else "备用通道"
            } else {
                if (hasFallbackConfigured()) "服务器中心" else ""
            }
        }
        if (isDecentralizedLanMode()) {
            if (useFallbackOverride && hasFallbackConfigured()) {
                return if (LanDiscoveryHelper.isTailscaleUrl(prefs.fallbackServerUrl)) "Tailscale" else "备用通道"
            }
            return "局域网对等"
        }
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
        if (isServerCentricMode()) {
            return if (useFallbackOverride && hasFallbackConfigured()) {
                when {
                    LanDiscoveryHelper.isPrivateLanUrl(prefs.fallbackServerUrl) -> SyncChannel.LAN
                    LanDiscoveryHelper.isTailscaleUrl(prefs.fallbackServerUrl) -> SyncChannel.TAILSCALE
                    else -> SyncChannel.FALLBACK_SELF_HOSTED
                }
            } else {
                SyncChannel.FALLBACK_SELF_HOSTED
            }
        }
        if (isDecentralizedLanMode()) {
            if (useFallbackOverride && hasFallbackConfigured()) {
                return if (LanDiscoveryHelper.isTailscaleUrl(prefs.fallbackServerUrl)) {
                    SyncChannel.TAILSCALE
                } else {
                    SyncChannel.FALLBACK_SELF_HOSTED
                }
            }
            return if (wsOpened) SyncChannel.LAN else SyncChannel.LOCAL_HOST
        }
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

    private fun computeTotalPeers(): Int {
        val localRelay = if (isDecentralizedLanMode() || serverLanFailoverActive) {
            SyncRuntime.getLocalRelayServer()
        } else {
            null
        }
        val hasExtraPeers = extraLanPeers.values.any { it.opened }
        if (localRelay == null && !hasExtraPeers) {
            return if (wsOpened) maxOf(1, outboundReportedPeers) else 1
        }
        val peerIds = HashSet<String>()
        localRelay?.connectedPeerDeviceIds()?.let { peerIds.addAll(it) }
        val outId = outboundPeerDeviceId
        if (wsOpened && outId.isNotEmpty()) {
            peerIds.add(outId)
        }
        for (peer in extraLanPeers.values) {
            if (peer.opened) {
                peerIds.add(peer.peerDeviceId.ifEmpty { peer.baseUrl })
            }
        }
        peerIds.remove(prefs.deviceId)
        val directCount = 1 + peerIds.size
        return maxOf(directCount, if (wsOpened) outboundReportedPeers else 1)
    }

    private fun attachLocalRelayBridgeIfNeeded() {
        val relay = SyncRuntime.getLocalRelayServer() ?: return
        if (!isDecentralizedLanMode() && !serverLanFailoverActive) {
            relay.onExternalEnvelope = null
            relay.onPeersChanged = null
            return
        }
        relay.onExternalEnvelope = { env, senderDeviceId ->
            handleLocalRelayInboundEnvelope(env, senderDeviceId)
        }
        relay.onPeersChanged = {
            if (running) {
                currentPeers = computeTotalPeers()
                publishDecentralizedOrConnectedStatus()
            }
        }
    }

    private fun publishDecentralizedOrConnectedStatus() {
        if (!running) return
        currentPeers = computeTotalPeers()
        if (wsOpened && !serverLanFailoverActive) {
            publishConnectedStatus(usingFallback && hasFallbackConfigured())
            return
        }
        if (serverLanFailoverActive) {
            val total = currentPeers
            val extraRtt = extraLanPeers.values.mapNotNull { if (it.opened) it.rttMs else null }.minOrNull()
            val rttSuffix = extraRtt?.let { " · ${it}ms" } ?: ""
            val label = if (total <= 1) {
                "服务器暂不可达 · 已自动切局域网兜底"
            } else {
                "局域网自动兜底 · ${total}台在线$rttSuffix"
            }
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = true,
                    label = label,
                    peers = total,
                    rttMs = extraRtt,
                    state = SyncState.CONNECTED,
                    channel = SyncChannel.LAN
                )
            )
            return
        }
        if (hasLocalRelayRunning()) {
            val total = currentPeers
            val extraRtt = extraLanPeers.values.mapNotNull { if (it.opened) it.rttMs else null }.minOrNull()
            val rttSuffix = extraRtt?.let { " · ${it}ms" } ?: ""
            val label = if (total <= 1) {
                "局域网对等节点就绪 · 等待其他设备加入"
            } else {
                "局域网对等 · ${total}台在线$rttSuffix"
            }
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = true,
                    label = label,
                    peers = total,
                    rttMs = extraRtt,
                    state = SyncState.CONNECTED,
                    channel = if (extraLanPeers.values.any { it.opened }) SyncChannel.LAN else SyncChannel.LOCAL_HOST
                )
            )
        }
    }

    private fun handleLocalRelayInboundEnvelope(env: JSONObject, senderDeviceId: String = "") {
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

    private var heartbeatFuture: ScheduledFuture<*>? = null
    private var reconnectFuture: ScheduledFuture<*>? = null
    private val seenKeys = ArrayDeque<String>()
    private val seenSet = HashSet<String>()
    private var activeConfigSignature: String = ""
    @Volatile
    private var lastSubnetScanAtMs: Long = 0L

    private fun currentConfigSignature(): String {
        return listOf(
            prefs.serverUrl,
            prefs.fallbackServerUrl,
            prefs.passphrase,
            prefs.accessKey,
            prefs.fallbackAccessKey,
            prefs.localHostEnabled.toString(),
            SyncRuntime.activeLocalHostPort.toString()
        ).joinToString("|")
    }

    private fun consumeSubnetScanAllowance(force: Boolean): Boolean {
        val now = System.currentTimeMillis()
        if (force || (now - lastSubnetScanAtMs) >= 300_000L) {
            lastSubnetScanAtMs = now
            return true
        }
        return false
    }

    @Synchronized
    fun start(forceRestart: Boolean = true) {
        prefs.normalizeServerCentricIfNeeded()
        if (!prefs.isEnabled || !prefs.isConfigured) {
            stop()
            SyncRepository.updateStatus(
                SyncStatus(false, "未配置或未开启", state = SyncState.IDLE)
            )
            return
        }
        val configSig = currentConfigSignature()
        if (!forceRestart && running && activeKeys != null && activeConfigSignature == configSig) {
            attachLocalRelayBridgeIfNeeded()
            if (!wsOpened && ws == null && reconnectFuture == null && activeBaseUrl().isNotEmpty()) {
                openWebSocket()
            }
            return
        }
        stopInternal(resetStatus = false)
        activeConfigSignature = configSig
        val keys = AnShotCrypto.deriveKeys(prefs.passphrase)
        if (lastActiveRoomId.isNotEmpty() && lastActiveRoomId != keys.roomID) {
            // 切换房间或更换口令时彻底清理旧房间的墓碑与去重状态，严防跨房间串写删除墓碑
            recentDeletedAtMs.clear()
            syncedTimestampById.clear()
            synchronized(seenSet) {
                seenSet.clear()
                seenKeys.clear()
            }
        }
        lastActiveRoomId = keys.roomID
        running = true
        reconnectAttempt = 0
        activeKeys = keys
        attachLocalRelayBridgeIfNeeded()

        if (isServerCentricMode()) {
            // 服务器中心模式：Wi-Fi 与 5G 下均直连公网中心服务器，绝不降级成局域网单点
            usingFallback = false
            openWebSocket()
            return
        }

        if (isDecentralizedLanMode()) {
            val hasWifi = LanDiscoveryHelper.isWifiTransportActive(appContext)
            usingFallback = hasFallbackConfigured() && !hasWifi
            if (activeBaseUrl().isNotEmpty()) {
                if (hasLocalRelayRunning()) {
                    publishDecentralizedOrConnectedStatus()
                }
                openWebSocket()
                if (hasWifi && !usingFallback) {
                    discoverExtraDecentralizedPeersAsync()
                }
            } else {
                // 本机独立开启去中心化局域网房间（尚无已知对等节点）：先立刻进入就绪状态，同时静默搜索同房间其他节点
                publishDecentralizedOrConnectedStatus()
                if (hasWifi) {
                    if (shouldRunLanAutoDiscovery()) {
                        triggerLanAutoDiscoveryAsync(
                            fallbackDelaySec = 20L,
                            reason = "等待同网段节点",
                            fallbackOnMiss = hasFallbackConfigured(),
                            errorCode = SyncErrorCode.NONE,
                            keepLocalReadyOnMiss = hasLocalRelayRunning()
                        )
                    } else {
                        reconnectFuture?.cancel(false)
                        reconnectFuture = scheduler.schedule({
                            if (running && !wsOpened && LanDiscoveryHelper.isWifiTransportActive(appContext)) {
                                triggerLanAutoDiscoveryAsync(
                                    fallbackDelaySec = 20L,
                                    reason = "静默搜索同网段节点",
                                    fallbackOnMiss = hasFallbackConfigured(),
                                    errorCode = SyncErrorCode.NONE,
                                    keepLocalReadyOnMiss = hasLocalRelayRunning()
                                )
                            }
                        }, 9L, TimeUnit.SECONDS)
                    }
                }
            }
            return
        }

        // 其他非公网双通道（如旧版 Tailscale）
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
            sendManifest(currentWs)
            sendJson(JSONObject().put("type", "ping").put("ts", System.currentTimeMillis()))
            if (useFb) {
                if (isServerCentricMode()) {
                    probePrimaryServerFailbackIfNeeded(force = true)
                } else if (LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl) && LanDiscoveryHelper.isWifiTransportActive(appContext)) {
                    probeLanFailbackIfNeeded(force = true)
                }
            }
        } else if (running) {
            reconnectAttempt = 0
            lastLanDiscoveryAtMs = 0L
            lastSubnetScanAtMs = 0L
            if (isServerCentricMode()) {
                usingFallback = false
                if (serverLanFailoverActive) {
                    extraLanPeers.values.forEach { p ->
                        p.ws?.takeIf { p.opened }?.let { sendManifest(it) }
                    }
                }
                openWebSocket()
                return
            }
            val primaryIsLan = isDecentralizedLanMode() || LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)
            val hasWifi = LanDiscoveryHelper.isWifiTransportActive(appContext)
            if (primaryIsLan && hasWifi) {
                if (!lanDiscoveryInFlight) {
                    reconnectFuture?.cancel(false)
                    reconnectFuture = null
                    ws?.cancel()
                    ws = null
                    wsOpened = false
                    usingFallback = false
                    triggerLanAutoDiscoveryAsync(
                        fallbackDelaySec = 2L,
                        reason = "正在搜索局域网对等节点",
                        fallbackOnMiss = hasFallbackConfigured(),
                        errorCode = SyncErrorCode.NETWORK,
                        keepLocalReadyOnMiss = hasLocalRelayRunning(),
                        forceSubnetScan = true
                    )
                }
                return
            }
            usingFallback = hasFallbackConfigured() && primaryIsLan && !hasWifi
            if (activeBaseUrl().isNotEmpty()) {
                openWebSocket()
            } else {
                publishDecentralizedOrConnectedStatus()
            }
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
        verifiedPeerLanEndpoints.clear()
        val previousWifi = lastKnownWifiActive
        lastKnownWifiActive = hasWifi
        val becameWifi = wifiJustConnected || (previousWifi == false && hasWifi)

        if (isServerCentricMode()) {
            // 服务器中心模式：网络变化时始终优先连回公网中心服务器；若离开 Wi-Fi 则立即关闭按需局域网兜底并重拨公网
            var exitedFailover = false
            if (!hasWifi && serverLanFailoverActive) {
                exitServerLanFailover()
                exitedFailover = true
            } else if (hasWifi && serverLanFailoverActive && becameWifi) {
                refreshServerFailoverLanPeersAsync(force = true)
            }
            if (ws == null || !wsOpened || exitedFailover) {
                if (ws != null && !wsOpened && !becameWifi && !exitedFailover) return
                reconnectAttempt = 0
                usingFallback = false
                openWebSocket()
            } else if (usingFallback) {
                probePrimaryServerFailbackIfNeeded(force = true)
            }
            return
        }

        val primaryIsLan = isDecentralizedLanMode() || LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)
        val hasFallback = hasFallbackConfigured()

        if (ws == null || !wsOpened) {
            // 若已有一条半开握手在跑但并非刚切入 Wi-Fi，避免连续的 onCapabilitiesChanged 回调打断正常握手
            if (ws != null && !wsOpened && !becameWifi) {
                return
            }
            reconnectAttempt = 0
            if (becameWifi) {
                lastLanDiscoveryAtMs = 0L
                lastSubnetScanAtMs = 0L
            }
            if (primaryIsLan && hasWifi && (becameWifi || shouldRunLanAutoDiscovery())) {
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
                        errorCode = SyncErrorCode.NETWORK,
                        keepLocalReadyOnMiss = hasLocalRelayRunning(),
                        forceSubnetScan = becameWifi
                    )
                }
                return
            }
            if (hasFallback && primaryIsLan) {
                usingFallback = !hasWifi
            }
            if (activeBaseUrl().isNotEmpty()) {
                openWebSocket()
            } else {
                publishDecentralizedOrConnectedStatus()
            }
            return
        }

        if (hasFallback && primaryIsLan) {
            if (!hasWifi && !usingFallback) {
                // 走出 Wi-Fi 切到 5G：立刻切到 Tailscale 兜底，不等 25s 心跳超时。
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

                recentDeletedAtMs.remove(id.trim().lowercase(Locale.ROOT))
                recordSyncedTimestamp(id, now)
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
                if (!outboundBlobOk && !localBlobOk && !meshBlobOk) return@runCatching PushStatus.FAILED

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

                recentDeletedAtMs.remove(id.trim().lowercase(Locale.ROOT))
                recordSyncedTimestamp(id, now)
                if (!transmitEnvelope(env, keys)) {
                    return@runCatching PushStatus.FAILED
                }
                // 服务器在线且处于同 Wi-Fi 时：异步将加密 Blob 预推至已过 HMAC 验签的同子网对端缓存，不阻塞主发送链路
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
    fun deleteItems(itemIds: List<String>) {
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
                    recentDeletedAtMs.remove(updated.id.trim().lowercase(Locale.ROOT))
                    recordSyncedTimestamp(updated.id, now)
                    transmitEnvelope(env, keys)
                }
            }
        }
        return updated
    }

    private fun stopInternal(resetStatus: Boolean) {
        running = false
        activeConfigSignature = ""
        heartbeatFuture?.cancel(false)
        heartbeatFuture = null
        reconnectFuture?.cancel(false)
        reconnectFuture = null
        currentWsClosed?.set(true)
        currentWsClosed = null
        ws?.close(1000, "stopped")
        ws = null
        wsOpened = false
        outboundPeerDeviceId = ""
        outboundReportedPeers = 1
        synchronized(lanMeshLock) {
            closeAllExtraLanPeersLocked()
            if (serverLanFailoverActive) {
                serverLanFailoverActive = false
            }
        }
        SyncRuntime.setFailoverLanRelayActive(appContext, false)
        peerLanEndpointsByDeviceId.clear()
        verifiedPeerLanEndpoints.clear()
        if (resetStatus) {
            recentDeletedAtMs.clear()
            syncedTimestampById.clear()
            lastActiveRoomId = ""
            synchronized(seenSet) {
                seenSet.clear()
                seenKeys.clear()
            }
        }
        activeKeys = null
        SyncRuntime.getLocalRelayServer()?.let { relay ->
            relay.onExternalEnvelope = null
            relay.onPeersChanged = null
        }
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
        currentWsClosed?.set(true)
        currentWsClosed = null
        ws?.cancel()
        ws = null
        wsOpened = false
        outboundPeerDeviceId = ""
        outboundReportedPeers = 1

        val useFb = usingFallback && hasFallbackConfigured()
        val base = activeBaseUrl(useFb)
        if (base.isEmpty()) {
            publishDecentralizedOrConnectedStatus()
            return
        }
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

        // 去中心化局域网模式（或服务器断网自动兜底期间）若本机已有活跃局域网通道，保持在线态并后台静默重连
        val localHasInbound = hasLocalRelayRunning() && (SyncRuntime.getLocalRelayServer()?.inboundClientCount() ?: 0) > 0
        if (serverLanFailoverActive || (localHasInbound && !useFb)) {
            publishDecentralizedOrConnectedStatus()
        } else {
            val routeSuffix = if (routeLabel.isNotEmpty()) "（$routeLabel）" else ""
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = false,
                    label = "连接中$routeSuffix…",
                    state = SyncState.CONNECTING,
                    channel = activeChannel(useFb)
                )
            )
        }
        val request = Request.Builder()
            .url(sb.toString())
            .applyAuthHeaders(keys, key)
            .build()

        val wsClosedToken = AtomicBoolean(false)
        currentWsClosed = wsClosedToken
        val createdWs = clientForUrl(base).newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (wsClosedToken.get()) return
                ws = webSocket
                wsOpened = true
                reconnectAttempt = 0
                if (!useFb && LanDiscoveryHelper.isPrivateLanUrl(base)) {
                    prefs.recordLearnedLanEndpoints(emptyList(), activeUrl = base)
                }
                heartbeatFuture?.cancel(false)
                heartbeatFuture = scheduler.scheduleWithFixedDelay({
                    if (running && !wsClosedToken.get()) {
                        sendJson(JSONObject().put("type", "ping").put("ts", System.currentTimeMillis()))
                        if (useFb) {
                            if (isServerCentricMode()) {
                                probePrimaryServerFailbackIfNeeded(force = false, minIntervalMs = 30_000L)
                            } else if (LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl) &&
                                LanDiscoveryHelper.isWifiTransportActive(appContext)
                            ) {
                                probeLanFailbackIfNeeded(force = false, minIntervalMs = 45_000L)
                            }
                        }
                    }
                }, 25, 25, TimeUnit.SECONDS)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (wsClosedToken.get()) return
                handleInboundMessage(text, useFb)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (!wsClosedToken.compareAndSet(false, true)) return
                val code = response?.code
                val msg = if (code == 403) "访问密钥错误（403）" else (t.message ?: "连接中断")
                val errorCode = if (code == 403) SyncErrorCode.AUTH_403 else SyncErrorCode.NETWORK
                scheduleReconnect(msg, failedOnFallback = useFb, errorCode = errorCode)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (!wsClosedToken.compareAndSet(false, true)) return
                if (running) {
                    scheduleReconnect("连接已关闭", failedOnFallback = useFb, errorCode = SyncErrorCode.CLOSED)
                }
            }
        })
        if (!wsClosedToken.get()) {
            ws = createdWs
        } else {
            runCatching { createdWs.cancel() }
        }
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
        outboundPeerDeviceId = ""
        outboundReportedPeers = 1
        reconnectAttempt++
        val delaySec = minOf(30L, 1L shl minOf(reconnectAttempt - 1, 5))

        val hasFallback = hasFallbackConfigured()
        val hasWifi = LanDiscoveryHelper.isWifiTransportActive(appContext)

        // 1) 服务器中心模式：公网服务器暂不可达时，若处于 Wi-Fi 自动拉起按需局域网兜底网格（零手动切换），
        // 后台持续探测公网服务器恢复并自动回切 + Manifest 对账补齐离线数据。
        if (isServerCentricMode()) {
            if (!failedOnFallback) {
                if (errorCode != SyncErrorCode.AUTH_403 && hasWifi) {
                    enterServerLanFailover()
                    val probeDelay = minOf(20L, maxOf(4L, delaySec))
                    reconnectFuture?.cancel(false)
                    reconnectFuture = scheduler.schedule({ openWebSocket() }, probeDelay, TimeUnit.SECONDS)
                    return
                }
                val fbReachable = hasFallback &&
                    errorCode != SyncErrorCode.AUTH_403 &&
                    (!LanDiscoveryHelper.isPrivateLanUrl(prefs.fallbackServerUrl) || hasWifi)
                if (fbReachable) {
                    usingFallback = true
                    reconnectAttempt = 0
                    SyncRepository.updateStatus(
                        SyncStatus(
                            connected = false,
                            label = "服务器暂不可达，已切至${activeRouteLabel(true)}…",
                            state = SyncState.SWITCHING,
                            errorCode = SyncErrorCode.NONE,
                            channel = activeChannel(true)
                        )
                    )
                    openWebSocket()
                    return
                }
            } else {
                // 备用通道断连时切回公网中心服务器重试
                usingFallback = false
            }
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
            return
        }

        // 2) 去中心化局域网模式：某个对等节点离线时（如 Mac 休眠）本机中继仍保持在线，同时后台探测其他节点
        if (isDecentralizedLanMode()) {
            if (!failedOnFallback) {
                if (errorCode != SyncErrorCode.AUTH_403 && hasWifi && shouldRunLanAutoDiscovery()) {
                    triggerLanAutoDiscoveryAsync(
                        fallbackDelaySec = delaySec,
                        reason = reason,
                        fallbackOnMiss = hasFallback,
                        errorCode = errorCode,
                        keepLocalReadyOnMiss = hasLocalRelayRunning()
                    )
                    return
                }
                if (hasFallback && !hasWifi) {
                    usingFallback = true
                    reconnectAttempt = 0
                    openWebSocket()
                    return
                }
            } else if (hasWifi && shouldRunLanAutoDiscovery()) {
                triggerLanAutoDiscoveryAsync(
                    fallbackDelaySec = delaySec,
                    reason = reason,
                    fallbackOnMiss = false,
                    errorCode = errorCode,
                    keepLocalReadyOnMiss = hasLocalRelayRunning()
                )
                return
            }

            if (hasLocalRelayRunning()) {
                publishDecentralizedOrConnectedStatus()
                val quietDelay = minOf(25L, maxOf(8L, delaySec * 2L))
                reconnectFuture?.cancel(false)
                reconnectFuture = scheduler.schedule({
                    if (!running || wsOpened) return@schedule
                    if (LanDiscoveryHelper.isWifiTransportActive(appContext) && shouldRunLanAutoDiscovery()) {
                        triggerLanAutoDiscoveryAsync(
                            fallbackDelaySec = quietDelay,
                            reason = "静默搜索同网段节点",
                            fallbackOnMiss = false,
                            errorCode = SyncErrorCode.NONE,
                            keepLocalReadyOnMiss = true
                        )
                    } else if (activeBaseUrl().isNotEmpty()) {
                        openWebSocket()
                    }
                }, quietDelay, TimeUnit.SECONDS)
                return
            }
        }

        val primaryIsLan = LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)
        if (!failedOnFallback) {
            if (errorCode != SyncErrorCode.AUTH_403 && primaryIsLan && hasWifi && shouldRunLanAutoDiscovery()) {
                triggerLanAutoDiscoveryAsync(delaySec, reason, fallbackOnMiss = hasFallback, errorCode = errorCode)
                return
            }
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
        if (isServerCentricMode()) return false
        if (!isDecentralizedLanMode() && !LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)) return false
        val now = System.currentTimeMillis()
        // 避免高频扫描：首次断连立刻搜寻，之后至少间隔 8 秒
        return (now - lastLanDiscoveryAtMs) >= 8_000L
    }

    private fun triggerLanAutoDiscoveryAsync(
        fallbackDelaySec: Long,
        reason: String,
        fallbackOnMiss: Boolean,
        errorCode: SyncErrorCode = SyncErrorCode.NETWORK,
        keepLocalReadyOnMiss: Boolean = false,
        forceSubnetScan: Boolean = false
    ) {
        val keys = activeKeys ?: return
        lanDiscoveryInFlight = true
        lastLanDiscoveryAtMs = System.currentTimeMillis()
        val allowSubnet = consumeSubnetScanAllowance(force = forceSubnetScan)
        val silentWithLocalRelay = keepLocalReadyOnMiss && hasLocalRelayRunning()
        if (silentWithLocalRelay) {
            publishDecentralizedOrConnectedStatus()
        } else {
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = false,
                    label = "正在局域网寻找同房间节点…",
                    state = SyncState.SEARCHING,
                    errorCode = SyncErrorCode.NONE,
                    channel = SyncChannel.LAN
                )
            )
        }
        discoveryExecutor.execute {
            val currentUrl = prefs.serverUrl
            val discoveredList = runCatching {
                LanDiscoveryHelper.discoverLanPeers(
                    context = appContext,
                    currentServerUrl = currentUrl,
                    keys = keys,
                    accessKey = prefs.accessKey,
                    timeoutMs = if (fallbackOnMiss) 2600L else 4200L,
                    learnedLanUrls = prefs.learnedLanUrls,
                    learnedLanHostName = prefs.learnedLanHostName,
                    excludeDeviceId = prefs.deviceId,
                    excludeLocalPort = SyncRuntime.activeLocalHostPort,
                    maxPeers = extraPeerMaxCount,
                    allowSubnetFallback = allowSubnet
                )
            }.getOrDefault(emptyList()).filter { it.isNotBlank() && !isSelfTargetUrl(it) }
            lanDiscoveryInFlight = false
            if (!running) return@execute
            val discovered = discoveredList.firstOrNull()
            if (!discovered.isNullOrBlank()) {
                if (discovered != prefs.serverUrl) {
                    prefs.serverUrl = discovered
                    SyncBridgeProvider.notifyStateChanged(appContext)
                }
                prefs.recordLearnedLanEndpoints(discoveredList, activeUrl = discovered)
                usingFallback = false
                reconnectAttempt = 0
                if (!silentWithLocalRelay) {
                    SyncRepository.updateStatus(
                        SyncStatus(
                            connected = false,
                            label = "已发现同网段节点，正在连接…",
                            state = SyncState.CONNECTING,
                            channel = SyncChannel.LAN
                        )
                    )
                }
                openWebSocket()
                // 多节点去中心化网格：同时接入其余同网段对等设备，根治 4+ 设备分岛裂脑
                for (extraUrl in discoveredList.drop(1)) {
                    connectExtraLanPeer(extraUrl)
                }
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
            } else if (keepLocalReadyOnMiss && hasLocalRelayRunning()) {
                // 去中心化本机节点继续在线等待，指数退避静默探测（仅走 NSD/已学地址，受 5 分钟冷却限制不触发 /24 风暴）
                publishDecentralizedOrConnectedStatus()
                val quietDelay = minOf(120L, maxOf(30L, fallbackDelaySec * 2L))
                reconnectFuture?.cancel(false)
                reconnectFuture = scheduler.schedule({
                    if (running && !wsOpened && LanDiscoveryHelper.isWifiTransportActive(appContext)) {
                        triggerLanAutoDiscoveryAsync(
                            fallbackDelaySec = quietDelay,
                            reason = "静默搜索同网段节点",
                            fallbackOnMiss = false,
                            errorCode = SyncErrorCode.NONE,
                            keepLocalReadyOnMiss = true,
                            forceSubnetScan = false
                        )
                    }
                }, quietDelay, TimeUnit.SECONDS)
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
     * 服务器中心模式的 Make-Before-Break 回切：当前处于备用通道时后台静默探测公网中心服务器，确认恢复后无缝回切。
     */
    private fun probePrimaryServerFailbackIfNeeded(force: Boolean, minIntervalMs: Long = 30_000L) {
        if (!running || !usingFallback || !isServerCentricMode() || lanFailbackProbeInFlight) return
        val keys = activeKeys ?: return
        val now = System.currentTimeMillis()
        if (!force && (now - lastLanFailbackProbeAtMs) < minIntervalMs) return

        lanFailbackProbeInFlight = true
        lastLanFailbackProbeAtMs = now
        discoveryExecutor.execute {
            try {
                val ok = LanDiscoveryHelper.quickProbeEndpoint(
                    baseUrl = prefs.serverUrl,
                    keys = keys,
                    accessKey = prefs.accessKey,
                    timeoutMs = 1500L,
                    context = appContext
                )
                if (ok && running && usingFallback) {
                    usingFallback = false
                    reconnectAttempt = 0
                    openWebSocket()
                }
            } finally {
                lanFailbackProbeInFlight = false
            }
        }
    }

    /**
     * Make-Before-Break 自动回切局域网：当前在 Tailscale 兜底通道且手机已接入 Wi-Fi 时，
     * 后台静默探测局域网节点；只有确认可达后才平滑回切，探不通绝不打断活跃兜底连接。
     */
    private fun probeLanFailbackIfNeeded(force: Boolean, minIntervalMs: Long = 6_000L) {
        if (!running || !usingFallback || !hasFallbackConfigured() || lanFailbackProbeInFlight) return
        if (isServerCentricMode()) return
        if (!isDecentralizedLanMode() && !LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)) return
        val keys = activeKeys ?: return
        val now = System.currentTimeMillis()
        if (!force && (now - lastLanFailbackProbeAtMs) < minIntervalMs) return

        lanFailbackProbeInFlight = true
        lastLanFailbackProbeAtMs = now
        discoveryExecutor.execute {
            try {
                val lanUrl = prefs.serverUrl
                var targetLan: String? = null
                if (lanUrl.isNotBlank() && !isSelfTargetUrl(lanUrl) &&
                    LanDiscoveryHelper.quickProbeEndpoint(
                        lanUrl,
                        keys,
                        prefs.accessKey,
                        timeoutMs = 1100L,
                        context = appContext,
                        excludeDeviceId = prefs.deviceId
                    )
                ) {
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
                            learnedLanHostName = prefs.learnedLanHostName,
                            excludeDeviceId = prefs.deviceId,
                            excludeLocalPort = SyncRuntime.activeLocalHostPort
                        )
                    }.getOrNull()
                }
                if (!running || !usingFallback) return@execute
                if (!targetLan.isNullOrBlank() && !isSelfTargetUrl(targetLan)) {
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

    /**
     * 学习服务端通过 `hello`/`presence` 下发的多网卡直连地址与 `.local` 主机名（参考 T3 Code `learnRoutes`）。
     */
    private fun learnLanRoutesFromMessage(msg: JSONObject, fromFallback: Boolean) {
        if (isServerCentricMode() || fromFallback) return
        val arr = msg.optJSONArray("directEndpoints")
        val endpoints = if (arr != null && arr.length() > 0) {
            buildList(arr.length()) {
                for (i in 0 until arr.length()) {
                    val v = arr.optString(i, "").trim()
                    if (v.isNotEmpty() && !isSelfTargetUrl(v)) add(v)
                }
            }
        } else {
            emptyList()
        }
        val hostName = msg.optString("lanHostName", "").trim().takeIf { it.isNotEmpty() }
        val activeUrl = prefs.serverUrl.takeIf { LanDiscoveryHelper.isPrivateLanUrl(it) && !isSelfTargetUrl(it) }
        if (endpoints.isNotEmpty() || hostName != null || activeUrl != null) {
            prefs.recordLearnedLanEndpoints(
                endpoints = endpoints,
                hostName = hostName,
                activeUrl = activeUrl
            )
        }
    }

    private fun publishConnectedStatus(fromFallback: Boolean) {
        currentPeers = computeTotalPeers()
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

    private fun applyRemoteEnvelope(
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

    private fun loadLocalRelayBlobAsync(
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

    private fun downloadBlobAsync(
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

    private fun transmitEnvelope(env: JSONObject, keys: AnShotCrypto.DerivedKeys): Boolean {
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
        if (currentWs != null && wsOpened &&
            currentWs.send(JSONObject().put("type", "push").put("item", env).toString())
        ) {
            return true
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

    private fun recordDeletedTombstone(itemId: String, timestampMs: Long) {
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

    private fun recordSyncedTimestamp(itemId: String, timestampMs: Long) {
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

    private fun buildLocalManifestJsonArray(): JSONArray {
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

    private fun sendManifest(targetWs: WebSocket) {
        val msg = JSONObject()
            .put("type", "manifest")
            .put("manifest", buildLocalManifestJsonArray())
        targetWs.send(msg.toString())
    }

    private fun handleReconcileMissingIds(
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

    private fun isSafePeerLanEndpoint(raw: String): String? {
        val norm = AnShotCrypto.normalizeServerUrl(raw)
        if (!norm.startsWith("http://")) return null
        val uri = runCatching { URI(norm) }.getOrNull() ?: return null
        if (!uri.scheme.equals("http", ignoreCase = true)) return null
        if (!uri.userInfo.isNullOrEmpty() || !uri.query.isNullOrEmpty() || !uri.fragment.isNullOrEmpty()) return null
        val path = uri.path.orEmpty()
        if (path.isNotEmpty() && path != "/") return null
        val port = uri.port
        if (port !in 1..65535) return null
        val host = uri.host?.trim().orEmpty()
        if (host.isEmpty() || LanDiscoveryHelper.extractPrivateSubnetPrefix(host) == null) return null
        if (isSelfTargetUrl(norm)) return null
        return "http://$host:$port"
    }

    private fun updatePeerLanEndpointsFromMessage(msg: JSONObject) {
        val arr = msg.optJSONArray("peerLanEndpoints")
        if (arr == null || arr.length() == 0) {
            peerLanEndpointsByDeviceId.clear()
            return
        }
        val next = HashMap<String, List<String>>()
        val allDiscoveredUrls = ArrayList<String>()
        for (i in 0 until arr.length()) {
            val obj = arr.optJSONObject(i) ?: continue
            val devId = obj.optString("deviceId", "").trim()
            if (devId.isEmpty() || devId == prefs.deviceId) continue
            val eps = obj.optJSONArray("endpoints") ?: continue
            val urls = ArrayList<String>()
            for (j in 0 until minOf(eps.length(), 6)) {
                val safe = isSafePeerLanEndpoint(eps.optString(j, "")) ?: continue
                if (safe !in urls) {
                    urls.add(safe)
                    allDiscoveredUrls.add(safe)
                }
            }
            if (urls.isNotEmpty()) {
                next[devId] = urls
            }
        }
        peerLanEndpointsByDeviceId.clear()
        peerLanEndpointsByDeviceId.putAll(next)
        if (allDiscoveredUrls.isNotEmpty()) {
            prefs.recordLearnedLanEndpoints(allDiscoveredUrls)
        }
    }

    private fun verifyPeerLanRoomProof(
        lanBaseUrl: String,
        expectedDeviceId: String,
        keys: AnShotCrypto.DerivedKeys
    ): Boolean {
        val now = System.currentTimeMillis()
        val cacheKey = "$expectedDeviceId|$lanBaseUrl"
        verifiedPeerLanEndpoints[cacheKey]?.let { (ts, ok) ->
            if (now - ts < 90_000L) return ok
        }
        val probeClient = clientForUrl(lanBaseUrl).newBuilder()
            .connectTimeout(350, TimeUnit.MILLISECONDS)
            .readTimeout(450, TimeUnit.MILLISECONDS)
            .callTimeout(700, TimeUnit.MILLISECONDS)
            .pingInterval(0, TimeUnit.MILLISECONDS)
            .build()
        val detail = LanDiscoveryHelper.probeEndpointDetailed(
            client = probeClient,
            baseUrl = lanBaseUrl,
            keys = keys,
            accessKey = "",
            requireProof = true,
            excludeDeviceId = prefs.deviceId
        )
        val ok = detail.match == LanDiscoveryHelper.ProbeMatch.MATCH_ACTIVE_ROOM &&
            (expectedDeviceId.isEmpty() || detail.deviceId.isEmpty() || detail.deviceId == expectedDeviceId)
        verifiedPeerLanEndpoints[cacheKey] = now to ok
        if (verifiedPeerLanEndpoints.size > 64) {
            verifiedPeerLanEndpoints.clear()
            verifiedPeerLanEndpoints[cacheKey] = now to ok
        }
        return ok
    }

    private fun uploadBlobToUrl(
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
            clientForUrl(baseUrl).newBuilder()
                .connectTimeout(450, TimeUnit.MILLISECONDS)
                .writeTimeout(1200, TimeUnit.MILLISECONDS)
                .readTimeout(1000, TimeUnit.MILLISECONDS)
                .callTimeout(1800, TimeUnit.MILLISECONDS)
                .pingInterval(0, TimeUnit.MILLISECONDS)
                .build()
        } else {
            httpClientForUrl(baseUrl)
        }
        return runCatching { effectiveClient.newCall(req).execute().use { it.isSuccessful } }.getOrDefault(false)
    }

    private fun downloadRawBlobFastLan(
        lanBaseUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        blobId: String
    ): ByteArray? {
        val req = Request.Builder()
            .url("$lanBaseUrl/api/v1/blobs/$blobId")
            .applyAuthHeaders(keys, "")
            .build()
        val fastClient = clientForUrl(lanBaseUrl).newBuilder()
            .connectTimeout(450, TimeUnit.MILLISECONDS)
            .readTimeout(1500, TimeUnit.MILLISECONDS)
            .callTimeout(2200, TimeUnit.MILLISECONDS)
            .pingInterval(0, TimeUnit.MILLISECONDS)
            .build()
        return runCatching {
            fastClient.newCall(req).execute().use { resp ->
                if (resp.isSuccessful) resp.body?.bytes() else null
            }
        }.getOrNull()
    }

    private fun prepushBlobToSameSubnetPeers(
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

    private fun enterServerLanFailover() {
        if (!running || !isServerCentricMode()) return
        val firstEnter: Boolean
        synchronized(lanMeshLock) {
            firstEnter = !serverLanFailoverActive
            serverLanFailoverActive = true
        }
        SyncRuntime.setFailoverLanRelayActive(appContext, true)
        attachLocalRelayBridgeIfNeeded()
        publishDecentralizedOrConnectedStatus()
        if (firstEnter) {
            SyncBridgeProvider.notifyStateChanged(appContext)
        }
        refreshServerFailoverLanPeersAsync(force = firstEnter)
    }

    private fun exitServerLanFailover() {
        val wasActive: Boolean
        synchronized(lanMeshLock) {
            wasActive = serverLanFailoverActive
            serverLanFailoverActive = false
            closeAllExtraLanPeersLocked()
        }
        SyncRuntime.setFailoverLanRelayActive(appContext, false)
        if (wasActive) {
            SyncBridgeProvider.notifyStateChanged(appContext)
        }
    }

    private fun discoverExtraDecentralizedPeersAsync() {
        val keys = activeKeys ?: return
        if (!running || !isDecentralizedLanMode() || lanDiscoveryInFlight) return
        val now = System.currentTimeMillis()
        if (now - lastLanDiscoveryAtMs < 15_000L) return
        lanDiscoveryInFlight = true
        lastLanDiscoveryAtMs = now
        val allowSubnet = consumeSubnetScanAllowance(force = false)
        discoveryExecutor.execute {
            val found = runCatching {
                LanDiscoveryHelper.discoverLanPeers(
                    context = appContext,
                    currentServerUrl = prefs.serverUrl,
                    keys = keys,
                    accessKey = "",
                    timeoutMs = 2600L,
                    learnedLanUrls = prefs.learnedLanUrls,
                    learnedLanHostName = prefs.learnedLanHostName,
                    excludeDeviceId = prefs.deviceId,
                    excludeLocalPort = SyncRuntime.activeLocalHostPort,
                    maxPeers = extraPeerMaxCount,
                    allowSubnetFallback = allowSubnet
                )
            }.getOrDefault(emptyList())
            lanDiscoveryInFlight = false
            if (!running || !isDecentralizedLanMode()) return@execute
            for (url in found) {
                connectExtraLanPeer(url)
            }
            publishDecentralizedOrConnectedStatus()
        }
    }

    private fun refreshServerFailoverLanPeersAsync(force: Boolean = false) {
        val keys = activeKeys ?: return
        if (!running || !serverLanFailoverActive || lanDiscoveryInFlight) return
        val now = System.currentTimeMillis()
        val hasConnectedLanPeers = extraLanPeers.values.any { it.opened } ||
            (SyncRuntime.getLocalRelayServer()?.inboundClientCount() ?: 0) > 0
        // 已有局域网对等连接时 60s 轻探一次，未找到节点时 15s 探一次，杜绝每 20s 无休止 /24 子网扫描耗电
        val minInterval = if (hasConnectedLanPeers) 60_000L else 15_000L
        if (!force && (now - lastLanDiscoveryAtMs) < minInterval) return
        lanDiscoveryInFlight = true
        lastLanDiscoveryAtMs = now
        val allowSubnet = consumeSubnetScanAllowance(force = force)
        val seedUrls = LinkedHashSet<String>()
        peerLanEndpointsByDeviceId.values.forEach { seedUrls.addAll(it) }
        seedUrls.addAll(prefs.learnedLanUrls)
        if (prefs.fallbackServerUrl.isNotBlank() && LanDiscoveryHelper.isPrivateLanUrl(prefs.fallbackServerUrl)) {
            seedUrls.add(prefs.fallbackServerUrl)
        }
        discoveryExecutor.execute {
            val found = runCatching {
                LanDiscoveryHelper.discoverLanPeers(
                    context = appContext,
                    currentServerUrl = seedUrls.firstOrNull().orEmpty(),
                    keys = keys,
                    accessKey = "",
                    timeoutMs = 2600L,
                    learnedLanUrls = seedUrls.toList(),
                    learnedLanHostName = prefs.learnedLanHostName,
                    excludeDeviceId = prefs.deviceId,
                    excludeLocalPort = SyncRuntime.activeLocalHostPort,
                    maxPeers = extraPeerMaxCount,
                    allowSubnetFallback = allowSubnet
                )
            }.getOrDefault(emptyList())
            lanDiscoveryInFlight = false
            if (!running || !serverLanFailoverActive) return@execute
            for (url in found) {
                connectExtraLanPeer(url)
            }
            // 若同 Wi-Fi 未发现局域网对等节点且配置了 Tailscale 等非局域网备用通道，自动尝试切换备用通道
            val anyLanConnected = found.isNotEmpty() ||
                extraLanPeers.values.any { it.opened } ||
                (SyncRuntime.getLocalRelayServer()?.inboundClientCount() ?: 0) > 0
            if (!anyLanConnected && hasFallbackConfigured() && !LanDiscoveryHelper.isPrivateLanUrl(prefs.fallbackServerUrl)) {
                exitServerLanFailover()
                usingFallback = true
                reconnectAttempt = 0
                openWebSocket()
                return@execute
            }
            publishDecentralizedOrConnectedStatus()
        }
    }

    private fun connectExtraLanPeer(rawUrl: String) {
        val keys = activeKeys ?: return
        val norm = AnShotCrypto.normalizeServerUrl(rawUrl)
        if (norm.isEmpty() || isSelfTargetUrl(norm)) return
        val conn: LanPeerConn
        synchronized(lanMeshLock) {
            if (!running || (!serverLanFailoverActive && !isDecentralizedLanMode())) return
            if (!serverLanFailoverActive && norm == AnShotCrypto.normalizeServerUrl(prefs.serverUrl)) return
            val existing = extraLanPeers[norm]
            if (existing != null && !existing.closed.get()) return
            if (extraLanPeers.size >= extraPeerMaxCount) return
            conn = LanPeerConn(baseUrl = norm)
            extraLanPeers[norm] = conn
        }
        val wsBase = when {
            norm.startsWith("https://", true) -> "wss://" + norm.substring(8)
            norm.startsWith("http://", true) -> "ws://" + norm.substring(7)
            else -> "ws://$norm"
        }
        fun enc(v: String) = URLEncoder.encode(v, "UTF-8")
        val url = "$wsBase/ws?room=${enc(keys.roomID)}&token=${enc(keys.authToken)}&since=0" +
            "&deviceId=${enc(prefs.deviceId)}&deviceName=${enc(prefs.deviceName)}&platform=android"
        val req = Request.Builder()
            .url(url)
            .applyAuthHeaders(keys, "")
            .build()
        val createdWs = clientForUrl(norm).newWebSocket(req, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (conn.closed.get()) {
                    runCatching { webSocket.close(1000, "closed") }
                    return
                }
                conn.ws = webSocket
                conn.opened = true
                publishDecentralizedOrConnectedStatus()
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (conn.closed.get()) return
                handleExtraLanPeerMessage(conn, webSocket, text)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (!conn.closed.compareAndSet(false, true)) return
                conn.opened = false
                conn.ws = null
                extraLanPeers.remove(norm, conn)
                publishDecentralizedOrConnectedStatus()
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (!conn.closed.compareAndSet(false, true)) return
                conn.opened = false
                conn.ws = null
                extraLanPeers.remove(norm, conn)
                publishDecentralizedOrConnectedStatus()
            }
        })
        synchronized(lanMeshLock) {
            if (conn.closed.get()) {
                runCatching { createdWs.cancel() }
            } else {
                conn.ws = createdWs
            }
        }
    }

    private fun handleExtraLanPeerMessage(conn: LanPeerConn, peerWs: WebSocket, raw: String) {
        val msg = runCatching { JSONObject(raw) }.getOrNull() ?: return
        when (msg.optString("type")) {
            "hello", "snapshot" -> {
                if (msg.optString("type") == "hello") {
                    val hostDevId = msg.optString("hostDeviceId", "").trim()
                    if (hostDevId.isNotEmpty()) {
                        val dupPeer = hostDevId == prefs.deviceId ||
                            (wsOpened && hostDevId == outboundPeerDeviceId) ||
                            extraLanPeers.values.any { it !== conn && it.opened && it.peerDeviceId == hostDevId } ||
                            (SyncRuntime.getLocalRelayServer()?.connectedPeerDeviceIds()?.contains(hostDevId) == true)
                        if (dupPeer) {
                            conn.closed.set(true)
                            conn.opened = false
                            conn.ws = null
                            extraLanPeers.remove(conn.baseUrl, conn)
                            peerWs.close(1000, "dup")
                            publishDecentralizedOrConnectedStatus()
                            return
                        }
                        conn.peerDeviceId = hostDevId
                    }
                    peerWs.send(JSONObject().put("type", "ping").put("ts", System.currentTimeMillis()).toString())
                    sendManifest(peerWs)
                }
                val items = msg.optJSONArray("items") ?: JSONArray()
                for (i in 0 until items.length()) {
                    items.optJSONObject(i)?.let {
                        applyRemoteEnvelope(
                            env = it,
                            allowAutoWriteClipboard = false,
                            fromFallback = false,
                            sourceBaseUrlOverride = conn.baseUrl
                        )
                    }
                }
                publishDecentralizedOrConnectedStatus()
            }

            "reconcile" -> {
                val items = msg.optJSONArray("items") ?: JSONArray()
                for (i in 0 until items.length()) {
                    items.optJSONObject(i)?.let {
                        applyRemoteEnvelope(
                            env = it,
                            allowAutoWriteClipboard = false,
                            fromFallback = false,
                            sourceBaseUrlOverride = conn.baseUrl
                        )
                    }
                }
                val missing = msg.optJSONArray("missingIds")
                if (missing != null && missing.length() > 0) {
                    handleReconcileMissingIds(
                        missingIds = missing,
                        targetWs = peerWs,
                        targetBaseUrl = conn.baseUrl,
                        targetAccessKey = ""
                    )
                }
                publishDecentralizedOrConnectedStatus()
            }

            "event" -> {
                msg.optJSONObject("item")?.let {
                    applyRemoteEnvelope(
                        env = it,
                        allowAutoWriteClipboard = prefs.autoWriteClipboard,
                        fromFallback = false,
                        sourceBaseUrlOverride = conn.baseUrl
                    )
                }
                publishDecentralizedOrConnectedStatus()
            }

            "pong" -> {
                val ts = msg.optLong("ts", 0L)
                if (ts > 0L) conn.rttMs = maxOf(1L, System.currentTimeMillis() - ts)
                publishDecentralizedOrConnectedStatus()
            }
        }
    }

    private fun forwardEnvelopeToExtraLanPeers(
        env: JSONObject,
        keys: AnShotCrypto.DerivedKeys,
        encryptedBlob: ByteArray?,
        blobId: String,
        excludeBaseUrl: String?,
        excludeOriginDeviceId: String,
        excludeSenderDeviceId: String = ""
    ) {
        if (extraLanPeers.isEmpty()) return
        val pushText = JSONObject().put("type", "push").put("item", env).toString()
        for (peer in extraLanPeers.values) {
            if (peer.closed.get() || !peer.opened) continue
            val pws = peer.ws ?: continue
            if (excludeBaseUrl != null && peer.baseUrl == excludeBaseUrl) continue
            if (excludeOriginDeviceId.isNotEmpty() && peer.peerDeviceId == excludeOriginDeviceId) continue
            if (excludeSenderDeviceId.isNotEmpty() && peer.peerDeviceId == excludeSenderDeviceId) continue
            runCatching {
                if (blobId.isNotEmpty() && encryptedBlob != null && encryptedBlob.isNotEmpty()) {
                    uploadBlobToUrl(peer.baseUrl, "", keys, blobId, encryptedBlob)
                }
                pws.send(pushText)
            }
        }
    }

    private fun closeAllExtraLanPeersLocked() {
        val snapshot = extraLanPeers.values.toList()
        extraLanPeers.clear()
        for (peer in snapshot) {
            peer.closed.set(true)
            peer.opened = false
            runCatching { peer.ws?.close(1000, "closed") }
            peer.ws = null
        }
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
