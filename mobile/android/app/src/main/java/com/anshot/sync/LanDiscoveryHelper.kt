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
import java.net.InetAddress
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
    // 给予 NSD/mDNS 与已学习多网卡路由充足命中窗口，避免 280ms 过早触发全网段 /24 TCP 探测风暴
    private const val SUBNET_SCAN_DELAY_MS = 1800L
    private const val SUBNET_TCP_PROBE_TIMEOUT_MS = 130
    // 控制瞬时线程峰值（32 线程兼顾 0.7~1.0s 扫完 1..254 主端口与低后台 RSS 占用）
    private const val SUBNET_SCAN_WORKERS = 32
    private val nonceRandom = SecureRandom()

    internal enum class ProbeMatch {
        NONE,
        MATCH_COMPAT,
        MATCH_ACTIVE_ROOM
    }

    internal data class ProbeDetail(
        val match: ProbeMatch,
        val deviceId: String = ""
    )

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
     * 判断两个 IPv4 地址是否位于同一个私网 `/24` 子网。
     */
    internal fun isSamePrivateSubnet(ipA: String?, ipB: String?): Boolean {
        if (ipA.isNullOrBlank() || ipB.isNullOrBlank()) return false
        val prefixA = extractPrivateSubnetPrefix(ipA) ?: return false
        val prefixB = extractPrivateSubnetPrefix(ipB) ?: return false
        return prefixA == prefixB
    }

    /**
     * 规范化 `.local` mDNS 主机名（如 `MacBook-Pro.local`），拒绝非法字符、IP 字面量及非 `.local` 多段域名。
     */
    internal fun normalizeLocalHostName(raw: String?): String? {
        val trimmed = raw.orEmpty().trim().trimEnd('.')
        if (trimmed.isEmpty() || trimmed.length > 128) return null
        val lower = trimmed.lowercase(Locale.ROOT)
        if (lower == "localhost" || lower == "127.0.0.1" || lower == "::1") return null
        if (trimmed.contains(':') || trimmed.all { it.isDigit() || it == '.' }) return null
        val normalized = when {
            lower.endsWith(".local") -> trimmed
            !trimmed.contains('.') -> "$trimmed.local"
            else -> return null
        }
        val valid = normalized.all { it.isLetterOrDigit() || it == '-' || it == '.' }
        return if (valid) normalized else null
    }

    /**
     * 合并并去重已学习的局域网多网卡直连路由池（参考 T3 Code `mergeLearnedRoutes`）：
     * 优先保留当前活跃地址与最新下发的多网卡地址，仅收录合法私有局域网 URL，上限默认 6 条。
     */
    internal fun mergeLearnedLanUrls(
        existing: List<String>,
        incoming: List<String>,
        currentPrimary: String?,
        maxEntries: Int = 6
    ): List<String> {
        val result = ArrayList<String>(maxEntries)
        val seen = LinkedHashSet<String>()
        fun appendIfValid(raw: String?) {
            if (result.size >= maxEntries) return
            val norm = AnShotCrypto.normalizeServerUrl(raw.orEmpty())
            if (norm.isEmpty()) return
            val host = extractHost(norm)?.lowercase(Locale.ROOT) ?: return
            if (host == "localhost" || host == "127.0.0.1" || host == "::1") return
            if (!isPrivateLanUrl(norm)) return
            if (host.count { it == '.' } == 3 && isProxyOrVirtualIPv4(host)) return
            if (seen.add(norm)) {
                result.add(norm)
            }
        }
        appendIfValid(currentPrimary)
        for (url in incoming) appendIfValid(url)
        for (url in existing) appendIfValid(url)
        return result
    }

    /**
     * 对一组候选局域网 IPv4（如 NSD 返回的多网卡地址或 `.local` 解析结果）过滤虚拟/代理 IP 并按可达概率排序：
     * 1) 与手机当前 Wi-Fi 同 `/24` 网段排最前；
     * 2) 常见真实局域网段（排除常见虚拟机默认桥接如 `172.17.0.1` / `10.211.55.x` / `10.37.129.x`）次之；
     * 3) 其余合法私网地址保底，绝不因首个 IP 是虚拟网卡而丢弃真实局域网 IP。
     */
    internal fun rankLanIpv4Candidates(ips: List<String>, localWifiIp: String?): List<String> {
        val localPrefix = localWifiIp?.let { extractPrivateSubnetPrefix(it) }
        val unique = LinkedHashSet<String>()
        for (ip in ips) {
            val clean = ip.trim()
            if (clean.isEmpty() || isProxyOrVirtualIPv4(clean)) continue
            if (extractPrivateSubnetPrefix(clean) == null) continue
            unique.add(clean)
        }
        return unique.sortedWith(compareBy<String> { ip ->
            when {
                localPrefix != null && ip.startsWith(localPrefix) -> 0
                isLikelyVmBridgeIPv4(ip) -> 2
                ip.startsWith("192.168.") -> 1
                else -> 1
            }
        })
    }

    private fun isLikelyVmBridgeIPv4(ip: String): Boolean {
        return ip == "172.17.0.1" ||
            ip.startsWith("10.211.55.") ||
            ip.startsWith("10.37.129.") ||
            ip.startsWith("192.168.64.") ||
            ip.startsWith("192.168.122.")
    }

    /**
     * 生成 `/24` 子网的待探测主机 IP 列表（自动排除本机 IP 与已优先扫描的旧 IP）：
     * 优先探测上次旧 IP 周围 ±16 与手机自身 IP 周围 ±16（路由器 DHCP 池往往连续分配），
     * 再覆盖其余 1..254 全网段，大幅缩短命中时间。
     */
    internal fun buildSubnetScanCandidates(
        localIpv4: String,
        excludeHost: String? = null,
        hintHost: String? = null
    ): List<String> {
        val prefix = extractPrivateSubnetPrefix(localIpv4) ?: return emptyList()
        val localOctet = localIpv4.substringAfterLast('.').toIntOrNull()
        val hintOctet = if (isSamePrivateSubnet(hintHost, localIpv4)) {
            hintHost?.substringAfterLast('.')?.toIntOrNull()
        } else {
            null
        }
        val addedOctets = BooleanArray(255)
        val out = ArrayList<String>(253)

        fun tryAddOctet(octet: Int) {
            if (octet !in 1..254 || addedOctets[octet]) return
            addedOctets[octet] = true
            val candidate = "$prefix$octet"
            if (candidate == localIpv4) return
            if (!excludeHost.isNullOrBlank() && candidate.equals(excludeHost, ignoreCase = true)) return
            out.add(candidate)
        }

        fun addNeighborhood(center: Int?, radius: Int) {
            if (center == null || center !in 1..254) return
            for (delta in 1..radius) {
                tryAddOctet(center + delta)
                tryAddOctet(center - delta)
            }
        }

        // 1) 上次 Mac IP 邻近段（DHCP 续租漂移最常见）
        addNeighborhood(hintOctet, 16)
        // 2) 本机 Wi-Fi IP 邻近段（同路由器同 DHCP 池分配区，如 .100 起跳）
        addNeighborhood(localOctet, 16)
        // 3) 全段 1..254 完整覆盖
        for (hostOctet in 1..254) {
            tryAddOctet(hostOctet)
        }
        return out
    }

    /**
     * 构建 Port-First 分波次子网扫描端口序：第 1 波先扫全网段的主端口（0.7s 内扫满 1..254），
     * 彻底避免单 IP 串行试 4 个端口导致尾号 > 40 / > 100 的主机在超时前根本扫不到的缺陷。
     */
    internal fun buildSubnetScanPortWaves(oldPort: Int): List<Int> = buildList {
        if (oldPort in 1024..65535) add(oldPort)
        for (p in intArrayOf(8787, 8788, 8789, 8790)) {
            if (p !in this) add(p)
        }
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

    /** 查找当前活跃的 Wi-Fi / 有线局域网 Network，供双网与代理环境下将同网段连接直连到物理局域网接口。 */
    internal fun findActiveLanNetwork(context: Context): Network? {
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
     *
     * 关键修复：同时检查全部活跃 Network 与底层物理 Wi-Fi/有线网卡私有 IPv4，
     * 彻底解决手机开启 Clash/V2Ray/Tailscale VPN 或刚连上未验证 Wi-Fi 时 `activeNetwork` 被遮蔽误判为无 Wi-Fi 的问题。
     */
    fun isWifiTransportActive(context: Context): Boolean {
        if (findActiveLanNetwork(context) != null) return true
        if (detectLocalWifiIPv4() != null) return true
        val cm = context.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return true
        val active = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(active) ?: return false
        return caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
    }

    /**
     * 轻量单点极速探测（用于 Make-Before-Break 自动回切局域网：先确认通了再切，绝不误断活跃兜底通道）。
     * 当传入 `context` 且目标与本机 Wi-Fi 同网段时自动绑定物理局域网 SocketFactory，穿透 VPN 与双网加速。
     */
    fun quickProbeEndpoint(
        baseUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        accessKey: String,
        timeoutMs: Long = 1200L,
        context: Context? = null,
        excludeDeviceId: String = ""
    ): Boolean {
        val norm = AnShotCrypto.normalizeServerUrl(baseUrl)
        if (norm.isEmpty()) return false
        val builder = OkHttpClient.Builder()
            .cache(null)
            .connectTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .readTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .callTimeout(timeoutMs + 400L, TimeUnit.MILLISECONDS)
        if (context != null && isPrivateLanUrl(norm)) {
            val host = extractHost(norm)
            val localWifiIp = detectLocalWifiIPv4()
            if (isSamePrivateSubnet(host, localWifiIp)) {
                findActiveLanNetwork(context)?.socketFactory?.let { builder.socketFactory(it) }
            }
        }
        val probeClient = builder.build()
        return try {
            probeEndpoint(probeClient, norm, keys, accessKey, excludeDeviceId = excludeDeviceId) != ProbeMatch.NONE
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
     * 在局域网内自动搜寻与当前口令匹配的 Mac anShot 同步服务（多通道并发竞争）：
     * - 通道 0：第 0ms 并发探测已学习的多网卡直连路由池（参考 T3 Code 路由学习）与 `.local` mDNS 主机名直解；
     * - 通道 A：在原局域网 IP 上顺延探测 8787..8798 常用端口；
     * - 通道 B：Android 原生 NsdManager 发现 `_anshot-sync._tcp.` 并提交全部合法多网卡 IPv4（同网段优先）；
     * - 通道 C：Port-First 分波次 `/24` 全子网轻探活兜底（0.7s 即可扫满 1..254 主端口，突破路由器屏蔽 mDNS）。
     *
     * @return 新发现的可用服务端地址（如 `http://192.168.31.36:8789`），未找到返回 null。
     */
    fun discoverLanServer(
        context: Context,
        currentServerUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        accessKey: String,
        timeoutMs: Long = 5200L,
        learnedLanUrls: List<String> = emptyList(),
        learnedLanHostName: String = "",
        excludeDeviceId: String = "",
        excludeLocalPort: Int = 0,
        allowSubnetFallback: Boolean = true
    ): String? = discoverLanPeersInternal(
        context = context,
        currentServerUrl = currentServerUrl,
        keys = keys,
        accessKey = accessKey,
        timeoutMs = timeoutMs,
        learnedLanUrls = learnedLanUrls,
        learnedLanHostName = learnedLanHostName,
        excludeDeviceId = excludeDeviceId,
        excludeLocalPort = excludeLocalPort,
        maxPeers = 1,
        stopOnFirstExact = true,
        allowSubnetFallback = allowSubnetFallback
    ).firstOrNull()

    /**
     * 在同一局域网内并行发现多个同房间对等节点（Mac / 其他 Android），按 deviceId 自动去重，
     * 用于去中心化局域网多节点网状互联与断网兜底（默认最多返回 4 台不同设备）。
     */
    fun discoverLanPeers(
        context: Context,
        currentServerUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        accessKey: String,
        timeoutMs: Long = 3200L,
        learnedLanUrls: List<String> = emptyList(),
        learnedLanHostName: String = "",
        excludeDeviceId: String = "",
        excludeLocalPort: Int = 0,
        maxPeers: Int = 4,
        allowSubnetFallback: Boolean = true
    ): List<String> = discoverLanPeersInternal(
        context = context,
        currentServerUrl = currentServerUrl,
        keys = keys,
        accessKey = accessKey,
        timeoutMs = timeoutMs,
        learnedLanUrls = learnedLanUrls,
        learnedLanHostName = learnedLanHostName,
        excludeDeviceId = excludeDeviceId,
        excludeLocalPort = excludeLocalPort,
        maxPeers = maxPeers.coerceIn(1, 6),
        stopOnFirstExact = false,
        allowSubnetFallback = allowSubnetFallback
    )

    private fun discoverLanPeersInternal(
        context: Context,
        currentServerUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        accessKey: String,
        timeoutMs: Long,
        learnedLanUrls: List<String>,
        learnedLanHostName: String,
        excludeDeviceId: String,
        excludeLocalPort: Int,
        maxPeers: Int,
        stopOnFirstExact: Boolean,
        allowSubnetFallback: Boolean
    ): List<String> {
        val appCtx = context.applicationContext
        val localWifiIp = detectLocalWifiIPv4()
        val selfIps = HashSet<String>().apply {
            add("127.0.0.1")
            add("localhost")
            add("::1")
            localWifiIp?.let { add(it) }
            LocalLanRelayServer.detectLocalLanAddresses().forEach { add(it.ipAddress) }
        }
        val lanNetwork = findActiveLanNetwork(appCtx)
        val lanSocketFactory = lanNetwork?.socketFactory
        val defaultProbeClient = OkHttpClient.Builder()
            .cache(null)
            .connectTimeout(800, TimeUnit.MILLISECONDS)
            .readTimeout(1050, TimeUnit.MILLISECONDS)
            .callTimeout(1600, TimeUnit.MILLISECONDS)
            .build()
        val lanProbeClient = if (lanSocketFactory != null) {
            defaultProbeClient.newBuilder().socketFactory(lanSocketFactory).build()
        } else {
            defaultProbeClient
        }

        val probePool: ExecutorService = Executors.newFixedThreadPool(6) { r ->
            Thread(r, "anshot-lan-probe").apply { isDaemon = true }
        }
        val visited = ConcurrentHashMap.newKeySet<String>()
        val discoveredExact = ConcurrentHashMap<String, String>()
        val discoveredCompat = ConcurrentHashMap<String, String>()
        val firstExactAtMs = AtomicReference<Long?>(null)
        val doneLatch = CountDownLatch(1)
        val finished = AtomicBoolean(false)

        val oldHost = extractHost(currentServerUrl)
        val oldPort = extractPort(currentServerUrl)

        fun clientForCandidate(normalizedUrl: String): OkHttpClient {
            val host = extractHost(normalizedUrl)
            return if (lanSocketFactory != null && isSamePrivateSubnet(host, localWifiIp)) {
                lanProbeClient
            } else {
                defaultProbeClient
            }
        }

        fun recordPeer(bucket: ConcurrentHashMap<String, String>, peerKey: String, normalizedUrl: String) {
            val existing = bucket.putIfAbsent(peerKey, normalizedUrl)
            if (existing != null) {
                // 若同设备多网卡同时响应，优先保留与本机同 /24 子网的地址
                val oldSame = isSamePrivateSubnet(extractHost(existing), localWifiIp)
                val newSame = isSamePrivateSubnet(extractHost(normalizedUrl), localWifiIp)
                if (!oldSame && newSame) {
                    bucket[peerKey] = normalizedUrl
                }
            }
        }

        fun submitCandidate(rawUrl: String, requireProof: Boolean = false) {
            if (finished.get()) return
            val normalized = AnShotCrypto.normalizeServerUrl(rawUrl)
            if (normalized.isEmpty()) return
            if (excludeLocalPort > 0) {
                val candHost = extractHost(normalized)?.lowercase(Locale.ROOT)?.removePrefix("[")?.removeSuffix("]")
                val candPort = extractPort(normalized)
                if (candPort == excludeLocalPort && candHost != null && candHost in selfIps) {
                    return
                }
            }
            if (!visited.add(normalized)) return
            runCatching {
                probePool.execute {
                    if (finished.get()) return@execute
                    val clientToUse = clientForCandidate(normalized)
                    var detail = probeEndpointDetailed(
                        clientToUse,
                        normalized,
                        keys,
                        accessKey,
                        requireProof = requireProof,
                        excludeDeviceId = excludeDeviceId
                    )
                    // 若绑定物理 Wi-Fi SocketFactory 未命中但存在默认路由，做一次非阻塞补测（兼容特殊双网/热点拓扑）
                    if (detail.match == ProbeMatch.NONE && clientToUse !== defaultProbeClient && !finished.get()) {
                        detail = probeEndpointDetailed(
                            defaultProbeClient,
                            normalized,
                            keys,
                            accessKey,
                            requireProof = requireProof,
                            excludeDeviceId = excludeDeviceId
                        )
                    }
                    val peerKey = detail.deviceId.ifEmpty { normalized }
                    when (detail.match) {
                        ProbeMatch.MATCH_ACTIVE_ROOM -> {
                            recordPeer(discoveredExact, peerKey, normalized)
                            firstExactAtMs.compareAndSet(null, System.currentTimeMillis())
                            if (stopOnFirstExact || discoveredExact.size >= maxPeers) {
                                finished.set(true)
                                doneLatch.countDown()
                            }
                        }

                        ProbeMatch.MATCH_COMPAT -> {
                            recordPeer(discoveredCompat, peerKey, normalized)
                            // 兼容旧版未下发 roomProof/roomActive 字段的 Mac：同 IP 端口顺延命中可立即返回
                            val newHost = extractHost(normalized)
                            if (oldHost != null && oldHost.equals(newHost, ignoreCase = true)) {
                                recordPeer(discoveredExact, peerKey, normalized)
                                firstExactAtMs.compareAndSet(null, System.currentTimeMillis())
                                if (stopOnFirstExact || discoveredExact.size >= maxPeers) {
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

        // 通道 0：第 0ms 并发探测已学习的多网卡直连地址（与当前 Wi-Fi 同网段优先）
        val rankedLearned = mergeLearnedLanUrls(
            existing = learnedLanUrls,
            incoming = emptyList(),
            currentPrimary = currentServerUrl
        ).sortedBy { url ->
            val h = extractHost(url)
            if (isSamePrivateSubnet(h, localWifiIp)) 0 else 1
        }
        for (url in rankedLearned) {
            submitCandidate(url)
            val h = extractHost(url)
            val p = extractPort(url)
            if (!h.isNullOrBlank() && oldPort in 1024..65535 && oldPort != p) {
                submitCandidate("http://$h:$oldPort")
            }
        }

        // 通道 M：异步通过系统原生 mDNS 解析已学习的 Mac `.local` 主机名（绕过 NsdManager 偶发延迟）
        val normHostName = normalizeLocalHostName(learnedLanHostName)
        if (!normHostName.isNullOrBlank()) {
            runCatching {
                probePool.execute {
                    if (finished.get()) return@execute
                    val resolvedIps = ArrayList<String>()
                    fun collectAddresses(addrs: Array<InetAddress>?) {
                        addrs?.forEach { addr ->
                            if (addr is Inet4Address) {
                                addr.hostAddress?.let { resolvedIps.add(it) }
                            }
                        }
                    }
                    if (lanNetwork != null) {
                        runCatching { collectAddresses(lanNetwork.getAllByName(normHostName)) }
                    }
                    if (resolvedIps.isEmpty() && !finished.get()) {
                        runCatching { collectAddresses(InetAddress.getAllByName(normHostName)) }
                    }
                    val rankedIps = rankLanIpv4Candidates(resolvedIps, localWifiIp)
                    val hostPorts = buildSubnetScanPortWaves(oldPort)
                    for (ip in rankedIps) {
                        if (finished.get()) break
                        for (port in hostPorts) {
                            submitCandidate("http://$ip:$port")
                        }
                    }
                }
            }
        }

        // 通道 A：在原局域网 IP 上顺延探测 8787..8798，毫秒级解决 Mac 端口顺延漂移（如 8788 → 8789）
        if (!oldHost.isNullOrBlank() && oldHost != "localhost" && oldHost != "127.0.0.1") {
            val orderedPorts = buildList {
                if (oldPort in 1024..65535) {
                    add(oldPort)
                    if (oldPort + 1 in 1024..65535) add(oldPort + 1)
                    if (oldPort - 1 in 1024..65535) add(oldPort - 1)
                }
                for (p in LAN_PORT_POOL) {
                    if (p !in this) add(p)
                }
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
        var subnetWaveDriver: Thread? = null
        val subnetScanStarted = AtomicBoolean(false)

        fun startSubnetFallbackScanIfNeeded() {
            if (finished.get() || !subnetScanStarted.compareAndSet(false, true)) return
            val localIp = localWifiIp ?: detectLocalWifiIPv4() ?: return
            val candidates = buildSubnetScanCandidates(localIp, excludeHost = oldHost, hintHost = oldHost)
            if (candidates.isEmpty()) return

            // Port-First 按波次惰性投递：先只投递第 1 波主端口（253 任务，32 并发 × 130ms ≈ 0.7~1.0s 扫完全段），
            // 第 1 波完成且尚未命中再投递第 2 波，避免一次性向队列堆入 1265 个闭包对象并严控后台线程栈内存峰值。
            val portWaves = buildSubnetScanPortWaves(oldPort)
            val pool = Executors.newFixedThreadPool(SUBNET_SCAN_WORKERS) { r ->
                Thread(r, "anshot-subnet-scan").apply { isDaemon = true }
            }
            subnetScanPool = pool
            val driver = Thread({
                for (port in portWaves) {
                    if (finished.get()) break
                    val waveLatch = CountDownLatch(candidates.size)
                    for (ip in candidates) {
                        if (finished.get()) {
                            waveLatch.countDown()
                            continue
                        }
                        val submitted = runCatching {
                            pool.execute {
                                try {
                                    if (!finished.get() &&
                                        quickTcpReachable(ip, port, SUBNET_TCP_PROBE_TIMEOUT_MS, socketFactory = lanSocketFactory)
                                    ) {
                                        submitCandidate("http://$ip:$port", requireProof = true)
                                    }
                                } finally {
                                    waveLatch.countDown()
                                }
                            }
                            true
                        }.getOrDefault(false)
                        if (!submitted) {
                            waveLatch.countDown()
                        }
                    }
                    // 等待当前波次完成或发现提前终止（每 120ms 轮询一次 finished 避免阻塞退出）
                    while (!finished.get()) {
                        if (runCatching { waveLatch.await(120L, TimeUnit.MILLISECONDS) }.getOrDefault(true)) {
                            break
                        }
                    }
                }
            }, "anshot-subnet-driver").apply { isDaemon = true }
            subnetWaveDriver = driver
            driver.start()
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
                            if (!ip.isNullOrBlank() && port in 1..65535 && !ip.contains(':') && !isProxyOrVirtualIPv4(ip)) {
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
                                    // API 34+ 可能返回 Mac 全部多网卡 IP（含 Docker/Parallels/Fake-IP），
                                    // 过滤虚拟网卡并按同网段优先排序后提交全部合法 IPv4 并发探测。
                                    val rankedIps = rankLanIpv4Candidates(
                                        ips = updated.hostAddresses
                                            .filterIsInstance<Inet4Address>()
                                            .mapNotNull { it.hostAddress },
                                        localWifiIp = localWifiIp
                                    )
                                    for (ipv4 in rankedIps) {
                                        if (finished.get()) break
                                        submitCandidate("http://$ipv4:$port")
                                    }
                                }
                            }
                            synchronized(registeredCallbacks) {
                                if (finished.get()) return
                                val registered = runCatching {
                                    mgr.registerServiceInfoCallback(serviceInfo, probePool, cb)
                                    true
                                }.getOrDefault(false)
                                if (registered) {
                                    registeredCallbacks.add(cb)
                                }
                            }
                        } else {
                            resolveQueue.offer(serviceInfo)
                            drainLegacyResolveQueue(mgr)
                        }
                    }
                }
                discoveryListener = listener
                runCatching { mgr.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener) }
            }

            // 若精确命中房间活跃的主机会立即唤醒；若通道 0/M/A/B 短窗内无果则启动通道 C (Port-First /24 全子网兜底)
            val startAt = System.currentTimeMillis()
            val deadline = startAt + timeoutMs
            while (!finished.get()) {
                val now = System.currentTimeMillis()
                val remain = deadline - now
                if (remain <= 0L) break
                if (allowSubnetFallback && discoveredExact.isEmpty() && now - startAt >= SUBNET_SCAN_DELAY_MS) {
                    startSubnetFallbackScanIfNeeded()
                }
                val firstFound = firstExactAtMs.get()
                if (!stopOnFirstExact && firstFound != null && (now - firstFound) >= 750L) {
                    // 多节点发现：已找到至少 1 台对等设备且额外等待 750ms 收集其余同网段设备后及时返回
                    break
                }
                val waitSlice = if (discoveredCompat.isNotEmpty() || firstFound != null) {
                    minOf(remain, 260L)
                } else {
                    minOf(remain, 240L)
                }
                if (doneLatch.await(waitSlice, TimeUnit.MILLISECONDS)) break
                if (stopOnFirstExact && discoveredCompat.isNotEmpty() && System.currentTimeMillis() + 1800L >= deadline) {
                    break
                }
            }
        } finally {
            finished.set(true)
            runCatching { subnetWaveDriver?.interrupt() }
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
            runCatching { defaultProbeClient.connectionPool.evictAll() }
            runCatching { defaultProbeClient.dispatcher.executorService.shutdownNow() }
        }

        val combined = LinkedHashSet<String>()
        for (url in discoveredExact.values) {
            if (combined.size >= maxPeers) break
            combined.add(url)
        }
        if (combined.isEmpty() || !stopOnFirstExact) {
            for (url in discoveredCompat.values) {
                if (combined.size >= maxPeers) break
                combined.add(url)
            }
        }
        return combined.toList()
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
        requireProof: Boolean = false,
        excludeDeviceId: String = ""
    ): ProbeMatch = probeEndpointDetailed(
        client = client,
        baseUrl = baseUrl,
        keys = keys,
        accessKey = accessKey,
        requireProof = requireProof,
        excludeDeviceId = excludeDeviceId
    ).match

    internal fun probeEndpointDetailed(
        client: OkHttpClient,
        baseUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        accessKey: String,
        requireProof: Boolean = false,
        excludeDeviceId: String = ""
    ): ProbeDetail {
        val nonce = generateNonceHex()
        var hasRoomActiveFlag = false
        var isRoomActive = false
        var proofFieldPresent = false
        var proofValue = ""
        var remoteDeviceId = ""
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
                if (obj.has("deviceId")) {
                    remoteDeviceId = obj.optString("deviceId", "").trim()
                }
                true
            }
        }.getOrDefault(false)
        if (!healthOk) return ProbeDetail(ProbeMatch.NONE)
        if (excludeDeviceId.isNotEmpty() && remoteDeviceId.isNotEmpty() && remoteDeviceId == excludeDeviceId) {
            return ProbeDetail(ProbeMatch.NONE)
        }

        // 优先执行挑战-响应验签：服务端证明自身持有房间 authToken，客户端全程无需向未知主机暴露令牌
        if (proofFieldPresent && proofValue.isNotEmpty()) {
            val expectedProof = AnShotCrypto.computeDiscoveryProof(keys.roomID, keys.authToken, nonce)
            return if (AnShotCrypto.constantTimeEquals(proofValue, expectedProof)) {
                ProbeDetail(ProbeMatch.MATCH_ACTIVE_ROOM, remoteDeviceId)
            } else {
                ProbeDetail(ProbeMatch.NONE)
            }
        }

        // 盲扫模式严格要求挑战-响应证明，彻底杜绝向局域网恶意伪造 /healthz 节点泄露 Bearer authToken
        if (requireProof) {
            return ProbeDetail(ProbeMatch.NONE)
        }

        // 兼容旧版未实现 roomProof 的已知主机：若明确反馈房间不活跃则跳过
        if (hasRoomActiveFlag && !isRoomActive) {
            return ProbeDetail(ProbeMatch.NONE)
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
        if (!authOk) return ProbeDetail(ProbeMatch.NONE)

        return if (hasRoomActiveFlag && isRoomActive) {
            ProbeDetail(ProbeMatch.MATCH_ACTIVE_ROOM, remoteDeviceId)
        } else {
            ProbeDetail(ProbeMatch.MATCH_COMPAT, remoteDeviceId)
        }
    }
}
