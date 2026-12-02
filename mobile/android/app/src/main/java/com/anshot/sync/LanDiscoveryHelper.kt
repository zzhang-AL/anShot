package com.anshot.sync

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.net.Inet4Address
import java.net.URI
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * 局域网 Mac 同步服务自动发现工具（按需瞬时运行，发现完成或超时即释放全部线程与组播锁，零后台常驻开销）。
 *
 * 解决「连接过一次后，Mac 局域网端口顺延（如 8787→8788→8789）或 Wi-Fi DHCP 更换 IP 后失联、被迫重新扫码」的问题：
 * 1. 通道 A：在已记录的旧局域网 IP 上极速顺延探测 8787..8798 常用端口（毫秒级找回端口漂移，不依赖路由器 mDNS）；
 * 2. 通道 B：通过 Android 原生 NsdManager 监听 Mac 发布的 Bonjour 服务 `_anshot-sync._tcp.`，IP 与端口双变化也能自动找回；
 * 3. 对候选地址执行 `/healthz` + 房间密钥 `/api/v1/items` 校验，确认是同口令 Mac 后立即热更新 serverUrl 并秒连。
 */
internal object LanDiscoveryHelper {

    private const val SERVICE_TYPE = "_anshot-sync._tcp."
    private val LAN_PORT_POOL = intArrayOf(8787, 8788, 8789, 8790, 8791, 8792, 8793, 8794, 8795, 8796, 8797, 8798)

    private enum class ProbeMatch {
        NONE,
        MATCH_COMPAT,
        MATCH_ACTIVE_ROOM
    }

    /**
     * 判断服务器地址是否为局域网地址（公网自部署域名与 Tailscale 地址不走局域网 mDNS 发现）。
     */
    fun isPrivateLanUrl(url: String): Boolean {
        val host = extractHost(url)?.lowercase() ?: return false
        if (host.endsWith(".local") || host == "localhost" || host == "127.0.0.1") return true
        if (host.startsWith("192.168.") || host.startsWith("10.")) return true
        if (host.startsWith("172.")) {
            val parts = host.split('.')
            val second = parts.getOrNull(1)?.toIntOrNull() ?: return false
            return second in 16..31
        }
        return false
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
        val probeClient = OkHttpClient.Builder()
            .cache(null)
            .connectTimeout(850, TimeUnit.MILLISECONDS)
            .readTimeout(1100, TimeUnit.MILLISECONDS)
            .callTimeout(1700, TimeUnit.MILLISECONDS)
            .build()

        val probePool: ExecutorService = Executors.newFixedThreadPool(3)
        val visited = ConcurrentHashMap.newKeySet<String>()
        val bestExact = AtomicReference<String?>(null)
        val bestCompat = AtomicReference<String?>(null)
        val doneLatch = CountDownLatch(1)
        val finished = AtomicBoolean(false)

        fun submitCandidate(rawUrl: String) {
            if (finished.get()) return
            val normalized = AnShotCrypto.normalizeServerUrl(rawUrl)
            if (normalized.isEmpty() || !visited.add(normalized)) return
            runCatching {
                probePool.execute {
                    if (finished.get()) return@execute
                    when (probeEndpoint(probeClient, normalized, keys, accessKey)) {
                        ProbeMatch.MATCH_ACTIVE_ROOM -> {
                            if (bestExact.compareAndSet(null, normalized)) {
                                finished.set(true)
                                doneLatch.countDown()
                            }
                        }

                        ProbeMatch.MATCH_COMPAT -> {
                            bestCompat.compareAndSet(null, normalized)
                            // 兼容旧版未下发 roomActive 字段的 Mac：同 IP 端口顺延命中可立即返回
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

            // 若精确命中房间活跃的 Mac 会立即唤醒；若仅命中兼容候选则短等 1.4 秒确保没有更优房间匹配
            val deadline = System.currentTimeMillis() + timeoutMs
            while (!finished.get()) {
                val remain = deadline - System.currentTimeMillis()
                if (remain <= 0L) break
                val waitSlice = if (bestCompat.get() != null) minOf(remain, 900L) else minOf(remain, 350L)
                if (doneLatch.await(waitSlice, TimeUnit.MILLISECONDS)) break
                if (bestCompat.get() != null && System.currentTimeMillis() + 1800L >= deadline) {
                    break
                }
            }
        } finally {
            finished.set(true)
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

    private fun probeEndpoint(
        client: OkHttpClient,
        baseUrl: String,
        keys: AnShotCrypto.DerivedKeys,
        accessKey: String
    ): ProbeMatch {
        // 1) 校验 /healthz 是否为 anShot 同步服务
        var hasRoomActiveFlag = false
        var isRoomActive = false
        val healthReq = Request.Builder()
            .url("$baseUrl/healthz?room=${keys.roomID}")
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
                true
            }
        }.getOrDefault(false)
        if (!healthOk) return ProbeMatch.NONE

        // 如果新版 Mac 明确反馈该房间在本机不活跃，则跳过（避免多台 Mac 局域网中误连别人的 Mac）
        if (hasRoomActiveFlag && !isRoomActive) {
            return ProbeMatch.NONE
        }

        // 2) 使用本机口令派生的 roomID + authToken 校验鉴权接口，防止连错不同口令的房间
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
