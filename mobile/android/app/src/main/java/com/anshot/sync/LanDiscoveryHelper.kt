package com.anshot.sync

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.net.URI
import java.security.SecureRandom
import java.util.Collections
import java.util.Locale
import javax.net.SocketFactory
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * 局域网 Mac / 移动端主机同步服务自动发现工具（按需瞬时运行，发现完成或超时即释放全部线程与组播锁，零后台常驻开销）。
 *
 * 解决「连接过一次后，主机局域网端口顺延（如 8787→8788→8789）或 Wi-Fi DHCP 更换 IP 后失联、被迫重新扫码」的问题：
 * 1. 通道 A：在已记录的旧局域网 IP 上极速顺延探测 8787..8798 常用端口（毫秒级找回端口漂移，不依赖路由器 mDNS）；
 * 2. 通道 B：通过 Android 原生 NsdManager 监听主机发布的 Bonjour 服务 `_anshot-sync._tcp.`，IP 与端口双变化也能自动找回；
 * 3. 通道 C：当企业/校园路由器屏蔽 mDNS 组播导致通道 A/B 均未及时命中时，按需触发一次短时 `/24` 子网并发 TCP 轻探活兜底；
 * 4. 对候选地址执行 `/healthz` + 房间密钥 `/api/v1/items` 校验，确认是同口令主机后立即热更新 serverUrl 并秒连。
 */
internal object LanDiscoveryHelper {

    private const val SERVICE_TYPE = "_anshot-sync._tcp."
    private val LAN_PORT_POOL = intArrayOf(8787, 8788, 8789, 8790, 8791, 8792, 8793, 8794, 8795, 8796, 8797, 8798)
    private const val SUBNET_SCAN_DELAY_MS = 650L
    private const val SUBNET_TCP_PROBE_TIMEOUT_MS = 220
    private const val SUBNET_SCAN_WORKERS = 32
    private val nonceRandom = SecureRandom()

    internal enum class ProbeMatch {
        NONE,
        MATCH_COMPAT,
        MATCH_ACTIVE_ROOM
    }

    /**
     * 判断服务器地址是否为局域网地址（公网自部署域名、公网 IPv6 与 Tailscale 地址不走局域网 mDNS 发现）。
     */
    fun isPrivateLanUrl(url: String): Boolean {
        val rawHost = extractHost(url)?.lowercase(Locale.ROOT) ?: return false
        val host = rawHost.removePrefix("[").removeSuffix("]").substringBefore('%')
        if (host.endsWith(".local") || host == "localhost" || host == "127.0.0.1" || host == "::1") return true
        if (host.startsWith("192.168.") || host.startsWith("10.")) return true
        if (host.startsWith("172.")) {
            val parts = host.split('.')
            val second = parts.getOrNull(1)?.toIntOrNull() ?: return false
            return second in 16..31
        }
        if (host.contains(':')) {
            return host.startsWith("fe80:") || host.startsWith("fc") || host.startsWith("fd")
        }
        return false
    }

    /**
     * 判断 IPv4 地址是否为代理 Fake-IP（`198.18.0.0/15`）、回环、链路自配或 VirtualBox 虚拟网卡地址。
     */
    internal fun isProxyOrVirtualIPv4(ip: String): Boolean {
        val parts = ip.split('.')
        if (parts.size != 4) return true
        val a = parts[0].toIntOrNull() ?: return true
        val b = parts[1].toIntOrNull() ?: return true
        val c = parts[2].toIntOrNull() ?: return true
        val d = parts[3].toIntOrNull() ?: return true
        if (a !in 0..255 || b !in 0..255 || c !in 0..255 || d !in 0..255) return true
        if (a == 0 || a == 127) return true
        if (a == 169 && b == 254) return true
        if (a == 198 && (b == 18 || b == 19)) return true
        if (a == 192 && b == 168 && c == 56 && d == 1) return true
        return false
    }

    /**
     * 从合法私网 IPv4 提取 `/24` 网段前缀（如 `192.168.31.18` -> `192.168.31.`），非法或虚拟段返回 null。
     */
    internal fun extractPrivateSubnetPrefix(ipv4: String): String? {
        if (isProxyOrVirtualIPv4(ipv4)) return null
        val parts = ipv4.split('.')
        if (parts.size != 4) return null
        val a = parts[0].toIntOrNull() ?: return null
        val b = parts[1].toIntOrNull() ?: return null
        val c = parts[2].toIntOrNull() ?: return null
        val isPrivate = (a == 192 && b == 168) || a == 10 || (a == 172 && b in 16..31)
        if (!isPrivate) return null
        return "$a.$b.$c."
    }

    /**
     * 生成 `/24` 子网的待探测主机 IP 列表（自动排除本机 IP 与已优先扫描的旧 IP，并把常见 DHCP 低位主机排在前面）。
     */
    internal fun buildSubnetScanCandidates(localIpv4: String, excludeHost: String? = null): List<String> {
        val prefix = extractPrivateSubnetPrefix(localIpv4) ?: return emptyList()
        val out = ArrayList<String>(253)
        for (hostOctet in 1..254) {
            val candidate = "$prefix$hostOctet"
            if (candidate == localIpv4) continue
            if (!excludeHost.isNullOrBlank() && candidate.equals(excludeHost, ignoreCase = true)) continue
            out.add(candidate)
        }
        return out
    }

    /**
     * 轻量 TCP 端口探活（220ms 快速判断局域网目标端口是否处于监听状态，可选绑定 Wi-Fi SocketFactory 避免双网误走蜂窝）。
     */
    internal fun quickTcpReachable(
        ip: String,
        port: Int,
        timeoutMs: Int = SUBNET_TCP_PROBE_TIMEOUT_MS,
        socketFactory: SocketFactory? = null
    ): Boolean {
        if (port !in 1..65535) return false
        return runCatching {
            val sock = socketFactory?.createSocket() ?: Socket()
            sock.use {
                it.connect(InetSocketAddress(ip, port), timeoutMs)
                true
            }
        }.getOrDefault(false)
    }

    /** 查找当前活跃的 Wi-Fi / 有线局域网 Network，供双网设备将通道 C 绑定到局域网接口。 */
    private fun findActiveLanNetwork(context: Context): Network? {
        val cm = context.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return null
        val active = cm.activeNetwork
        if (active != null) {
            val caps = cm.getNetworkCapabilities(active)
            if (caps != null && (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))) {
                return active
            }
        }
        return runCatching {
            @Suppress("DEPRECATION")
            cm.allNetworks.firstOrNull { net ->
                val caps = cm.getNetworkCapabilities(net)
                caps != null && (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))
            }
        }.getOrNull()
    }

    /**
     * 读取手机当前 Wi-Fi / 以太网局域网 IPv4（自动排除蜂窝数据、VPN 隧道与虚拟网段）。
     */
    internal fun detectLocalWifiIPv4(): String? {
        var bestIp: String? = null
        var bestScore = Int.MAX_VALUE
        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return@runCatching
            for (ni in Collections.list(ifaces)) {
                if (!ni.isUp || ni.isLoopback || ni.isVirtual) continue
                val name = ni.name.orEmpty().lowercase(Locale.ROOT)
                if (name.startsWith("rmnet") ||
                    name.startsWith("ccmni") ||
                    name.startsWith("pdp") ||
                    name.startsWith("tun") ||
                    name.startsWith("tap") ||
                    name.startsWith("ppp") ||
                    name.startsWith("dummy") ||
                    name.startsWith("v4-rmnet") ||
                    name.startsWith("vmnet") ||
                    name.startsWith("vnic") ||
                    name.startsWith("lo")
                ) {
                    continue
                }
                for (addr in Collections.list(ni.inetAddresses)) {
                    if (addr !is Inet4Address || addr.isLoopbackAddress || addr.isLinkLocalAddress) continue
                    val ip = addr.hostAddress ?: continue
                    if (extractPrivateSubnetPrefix(ip) == null) continue
                    val score = when {
                        name.startsWith("wlan") -> 0
                        name.startsWith("eth") || name.startsWith("en") -> 1
                        name.startsWith("ap") || name.startsWith("swlan") || name.startsWith("softap") -> 2
                        else -> 5
                    }
                    if (score < bestScore) {
                        bestScore = score
                        bestIp = ip
                    }
                }
            }
        }
        return bestIp
    }

    /**
     * 判断服务器地址是否为 Tailscale 虚拟内网地址（RFC 6598 `100.64.0.0/10` 或 `.ts.net` MagicDNS）。
     */
    fun isTailscaleUrl(url: String): Boolean {
        val host = extractHost(url)?.lowercase() ?: return false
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

    /**
     * 检查当前手机是否连接到局域网传输层（Wi-Fi 或有线以太网）；纯 5G/蜂窝网络下返回 false。
     */
    fun isWifiTransportActive(context: Context): Boolean {
        val cm = context.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return true
        val active = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(active) ?: return false
        return caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
    }

    /**
     * 轻量单点极速探测（用于 Make-Before-Break 自动回切局域网：先确认通了再切，绝不误断活跃兜底通道）。
     */
    fun quickProbeEndpoint(
        baseUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        accessKey: String,
        timeoutMs: Long = 1200L
    ): Boolean {
        val norm = AnShotCrypto.normalizeServerUrl(baseUrl)
        if (norm.isEmpty()) return false
        val probeClient = OkHttpClient.Builder()
            .cache(null)
            .connectTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .readTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .callTimeout(timeoutMs + 400L, TimeUnit.MILLISECONDS)
            .build()
        return try {
            probeEndpoint(probeClient, norm, keys, accessKey) != ProbeMatch.NONE
        } finally {
            runCatching { probeClient.connectionPool.evictAll() }
            runCatching { probeClient.dispatcher.executorService.shutdownNow() }
        }
    }

    internal fun extractHost(url: String): String? = runCatching {
        URI(AnShotCrypto.normalizeServerUrl(url)).host
    }.getOrNull()

    internal fun extractPort(url: String): Int = runCatching {
        URI(AnShotCrypto.normalizeServerUrl(url)).port
    }.getOrDefault(-1)

    /**
     * 在局域网内自动搜寻与当前口令匹配的 Mac anShot 同步服务。
     * @return 新发现的可用服务端地址（如 `http://192.168.31.36:8789`），未找到返回 null。
     */
    fun discoverLanServer(
        context: Context,
        currentServerUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        accessKey: String,
        timeoutMs: Long = 3800L
    ): String? {
        val appCtx = context.applicationContext
        val lanNetwork = findActiveLanNetwork(appCtx)
        val lanSocketFactory = lanNetwork?.socketFactory
        val probeClientBuilder = OkHttpClient.Builder()
            .cache(null)
            .connectTimeout(850, TimeUnit.MILLISECONDS)
            .readTimeout(1100, TimeUnit.MILLISECONDS)
            .callTimeout(1700, TimeUnit.MILLISECONDS)
        if (lanSocketFactory != null) {
            probeClientBuilder.socketFactory(lanSocketFactory)
        }
        val probeClient = probeClientBuilder.build()

        val probePool: ExecutorService = Executors.newFixedThreadPool(4)
        val visited = ConcurrentHashMap.newKeySet<String>()
        val bestExact = AtomicReference<String?>(null)
        val bestCompat = AtomicReference<String?>(null)
        val doneLatch = CountDownLatch(1)
        val finished = AtomicBoolean(false)

        fun submitCandidate(rawUrl: String, requireProof: Boolean = false) {
            if (finished.get()) return
            val normalized = AnShotCrypto.normalizeServerUrl(rawUrl)
            if (normalized.isEmpty() || !visited.add(normalized)) return
            runCatching {
                probePool.execute {
                    if (finished.get()) return@execute
                    when (probeEndpoint(probeClient, normalized, keys, accessKey, requireProof = requireProof)) {
                        ProbeMatch.MATCH_ACTIVE_ROOM -> {
                            if (bestExact.compareAndSet(null, normalized)) {
                                finished.set(true)
                                doneLatch.countDown()
                            }
                        }

                        ProbeMatch.MATCH_COMPAT -> {
                            bestCompat.compareAndSet(null, normalized)
                            // 兼容旧版未下发 roomProof/roomActive 字段的 Mac：同 IP 端口顺延命中可立即返回
                            val oldHost = extractHost(currentServerUrl)
                            val newHost = extractHost(normalized)
                            if (oldHost != null && oldHost.equals(newHost, ignoreCase = true)) {
                                if (bestExact.compareAndSet(null, normalized)) {
                                    finished.set(true)
                                    doneLatch.countDown()
                                }
                            }
                        }

                        ProbeMatch.NONE -> Unit
                    }
                }
            }
        }

        // 通道 A：先在原局域网 IP 上顺延探测 8787..8798，毫秒级解决 Mac 端口顺延漂移（如 8788 → 8789）
        val oldHost = extractHost(currentServerUrl)
        val oldPort = extractPort(currentServerUrl)
        if (!oldHost.isNullOrBlank() && oldHost != "localhost" && oldHost != "127.0.0.1") {
            val orderedPorts = buildList {
                if (oldPort in 1024..65535) {
                    if (oldPort + 1 in 1024..65535) add(oldPort + 1)
                    if (oldPort - 1 in 1024..65535) add(oldPort - 1)
                }
                for (p in LAN_PORT_POOL) {
                    if (p != oldPort && p !in this) add(p)
                }
                if (oldPort in 1024..65535 && oldPort !in this) add(oldPort)
            }
            for (p in orderedPorts) {
                submitCandidate("http://$oldHost:$p")
            }
        }

        // 通道 B：Android 原生 NsdManager 监听 Mac 发布的 Bonjour 服务 `_anshot-sync._tcp.`
        var multicastLock: WifiManager.MulticastLock? = null
        var nsdManager: NsdManager? = null
        var discoveryListener: NsdManager.DiscoveryListener? = null
        val registeredCallbacks = ArrayList<Any>()
        val resolveQueue = LinkedBlockingQueue<NsdServiceInfo>()
        val resolving = AtomicBoolean(false)
        var subnetScanPool: ExecutorService? = null
        val subnetScanStarted = AtomicBoolean(false)

        fun startSubnetFallbackScanIfNeeded() {
            if (finished.get() || !subnetScanStarted.compareAndSet(false, true)) return
            val localIp = detectLocalWifiIPv4() ?: return
            val candidates = buildSubnetScanCandidates(localIp, excludeHost = oldHost)
            if (candidates.isEmpty()) return

            // 优先扫描原端口及常用顺延端口 8787..8790（去重最多 4 个），配合 32 并发快速完成 /24 兜底；
            // 所有盲扫候选必须通过 /healthz HMAC 挑战-响应证明，严禁向未知主机发送 Authorization 令牌。
            val scanPorts = buildList {
                if (oldPort in 1024..65535) add(oldPort)
                for (p in intArrayOf(8787, 8788, 8789, 8790)) {
                    if (p !in this) add(p)
                }
            }
            val pool = Executors.newFixedThreadPool(SUBNET_SCAN_WORKERS)
            subnetScanPool = pool
            for (ip in candidates) {
                if (finished.get()) break
                runCatching {
                    pool.execute {
                        if (finished.get()) return@execute
                        for (port in scanPorts) {
                            if (finished.get()) return@execute
                            if (quickTcpReachable(ip, port, SUBNET_TCP_PROBE_TIMEOUT_MS, socketFactory = lanSocketFactory)) {
                                submitCandidate("http://$ip:$port", requireProof = true)
                            }
                        }
                    }
                }
            }
        }

        fun drainLegacyResolveQueue(mgr: NsdManager) {
            if (finished.get()) return
            if (!resolving.compareAndSet(false, true)) return
            val next = resolveQueue.poll()
            if (next == null) {
                resolving.set(false)
                return
            }
            @Suppress("DEPRECATION")
            runCatching {
                mgr.resolveService(next, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(serviceInfo: NsdServiceInfo?, errorCode: Int) {
                        resolving.set(false)
                        drainLegacyResolveQueue(mgr)
                    }

                    override fun onServiceResolved(resolved: NsdServiceInfo?) {
                        resolving.set(false)
                        if (resolved != null) {
                            val ip = resolved.host?.hostAddress
                            val port = resolved.port
                            if (!ip.isNullOrBlank() && port in 1..65535 && !ip.startsWith("169.254.") && !ip.contains(':')) {
                                submitCandidate("http://$ip:$port")
                            }
                        }
                        drainLegacyResolveQueue(mgr)
                    }
                })
            }.onFailure {
                resolving.set(false)
            }
        }

        try {
            val wifiMgr = appCtx.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            multicastLock = runCatching {
                wifiMgr?.createMulticastLock("anshot_lan_discover")?.apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }.getOrNull()

            nsdManager = appCtx.getSystemService(Context.NSD_SERVICE) as? NsdManager
            if (nsdManager != null) {
                val mgr = nsdManager
                val listener = object : NsdManager.DiscoveryListener {
                    override fun onDiscoveryStarted(regType: String?) = Unit
                    override fun onDiscoveryStopped(serviceType: String?) = Unit
                    override fun onStartDiscoveryFailed(serviceType: String?, errorCode: Int) = Unit
                    override fun onStopDiscoveryFailed(serviceType: String?, errorCode: Int) = Unit
                    override fun onServiceLost(serviceInfo: NsdServiceInfo?) = Unit

                    override fun onServiceFound(serviceInfo: NsdServiceInfo?) {
                        if (serviceInfo == null || finished.get()) return
                        val type = serviceInfo.serviceType ?: return
                        if (!type.contains("_anshot-sync", ignoreCase = true)) return

                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                            val cb = object : NsdManager.ServiceInfoCallback {
                                override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) = Unit
                                override fun onServiceLost() = Unit
                                override fun onServiceInfoCallbackUnregistered() = Unit
                                override fun onServiceUpdated(updated: NsdServiceInfo) {
                                    if (finished.get()) return
                                    val port = updated.port
                                    if (port !in 1..65535) return
                                    val ipv4 = updated.hostAddresses
                                        .filterIsInstance<Inet4Address>()
                                        .mapNotNull { it.hostAddress }
                                        .firstOrNull { !it.startsWith("127.") && !it.startsWith("169.254.") }
                                    if (!ipv4.isNullOrBlank()) {
                                        submitCandidate("http://$ipv4:$port")
                                    }
                                }
                            }
                            synchronized(registeredCallbacks) {
                                registeredCallbacks.add(cb)
                            }
                            runCatching { mgr.registerServiceInfoCallback(serviceInfo, probePool, cb) }
                        } else {
                            resolveQueue.offer(serviceInfo)
                            drainLegacyResolveQueue(mgr)
                        }
                    }
                }
                discoveryListener = listener
                runCatching { mgr.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener) }
            }

            // 若精确命中房间活跃的主机会立即唤醒；若通道 A/B 短窗内无果则启动通道 C (/24 子网轻探测兜底)
            val startAt = System.currentTimeMillis()
            val deadline = startAt + timeoutMs
            while (!finished.get()) {
                val now = System.currentTimeMillis()
                val remain = deadline - now
                if (remain <= 0L) break
                if (bestExact.get() == null && now - startAt >= SUBNET_SCAN_DELAY_MS) {
                    startSubnetFallbackScanIfNeeded()
                }
                val waitSlice = if (bestCompat.get() != null) minOf(remain, 900L) else minOf(remain, 320L)
                if (doneLatch.await(waitSlice, TimeUnit.MILLISECONDS)) break
                if (bestCompat.get() != null && System.currentTimeMillis() + 1800L >= deadline) {
                    break
                }
            }
        } finally {
            finished.set(true)
            runCatching { subnetScanPool?.shutdownNow() }
            if (nsdManager != null && discoveryListener != null) {
                runCatching { nsdManager.stopServiceDiscovery(discoveryListener) }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE && nsdManager != null) {
                synchronized(registeredCallbacks) {
                    for (cb in registeredCallbacks) {
                        runCatching {
                            nsdManager.unregisterServiceInfoCallback(cb as NsdManager.ServiceInfoCallback)
                        }
                    }
                    registeredCallbacks.clear()
                }
            }
            runCatching {
                if (multicastLock?.isHeld == true) multicastLock.release()
            }
            runCatching { probePool.shutdownNow() }
            runCatching { probeClient.connectionPool.evictAll() }
            runCatching { probeClient.dispatcher.executorService.shutdownNow() }
        }

        return bestExact.get() ?: bestCompat.get()
    }

    private fun generateNonceHex(): String {
        val bytes = ByteArray(16)
        nonceRandom.nextBytes(bytes)
        val sb = StringBuilder(32)
        for (b in bytes) {
            sb.append(String.format("%02x", b.toInt() and 0xFF))
        }
        return sb.toString()
    }

    /**
     * 零泄露端点探测：
     * 1. 先以随机 `nonce` 请求无认证的 `/healthz?room=...&nonce=...`，要求服务端用房间共享密钥返回 HMAC-SHA256 `roomProof`；
     * 2. 若 `roomProof` 常量时间验签通过，直接确认为合法同房间主机（0 凭据外发且省去二次 HTTP 往返）；
     * 3. 若服务端返回了错误 `roomProof`，立即拒绝；
     * 4. 若 `requireProof == true`（`/24` 盲扫模式）且服务端未返回合法 `roomProof`，严禁发送 `Authorization` / `X-Access-Key`，立即返回 `NONE`；
     * 5. 仅在通道 A/B 兼容未升级的旧版主机时，回退至 `/api/v1/items` 校验。
     */
    internal fun probeEndpoint(
        client: OkHttpClient,
        baseUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        accessKey: String,
        requireProof: Boolean = false
    ): ProbeMatch {
        val nonce = generateNonceHex()
        var hasRoomActiveFlag = false
        var isRoomActive = false
        var proofFieldPresent = false
        var proofValue = ""
        val healthReq = Request.Builder()
            .url("$baseUrl/healthz?room=${keys.roomID}&nonce=$nonce")
            .get()
            .build()
        val healthOk = runCatching {
            client.newCall(healthReq).execute().use { resp ->
                if (!resp.isSuccessful) return@use false
                val body = resp.body?.string().orEmpty()
                val obj = JSONObject(body)
                if (!obj.optBoolean("ok", false)) return@use false
                val svc = obj.optString("service", "")
                if (svc.isNotEmpty() && !svc.contains("anshot", ignoreCase = true)) return@use false
                if (obj.has("roomActive")) {
                    hasRoomActiveFlag = true
                    isRoomActive = obj.optBoolean("roomActive", false)
                }
                if (obj.has("roomProof")) {
                    proofFieldPresent = true
                    proofValue = obj.optString("roomProof", "").trim()
                }
                true
            }
        }.getOrDefault(false)
        if (!healthOk) return ProbeMatch.NONE

        // 优先执行挑战-响应验签：服务端证明自身持有房间 authToken，客户端全程无需向未知主机暴露令牌
        if (proofFieldPresent && proofValue.isNotEmpty()) {
            val expectedProof = AnShotCrypto.computeDiscoveryProof(keys.roomID, keys.authToken, nonce)
            return if (AnShotCrypto.constantTimeEquals(proofValue, expectedProof)) {
                ProbeMatch.MATCH_ACTIVE_ROOM
            } else {
                ProbeMatch.NONE
            }
        }

        // 盲扫模式严格要求挑战-响应证明，彻底杜绝向局域网恶意伪造 /healthz 节点泄露 Bearer authToken
        if (requireProof) {
            return ProbeMatch.NONE
        }

        // 兼容旧版未实现 roomProof 的已知主机：若明确反馈房间不活跃则跳过
        if (hasRoomActiveFlag && !isRoomActive) {
            return ProbeMatch.NONE
        }

        val itemsReqBuilder = Request.Builder()
            .url("$baseUrl/api/v1/items?since=0&limit=1")
            .header("X-Sync-Room", keys.roomID)
            .header("Authorization", "Bearer ${keys.authToken}")
        if (accessKey.isNotEmpty()) {
            itemsReqBuilder.header("X-Access-Key", accessKey)
        }
        val authOk = runCatching {
            client.newCall(itemsReqBuilder.build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
        if (!authOk) return ProbeMatch.NONE

        return if (hasRoomActiveFlag && isRoomActive) {
            ProbeMatch.MATCH_ACTIVE_ROOM
        } else {
            ProbeMatch.MATCH_COMPAT
        }
    }
}
