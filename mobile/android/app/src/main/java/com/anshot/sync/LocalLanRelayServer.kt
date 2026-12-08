package com.anshot.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.Base64
import java.util.Collections
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.ExecutorService
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Android 端内置极轻量局域网直连同步中继服务（零第三方依赖，仅在用户开启「本机局域网主机」时运行）。
 *
 * 设计目标：
 * - 不使用 Mac 且没有自部署服务器时，同一 Wi-Fi 或手机个人热点下的另一台 Android / iPhone / Mac
 *   扫描本机二维码即可 1 秒互通文字与图片剪贴板；
 * - 与 Go 版 `sync-server` 及 macOS `ShelfLANRelayServer` 100% 协议兼容（HTTP / RFC 6455 WebSocket / Blob / iOS 快捷指令 / `/pair`）；
 * - 默认关闭（0 端口、0 线程、0 内存占用），关闭即立刻释放监听与连接。
 */
internal class LocalLanRelayServer(
    private val blobRootDir: File,
    private val webAssetReader: (String) -> ByteArray?,
    private val nsdContext: Context? = null,
    private val deviceNameProvider: () -> String = { "Android" },
    private val deviceIdProvider: () -> String = { "" }
) {

    companion object {
        private const val WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        private const val SERVICE_TYPE = "_anshot-sync._tcp."
        private const val MAX_BODY_BYTES = 16 * 1024 * 1024
        private const val MAX_ITEMS_PER_ROOM = 80
        private const val MAX_BLOBS_PER_ROOM = 40
        private const val SHORTCUT_SYNCED_SENTINEL = "__ANSHOT_SYNCED__"
        private const val DEFAULT_APK_URL =
            "https://github.com/zzhang-AL/anShot/releases/latest/download/anShot-Sync-Android.apk"
        private const val DEFAULT_RELEASES_URL =
            "https://github.com/zzhang-AL/anShot/releases"
        private val PORT_CANDIDATES = intArrayOf(8787, 8788, 8789, 8790, 8791, 8792, 8793, 8794, 8795, 8796, 8797, 8798)

        data class LocalLanAddress(
            val interfaceName: String,
            val ipAddress: String,
            val priority: Int
        )

        /**
         * 探测手机当前可用于局域网 / 个人热点扫码直连的 IPv4 地址列表（按优先级排序）。
         * 优先 Wi-Fi（wlan*）与个人热点（ap* / swlan* / softap*），自动过滤回环、蜂窝数据与 VPN 隧道。
         */
        fun detectLocalLanAddresses(): List<LocalLanAddress> {
            val out = ArrayList<LocalLanAddress>()
            val seen = HashSet<String>()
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
                        if (ip.isBlank() || ip.startsWith("169.254.") || isNonRoutableOrVirtualIp(ip) || !seen.add(ip)) continue
                        if (!isPrivateLanIp(ip)) continue
                        val priority = when {
                            name.startsWith("wlan") || name.startsWith("en") -> 0
                            name.startsWith("ap") || name.startsWith("swlan") || name.startsWith("softap") -> 1
                            name.startsWith("eth") || name.startsWith("rndis") -> 2
                            else -> 5
                        }
                        out.add(LocalLanAddress(ni.name.orEmpty(), ip, priority))
                    }
                }
            }
            out.sortWith(compareBy<LocalLanAddress> { it.priority }.thenBy { it.interfaceName })
            return out
        }

        @Volatile
        private var cachedPrimaryLanPort: Int = -1
        @Volatile
        private var cachedPrimaryLanUrl: String = ""
        @Volatile
        private var cachedPrimaryLanAtMs: Long = 0L

        /** 返回本机局域网主地址（带 3 秒短时缓存，避免高频快照刷新重复枚举全部内核网卡）。 */
        fun resolvePrimaryLanUrl(port: Int, forceRefresh: Boolean = false): String {
            if (port !in 1..65535) return ""
            val now = System.currentTimeMillis()
            if (!forceRefresh && cachedPrimaryLanPort == port && (now - cachedPrimaryLanAtMs) < 3_000L) {
                return cachedPrimaryLanUrl
            }
            val ip = detectLocalLanAddresses().firstOrNull()?.ipAddress
            val resolved = if (ip.isNullOrBlank()) "" else "http://$ip:$port"
            cachedPrimaryLanPort = port
            cachedPrimaryLanUrl = resolved
            cachedPrimaryLanAtMs = now
            return resolved
        }

        private fun isNonRoutableOrVirtualIp(ip: String): Boolean {
            val parts = ip.split('.')
            if (parts.size != 4) return true
            val a = parts[0].toIntOrNull() ?: return true
            val b = parts[1].toIntOrNull() ?: return true
            val c = parts[2].toIntOrNull() ?: return true
            val d = parts[3].toIntOrNull() ?: return true
            // 代理软件常见 Fake-IP 基准段 198.18.0.0/15 与 VirtualBox 默认 Host-Only 地址
            if (a == 198 && (b == 18 || b == 19)) return true
            if (a == 192 && b == 168 && c == 56 && d == 1) return true
            return false
        }

        private fun isPrivateLanIp(ip: String): Boolean {
            if (ip.startsWith("192.168.") || ip.startsWith("10.")) return true
            if (ip.startsWith("172.")) {
                val second = ip.split('.').getOrNull(1)?.toIntOrNull() ?: return false
                return second in 16..31
            }
            return false
        }

        fun createForAndroid(context: Context): LocalLanRelayServer {
            val appCtx = context.applicationContext
            val blobDir = File(appCtx.cacheDir, "lan_relay_blobs").apply { mkdirs() }
            return LocalLanRelayServer(
                blobRootDir = blobDir,
                webAssetReader = { relPath ->
                    runCatching { appCtx.assets.open(relPath).use { it.readBytes() } }.getOrNull()
                },
                nsdContext = appCtx,
                deviceNameProvider = { SyncPrefs(appCtx).deviceName },
                deviceIdProvider = { SyncPrefs(appCtx).deviceId }
            )
        }
    }

    private data class ShortcutSnapshot(
        val contentType: String,
        val data: ByteArray,
        val fingerprint: String,
        val updatedAtMs: Long
    )

    private data class RoomState(
        val roomId: String,
        val authToken: String,
        var seq: Long = 0L,
        val items: ArrayList<JSONObject> = ArrayList(),
        val clients: CopyOnWriteArraySet<WsSession> = CopyOnWriteArraySet(),
        @Volatile var shortcutLatest: ShortcutSnapshot? = null,
        @Volatile var shortcutLastSyncedFp: String = "",
        @Volatile var shortcutLastPushedFp: String = "",
        @Volatile var shortcutLastPushedAtMs: Long = 0L,
        @Volatile var shortcutLastPushedEnv: JSONObject? = null
    )

    private inner class WsSession(
        val room: RoomState,
        val deviceId: String,
        val deviceName: String,
        val platform: String,
        private val socket: Socket,
        private val out: OutputStream
    ) {
        private val writeLock = Any()
        private val closed = AtomicBoolean(false)

        fun sendText(text: String): Boolean = sendFrame(0x1, text.toByteArray(StandardCharsets.UTF_8))

        fun sendPong(payload: ByteArray) {
            sendFrame(0xA, payload.copyOf(minOf(payload.size, 125)))
        }

        fun sendClose() {
            sendFrame(0x8, ByteArray(0))
            closeQuietly()
        }

        private fun sendFrame(opcode: Int, payload: ByteArray): Boolean {
            if (closed.get()) return false
            return synchronized(writeLock) {
                if (closed.get()) return@synchronized false
                try {
                    val len = payload.size
                    val header = when {
                        len < 126 -> byteArrayOf((0x80 or (opcode and 0x0F)).toByte(), len.toByte())
                        len <= 65535 -> byteArrayOf(
                            (0x80 or (opcode and 0x0F)).toByte(),
                            126.toByte(),
                            ((len ushr 8) and 0xFF).toByte(),
                            (len and 0xFF).toByte()
                        )
                        else -> {
                            val longLen = len.toLong()
                            byteArrayOf(
                                (0x80 or (opcode and 0x0F)).toByte(),
                                127.toByte(),
                                ((longLen ushr 56) and 0xFF).toByte(),
                                ((longLen ushr 48) and 0xFF).toByte(),
                                ((longLen ushr 40) and 0xFF).toByte(),
                                ((longLen ushr 32) and 0xFF).toByte(),
                                ((longLen ushr 24) and 0xFF).toByte(),
                                ((longLen ushr 16) and 0xFF).toByte(),
                                ((longLen ushr 8) and 0xFF).toByte(),
                                (longLen and 0xFF).toByte()
                            )
                        }
                    }
                    out.write(header)
                    if (len > 0) out.write(payload)
                    out.flush()
                    true
                } catch (_: Throwable) {
                    closeQuietly()
                    false
                }
            }
        }

        fun closeQuietly() {
            if (closed.compareAndSet(false, true)) {
                runCatching { socket.close() }
            }
        }
    }

    private val rooms = ConcurrentHashMap<String, RoomState>()
    private val startedAtMs = System.currentTimeMillis()
    private val running = AtomicBoolean(false)

    /** 去中心化局域网模式下，收到外部节点发来的新信封时触发进程内回调，参数为 (信封, 直接发送方 deviceId)。 */
    @Volatile
    var onExternalEnvelope: ((JSONObject, String) -> Unit)? = null

    /** 当有远端节点连入或断开本机对等中继时触发。 */
    @Volatile
    var onPeersChanged: (() -> Unit)? = null

    @Volatile
    private var serverSocket: ServerSocket? = null

    @Volatile
    private var acceptThread: Thread? = null

    @Volatile
    private var workerPool: ExecutorService? = null

    @Volatile
    var activePort: Int = 0
        private set

    @Volatile
    private var primaryRoomId: String = ""

    @Volatile
    private var primaryAuthToken: String = ""

    private var nsdManager: NsdManager? = null
    private var nsdRegListener: NsdManager.RegistrationListener? = null

    val isRunning: Boolean
        get() = running.get() && activePort > 0

    /** 返回当前房间内所有连入本机对等中继的远端设备 ID 集合（自动排除自身）。 */
    fun connectedPeerDeviceIds(): Set<String> {
        val room = rooms[primaryRoomId] ?: return emptySet()
        val selfId = deviceIdProvider().trim()
        val out = HashSet<String>()
        for (c in room.clients) {
            val id = c.deviceId.trim()
            if (id.isNotEmpty() && id != selfId) {
                out.add(id)
            }
        }
        return out
    }

    fun inboundClientCount(): Int = rooms[primaryRoomId]?.clients?.size ?: 0

    private fun effectivePeerCount(room: RoomState): Int {
        val selfId = deviceIdProvider().trim()
        val includeInProcessSelf = onExternalEnvelope != null &&
            (selfId.isEmpty() || room.clients.none { it.deviceId == selfId })
        return maxOf(1, room.clients.size + if (includeInProcessSelf) 1 else 0)
    }

    /** 供本机 SyncEngine 进程内直发信封至全部连入的局域网对等节点（不会回环触发 onExternalEnvelope）。 */
    fun publishLocalEnvelope(roomId: String, authToken: String, raw: JSONObject): Boolean {
        val room = authorizeRoom(roomId, authToken) ?: return false
        val (saved, changed) = appendEnvelope(
            room = room,
            raw = raw,
            fallbackDeviceId = deviceIdProvider(),
            fallbackDeviceName = deviceNameProvider(),
            fallbackPlatform = "android"
        )
        if (changed) {
            broadcastEvent(room, saved, exclude = null)
        }
        return true
    }

    /** 供本机 SyncEngine 进程内原子写入图片加密 Blob，免去回环 HTTP 拷贝与半写并发读损坏。 */
    fun saveLocalBlob(roomId: String, authToken: String, blobId: String, bytes: ByteArray): Boolean {
        val cleanId = blobId.trim()
        if (cleanId.isEmpty() || cleanId.contains('/') || cleanId.contains("..") || bytes.isEmpty()) return false
        val room = authorizeRoom(roomId, authToken) ?: return false
        val roomDir = File(blobRootDir, room.roomId).apply { mkdirs() }
        writeFileAtomically(File(roomDir, "$cleanId.bin"), bytes)
        pruneRoomBlobs(roomDir)
        return true
    }

    private fun writeFileAtomically(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, ".${target.name}.${Thread.currentThread().id}.${System.nanoTime()}.tmp")
        try {
            tmp.writeBytes(bytes)
            if (!tmp.renameTo(target)) {
                tmp.copyTo(target, overwrite = true)
                tmp.delete()
            }
        } catch (t: Throwable) {
            runCatching { tmp.delete() }
            throw t
        }
    }

    /** 供本机 SyncEngine 进程内读取远端上传到本机的 Blob。 */
    fun readLocalBlob(roomId: String, blobId: String): ByteArray? {
        val cleanId = blobId.trim()
        if (cleanId.isEmpty() || cleanId.contains('/') || cleanId.contains("..")) return null
        val file = File(File(blobRootDir, roomId), "$cleanId.bin")
        return if (file.isFile) runCatching { file.readBytes() }.getOrNull() else null
    }

    /** 供本机 SyncEngine 进程内刷新 iOS 快捷指令最新快照。 */
    fun updateShortcutLatest(roomId: String, authToken: String, contentType: String, data: ByteArray) {
        if (data.isEmpty()) return
        val room = authorizeRoom(roomId, authToken) ?: return
        setShortcutLatest(room, contentType, data)
    }

    private fun notifyExternalEnvelope(room: RoomState, saved: JSONObject, senderDeviceId: String) {
        if (primaryRoomId.isNotEmpty() && room.roomId != primaryRoomId) return
        val cb = onExternalEnvelope ?: return
        val copy = runCatching { JSONObject(saved.toString()) }.getOrNull() ?: return
        runCatching { cb.invoke(copy, senderDeviceId) }
    }

    @Synchronized
    fun start(preferredPort: Int = 8787, roomId: String = "", authToken: String = ""): Int {
        val nextRoom = roomId.trim()
        val nextToken = authToken.trim()
        val roomChanged = (nextRoom != primaryRoomId) || (nextToken != primaryAuthToken)
        primaryRoomId = nextRoom
        primaryAuthToken = nextToken
        if (roomChanged && primaryRoomId.isNotEmpty()) {
            // 切换房间或更换口令时立即断开旧房间客户端并清理旧房间状态，防止串房干扰或泄露 /healthz 证明
            val iter = rooms.entries.iterator()
            while (iter.hasNext()) {
                val (rid, st) = iter.next()
                if (rid != primaryRoomId || (primaryAuthToken.isNotEmpty() && st.authToken != primaryAuthToken)) {
                    for (c in st.clients) {
                        runCatching { c.sendClose() }
                    }
                    st.clients.clear()
                    iter.remove()
                }
            }
        }
        if (primaryRoomId.isNotEmpty() && primaryAuthToken.isNotEmpty()) {
            rooms.compute(primaryRoomId) { _, existing ->
                if (existing != null && existing.authToken == primaryAuthToken) {
                    existing
                } else {
                    existing?.clients?.forEach { runCatching { it.sendClose() } }
                    RoomState(primaryRoomId, primaryAuthToken)
                }
            }
        }
        if (running.get() && activePort > 0) {
            return activePort
        }

        val bound = bindServerSocket(preferredPort) ?: return 0
        serverSocket = bound
        activePort = bound.localPort
        running.set(true)

        val pool = ThreadPoolExecutor(
            0,
            24,
            25L,
            TimeUnit.SECONDS,
            SynchronousQueue()
        ) { r ->
            Thread(r, "anshot-lan-worker").apply { isDaemon = true }
        }
        workerPool = pool

        val acceptor = Thread({
            while (running.get()) {
                val client = try {
                    bound.accept()
                } catch (_: Throwable) {
                    break
                }
                runCatching {
                    pool.execute { handleClientSocket(client) }
                }.onFailure {
                    runCatching { client.close() }
                }
            }
        }, "anshot-lan-accept").apply {
            isDaemon = true
            start()
        }
        acceptThread = acceptor

        registerNsdServiceIfPossible(activePort)
        return activePort
    }

    @Synchronized
    fun stop() {
        running.set(false)
        activePort = 0
        unregisterNsdService()
        runCatching { serverSocket?.close() }
        serverSocket = null
        acceptThread = null
        rooms.values.forEach { room ->
            room.clients.forEach { it.closeQuietly() }
            room.clients.clear()
        }
        runCatching { workerPool?.shutdownNow() }
        workerPool = null
    }

    private fun bindServerSocket(preferredPort: Int): ServerSocket? {
        if (preferredPort == 0) {
            return runCatching {
                ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress("0.0.0.0", 0))
                }
            }.getOrNull()
        }
        val candidates = ArrayList<Int>(PORT_CANDIDATES.size + 1)
        if (preferredPort in 1024..65535) candidates.add(preferredPort)
        for (p in PORT_CANDIDATES) {
            if (p !in candidates) candidates.add(p)
        }
        for (p in candidates) {
            val s = runCatching {
                ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress("0.0.0.0", p))
                }
            }.getOrNull()
            if (s != null) return s
        }
        return runCatching {
            ServerSocket().apply {
                reuseAddress = true
                bind(InetSocketAddress("0.0.0.0", 0))
            }
        }.getOrNull()
    }

    private fun registerNsdServiceIfPossible(port: Int) {
        val ctx = nsdContext ?: return
        if (port !in 1..65535) return
        unregisterNsdService()
        runCatching {
            val mgr = ctx.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return@runCatching
            val safeName = deviceNameProvider().replace(Regex("""[^A-Za-z0-9\-\u4e00-\u9fa5 ]"""), "").trim().take(24)
            val serviceInfo = NsdServiceInfo().apply {
                serviceName = if (safeName.isNotEmpty()) "anShot-$safeName" else "anShot-Android"
                serviceType = SERVICE_TYPE
                setPort(port)
            }
            val listener = object : NsdManager.RegistrationListener {
                override fun onRegistrationFailed(info: NsdServiceInfo?, errorCode: Int) = Unit
                override fun onUnregistrationFailed(info: NsdServiceInfo?, errorCode: Int) = Unit
                override fun onServiceRegistered(info: NsdServiceInfo?) = Unit
                override fun onServiceUnregistered(info: NsdServiceInfo?) = Unit
            }
            nsdManager = mgr
            nsdRegListener = listener
            mgr.registerService(serviceInfo, NsdManager.PROTOCOL_DNS_SD, listener)
        }
    }

    private fun unregisterNsdService() {
        val mgr = nsdManager
        val listener = nsdRegListener
        nsdManager = null
        nsdRegListener = null
        if (mgr != null && listener != null) {
            runCatching { mgr.unregisterService(listener) }
        }
    }

    private data class HttpRequest(
        val method: String,
        val path: String,
        val query: Map<String, String>,
        val headers: Map<String, String>,
        val body: ByteArray
    )

    private fun handleClientSocket(socket: Socket) {
        var keepOpenForWs = false
        try {
            socket.tcpNoDelay = true
            socket.soTimeout = 15_000
            val input = BufferedInputStream(socket.getInputStream(), 8192)
            val out = socket.getOutputStream()

            val req = readHttpRequest(input) ?: return
            if (req.method == "OPTIONS") {
                writeResponse(out, 204, "No Content", "text/plain; charset=utf-8", ByteArray(0))
                return
            }

            if (req.path == "/ws") {
                keepOpenForWs = handleWebSocketUpgrade(socket, input, out, req)
                return
            }

            when {
                req.path == "/healthz" -> handleHealth(out, req)
                req.path == "/api/v1/items" -> handleItems(out, req)
                req.path.startsWith("/api/v1/items/") -> handleItemDelete(out, req)
                req.path.startsWith("/api/v1/blobs/") -> handleBlob(out, req)
                req.path == "/api/v1/shortcuts/profile" -> handleShortcutProfile(out, req)
                req.path == "/api/v1/shortcuts/sync" -> handleShortcutSmartSync(out, req)
                req.path == "/api/v1/shortcuts/push" -> handleShortcutPush(out, req)
                req.path == "/api/v1/shortcuts/latest" -> handleShortcutLatest(out, req)
                req.path == "/m" || req.path == "/m/" -> writeRedirect(out, "/pair")
                else -> handleStaticAsset(out, req)
            }
        } catch (_: Throwable) {
            // 客户端超时或中途断开属正常现象
        } finally {
            if (!keepOpenForWs) {
                runCatching { socket.close() }
            }
        }
    }

    private fun readHttpRequest(input: BufferedInputStream): HttpRequest? {
        val requestLine = readAsciiLine(input) ?: return null
        if (requestLine.isEmpty()) return null
        val parts = requestLine.split(' ')
        if (parts.size < 2) return null
        val method = parts[0].trim().uppercase(Locale.ROOT)
        val rawTarget = parts[1].trim()
        val qIdx = rawTarget.indexOf('?')
        val path = if (qIdx >= 0) rawTarget.substring(0, qIdx) else rawTarget
        val queryStr = if (qIdx >= 0) rawTarget.substring(qIdx + 1) else ""
        val query = parseQuery(queryStr)

        val headers = HashMap<String, String>()
        while (true) {
            val line = readAsciiLine(input) ?: return null
            if (line.isEmpty()) break
            val colon = line.indexOf(':')
            if (colon > 0) {
                val k = line.substring(0, colon).trim().lowercase(Locale.ROOT)
                val v = line.substring(colon + 1).trim()
                headers[k] = v
            }
        }

        val contentLength = headers["content-length"]?.toIntOrNull() ?: 0
        if (contentLength < 0 || contentLength > MAX_BODY_BYTES) {
            return null
        }
        val body = if (contentLength > 0) {
            readExactBytes(input, contentLength)
        } else {
            ByteArray(0)
        }
        return HttpRequest(method, path, query, headers, body)
    }

    private fun readAsciiLine(input: InputStream): String? {
        val buf = ByteArrayOutputStream(128)
        var b = input.read()
        if (b == -1) return null
        while (b != -1) {
            if (b == '\n'.code) break
            if (b != '\r'.code) {
                buf.write(b)
                if (buf.size() > 16_384) throw IOException("header line too long")
            }
            b = input.read()
        }
        return buf.toString(StandardCharsets.UTF_8.name())
    }

    private fun readExactBytes(input: InputStream, count: Int): ByteArray {
        val data = ByteArray(count)
        var offset = 0
        while (offset < count) {
            val n = input.read(data, offset, count - offset)
            if (n < 0) throw EOFException("unexpected EOF")
            offset += n
        }
        return data
    }

    private fun parseQuery(raw: String): Map<String, String> {
        if (raw.isEmpty()) return emptyMap()
        val map = HashMap<String, String>()
        for (pair in raw.split('&')) {
            if (pair.isEmpty()) continue
            val eq = pair.indexOf('=')
            val k = if (eq >= 0) pair.substring(0, eq) else pair
            val v = if (eq >= 0) pair.substring(eq + 1) else ""
            val dk = runCatching { URLDecoder.decode(k, "UTF-8") }.getOrDefault(k)
            val dv = runCatching { URLDecoder.decode(v, "UTF-8") }.getOrDefault(v)
            map[dk] = dv
        }
        return map
    }

    private fun extractRoomAndToken(req: HttpRequest): Pair<String, String> {
        val room = req.headers["x-sync-room"]?.trim().takeUnless { it.isNullOrEmpty() }
            ?: req.query["room"]?.trim().orEmpty()
        var token = ""
        val auth = req.headers["authorization"]?.trim().orEmpty()
        if (auth.startsWith("Bearer ", ignoreCase = true)) {
            token = auth.substring(7).trim()
        }
        if (token.isEmpty()) {
            token = req.query["token"]?.trim().orEmpty()
        }
        return room to token
    }

    private fun authorizeRoom(roomId: String, authToken: String): RoomState? {
        if (roomId.length < 8 || roomId.length > 128 || authToken.length < 16) return null
        if (primaryRoomId.isNotEmpty() && primaryAuthToken.isNotEmpty()) {
            // 本机主机模式已显式绑定房间时，严格仅放行该房间，杜绝局域网陌生设备自建房占用资源
            if (roomId != primaryRoomId || !AnShotCrypto.constantTimeEquals(authToken, primaryAuthToken)) {
                return null
            }
            return rooms.computeIfAbsent(primaryRoomId) { RoomState(primaryRoomId, primaryAuthToken) }
        }
        val existing = rooms[roomId]
        if (existing != null) {
            return if (AnShotCrypto.constantTimeEquals(existing.authToken, authToken)) existing else null
        }
        if (rooms.size >= 16) return null
        val created = rooms.computeIfAbsent(roomId) { RoomState(roomId, authToken) }
        return if (AnShotCrypto.constantTimeEquals(created.authToken, authToken)) created else null
    }

    private fun isValidDiscoveryNonce(nonce: String): Boolean {
        if (nonce.length !in 8..64) return false
        return nonce.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '-' || it == '_' }
    }

    private fun handleHealth(out: OutputStream, req: HttpRequest) {
        val qRoom = req.query["room"]?.trim().orEmpty()
        var tokenForProof = ""
        val roomActive = when {
            qRoom.isEmpty() -> true
            primaryRoomId.isNotEmpty() -> {
                if (qRoom == primaryRoomId) {
                    tokenForProof = primaryAuthToken
                    true
                } else {
                    false
                }
            }
            else -> {
                val st = rooms[qRoom]
                if (st != null) {
                    tokenForProof = st.authToken
                    true
                } else {
                    false
                }
            }
        }
        val json = JSONObject()
            .put("ok", true)
            .put("service", "anshot-android-lan-relay")
            .put("version", "1.0.0")
            .put("roomActive", roomActive)
            .put("uptimeMs", System.currentTimeMillis() - startedAtMs)
        val nonce = req.query["nonce"]?.trim().orEmpty()
        if (qRoom.isNotEmpty() && tokenForProof.isNotEmpty() && isValidDiscoveryNonce(nonce)) {
            json.put("roomProof", AnShotCrypto.computeDiscoveryProof(qRoom, tokenForProof, nonce))
            val devId = deviceIdProvider().trim()
            if (devId.isNotEmpty()) {
                json.put("deviceId", devId)
            }
        }
        writeJson(out, 200, json)
    }

    private fun handleItems(out: OutputStream, req: HttpRequest) {
        val (roomId, token) = extractRoomAndToken(req)
        val room = authorizeRoom(roomId, token)
        if (room == null) {
            writeText(out, 401, "Unauthorized", "unauthorized")
            return
        }
        when (req.method) {
            "GET" -> {
                val since = req.query["since"]?.toLongOrNull() ?: 0L
                val (seq, arr) = snapshotItems(room, since)
                writeJson(
                    out,
                    200,
                    JSONObject()
                        .put("room", room.roomId)
                        .put("seq", seq)
                        .put("peers", effectivePeerCount(room))
                        .put("items", arr)
                )
            }

            "POST" -> {
                val env = runCatching { JSONObject(String(req.body, StandardCharsets.UTF_8)) }.getOrNull()
                if (env == null) {
                    writeText(out, 400, "Bad Request", "invalid json")
                    return
                }
                val senderDevId = req.headers["x-device-id"].orEmpty()
                val (saved, changed) = appendEnvelope(
                    room = room,
                    raw = env,
                    fallbackDeviceId = senderDevId,
                    fallbackDeviceName = req.headers["x-device-name"].orEmpty(),
                    fallbackPlatform = req.headers["x-platform"].orEmpty()
                )
                if (changed) {
                    broadcastEvent(room, saved, exclude = null)
                    notifyExternalEnvelope(room, saved, senderDevId)
                }
                writeJson(out, 200, saved)
            }

            else -> writeText(out, 405, "Method Not Allowed", "method not allowed")
        }
    }

    private fun handleItemDelete(out: OutputStream, req: HttpRequest) {
        if (req.method != "DELETE") {
            writeText(out, 405, "Method Not Allowed", "method not allowed")
            return
        }
        val (roomId, token) = extractRoomAndToken(req)
        val room = authorizeRoom(roomId, token)
        if (room == null) {
            writeText(out, 401, "Unauthorized", "unauthorized")
            return
        }
        val itemId = req.path.removePrefix("/api/v1/items/").trim()
        if (itemId.isEmpty()) {
            writeText(out, 400, "Bad Request", "missing id")
            return
        }
        val raw = JSONObject()
            .put("id", itemId)
            .put("op", "delete")
            .put("encrypted", false)
            .put("payload", "")
        val senderDevId = req.headers["x-device-id"].orEmpty()
        val (saved, changed) = appendEnvelope(
            room = room,
            raw = raw,
            fallbackDeviceId = senderDevId,
            fallbackDeviceName = req.headers["x-device-name"].orEmpty(),
            fallbackPlatform = req.headers["x-platform"].orEmpty()
        )
        if (changed) {
            broadcastEvent(room, saved, exclude = null)
            notifyExternalEnvelope(room, saved, senderDevId)
        }
        writeJson(out, 200, saved)
    }

    private fun handleBlob(out: OutputStream, req: HttpRequest) {
        val (roomId, token) = extractRoomAndToken(req)
        val room = authorizeRoom(roomId, token)
        if (room == null) {
            writeText(out, 401, "Unauthorized", "unauthorized")
            return
        }
        val blobId = req.path.removePrefix("/api/v1/blobs/").trim()
        if (blobId.isEmpty() || blobId.contains('/') || blobId.contains("..")) {
            writeText(out, 400, "Bad Request", "invalid blobId")
            return
        }
        val roomDir = File(blobRootDir, room.roomId).apply { mkdirs() }
        val file = File(roomDir, "$blobId.bin")
        when (req.method) {
            "PUT", "POST" -> {
                if (req.body.isEmpty()) {
                    writeText(out, 400, "Bad Request", "empty body")
                    return
                }
                writeFileAtomically(file, req.body)
                pruneRoomBlobs(roomDir)
                writeJson(out, 200, JSONObject().put("blobId", blobId).put("size", req.body.size))
            }

            "GET" -> {
                if (!file.isFile) {
                    writeText(out, 404, "Not Found", "not found")
                    return
                }
                val bytes = file.readBytes()
                writeResponse(
                    out,
                    200,
                    "OK",
                    "application/octet-stream",
                    bytes,
                    extraHeaders = mapOf("Cache-Control" to "private, max-age=86400")
                )
            }

            else -> writeText(out, 405, "Method Not Allowed", "method not allowed")
        }
    }

    private fun pruneRoomBlobs(dir: File) {
        val files = dir.listFiles() ?: return
        if (files.size <= MAX_BLOBS_PER_ROOM) return
        files.sortBy { it.lastModified() }
        val excess = files.size - MAX_BLOBS_PER_ROOM
        for (i in 0 until excess) {
            runCatching { files[i].delete() }
        }
    }

    private fun handleShortcutProfile(out: OutputStream, req: HttpRequest) {
        if (req.method != "GET") {
            writeText(out, 405, "Method Not Allowed", "method not allowed")
            return
        }
        writeJson(
            out,
            200,
            JSONObject()
                .put("mode", "androidLan")
                .put("dynamicShortcuts", false)
                .put("androidApkUrl", DEFAULT_APK_URL)
                .put("androidReleasesUrl", DEFAULT_RELEASES_URL)
        )
    }

    private fun handleShortcutLatest(out: OutputStream, req: HttpRequest) {
        val (roomId, token) = extractRoomAndToken(req)
        val room = authorizeRoom(roomId, token)
        if (room == null) {
            writeText(out, 401, "Unauthorized", "unauthorized")
            return
        }
        when (req.method) {
            "PUT", "POST" -> {
                if (req.body.isEmpty()) {
                    writeText(out, 400, "Bad Request", "empty body")
                    return
                }
                val ct = req.headers["content-type"]?.trim()?.takeIf { it.isNotEmpty() }
                    ?: sniffImageMime(req.body).ifEmpty { "text/plain; charset=utf-8" }
                setShortcutLatest(room, ct, req.body)
                writeResponse(out, 204, "No Content", "text/plain; charset=utf-8", ByteArray(0))
            }

            "GET" -> {
                val snap = resolveLatestShortcut(room)
                if (snap == null) {
                    writeResponse(out, 204, "No Content", "text/plain; charset=utf-8", ByteArray(0))
                    return
                }
                writeResponse(
                    out,
                    200,
                    "OK",
                    snap.contentType,
                    snap.data,
                    extraHeaders = mapOf("Cache-Control" to "no-store")
                )
            }

            else -> writeText(out, 405, "Method Not Allowed", "method not allowed")
        }
    }

    private fun handleShortcutPush(out: OutputStream, req: HttpRequest) {
        if (req.method != "POST") {
            writeText(out, 405, "Method Not Allowed", "method not allowed")
            return
        }
        val (roomId, token) = extractRoomAndToken(req)
        val room = authorizeRoom(roomId, token)
        if (room == null) {
            writeText(out, 401, "Unauthorized", "unauthorized")
            return
        }
        val parsed = parseShortcutInbound(req)
        if (parsed == null) {
            writeText(out, 400, "Bad Request", "empty payload")
            return
        }
        val now = System.currentTimeMillis()
        val prevEnv = room.shortcutLastPushedEnv
        if (prevEnv != null && (now - room.shortcutLastPushedAtMs) <= 30_000L && room.shortcutLastPushedFp == parsed.fingerprint) {
            room.shortcutLastSyncedFp = parsed.fingerprint
            writeJson(out, 200, prevEnv)
            return
        }
        val saved = persistShortcutInbound(room, parsed)
        room.shortcutLastSyncedFp = parsed.fingerprint
        writeJson(out, 200, saved)
    }

    private fun handleShortcutSmartSync(out: OutputStream, req: HttpRequest) {
        if (req.method != "POST") {
            writeText(out, 405, "Method Not Allowed", "method not allowed")
            return
        }
        val (roomId, token) = extractRoomAndToken(req)
        val room = authorizeRoom(roomId, token)
        if (room == null) {
            writeText(out, 401, "Unauthorized", "unauthorized")
            return
        }
        val clientItem = parseShortcutInbound(req)
        val serverLatest = resolveLatestShortcut(room)
        val lastSynced = room.shortcutLastSyncedFp

        fun sendSentinel(action: String) {
            writeResponse(
                out,
                200,
                "OK",
                "text/plain; charset=utf-8",
                SHORTCUT_SYNCED_SENTINEL.toByteArray(StandardCharsets.UTF_8),
                extraHeaders = mapOf("Cache-Control" to "no-store", "X-AnShot-Action" to action)
            )
        }

        fun sendPulled(snap: ShortcutSnapshot) {
            room.shortcutLastSyncedFp = snap.fingerprint
            writeResponse(
                out,
                200,
                "OK",
                snap.contentType,
                snap.data,
                extraHeaders = mapOf("Cache-Control" to "no-store", "X-AnShot-Action" to "pulled")
            )
        }

        fun pushClient(item: ParsedShortcutInbound) {
            persistShortcutInbound(room, item)
            room.shortcutLastSyncedFp = item.fingerprint
            sendSentinel("pushed")
        }

        val forcePush = req.query["force"].equals("push", ignoreCase = true)
        if (forcePush && clientItem != null) {
            if (serverLatest != null && serverLatest.fingerprint == clientItem.fingerprint) {
                room.shortcutLastSyncedFp = clientItem.fingerprint
                sendSentinel("noop")
                return
            }
            pushClient(clientItem)
            return
        }

        if (clientItem == null) {
            if (serverLatest != null) sendPulled(serverLatest) else sendSentinel("noop")
            return
        }
        if (serverLatest == null) {
            pushClient(clientItem)
            return
        }
        if (clientItem.fingerprint == serverLatest.fingerprint) {
            room.shortcutLastSyncedFp = serverLatest.fingerprint
            sendSentinel("noop")
            return
        }
        if (lastSynced.isNotEmpty() && clientItem.fingerprint == lastSynced) {
            sendPulled(serverLatest)
            return
        }
        val now = System.currentTimeMillis()
        if (lastSynced.isEmpty() && serverLatest.updatedAtMs > 0 && (now - serverLatest.updatedAtMs) <= 60_000L) {
            sendPulled(serverLatest)
            return
        }
        pushClient(clientItem)
    }

    private data class ParsedShortcutInbound(
        val contentType: String,
        val data: ByteArray,
        val text: String,
        val isImage: Boolean,
        val deviceName: String,
        val platform: String,
        val fingerprint: String
    )

    private fun parseShortcutInbound(req: HttpRequest): ParsedShortcutInbound? {
        if (req.body.isEmpty()) return null
        var deviceName = req.headers["x-device-name"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: req.query["device"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: "iPhone"
        var platform = req.headers["x-platform"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: req.query["platform"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: "ios"
        val rawCt = req.headers["content-type"]?.lowercase(Locale.ROOT)?.trim().orEmpty()
        val imgMime = if (rawCt.startsWith("image/")) {
            rawCt.substringBefore(';')
        } else {
            sniffImageMime(req.body)
        }
        if (imgMime.isNotEmpty()) {
            return ParsedShortcutInbound(
                contentType = imgMime,
                data = req.body,
                text = "",
                isImage = true,
                deviceName = deviceName,
                platform = platform,
                fingerprint = "img:${sha256Hex(req.body)}"
            )
        }
        var text = String(req.body, StandardCharsets.UTF_8).trim()
        if (rawCt.contains("application/json")) {
            val obj = runCatching { JSONObject(text) }.getOrNull()
            if (obj != null && obj.has("text")) {
                text = obj.optString("text", "").trim()
                obj.optString("deviceName", "").trim().takeIf { it.isNotEmpty() }?.let { deviceName = it }
                obj.optString("platform", "").trim().takeIf { it.isNotEmpty() }?.let { platform = it }
            }
        }
        if (text.isEmpty()) return null
        val bytes = text.toByteArray(StandardCharsets.UTF_8)
        return ParsedShortcutInbound(
            contentType = "text/plain; charset=utf-8",
            data = bytes,
            text = text,
            isImage = false,
            deviceName = deviceName,
            platform = platform,
            fingerprint = "txt:${sha256Hex(text.replace("\r\n", "\n").toByteArray(StandardCharsets.UTF_8))}"
        )
    }

    private fun persistShortcutInbound(room: RoomState, item: ParsedShortcutInbound): JSONObject {
        val now = System.currentTimeMillis()
        if (item.isImage) {
            val blobId = "sc-${UUID.randomUUID().toString().replace("-", "").take(16)}"
            val roomDir = File(blobRootDir, room.roomId).apply { mkdirs() }
            File(roomDir, "$blobId.bin").writeBytes(item.data)
            pruneRoomBlobs(roomDir)
            setShortcutLatest(room, item.contentType, item.data)
            val payloadObj = JSONObject()
                .put("kind", "image")
                .put("title", "${item.deviceName} 图片")
                .put("sourceAppName", item.deviceName)
                .put("imageMime", item.contentType)
                .put("blobId", blobId)
                .put("createdAtMs", now)
                .put("lastUsedAtMs", now)
            val env = JSONObject()
                .put("id", UUID.randomUUID().toString())
                .put("originDeviceId", "shortcut-${item.platform}")
                .put("originDeviceName", item.deviceName)
                .put("platform", item.platform)
                .put("op", "upsert")
                .put("encrypted", false)
                .put("payload", payloadObj.toString())
                .put("blobId", blobId)
                .put("blobSize", item.data.size)
                .put("contentType", item.contentType)
                .put("createdAt", now)
            val (saved, changed) = appendEnvelope(room, env, "shortcut-${item.platform}", item.deviceName, item.platform)
            room.shortcutLastPushedFp = item.fingerprint
            room.shortcutLastPushedAtMs = now
            room.shortcutLastPushedEnv = saved
            if (changed) {
                broadcastEvent(room, saved, exclude = null)
                notifyExternalEnvelope(room, saved, "shortcut-${item.platform}")
            }
            return saved
        }

        setShortcutLatest(room, "text/plain; charset=utf-8", item.data)
        val payloadObj = JSONObject()
            .put("kind", "text")
            .put("title", item.text.replace(Regex("""\s+"""), " ").take(80))
            .put("textContent", item.text)
            .put("sourceAppName", item.deviceName)
            .put("createdAtMs", now)
            .put("lastUsedAtMs", now)
        val env = JSONObject()
            .put("id", UUID.randomUUID().toString())
            .put("originDeviceId", "shortcut-${item.platform}")
            .put("originDeviceName", item.deviceName)
            .put("platform", item.platform)
            .put("op", "upsert")
            .put("encrypted", false)
            .put("payload", payloadObj.toString())
            .put("createdAt", now)
        val (saved, changed) = appendEnvelope(room, env, "shortcut-${item.platform}", item.deviceName, item.platform)
        room.shortcutLastPushedFp = item.fingerprint
        room.shortcutLastPushedAtMs = now
        room.shortcutLastPushedEnv = saved
        if (changed) {
            broadcastEvent(room, saved, exclude = null)
            notifyExternalEnvelope(room, saved, "shortcut-${item.platform}")
        }
        return saved
    }

    private fun setShortcutLatest(room: RoomState, contentType: String, data: ByteArray) {
        val copy = data.copyOf()
        val isImg = contentType.lowercase(Locale.ROOT).startsWith("image/") || sniffImageMime(copy).isNotEmpty()
        val fp = if (isImg) {
            "img:${sha256Hex(copy)}"
        } else {
            val norm = String(copy, StandardCharsets.UTF_8).trim().replace("\r\n", "\n")
            "txt:${sha256Hex(norm.toByteArray(StandardCharsets.UTF_8))}"
        }
        room.shortcutLatest = ShortcutSnapshot(contentType, copy, fp, System.currentTimeMillis())
    }

    private fun resolveLatestShortcut(room: RoomState): ShortcutSnapshot? {
        room.shortcutLatest?.takeIf { it.data.isNotEmpty() }?.let { return it }
        synchronized(room) {
            for (i in room.items.size - 1 downTo 0) {
                val env = room.items[i]
                if (env.optString("op") != "upsert" || env.optBoolean("encrypted", true)) continue
                val payload = runCatching { JSONObject(env.optString("payload", "")) }.getOrNull() ?: continue
                val text = payload.optString("textContent", "").trim()
                if (text.isNotEmpty()) {
                    val bytes = text.toByteArray(StandardCharsets.UTF_8)
                    return ShortcutSnapshot(
                        contentType = "text/plain; charset=utf-8",
                        data = bytes,
                        fingerprint = "txt:${sha256Hex(text.replace("\r\n", "\n").toByteArray(StandardCharsets.UTF_8))}",
                        updatedAtMs = env.optLong("createdAt", 0L)
                    )
                }
            }
        }
        return null
    }

    private fun handleStaticAsset(out: OutputStream, req: HttpRequest) {
        if (req.method != "GET" && req.method != "HEAD") {
            writeText(out, 405, "Method Not Allowed", "method not allowed")
            return
        }
        var rel = req.path.trimStart('/')
        if (rel.isEmpty() || rel == "pair") {
            rel = "pair.html"
        }
        if (rel.contains("..")) {
            writeText(out, 400, "Bad Request", "invalid path")
            return
        }
        val bytes = webAssetReader(rel)
        if (bytes == null) {
            writeText(out, 404, "Not Found", "not found")
            return
        }
        val ct = when {
            rel.endsWith(".html", true) -> "text/html; charset=utf-8"
            rel.endsWith(".js", true) -> "application/javascript; charset=utf-8"
            rel.endsWith(".svg", true) -> "image/svg+xml"
            rel.endsWith(".css", true) -> "text/css; charset=utf-8"
            rel.endsWith(".shortcut", true) -> "application/x-apple-shortcut"
            else -> "application/octet-stream"
        }
        val extra = if (rel.endsWith(".shortcut", true)) {
            mapOf(
                "Content-Disposition" to "attachment; filename=\"${rel.substringAfterLast('/')}\"",
                "Cache-Control" to "no-store"
            )
        } else {
            emptyMap()
        }
        writeResponse(
            out = out,
            status = 200,
            reason = "OK",
            contentType = ct,
            body = if (req.method == "HEAD") ByteArray(0) else bytes,
            extraHeaders = extra,
            contentLengthOverride = bytes.size
        )
    }

    private fun handleWebSocketUpgrade(
        socket: Socket,
        input: BufferedInputStream,
        out: OutputStream,
        req: HttpRequest
    ): Boolean {
        val (roomId, token) = extractRoomAndToken(req)
        val room = authorizeRoom(roomId, token)
        if (room == null) {
            writeText(out, 401, "Unauthorized", "unauthorized")
            return false
        }
        val wsKey = req.headers["sec-websocket-key"]?.trim().orEmpty()
        if (wsKey.isEmpty() || !req.headers["upgrade"].equals("websocket", ignoreCase = true)) {
            writeText(out, 400, "Bad Request", "not websocket upgrade")
            return false
        }

        val sha1 = MessageDigest.getInstance("SHA-1").digest((wsKey + WS_GUID).toByteArray(StandardCharsets.US_ASCII))
        val accept = Base64.getEncoder().encodeToString(sha1)
        val handshake = "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: $accept\r\n\r\n"
        out.write(handshake.toByteArray(StandardCharsets.US_ASCII))
        out.flush()

        socket.soTimeout = 90_000
        val sinceSeq = req.query["since"]?.toLongOrNull() ?: 0L
        val deviceId = req.query["deviceId"]?.trim()?.takeIf { it.isNotEmpty() } ?: UUID.randomUUID().toString()
        val deviceName = req.query["deviceName"]?.trim()?.takeIf { it.isNotEmpty() } ?: "Device"
        val platform = req.query["platform"]?.trim()?.takeIf { it.isNotEmpty() } ?: "web"

        val session = WsSession(room, deviceId, deviceName, platform, socket, out)
        room.clients.add(session)
        try {
            val (seq, itemsArr) = snapshotItems(room, sinceSeq)
            val directEndpointsArr = JSONArray()
            val p = activePort
            if (p > 0) {
                detectLocalLanAddresses().take(6).forEach { addr ->
                    directEndpointsArr.put("http://${addr.ipAddress}:$p")
                }
            }
            val helloObj = JSONObject()
                .put("type", "hello")
                .put("seq", seq)
                .put("peers", effectivePeerCount(room))
                .put("items", itemsArr)
            val hostDevId = deviceIdProvider().trim()
            if (hostDevId.isNotEmpty()) {
                helloObj.put("hostDeviceId", hostDevId)
            }
            if (directEndpointsArr.length() > 0) {
                helloObj.put("directEndpoints", directEndpointsArr)
            }
            session.sendText(helloObj.toString())
            broadcastPresence(room, exclude = session)
            runCatching { onPeersChanged?.invoke() }
            readWebSocketLoop(session, input)
        } finally {
            room.clients.remove(session)
            session.closeQuietly()
            broadcastPresence(room, exclude = null)
            runCatching { onPeersChanged?.invoke() }
        }
        return true
    }

    private fun readWebSocketLoop(session: WsSession, input: BufferedInputStream) {
        val fragBuffer = ByteArrayOutputStream()
        var fragOpcode = 0
        while (running.get()) {
            val b0 = input.read()
            if (b0 == -1) break
            val b1 = input.read()
            if (b1 == -1) break

            val fin = (b0 and 0x80) != 0
            val opcode = b0 and 0x0F
            val masked = (b1 and 0x80) != 0
            var length = (b1 and 0x7F).toLong()
            if (length == 126L) {
                val ext = readExactBytes(input, 2)
                length = (((ext[0].toInt() and 0xFF) shl 8) or (ext[1].toInt() and 0xFF)).toLong()
            } else if (length == 127L) {
                val ext = readExactBytes(input, 8)
                length = 0L
                for (i in 0 until 8) {
                    length = (length shl 8) or (ext[i].toLong() and 0xFFL)
                }
            }
            if (length < 0L || length > MAX_BODY_BYTES) break
            val maskKey = if (masked) readExactBytes(input, 4) else null
            val payload = if (length > 0L) readExactBytes(input, length.toInt()) else ByteArray(0)
            if (maskKey != null) {
                for (i in payload.indices) {
                    payload[i] = (payload[i].toInt() xor maskKey[i and 3].toInt()).toByte()
                }
            }

            when (opcode) {
                0x8 -> {
                    session.sendClose()
                    return
                }
                0x9 -> session.sendPong(payload)
                0xA -> Unit
                0x1, 0x2 -> {
                    if (fin) {
                        if (opcode == 0x1) {
                            handleWsMessage(session, String(payload, StandardCharsets.UTF_8))
                        }
                    } else {
                        fragOpcode = opcode
                        fragBuffer.reset()
                        fragBuffer.write(payload)
                    }
                }
                0x0 -> {
                    if (fragOpcode == 0) break
                    fragBuffer.write(payload)
                    if (fragBuffer.size() > MAX_BODY_BYTES) break
                    if (fin) {
                        if (fragOpcode == 0x1) {
                            handleWsMessage(session, String(fragBuffer.toByteArray(), StandardCharsets.UTF_8))
                        }
                        fragOpcode = 0
                        fragBuffer.reset()
                    }
                }
                else -> break
            }
        }
    }

    private fun handleWsMessage(session: WsSession, raw: String) {
        val msg = runCatching { JSONObject(raw) }.getOrNull() ?: return
        when (msg.optString("type")) {
            "ping" -> {
                session.sendText(
                    JSONObject()
                        .put("type", "pong")
                        .put("ts", msg.optLong("ts", System.currentTimeMillis()))
                        .put("peers", effectivePeerCount(session.room))
                        .toString()
                )
            }

            "sync" -> {
                val since = msg.optLong("since", 0L)
                val (seq, itemsArr) = snapshotItems(session.room, since)
                session.sendText(
                    JSONObject()
                        .put("type", "snapshot")
                        .put("seq", seq)
                        .put("peers", effectivePeerCount(session.room))
                        .put("items", itemsArr)
                        .toString()
                )
            }

            "manifest" -> {
                val (seq, toClient, missingIds) = reconcile(session.room, msg.optJSONArray("manifest"))
                val resp = JSONObject()
                    .put("type", "reconcile")
                    .put("seq", seq)
                    .put("peers", effectivePeerCount(session.room))
                    .put("items", toClient)
                    .put("ts", System.currentTimeMillis())
                if (missingIds.length() > 0) {
                    resp.put("missingIds", missingIds)
                }
                session.sendText(resp.toString())
            }

            "push" -> {
                val itemObj = msg.optJSONObject("item") ?: msg
                val (saved, changed) = appendEnvelope(
                    room = session.room,
                    raw = itemObj,
                    fallbackDeviceId = session.deviceId,
                    fallbackDeviceName = session.deviceName,
                    fallbackPlatform = session.platform
                )
                session.sendText(
                    JSONObject()
                        .put("type", "ack")
                        .put("seq", saved.optLong("seq", 0L))
                        .put("peers", effectivePeerCount(session.room))
                        .toString()
                )
                if (changed) {
                    broadcastEvent(session.room, saved, exclude = session)
                    notifyExternalEnvelope(session.room, saved, session.deviceId)
                }
            }
        }
    }

    private fun appendEnvelope(
        room: RoomState,
        raw: JSONObject,
        fallbackDeviceId: String,
        fallbackDeviceName: String,
        fallbackPlatform: String
    ): Pair<JSONObject, Boolean> {
        val now = System.currentTimeMillis()
        val env = JSONObject()
        val id = raw.optString("id", "").trim().ifEmpty { UUID.randomUUID().toString() }
        val canonId = id.lowercase(Locale.ROOT)
        val op = raw.optString("op", "upsert").trim().ifEmpty { "upsert" }
        var newTs = raw.optLong("createdAt", now).takeIf { it > 0L } ?: now
        val payloadStr = raw.optString("payload", "")
        val blobIdStr = raw.optString("blobId", "")
        synchronized(room) {
            // 粘性删除墓碑 + 抗时钟偏差删除 + 重复内容抑制（ID 大小写无关匹配，根治网格回环广播风暴）
            val existing = room.items.firstOrNull { it.optString("id").lowercase(Locale.ROOT) == canonId }
            if (existing != null) {
                val oldTs = existing.optLong("createdAt", 0L)
                val oldOp = existing.optString("op", "upsert").ifEmpty { "upsert" }
                if (oldOp == "delete") {
                    return existing to false
                }
                if (op == "delete") {
                    if (newTs < oldTs) newTs = oldTs
                } else {
                    if (newTs < oldTs) {
                        return existing to false
                    }
                    if (newTs == oldTs &&
                        existing.optString("payload", "") == payloadStr &&
                        existing.optString("blobId", "") == blobIdStr
                    ) {
                        return existing to false
                    }
                }
            }

            room.seq += 1L
            val nextSeq = room.seq
            env.put("seq", nextSeq)
            env.put("id", id)
            env.put("room", room.roomId)
            env.put("originDeviceId", raw.optString("originDeviceId", "").ifEmpty { fallbackDeviceId })
            env.put("originDeviceName", raw.optString("originDeviceName", "").ifEmpty { fallbackDeviceName })
            env.put("platform", raw.optString("platform", "").ifEmpty { fallbackPlatform })
            env.put("op", op)
            env.put("encrypted", raw.optBoolean("encrypted", true))
            env.put("payload", payloadStr)
            blobIdStr.takeIf { it.isNotEmpty() }?.let { env.put("blobId", it) }
            val blobSize = raw.optLong("blobSize", 0L)
            if (blobSize > 0L) env.put("blobSize", blobSize)
            raw.optString("contentType", "").takeIf { it.isNotEmpty() }?.let { env.put("contentType", it) }
            env.put("createdAt", newTs)

            // 同 ID 去重保留最新信封，避免队列膨胀
            room.items.removeAll { it.optString("id").lowercase(Locale.ROOT) == canonId }
            room.items.add(env)
            while (room.items.size > MAX_ITEMS_PER_ROOM) {
                room.items.removeAt(0)
            }
            return env to true
        }
    }

    private data class ManifestEntry(
        val rawId: String,
        val updatedAt: Long,
        val op: String
    )

    private fun reconcile(
        room: RoomState,
        clientManifest: JSONArray?,
        maxItems: Int = MAX_ITEMS_PER_ROOM
    ): Triple<Long, JSONArray, JSONArray> {
        val cappedMax = maxItems.coerceIn(1, MAX_ITEMS_PER_ROOM)
        val clientByCanonId = LinkedHashMap<String, ManifestEntry>()
        if (clientManifest != null) {
            val count = minOf(clientManifest.length(), 512)
            for (i in 0 until count) {
                val obj = clientManifest.optJSONObject(i) ?: continue
                val rawId = obj.optString("id", "").trim()
                if (rawId.isEmpty() || rawId.length > 128) continue
                val canonId = rawId.lowercase(Locale.ROOT)
                val ts = obj.optLong("updatedAt", 0L)
                val op = obj.optString("op", "upsert").trim().ifEmpty { "upsert" }
                val prev = clientByCanonId[canonId]
                if (prev == null ||
                    (op == "delete" && prev.op != "delete") ||
                    (prev.op != "delete" && ts > prev.updatedAt) ||
                    (op == "delete" && prev.op == "delete" && ts > prev.updatedAt)
                ) {
                    clientByCanonId[canonId] = ManifestEntry(rawId, ts, op)
                }
            }
        }

        synchronized(room) {
            val serverByCanonId = HashMap<String, JSONObject>(room.items.size)
            val toClientList = ArrayList<JSONObject>()
            for (env in room.items) {
                val rawId = env.optString("id", "").trim()
                if (rawId.isEmpty()) continue
                val canonId = rawId.lowercase(Locale.ROOT)
                serverByCanonId[canonId] = env
                val sTs = env.optLong("createdAt", 0L)
                val sOp = env.optString("op", "upsert").ifEmpty { "upsert" }
                val cm = clientByCanonId[canonId]
                val needSend = when {
                    cm == null -> true
                    sOp == "delete" -> cm.op != "delete"
                    cm.op == "delete" -> false
                    else -> sTs > cm.updatedAt
                }
                if (needSend) {
                    toClientList.add(env)
                }
            }
            val trimmedToClient = if (toClientList.size > cappedMax) {
                toClientList.subList(toClientList.size - cappedMax, toClientList.size)
            } else {
                toClientList
            }
            val toClientArr = JSONArray()
            for (env in trimmedToClient) toClientArr.put(env)

            val missingCandidates = ArrayList<ManifestEntry>()
            for ((canonId, cm) in clientByCanonId) {
                val sEnv = serverByCanonId[canonId]
                val needUpload = if (sEnv == null) {
                    cm.op != "delete"
                } else {
                    val sTs = sEnv.optLong("createdAt", 0L)
                    val sOp = sEnv.optString("op", "upsert").ifEmpty { "upsert" }
                    if (sOp == "delete") {
                        false
                    } else {
                        cm.op == "delete" || cm.updatedAt > sTs
                    }
                }
                if (needUpload) {
                    missingCandidates.add(cm)
                }
            }
            missingCandidates.sortWith(
                compareByDescending<ManifestEntry> { it.op == "delete" }
                    .thenByDescending { it.updatedAt }
            )
            val missingArr = JSONArray()
            for (cm in missingCandidates.take(64)) {
                missingArr.put(cm.rawId)
            }
            return Triple(room.seq, toClientArr, missingArr)
        }
    }

    private fun snapshotItems(room: RoomState, sinceSeq: Long): Pair<Long, JSONArray> {
        synchronized(room) {
            val arr = JSONArray()
            for (item in room.items) {
                if (item.optLong("seq", 0L) > sinceSeq) {
                    arr.put(item)
                }
            }
            return room.seq to arr
        }
    }

    private fun broadcastEvent(room: RoomState, saved: JSONObject, exclude: WsSession?) {
        val text = JSONObject()
            .put("type", "event")
            .put("seq", saved.optLong("seq", 0L))
            .put("peers", effectivePeerCount(room))
            .put("item", saved)
            .toString()
        for (client in room.clients) {
            if (client === exclude) continue
            if (!client.sendText(text)) {
                room.clients.remove(client)
            }
        }
    }

    private fun broadcastPresence(room: RoomState, exclude: WsSession?) {
        val text = JSONObject()
            .put("type", "presence")
            .put("peers", effectivePeerCount(room))
            .toString()
        for (client in room.clients) {
            if (client === exclude) continue
            if (!client.sendText(text)) {
                room.clients.remove(client)
            }
        }
    }

    private fun writeJson(out: OutputStream, status: Int, json: JSONObject) {
        val reason = when (status) {
            200 -> "OK"
            400 -> "Bad Request"
            401 -> "Unauthorized"
            404 -> "Not Found"
            else -> "Error"
        }
        writeResponse(
            out,
            status,
            reason,
            "application/json; charset=utf-8",
            json.toString().toByteArray(StandardCharsets.UTF_8)
        )
    }

    private fun writeText(out: OutputStream, status: Int, reason: String, text: String) {
        writeResponse(out, status, reason, "text/plain; charset=utf-8", text.toByteArray(StandardCharsets.UTF_8))
    }

    private fun writeRedirect(out: OutputStream, location: String) {
        val hdr = "HTTP/1.1 302 Found\r\n" +
            "Location: $location\r\n" +
            "Content-Length: 0\r\n" +
            "Connection: close\r\n\r\n"
        out.write(hdr.toByteArray(StandardCharsets.US_ASCII))
        out.flush()
    }

    private fun writeResponse(
        out: OutputStream,
        status: Int,
        reason: String,
        contentType: String,
        body: ByteArray,
        extraHeaders: Map<String, String> = emptyMap(),
        contentLengthOverride: Int? = null
    ) {
        val declaredLength = contentLengthOverride ?: body.size
        val sb = StringBuilder(256)
            .append("HTTP/1.1 ").append(status).append(' ').append(reason).append("\r\n")
            .append("Content-Type: ").append(contentType).append("\r\n")
            .append("Content-Length: ").append(declaredLength).append("\r\n")
            .append("Access-Control-Allow-Origin: *\r\n")
            .append("Access-Control-Allow-Methods: GET, POST, PUT, DELETE, HEAD, OPTIONS\r\n")
            .append("Access-Control-Allow-Headers: Authorization, Content-Type, X-Sync-Room, X-Device-Id, X-Device-Name, X-Platform, X-Access-Key\r\n")
            .append("Connection: close\r\n")
        for ((k, v) in extraHeaders) {
            sb.append(k).append(": ").append(v).append("\r\n")
        }
        sb.append("\r\n")
        out.write(sb.toString().toByteArray(StandardCharsets.US_ASCII))
        if (body.isNotEmpty()) out.write(body)
        out.flush()
    }

    private fun sniffImageMime(data: ByteArray): String {
        if (data.size < 12) return ""
        if (data[0] == 0x89.toByte() && data[1] == 0x50.toByte() && data[2] == 0x4E.toByte() && data[3] == 0x47.toByte()) {
            return "image/png"
        }
        if (data[0] == 0xFF.toByte() && data[1] == 0xD8.toByte() && data[2] == 0xFF.toByte()) {
            return "image/jpeg"
        }
        if (data[0] == 0x47.toByte() && data[1] == 0x49.toByte() && data[2] == 0x46.toByte() && data[3] == 0x38.toByte()) {
            return "image/gif"
        }
        if (data[0] == 0x52.toByte() && data[1] == 0x49.toByte() && data[2] == 0x46.toByte() && data[3] == 0x46.toByte() &&
            data[8] == 0x57.toByte() && data[9] == 0x45.toByte() && data[10] == 0x42.toByte() && data[11] == 0x50.toByte()
        ) {
            return "image/webp"
        }
        return ""
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        val sb = StringBuilder(digest.size * 2)
        for (b in digest) {
            sb.append(String.format("%02x", b.toInt() and 0xFF))
        }
        return sb.toString()
    }
}
