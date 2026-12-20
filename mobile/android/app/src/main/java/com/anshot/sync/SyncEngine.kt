package com.anshot.sync

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.net.Uri
import android.os.PowerManager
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
class SyncEngine(internal val appContext: Context) {

    companion object {
        /** 亮屏交互态单一应用层心跳周期（秒）：远低于服务端 90s ReadDeadline，兼顾实时 RTT 与断线感知。 */
        internal const val HEARTBEAT_INTERACTIVE_SEC = 25L
        /** 息屏待机态单一应用层心跳周期（秒）：显著减少蜂窝/Wi-Fi 基带唤醒，仍远低于服务端 90s ReadDeadline。 */
        internal const val HEARTBEAT_IDLE_SEC = 55L
        /** 心跳 ping 发出后最大等待入站帧超时（毫秒），超时即判定为移动网络半开僵尸连接并立即自愈。 */
        internal const val PONG_TIMEOUT_MS = 12_000L
        /** 亮屏态发送前判定长连接疑似半开僵尸的静默阈值（毫秒）。 */
        internal const val STALE_SOCKET_INTERACTIVE_MS = 35_000L
        /** 息屏态发送前判定长连接疑似半开僵尸的静默阈值（毫秒），与 55s 心跳对齐避免误判。 */
        internal const val STALE_SOCKET_IDLE_MS = 65_000L
    }

    internal val prefs = SyncPrefs(appContext)
    // 图片持久化至私有 filesDir/sync_images，避免覆盖升级或系统清理 cacheDir 导致历史图片丢失（仍受 50 条上限淘汰控制）
    internal val imageCacheDir = File(appContext.filesDir, "sync_images").apply { mkdirs() }

    init {
        SyncRepository.attachStorage(File(appContext.filesDir, "sync_history.json"))
        PendingOutbox.attachStorage(
            File(appContext.filesDir, "sync_outbox.json"),
            File(appContext.filesDir, "outbox_images")
        )
        SyncDeduplicator.attachPersistence(object : SyncDeduplicator.StatePersistence {
            override fun load(): SyncDeduplicator.PersistedState = prefs.loadDeduplicatorState()
            override fun save(state: SyncDeduplicator.PersistedState) = prefs.saveDeduplicatorState(state)
        })
    }

    // 极精简 OkHttp 配置：空闲线程 15 秒自动归零，支持服务器主连 + 多节点局域网对等网 + 同 Wi-Fi 大图直拉并发
    internal val okHttpExecutor = ThreadPoolExecutor(
        0,
        8,
        15L,
        TimeUnit.SECONDS,
        SynchronousQueue()
    )

    internal val client = OkHttpClient.Builder()
        .cache(null)
        .connectionPool(ConnectionPool(4, 30, TimeUnit.SECONDS))
        .dispatcher(Dispatcher(okHttpExecutor).apply {
            maxRequests = 12
            maxRequestsPerHost = 4
        })
        .connectTimeout(5, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        // 关闭 OkHttp 独立协议 pingInterval，统一收口到自适应单应用层心跳（亮屏 25s / 息屏 55s），减少 >65% 射频唤醒
        .build()

    internal val defaultHttpClient: OkHttpClient = client.newBuilder()
        .readTimeout(15, TimeUnit.SECONDS)
        .writeTimeout(15, TimeUnit.SECONDS)
        .callTimeout(20, TimeUnit.SECONDS)
        .build()

    internal val defaultFastLanClient: OkHttpClient = client.newBuilder()
        .connectTimeout(450, TimeUnit.MILLISECONDS)
        .writeTimeout(1200, TimeUnit.MILLISECONDS)
        .readTimeout(1500, TimeUnit.MILLISECONDS)
        .callTimeout(2200, TimeUnit.MILLISECONDS)
        .build()

    internal val lanClientCacheLock = Any()
    internal var cachedLanNetwork: android.net.Network? = null
    internal var cachedLocalWifiIp: String? = null
    internal var cachedLanClient: OkHttpClient? = null
    internal var cachedLanHttpClient: OkHttpClient? = null
    internal var cachedLanFastClient: OkHttpClient? = null
    internal var cachedLanRouteAtMs: Long = 0L

    internal fun invalidateLanClientCache() {
        synchronized(lanClientCacheLock) {
            cachedLanNetwork = null
            cachedLocalWifiIp = null
            cachedLanClient = null
            cachedLanHttpClient = null
            cachedLanFastClient = null
            cachedLanRouteAtMs = 0L
        }
    }

    /**
     * 为同网段局域网直连按需复用共享线程池与连接池的 Wi-Fi 专用客户端，
     * 既能穿透全局代理（Clash/V2Ray）与双网加速，又不影响异地 VPN 跨网段或公网自部署连接。
     * 内置 5 秒网络拓扑缓存并在网络变化时即时失效，避免每次请求重复枚举内核网卡、发 Binder IPC 与重建 OkHttpClient。
     */
    internal fun clientForUrl(baseUrl: String): OkHttpClient {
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
                            .build()
                    }
                    cachedLanFastClient = cachedLanClient?.let {
                        it.newBuilder()
                            .connectTimeout(450, TimeUnit.MILLISECONDS)
                            .writeTimeout(1200, TimeUnit.MILLISECONDS)
                            .readTimeout(1500, TimeUnit.MILLISECONDS)
                            .callTimeout(2200, TimeUnit.MILLISECONDS)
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

    internal fun httpClientForUrl(baseUrl: String): OkHttpClient {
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
            .build()
    }

    internal fun fastLanClientForUrl(baseUrl: String): OkHttpClient {
        val base = clientForUrl(baseUrl)
        if (base === client) return defaultFastLanClient
        synchronized(lanClientCacheLock) {
            val cached = cachedLanFastClient
            if (cached != null && base === cachedLanClient) return cached
        }
        return base.newBuilder()
            .connectTimeout(450, TimeUnit.MILLISECONDS)
            .writeTimeout(1200, TimeUnit.MILLISECONDS)
            .readTimeout(1500, TimeUnit.MILLISECONDS)
            .callTimeout(2200, TimeUnit.MILLISECONDS)
            .build()
    }

    // 保活时长 70s > 息屏 55s 单心跳周期，避免息屏每 55s 销毁并重建定时器线程；停止同步时自动回收
    internal val scheduler = ScheduledThreadPoolExecutor(1).apply {
        setKeepAliveTime(70L, TimeUnit.SECONDS)
        allowCoreThreadTimeOut(true)
        removeOnCancelPolicy = true
    }
    /** 轻量推收执行器（文本推送、入站中继转发、删除），不被局域网扫描或大图下载阻塞。 */
    internal val ioExecutor = ThreadPoolExecutor(
        2,
        2,
        20L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ).apply {
        allowCoreThreadTimeOut(true)
    }
    /** 独立发现/下载/对账执行器（局域网发现、大图直拉竞速、Manifest 图片回补）。 */
    internal val discoveryExecutor = ThreadPoolExecutor(
        2,
        2,
        15L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ).apply {
        allowCoreThreadTimeOut(true)
    }

    @Volatile
    internal var ws: WebSocket? = null

    @Volatile
    internal var currentWsClosed: AtomicBoolean? = null

    @Volatile
    internal var wsOpened = false

    @Volatile
    internal var lastInboundAtMs: Long = 0L

    @Volatile
    internal var pendingPingSentAtMs: Long = 0L

    @Volatile
    internal var isScreenInteractive: Boolean =
        runCatching { (appContext.getSystemService(Context.POWER_SERVICE) as? PowerManager)?.isInteractive }.getOrNull() ?: true

    @Volatile
    internal var activeWsUseFallback: Boolean = false

    internal val heartbeatLock = Any()

    internal val outboxFlushing = AtomicBoolean(false)

    @Volatile
    internal var lastActiveRoomId: String = ""

    @Volatile
    internal var lastKnownWifiActive: Boolean? = null

    @Volatile
    internal var running = false

    @Volatile
    internal var activeKeys: AnShotCrypto.DerivedKeys? = null

    @Volatile
    internal var reconnectAttempt = 0

    @Volatile
    internal var currentPeers = 1

    @Volatile
    internal var currentRttMs: Long? = null

    @Volatile
    internal var lanDiscoveryInFlight = false

    @Volatile
    internal var lastLanDiscoveryAtMs = 0L

    @Volatile
    internal var usingFallback = false

    @Volatile
    internal var lanFailbackProbeInFlight = false

    @Volatile
    internal var lastLanFailbackProbeAtMs = 0L

    @Volatile
    internal var outboundPeerDeviceId: String = ""

    @Volatile
    internal var outboundReportedPeers: Int = 1

    /** 服务器中心模式下，公网服务器暂不可达且处于 Wi-Fi 时自动激活的局域网兜底状态。 */
    @Volatile
    internal var serverLanFailoverActive = false

    internal class LanPeerConn(
        val baseUrl: String,
        val closed: AtomicBoolean = AtomicBoolean(false),
        @Volatile var ws: WebSocket? = null,
        @Volatile var opened: Boolean = false,
        @Volatile var peerDeviceId: String = "",
        @Volatile var rttMs: Long? = null
    )

    internal val lanMeshLock = Any()

    /** 多节点去中心化局域网出站连接池（纯局域网副连 + 服务器断网自动兜底网格，上限 4 台不同对等设备）。 */
    internal val extraLanPeers = ConcurrentHashMap<String, LanPeerConn>()
    internal val extraPeerMaxCount = 4

    /** 服务器通过 `hello`/`presence` 下发的同房间其他设备私有局域网端点（用于同 Wi-Fi 大图直拉加速与断网秒切）。 */
    internal val peerLanEndpointsByDeviceId = ConcurrentHashMap<String, List<String>>()

    /** 已通过 `/healthz` HMAC `roomProof` + `deviceId` 零泄露验签的局域网直拉端点缓存（TTL 90s，网络切换即清空）。 */
    internal val verifiedPeerLanEndpoints = ConcurrentHashMap<String, Pair<Long, Boolean>>()

    /** 本地最近删除墓碑与已同步时间戳（按 lowercase 规范键存储，用于无游标 Manifest 对账，防大小写失配与墓碑复活）。 */
    internal val recentDeletedAtMs = ConcurrentHashMap<String, Pair<String, Long>>()
    internal val syncedTimestampById = ConcurrentHashMap<String, Long>()

    internal fun isDecentralizedLanMode(): Boolean = prefs.isDecentralizedLanMode()

    internal fun isServerCentricMode(): Boolean =
        !prefs.localHostEnabled && AnShotCrypto.isPublicInternetUrl(prefs.serverUrl)

    internal fun hasLocalRelayRunning(): Boolean =
        (isDecentralizedLanMode() || serverLanFailoverActive) && SyncRuntime.getLocalRelayServer()?.isRunning == true

    internal fun isSelfTargetUrl(url: String): Boolean {
        if (!hasLocalRelayRunning()) return false
        val norm = AnShotCrypto.normalizeServerUrl(url)
        if (norm.isEmpty()) return false
        val port = LanDiscoveryHelper.extractPort(norm)
        if (port != SyncRuntime.activeLocalHostPort || port <= 0) return false
        val host = LanDiscoveryHelper.extractHost(norm)?.lowercase()?.removePrefix("[")?.removeSuffix("]") ?: return false
        if (host == "127.0.0.1" || host == "localhost" || host == "::1") return true
        return LocalLanRelayServer.detectLocalLanAddresses().any { it.ipAddress == host }
    }

    internal fun hasFallbackConfigured(): Boolean {
        val fb = prefs.fallbackServerUrl
        return fb.isNotBlank() && fb != prefs.serverUrl && !isSelfTargetUrl(fb)
    }

    internal fun activeBaseUrl(useFallbackOverride: Boolean = usingFallback): String {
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

    internal fun activeAccessKey(useFallbackOverride: Boolean = usingFallback): String {
        return if (useFallbackOverride && hasFallbackConfigured()) prefs.fallbackAccessKey else prefs.accessKey
    }

    /** 当前实际通道的结构化表达（UI 层据此取词，不解析 label）。 */
    internal fun activeChannel(useFallbackOverride: Boolean = usingFallback): SyncChannel {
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

    internal fun computeTotalPeers(): Int {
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

    internal fun attachLocalRelayBridgeIfNeeded() {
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

    internal fun publishDecentralizedOrConnectedStatus() {
        if (!running) return
        currentPeers = computeTotalPeers()
        if (wsOpened && !serverLanFailoverActive) {
            publishConnectedStatus(usingFallback && hasFallbackConfigured())
            return
        }
        if (serverLanFailoverActive) {
            val total = currentPeers
            val extraRtt = extraLanPeers.values.mapNotNull { if (it.opened) it.rttMs else null }.minOrNull()
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = true,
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
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = true,
                    peers = total,
                    rttMs = extraRtt,
                    state = SyncState.CONNECTED,
                    channel = if (extraLanPeers.values.any { it.opened }) SyncChannel.LAN else SyncChannel.LOCAL_HOST
                )
            )
        }
    }

    internal var heartbeatFuture: ScheduledFuture<*>? = null
    internal var reconnectFuture: ScheduledFuture<*>? = null
    internal val seenKeys = ArrayDeque<String>()
    internal val seenSet = HashSet<String>()
    internal var activeConfigSignature: String = ""
    @Volatile
    internal var lastSubnetScanAtMs: Long = 0L

    internal fun currentConfigSignature(): String {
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

    internal fun consumeSubnetScanAllowance(force: Boolean): Boolean {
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
                SyncStatus(connected = false, state = SyncState.IDLE)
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
            // 切换房间或更换口令时彻底清理旧房间的墓碑、待发队列与去重状态，严防跨房间串写
            recentDeletedAtMs.clear()
            syncedTimestampById.clear()
            PendingOutbox.clear()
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
        val now = System.currentTimeMillis()
        verifiedPeerLanEndpoints.entries.removeIf { now - it.value.first >= 90_000L }
        ioExecutor.execute {
            runCatching { pruneOrphanImageFiles() }
        }
    }

    internal fun pruneOrphanImageFiles() {
        val cutoff = System.currentTimeMillis() - 10 * 60_000L
        val activePaths = SyncRepository.activeImagePaths()
        imageCacheDir.listFiles()?.forEach { f ->
            if (f.absolutePath !in activePaths && f.lastModified() < cutoff) {
                runCatching { f.delete() }
            }
        }
        // 清理异常闪退遗留的剪贴板暂存临时文件与离线队列孤儿图片
        val stageDir = File(appContext.cacheDir, "clip_stage")
        stageDir.listFiles()?.forEach { f ->
            if (f.lastModified() < cutoff) {
                runCatching { f.delete() }
            }
        }
        val outboxDir = File(appContext.filesDir, "outbox_images")
        val activeOutboxPaths = PendingOutbox.activeImagePaths()
        outboxDir.listFiles()?.forEach { f ->
            if (f.absolutePath !in activeOutboxPaths && f.lastModified() < cutoff) {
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
        QUEUED,
        DUPLICATE,
        OFFLINE,
        FAILED
    }

    /**
     * 亮屏 / 解锁 / Doze 退出 / 看门狗唤醒时主动探测 WebSocket 活性：
     * - 若连接已断则零退避立刻重连；
     * - 若连接超过 10 秒未收到任何帧，立即发 ping 并在 4 秒后验活，无 pong 立刻踢掉半开僵尸连接重连；
     * - 若连接健康则直接尝试补发离线待发队列。
     */
    fun onDeviceAwake() {
        if (!prefs.isEnabled || !prefs.isConfigured) return
        if (!running) {
            start(forceRestart = false)
            return
        }
        val currentWs = ws
        val closedToken = currentWsClosed
        if (currentWs != null && wsOpened && closedToken != null && !closedToken.get()) {
            val now = System.currentTimeMillis()
            if (lastInboundAtMs == 0L || (now - lastInboundAtMs) >= 10_000L) {
                val pingAt = now
                pendingPingSentAtMs = pingAt
                val sent = runCatching {
                    currentWs.send(JSONObject().put("type", "ping").put("ts", pingAt).toString())
                }.getOrDefault(false)
                if (!sent) {
                    if (closedToken.compareAndSet(false, true)) {
                        runCatching { currentWs.cancel() }
                        scheduleReconnect(failedOnFallback = usingFallback, errorCode = SyncErrorCode.NETWORK)
                    }
                    return
                }
                scheduler.schedule({
                    if (!running || closedToken.get()) return@schedule
                    if (lastInboundAtMs < pingAt && ws === currentWs) {
                        if (closedToken.compareAndSet(false, true)) {
                            runCatching { currentWs.cancel() }
                            scheduleReconnect(failedOnFallback = usingFallback, errorCode = SyncErrorCode.NETWORK)
                        }
                    } else if (wsOpened) {
                        flushPendingOutboxAsync()
                    }
                }, 4L, TimeUnit.SECONDS)
            } else {
                flushPendingOutboxAsync()
            }
            return
        }
        if (!lanDiscoveryInFlight) {
            reconnectAttempt = 0
            reconnectFuture?.cancel(false)
            reconnectFuture = null
            if (activeBaseUrl().isNotEmpty()) {
                openWebSocket()
            } else if (isDecentralizedLanMode() && LanDiscoveryHelper.isWifiTransportActive(appContext)) {
                triggerLanAutoDiscoveryAsync(
                    fallbackDelaySec = 6L,
                    fallbackOnMiss = hasFallbackConfigured(),
                    errorCode = SyncErrorCode.NONE,
                    keepLocalReadyOnMiss = hasLocalRelayRunning()
                )
            }
        }
    }


    /**
     * 屏幕亮灭切换时动态调整单应用层心跳周期（亮屏 25s / 息屏 55s）：
     * 仅在状态真正变化且主 WebSocket 已打开时平滑重排定时器，使用独立 heartbeatLock 避免与引擎主锁死锁。
     */
    fun onScreenStateChanged(interactive: Boolean) {
        val changed = (isScreenInteractive != interactive)
        isScreenInteractive = interactive
        if (!changed || !running || !wsOpened) return
        val currentWs = ws ?: return
        val closedToken = currentWsClosed ?: return
        if (closedToken.get()) return
        scheduleHeartbeat(currentWs, closedToken, activeWsUseFallback)
    }

    internal fun cancelHeartbeat() {
        synchronized(heartbeatLock) {
            heartbeatFuture?.cancel(false)
            heartbeatFuture = null
        }
    }

    internal fun scheduleHeartbeat(
        webSocket: WebSocket,
        wsClosedToken: AtomicBoolean,
        useFb: Boolean
    ) {
        val intervalSec = if (isScreenInteractive) HEARTBEAT_INTERACTIVE_SEC else HEARTBEAT_IDLE_SEC
        synchronized(heartbeatLock) {
            heartbeatFuture?.cancel(false)
            heartbeatFuture = null
            if (!running || wsClosedToken.get()) return
            heartbeatFuture = scheduler.scheduleWithFixedDelay({
                if (!running || wsClosedToken.get()) return@scheduleWithFixedDelay
                val now = System.currentTimeMillis()
                val lastPing = pendingPingSentAtMs
                // 超过 12 秒未收到任何入站帧（含上一轮 pong），判定为移动网络半开僵尸连接并立即自愈重连
                if (lastPing > 0L && lastInboundAtMs < lastPing && (now - lastPing) >= PONG_TIMEOUT_MS) {
                    if (wsClosedToken.compareAndSet(false, true)) {
                        runCatching { webSocket.cancel() }
                        scheduleReconnect(failedOnFallback = useFb, errorCode = SyncErrorCode.NETWORK)
                    }
                    return@scheduleWithFixedDelay
                }
                pendingPingSentAtMs = now
                sendJson(JSONObject().put("type", "ping").put("ts", now))
                // 顺路给局域网副连捎带一次保活 ping（零额外定时器、零额外射频唤醒）
                if (extraLanPeers.isNotEmpty()) {
                    val peerPing = JSONObject().put("type", "ping").put("ts", now).toString()
                    for (peer in extraLanPeers.values) {
                        if (peer.opened) {
                            runCatching { peer.ws?.send(peerPing) }
                        }
                    }
                }
                if (useFb) {
                    if (isServerCentricMode()) {
                        probePrimaryServerFailbackIfNeeded(force = false, minIntervalMs = 30_000L)
                    } else if (LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl) &&
                        LanDiscoveryHelper.isWifiTransportActive(appContext)
                    ) {
                        probeLanFailbackIfNeeded(force = false, minIntervalMs = 45_000L)
                    }
                }
            }, intervalSec, intervalSec, TimeUnit.SECONDS)
        }
    }

    internal fun stopInternal(resetStatus: Boolean) {
        running = false
        activeConfigSignature = ""
        cancelHeartbeat()
        reconnectFuture?.cancel(false)
        reconnectFuture = null
        currentWsClosed?.set(true)
        currentWsClosed = null
        ws?.close(1000, "stopped")
        ws = null
        wsOpened = false
        lastInboundAtMs = 0L
        pendingPingSentAtMs = 0L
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
            SyncRepository.updateStatus(SyncStatus(connected = false, state = SyncState.PAUSED))
        }
    }

    @Synchronized
    internal fun openWebSocket() {
        if (!running) return
        val keys = activeKeys ?: return
        reconnectFuture?.cancel(false)
        reconnectFuture = null
        cancelHeartbeat()
        currentWsClosed?.set(true)
        currentWsClosed = null
        ws?.cancel()
        ws = null
        wsOpened = false
        lastInboundAtMs = 0L
        pendingPingSentAtMs = 0L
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
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = false,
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
                lastInboundAtMs = System.currentTimeMillis()
                pendingPingSentAtMs = 0L
                reconnectAttempt = 0
                if (!useFb && LanDiscoveryHelper.isPrivateLanUrl(base)) {
                    prefs.recordLearnedLanEndpoints(emptyList(), activeUrl = base)
                }
                activeWsUseFallback = useFb
                scheduleHeartbeat(webSocket, wsClosedToken, useFb)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (wsClosedToken.get()) return
                lastInboundAtMs = System.currentTimeMillis()
                handleInboundMessage(text, useFb)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (!wsClosedToken.compareAndSet(false, true)) return
                val errorCode = if (response?.code == 403) SyncErrorCode.AUTH_403 else SyncErrorCode.NETWORK
                scheduleReconnect(failedOnFallback = useFb, errorCode = errorCode)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (!wsClosedToken.compareAndSet(false, true)) return
                if (running) {
                    scheduleReconnect(failedOnFallback = useFb, errorCode = SyncErrorCode.CLOSED)
                }
            }
        })
        if (!wsClosedToken.get()) {
            ws = createdWs
        } else {
            runCatching { createdWs.cancel() }
        }
    }

    internal fun scheduleReconnect(
        failedOnFallback: Boolean,
        errorCode: SyncErrorCode = SyncErrorCode.NETWORK
    ) {
        if (!running) return
        cancelHeartbeat()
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
            SyncRepository.updateStatus(
                SyncStatus(
                    connected = false,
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
                triggerLanAutoDiscoveryAsync(delaySec, fallbackOnMiss = hasFallback, errorCode = errorCode)
                return
            }
            if (hasFallback) {
                usingFallback = true
                reconnectAttempt = 0
                SyncRepository.updateStatus(
                    SyncStatus(
                        connected = false,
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
                triggerLanAutoDiscoveryAsync(delaySec, fallbackOnMiss = false, errorCode = errorCode)
                return
            }
        }

        // 403 鉴权失败时拉长最小重连间隔，避免状态胶囊每 1~2 秒频繁闪烁让用户点不到「修改密钥」
        val effectiveDelaySec = if (errorCode == SyncErrorCode.AUTH_403) maxOf(8L, delaySec) else delaySec
        SyncRepository.updateStatus(
            SyncStatus(
                connected = false,
                state = SyncState.RECONNECTING,
                errorCode = errorCode,
                retryInSec = effectiveDelaySec,
                channel = activeChannel(usingFallback)
            )
        )
        reconnectFuture?.cancel(false)
        reconnectFuture = scheduler.schedule({ openWebSocket() }, effectiveDelaySec, TimeUnit.SECONDS)
    }


    internal fun publishConnectedStatus(fromFallback: Boolean) {
        currentPeers = computeTotalPeers()
        SyncRepository.updateStatus(
            SyncStatus(
                connected = true,
                peers = currentPeers,
                rttMs = currentRttMs,
                state = SyncState.CONNECTED,
                channel = activeChannel(fromFallback)
            )
        )
    }


    internal fun sendJson(obj: JSONObject) {
        ws?.send(obj.toString())
    }

    internal fun Request.Builder.applyAuthHeaders(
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

}
