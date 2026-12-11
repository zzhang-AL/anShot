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
 * SyncEngine 局域网发现与多节点网状协调扩展：自动发现、主/备回切探测、端点验签、断网自动局域网兜底与对等连接池。
 */

internal fun SyncEngine.shouldRunLanAutoDiscovery(): Boolean {
    if (!running || lanDiscoveryInFlight) return false
    if (isServerCentricMode()) return false
    if (!isDecentralizedLanMode() && !LanDiscoveryHelper.isPrivateLanUrl(prefs.serverUrl)) return false
    val now = System.currentTimeMillis()
    // 避免高频扫描：首次断连立刻搜寻，之后至少间隔 8 秒
    return (now - lastLanDiscoveryAtMs) >= 8_000L
}

internal fun SyncEngine.triggerLanAutoDiscoveryAsync(
    fallbackDelaySec: Long,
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
                SyncController.notifyStateChanged()
            }
            prefs.recordLearnedLanEndpoints(discoveredList, activeUrl = discovered)
            usingFallback = false
            reconnectAttempt = 0
            if (!silentWithLocalRelay) {
                SyncRepository.updateStatus(
                    SyncStatus(
                        connected = false,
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
internal fun SyncEngine.probePrimaryServerFailbackIfNeeded(force: Boolean, minIntervalMs: Long = 30_000L) {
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
internal fun SyncEngine.probeLanFailbackIfNeeded(force: Boolean, minIntervalMs: Long = 6_000L) {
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
                    SyncController.notifyStateChanged()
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


/**
 * 学习服务端通过 `hello`/`presence` 下发的多网卡直连地址与 `.local` 主机名（参考 T3 Code `learnRoutes`）。
 */
internal fun SyncEngine.learnLanRoutesFromMessage(msg: JSONObject, fromFallback: Boolean) {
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


internal fun SyncEngine.isSafePeerLanEndpoint(raw: String): String? {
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

internal fun SyncEngine.updatePeerLanEndpointsFromMessage(msg: JSONObject) {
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

internal fun SyncEngine.verifyPeerLanRoomProof(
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


internal fun SyncEngine.enterServerLanFailover() {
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
        SyncController.notifyStateChanged()
    }
    refreshServerFailoverLanPeersAsync(force = firstEnter)
}

internal fun SyncEngine.exitServerLanFailover() {
    val wasActive: Boolean
    synchronized(lanMeshLock) {
        wasActive = serverLanFailoverActive
        serverLanFailoverActive = false
        closeAllExtraLanPeersLocked()
    }
    SyncRuntime.setFailoverLanRelayActive(appContext, false)
    if (wasActive) {
        SyncController.notifyStateChanged()
    }
}

internal fun SyncEngine.discoverExtraDecentralizedPeersAsync() {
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

internal fun SyncEngine.refreshServerFailoverLanPeersAsync(force: Boolean = false) {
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

internal fun SyncEngine.connectExtraLanPeer(rawUrl: String) {
    val keys = activeKeys ?: return
    val norm = AnShotCrypto.normalizeServerUrl(rawUrl)
    if (norm.isEmpty() || isSelfTargetUrl(norm)) return
    val conn: SyncEngine.LanPeerConn
    synchronized(lanMeshLock) {
        if (!running || (!serverLanFailoverActive && !isDecentralizedLanMode())) return
        if (!serverLanFailoverActive && norm == AnShotCrypto.normalizeServerUrl(prefs.serverUrl)) return
        val existing = extraLanPeers[norm]
        if (existing != null && !existing.closed.get()) return
        if (extraLanPeers.size >= extraPeerMaxCount) return
        conn = SyncEngine.LanPeerConn(baseUrl = norm)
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

internal fun SyncEngine.handleExtraLanPeerMessage(conn: SyncEngine.LanPeerConn, peerWs: WebSocket, raw: String) {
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

internal fun SyncEngine.forwardEnvelopeToExtraLanPeers(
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

internal fun SyncEngine.closeAllExtraLanPeersLocked() {
    val snapshot = extraLanPeers.values.toList()
    extraLanPeers.clear()
    for (peer in snapshot) {
        peer.closed.set(true)
        peer.opened = false
        runCatching { peer.ws?.close(1000, "closed") }
        peer.ws = null
    }
}

