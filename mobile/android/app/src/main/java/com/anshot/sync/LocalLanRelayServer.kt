package com.anshot.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import io.ktor.http.ContentType
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.OutgoingContent
import io.ktor.server.application.ApplicationCall
import io.ktor.server.application.ApplicationCallPipeline
import io.ktor.server.application.call
import io.ktor.server.application.install
import io.ktor.server.cio.CIO
import io.ktor.server.cio.CIOApplicationEngine
import io.ktor.server.engine.EmbeddedServer
import io.ktor.server.engine.applicationEnvironment
import io.ktor.server.engine.connector
import io.ktor.server.engine.embeddedServer
import io.ktor.server.request.httpMethod
import io.ktor.server.request.path
import io.ktor.server.request.receiveChannel
import io.ktor.server.response.header
import io.ktor.server.response.respond
import io.ktor.server.response.respondBytes
import io.ktor.server.response.respondRedirect
import io.ktor.server.response.respondText
import io.ktor.server.routing.delete
import io.ktor.server.routing.get
import io.ktor.server.routing.head
import io.ktor.server.routing.post
import io.ktor.server.routing.put
import io.ktor.server.routing.route
import io.ktor.server.routing.routing
import io.ktor.server.websocket.DefaultWebSocketServerSession
import io.ktor.server.websocket.WebSockets
import io.ktor.server.websocket.pingPeriod
import io.ktor.server.websocket.timeout
import io.ktor.server.websocket.webSocket
import io.ktor.utils.io.readAvailable
import io.ktor.websocket.CloseReason
import io.ktor.websocket.Frame
import io.ktor.websocket.close
import io.ktor.websocket.readText
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.slf4j.helpers.NOPLogger
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.Inet4Address
import java.net.NetworkInterface
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.Collections
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.time.Duration.Companion.seconds

/**
 * Android 端内置轻量局域网直连同步中继服务（基于协程 `ktor-server-cio` + `WebSockets`，按需启停）。
 *
 * 设计目标：
 * - 不使用 Mac 且没有自部署服务器时，同一 Wi-Fi 或手机个人热点下的另一台 Android / iPhone / Mac
 *   扫描本机二维码即可 1 秒互通文字与图片剪贴板；
 * - 与 Go 版 `sync-server` 及 macOS `ShelfLANRelayServer` 100% 协议兼容（HTTP / RFC 6455 WebSocket / Blob / iOS 快捷指令 / `/pair`）；
 * - 彻底摒弃手写 HTTP/WebSocket Socket 帧解析与阻塞线程池，默认关闭时 0 端口、0 协程、0 内存占用。
 */
internal class LocalLanRelayServer(
    private val blobRootDir: File,
    private val webAssetReader: (String) -> ByteArray?,
    private val nsdContext: Context? = null,
    private val deviceNameProvider: () -> String = { "Android" },
    private val deviceIdProvider: () -> String = { "" }
) {

    companion object {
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
        private val SAFE_NSD_NAME_REGEX = Regex("""[^A-Za-z0-9\-\u4e00-\u9fa5 ]""")
        private val WHITESPACE_REGEX = Regex("""\s+""")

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

    private class HeadOnlyContent(
        override val contentType: ContentType,
        override val contentLength: Long,
        override val headers: Headers
    ) : OutgoingContent.NoContent()

    private class WsSession(
        val room: RoomState,
        val deviceId: String,
        val deviceName: String,
        val platform: String,
        private val ws: DefaultWebSocketServerSession
    ) {
        private val closed = AtomicBoolean(false)
        val outbound = Channel<String>(capacity = 64, onBufferOverflow = BufferOverflow.DROP_OLDEST)

        fun sendText(text: String): Boolean {
            if (closed.get()) return false
            return outbound.trySend(text).isSuccess
        }

        fun sendClose(reason: String = "closing") {
            if (closed.compareAndSet(false, true)) {
                outbound.close()
                ws.launch {
                    runCatching { ws.close(CloseReason(CloseReason.Codes.NORMAL, reason)) }
                }
            }
        }

        fun markClosed() {
            if (closed.compareAndSet(false, true)) {
                outbound.close()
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
    private var server: EmbeddedServer<CIOApplicationEngine, CIOApplicationEngine.Configuration>? = null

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
        val tmp = File(target.parentFile, ".${target.name}.${System.identityHashCode(Thread.currentThread())}.${System.nanoTime()}.tmp")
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
                        runCatching { c.sendClose("room switched") }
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
                    existing?.clients?.forEach { runCatching { it.sendClose("room switched") } }
                    RoomState(primaryRoomId, primaryAuthToken)
                }
            }
        }
        if (running.get() && activePort > 0) {
            return activePort
        }

        val candidates = buildPortCandidates(preferredPort)
        for (candidate in candidates) {
            val started = startKtorOnPort(candidate) ?: continue
            server = started.first
            activePort = started.second
            running.set(true)
            registerNsdServiceIfPossible(activePort)
            return activePort
        }
        return 0
    }

    @Synchronized
    fun stop() {
        running.set(false)
        activePort = 0
        unregisterNsdService()
        rooms.values.forEach { room ->
            room.clients.forEach { it.sendClose("server stopping") }
            room.clients.clear()
        }
        val srv = server
        server = null
        if (srv != null) {
            runCatching { srv.stop(gracePeriodMillis = 150L, timeoutMillis = 600L) }
        }
    }

    private fun buildPortCandidates(preferredPort: Int): List<Int> {
        if (preferredPort == 0) return listOf(0)
        val list = ArrayList<Int>(PORT_CANDIDATES.size + 2)
        if (preferredPort in 1024..65535) list.add(preferredPort)
        for (p in PORT_CANDIDATES) {
            if (p !in list) list.add(p)
        }
        list.add(0)
        return list
    }

    private fun startKtorOnPort(
        port: Int
    ): Pair<EmbeddedServer<CIOApplicationEngine, CIOApplicationEngine.Configuration>, Int>? {
        val srv = embeddedServer(
            factory = CIO,
            environment = applicationEnvironment {
                log = NOPLogger.NOP_LOGGER
            },
            configure = {
                connector {
                    host = "0.0.0.0"
                    this.port = port
                }
                connectionIdleTimeoutSeconds = 90
            }
        ) {
            install(WebSockets) {
                pingPeriod = 45.seconds
                timeout = 30.seconds
                maxFrameSize = MAX_BODY_BYTES.toLong()
                masking = false
            }

            // 统一附加局域网 CORS 响应头、OPTIONS 预检处理与 /ws 升级前鉴权拦截
            intercept(ApplicationCallPipeline.Plugins) {
                call.response.header("Access-Control-Allow-Origin", "*")
                call.response.header("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, HEAD, OPTIONS")
                call.response.header(
                    "Access-Control-Allow-Headers",
                    "Authorization, Content-Type, X-Sync-Room, X-Device-Id, X-Device-Name, X-Platform, X-Access-Key"
                )
                if (call.request.httpMethod == HttpMethod.Options) {
                    call.respond(HttpStatusCode.NoContent)
                    finish()
                    return@intercept
                }
                if (call.request.path() == "/ws") {
                    val (roomId, token) = extractRoomAndToken(call)
                    if (authorizeRoom(roomId, token) == null) {
                        call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
                        finish()
                        return@intercept
                    }
                }
            }

            routing {
                get("/healthz") { handleHealth(call) }

                route("/api/v1/items") {
                    get { handleItemsGet(call) }
                    post { handleItemsPost(call) }
                }
                delete("/api/v1/items/{id...}") { handleItemDelete(call) }

                route("/api/v1/blobs/{id...}") {
                    get { handleBlobGet(call) }
                    put { handleBlobPut(call) }
                    post { handleBlobPut(call) }
                }

                get("/api/v1/shortcuts/profile") { handleShortcutProfile(call) }
                route("/api/v1/shortcuts/latest") {
                    get { handleShortcutLatestGet(call) }
                    put { handleShortcutLatestPut(call) }
                    post { handleShortcutLatestPut(call) }
                }
                post("/api/v1/shortcuts/push") { handleShortcutPush(call) }
                post("/api/v1/shortcuts/sync") { handleShortcutSmartSync(call) }

                get("/m") { call.respondRedirect("/pair", permanent = false) }
                get("/m/") { call.respondRedirect("/pair", permanent = false) }

                webSocket("/ws") { handleWebSocketSession(this) }

                get("/") { handleStaticAsset(call, isHead = false) }
                head("/") { handleStaticAsset(call, isHead = true) }
                get("/{path...}") { handleStaticAsset(call, isHead = false) }
                head("/{path...}") { handleStaticAsset(call, isHead = true) }
            }
        }

        return try {
            srv.start(wait = false)
            val resolved = runBlocking { srv.engine.resolvedConnectors().firstOrNull()?.port } ?: port
            if (resolved <= 0) {
                runCatching { srv.stop(50L, 200L) }
                null
            } else {
                srv to resolved
            }
        } catch (_: Throwable) {
            runCatching { srv.stop(50L, 200L) }
            null
        }
    }

    private fun registerNsdServiceIfPossible(port: Int) {
        val ctx = nsdContext ?: return
        if (port !in 1..65535) return
        unregisterNsdService()
        runCatching {
            val mgr = ctx.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return@runCatching
            val safeName = deviceNameProvider().replace(SAFE_NSD_NAME_REGEX, "").trim().take(24)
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

    private suspend fun readBoundedBody(call: ApplicationCall): ByteArray? {
        val declared = call.request.headers[HttpHeaders.ContentLength]?.toLongOrNull()
        if (declared != null && declared > MAX_BODY_BYTES) return null
        val channel = call.receiveChannel()
        val out = ByteArrayOutputStream()
        val buf = ByteArray(16 * 1024)
        while (true) {
            val n = channel.readAvailable(buf, 0, buf.size)
            if (n <= 0) break
            if (out.size() + n > MAX_BODY_BYTES) return null
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    }

    private fun extractRoomAndToken(call: ApplicationCall): Pair<String, String> {
        val room = call.request.headers["X-Sync-Room"]?.trim().takeUnless { it.isNullOrEmpty() }
            ?: call.request.queryParameters["room"]?.trim().orEmpty()
        var token = ""
        val auth = call.request.headers[HttpHeaders.Authorization]?.trim().orEmpty()
        if (auth.startsWith("Bearer ", ignoreCase = true)) {
            token = auth.substring(7).trim()
        }
        if (token.isEmpty()) {
            token = call.request.queryParameters["token"]?.trim().orEmpty()
        }
        return room to token
    }

    private fun authorizeRoom(roomId: String, authToken: String): RoomState? {
        if (roomId.length < 8 || roomId.length > 128 || authToken.length < 16) return null
        if (primaryRoomId.isNotEmpty() && primaryAuthToken.isNotEmpty()) {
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

    private suspend fun respondJson(call: ApplicationCall, status: HttpStatusCode, json: JSONObject) {
        call.respondText(
            text = json.toString(),
            contentType = ContentType.Application.Json,
            status = status
        )
    }

    private suspend fun handleHealth(call: ApplicationCall) {
        val qRoom = call.request.queryParameters["room"]?.trim().orEmpty()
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
        val nonce = call.request.queryParameters["nonce"]?.trim().orEmpty()
        if (qRoom.isNotEmpty() && tokenForProof.isNotEmpty() && isValidDiscoveryNonce(nonce)) {
            json.put("roomProof", AnShotCrypto.computeDiscoveryProof(qRoom, tokenForProof, nonce))
            val devId = deviceIdProvider().trim()
            if (devId.isNotEmpty()) {
                json.put("deviceId", devId)
            }
        }
        respondJson(call, HttpStatusCode.OK, json)
    }

    private suspend fun handleItemsGet(call: ApplicationCall) {
        val (roomId, token) = extractRoomAndToken(call)
        val room = authorizeRoom(roomId, token) ?: run {
            call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
            return
        }
        val since = call.request.queryParameters["since"]?.toLongOrNull() ?: 0L
        val (seq, arr) = snapshotItems(room, since)
        respondJson(
            call,
            HttpStatusCode.OK,
            JSONObject()
                .put("room", room.roomId)
                .put("seq", seq)
                .put("peers", effectivePeerCount(room))
                .put("items", arr)
        )
    }

    private suspend fun handleItemsPost(call: ApplicationCall) {
        val (roomId, token) = extractRoomAndToken(call)
        val room = authorizeRoom(roomId, token) ?: run {
            call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
            return
        }
        val body = readBoundedBody(call) ?: run {
            call.respondText("payload too large", ContentType.Text.Plain, HttpStatusCode.PayloadTooLarge)
            return
        }
        val env = runCatching { JSONObject(String(body, StandardCharsets.UTF_8)) }.getOrNull() ?: run {
            call.respondText("invalid json", ContentType.Text.Plain, HttpStatusCode.BadRequest)
            return
        }
        val senderDevId = call.request.headers["X-Device-Id"].orEmpty()
        val (saved, changed) = appendEnvelope(
            room = room,
            raw = env,
            fallbackDeviceId = senderDevId,
            fallbackDeviceName = call.request.headers["X-Device-Name"].orEmpty(),
            fallbackPlatform = call.request.headers["X-Platform"].orEmpty()
        )
        if (changed) {
            broadcastEvent(room, saved, exclude = null)
            notifyExternalEnvelope(room, saved, senderDevId)
        }
        respondJson(call, HttpStatusCode.OK, saved)
    }

    private suspend fun handleItemDelete(call: ApplicationCall) {
        val (roomId, token) = extractRoomAndToken(call)
        val room = authorizeRoom(roomId, token) ?: run {
            call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
            return
        }
        val itemId = call.parameters.getAll("id")?.joinToString("/")?.trim().orEmpty()
        if (itemId.isEmpty()) {
            call.respondText("missing id", ContentType.Text.Plain, HttpStatusCode.BadRequest)
            return
        }
        val raw = JSONObject()
            .put("id", itemId)
            .put("op", "delete")
            .put("encrypted", false)
            .put("payload", "")
        val senderDevId = call.request.headers["X-Device-Id"].orEmpty()
        val (saved, changed) = appendEnvelope(
            room = room,
            raw = raw,
            fallbackDeviceId = senderDevId,
            fallbackDeviceName = call.request.headers["X-Device-Name"].orEmpty(),
            fallbackPlatform = call.request.headers["X-Platform"].orEmpty()
        )
        if (changed) {
            broadcastEvent(room, saved, exclude = null)
            notifyExternalEnvelope(room, saved, senderDevId)
        }
        respondJson(call, HttpStatusCode.OK, saved)
    }

    private suspend fun handleBlobPut(call: ApplicationCall) {
        val (roomId, token) = extractRoomAndToken(call)
        val room = authorizeRoom(roomId, token) ?: run {
            call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
            return
        }
        val blobId = call.parameters.getAll("id")?.joinToString("/")?.trim().orEmpty()
        if (blobId.isEmpty() || blobId.contains('/') || blobId.contains("..")) {
            call.respondText("invalid blobId", ContentType.Text.Plain, HttpStatusCode.BadRequest)
            return
        }
        val body = readBoundedBody(call) ?: run {
            call.respondText("payload too large", ContentType.Text.Plain, HttpStatusCode.PayloadTooLarge)
            return
        }
        if (body.isEmpty()) {
            call.respondText("empty body", ContentType.Text.Plain, HttpStatusCode.BadRequest)
            return
        }
        val roomDir = File(blobRootDir, room.roomId).apply { mkdirs() }
        writeFileAtomically(File(roomDir, "$blobId.bin"), body)
        pruneRoomBlobs(roomDir)
        respondJson(call, HttpStatusCode.OK, JSONObject().put("blobId", blobId).put("size", body.size))
    }

    private suspend fun handleBlobGet(call: ApplicationCall) {
        val (roomId, token) = extractRoomAndToken(call)
        val room = authorizeRoom(roomId, token) ?: run {
            call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
            return
        }
        val blobId = call.parameters.getAll("id")?.joinToString("/")?.trim().orEmpty()
        if (blobId.isEmpty() || blobId.contains('/') || blobId.contains("..")) {
            call.respondText("invalid blobId", ContentType.Text.Plain, HttpStatusCode.BadRequest)
            return
        }
        val file = File(File(blobRootDir, room.roomId), "$blobId.bin")
        if (!file.isFile) {
            call.respondText("not found", ContentType.Text.Plain, HttpStatusCode.NotFound)
            return
        }
        call.response.header(HttpHeaders.CacheControl, "private, max-age=86400")
        call.respondBytes(file.readBytes(), ContentType.Application.OctetStream, HttpStatusCode.OK)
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

    private suspend fun handleShortcutProfile(call: ApplicationCall) {
        respondJson(
            call,
            HttpStatusCode.OK,
            JSONObject()
                .put("mode", "androidLan")
                .put("dynamicShortcuts", false)
                .put("androidApkUrl", DEFAULT_APK_URL)
                .put("androidReleasesUrl", DEFAULT_RELEASES_URL)
        )
    }

    private suspend fun handleShortcutLatestPut(call: ApplicationCall) {
        val (roomId, token) = extractRoomAndToken(call)
        val room = authorizeRoom(roomId, token) ?: run {
            call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
            return
        }
        val body = readBoundedBody(call) ?: run {
            call.respondText("payload too large", ContentType.Text.Plain, HttpStatusCode.PayloadTooLarge)
            return
        }
        if (body.isEmpty()) {
            call.respondText("empty body", ContentType.Text.Plain, HttpStatusCode.BadRequest)
            return
        }
        val ct = call.request.headers[HttpHeaders.ContentType]?.trim()?.takeIf { it.isNotEmpty() }
            ?: sniffImageMime(body).ifEmpty { "text/plain; charset=utf-8" }
        setShortcutLatest(room, ct, body)
        call.respond(HttpStatusCode.NoContent)
    }

    private suspend fun handleShortcutLatestGet(call: ApplicationCall) {
        val (roomId, token) = extractRoomAndToken(call)
        val room = authorizeRoom(roomId, token) ?: run {
            call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
            return
        }
        val snap = resolveLatestShortcut(room) ?: run {
            call.respond(HttpStatusCode.NoContent)
            return
        }
        call.response.header(HttpHeaders.CacheControl, "no-store")
        call.respondBytes(
            bytes = snap.data,
            contentType = runCatching { ContentType.parse(snap.contentType) }.getOrDefault(ContentType.Application.OctetStream),
            status = HttpStatusCode.OK
        )
    }

    private suspend fun handleShortcutPush(call: ApplicationCall) {
        val (roomId, token) = extractRoomAndToken(call)
        val room = authorizeRoom(roomId, token) ?: run {
            call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
            return
        }
        val body = readBoundedBody(call) ?: run {
            call.respondText("payload too large", ContentType.Text.Plain, HttpStatusCode.PayloadTooLarge)
            return
        }
        val parsed = parseShortcutInbound(call, body) ?: run {
            call.respondText("empty payload", ContentType.Text.Plain, HttpStatusCode.BadRequest)
            return
        }
        val now = System.currentTimeMillis()
        val prevEnv = room.shortcutLastPushedEnv
        if (prevEnv != null && (now - room.shortcutLastPushedAtMs) <= 30_000L && room.shortcutLastPushedFp == parsed.fingerprint) {
            room.shortcutLastSyncedFp = parsed.fingerprint
            respondJson(call, HttpStatusCode.OK, prevEnv)
            return
        }
        val saved = persistShortcutInbound(room, parsed)
        room.shortcutLastSyncedFp = parsed.fingerprint
        respondJson(call, HttpStatusCode.OK, saved)
    }

    private suspend fun handleShortcutSmartSync(call: ApplicationCall) {
        val (roomId, token) = extractRoomAndToken(call)
        val room = authorizeRoom(roomId, token) ?: run {
            call.respondText("unauthorized", ContentType.Text.Plain, HttpStatusCode.Unauthorized)
            return
        }
        val body = readBoundedBody(call) ?: run {
            call.respondText("payload too large", ContentType.Text.Plain, HttpStatusCode.PayloadTooLarge)
            return
        }
        val clientItem = parseShortcutInbound(call, body)
        val serverLatest = resolveLatestShortcut(room)
        val lastSynced = room.shortcutLastSyncedFp

        val protocolV2 = call.request.queryParameters["v"]?.trim() == "2"

        suspend fun sendSentinel(action: String) {
            val sentinel = if (protocolV2) {
                if (action == "pushed") "__ANSHOT_PUSHED__" else "__ANSHOT_NOOP__"
            } else {
                SHORTCUT_SYNCED_SENTINEL
            }
            call.response.header(HttpHeaders.CacheControl, "no-store")
            call.response.header("X-AnShot-Action", action)
            call.respondText(sentinel, ContentType.Text.Plain, HttpStatusCode.OK)
        }

        suspend fun sendPulled(snap: ShortcutSnapshot) {
            room.shortcutLastSyncedFp = snap.fingerprint
            call.response.header(HttpHeaders.CacheControl, "no-store")
            call.response.header("X-AnShot-Action", "pulled")
            call.respondBytes(
                bytes = snap.data,
                contentType = runCatching { ContentType.parse(snap.contentType) }.getOrDefault(ContentType.Application.OctetStream),
                status = HttpStatusCode.OK
            )
        }

        suspend fun pushClient(item: ParsedShortcutInbound) {
            persistShortcutInbound(room, item)
            room.shortcutLastSyncedFp = item.fingerprint
            sendSentinel("pushed")
        }

        val forcePush = call.request.queryParameters["force"].equals("push", ignoreCase = true)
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
        if (lastSynced.isEmpty() && serverLatest.updatedAtMs > 0 && (now - serverLatest.updatedAtMs) <= 600_000L) {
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

    private fun parseShortcutInbound(call: ApplicationCall, body: ByteArray): ParsedShortcutInbound? {
        if (body.isEmpty()) return null
        var deviceName = call.request.headers["X-Device-Name"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: call.request.queryParameters["device"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: "iPhone"
        var platform = call.request.headers["X-Platform"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: call.request.queryParameters["platform"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: "ios"
        val rawCt = call.request.headers[HttpHeaders.ContentType]?.lowercase(Locale.ROOT)?.trim().orEmpty()
        val imgMime = if (rawCt.startsWith("image/")) {
            rawCt.substringBefore(';')
        } else {
            sniffImageMime(body)
        }
        if (imgMime.isNotEmpty()) {
            return ParsedShortcutInbound(
                contentType = imgMime,
                data = body,
                text = "",
                isImage = true,
                deviceName = deviceName,
                platform = platform,
                fingerprint = "img:${sha256Hex(body)}"
            )
        }
        var text = String(body, StandardCharsets.UTF_8).trim()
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
            writeFileAtomically(File(roomDir, "$blobId.bin"), item.data)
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
            .put("title", item.text.replace(WHITESPACE_REGEX, " ").take(80))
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

    private suspend fun handleStaticAsset(call: ApplicationCall, isHead: Boolean) {
        val segments = call.parameters.getAll("path").orEmpty()
        var rel = segments.joinToString("/").trimStart('/')
        if (rel.isEmpty() || rel == "pair") {
            rel = "pair.html"
        }
        if (rel.contains("..")) {
            call.respondText("invalid path", ContentType.Text.Plain, HttpStatusCode.BadRequest)
            return
        }
        val bytes = webAssetReader(rel) ?: run {
            call.respondText("not found", ContentType.Text.Plain, HttpStatusCode.NotFound)
            return
        }
        val contentType = when {
            rel.endsWith(".html", true) -> ContentType.Text.Html
            rel.endsWith(".js", true) -> ContentType.Application.JavaScript
            rel.endsWith(".svg", true) -> ContentType.Image.SVG
            rel.endsWith(".css", true) -> ContentType.Text.CSS
            rel.endsWith(".shortcut", true) -> ContentType("application", "x-apple-shortcut")
            else -> ContentType.Application.OctetStream
        }
        val isShortcut = rel.endsWith(".shortcut", true)
        if (isShortcut) {
            call.response.header(
                HttpHeaders.ContentDisposition,
                "attachment; filename=\"${rel.substringAfterLast('/')}\""
            )
            call.response.header(HttpHeaders.CacheControl, "no-store")
        }
        if (isHead) {
            val extraHeaders = Headers.build {
                if (isShortcut) {
                    append(HttpHeaders.ContentDisposition, "attachment; filename=\"${rel.substringAfterLast('/')}\"")
                    append(HttpHeaders.CacheControl, "no-store")
                }
            }
            call.respond(HeadOnlyContent(contentType, bytes.size.toLong(), extraHeaders))
        } else {
            call.respondBytes(bytes, contentType, HttpStatusCode.OK)
        }
    }

    private suspend fun handleWebSocketSession(ws: DefaultWebSocketServerSession) {
        val (roomId, token) = extractRoomAndToken(ws.call)
        val room = authorizeRoom(roomId, token) ?: run {
            ws.close(CloseReason(CloseReason.Codes.VIOLATED_POLICY, "unauthorized"))
            return
        }
        val sinceSeq = ws.call.request.queryParameters["since"]?.toLongOrNull() ?: 0L
        val deviceId = ws.call.request.queryParameters["deviceId"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: UUID.randomUUID().toString()
        val deviceName = ws.call.request.queryParameters["deviceName"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: "Device"
        val platform = ws.call.request.queryParameters["platform"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: "web"

        val session = WsSession(room, deviceId, deviceName, platform, ws)
        room.clients.add(session)

        val senderJob = ws.launch {
            try {
                for (text in session.outbound) {
                    ws.outgoing.send(Frame.Text(text))
                }
            } catch (_: Throwable) {
                session.markClosed()
            }
        }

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

            for (frame in ws.incoming) {
                if (frame is Frame.Text) {
                    handleWsMessage(session, frame.readText())
                }
            }
        } catch (_: Throwable) {
            // 客户端正常或异常断开
        } finally {
            room.clients.remove(session)
            session.markClosed()
            senderJob.cancel()
            broadcastPresence(room, exclude = null)
            runCatching { onPeersChanged?.invoke() }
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
