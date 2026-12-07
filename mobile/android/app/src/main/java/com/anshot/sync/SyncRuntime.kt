package com.anshot.sync

import android.content.ClipboardManager
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri

/**
 * 零通知、零状态栏常驻图标的进程内同步运行时。
 *
 * - 默认全程静默运行单一 WebSocket 长连接与网络重连监听，绝不在手机状态栏常驻任何图标；
 * - 若用户开启了轻量无障碍「后台自动接管复制」，Android 系统会自动保活本进程，实现零状态栏图标的后台实时互通；
 * - 仅当用户在设置中手动开启「通知栏保活（可选）」时，才额外挂载 SyncForegroundService 通知。
 */
object SyncRuntime {

    data class LocalHostRuntimeInfo(
        val enabled: Boolean,
        val running: Boolean,
        val port: Int,
        val lanUrl: String
    )

    private val lock = Any()
    private var engine: SyncEngine? = null
    private var lanRelayServer: LocalLanRelayServer? = null
    private var appContext: Context? = null
    private var cachedPrefs: SyncPrefs? = null
    private var clipboardManager: ClipboardManager? = null
    private var connectivityManager: ConnectivityManager? = null
    private var listenersRegistered = false

    @Volatile
    var activeLocalHostPort: Int = 0
        private set

    private fun prefsFor(context: Context): SyncPrefs {
        cachedPrefs?.let { return it }
        return synchronized(lock) {
            cachedPrefs ?: SyncPrefs(context.applicationContext).also { cachedPrefs = it }
        }
    }

    private val primaryClipListener = ClipboardManager.OnPrimaryClipChangedListener {
        val ctx = appContext ?: return@OnPrimaryClipChangedListener
        val prefs = prefsFor(ctx)
        if (!prefs.isEnabled || !prefs.isConfigured) return@OnPrimaryClipChangedListener
        when (val payload = ClipboardBridge.readLocalClipboardForPush(ctx, forceIgnoreDedup = false)) {
            is ClipboardBridge.LocalClipboardPayload.Text -> ensureEngine(ctx).pushLocalText(payload.value)
            is ClipboardBridge.LocalClipboardPayload.ImageUri ->
                ensureEngine(ctx).pushLocalImageUri(payload.uri, rawClipboardDigest = payload.digest)
            null -> Unit
        }
    }

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            synchronized(lock) { engine }?.onNetworkChanged()
        }

        override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
            val ctx = appContext
            val hasWifi = if (ctx != null) {
                LanDiscoveryHelper.isWifiTransportActive(ctx)
            } else {
                networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                    networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
            }
            synchronized(lock) { engine }?.onNetworkCapabilitiesChanged(hasWifi)
        }

        override fun onLost(network: Network) {
            synchronized(lock) { engine }?.onNetworkChanged()
        }
    }

    /**
     * 专职监听 Wi-Fi / 有线局域网传输层上下线：
     * 解决开启 Clash/V2Ray/Tailscale VPN 或刚连上未验证 Wi-Fi 时，默认网络回调被 VPN/蜂窝遮蔽、
     * 收不到手机重连 Wi-Fi 唤醒事件的问题（参考 T3 Code 细粒度网络传输层监听）。
     */
    private val wifiNetworkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            synchronized(lock) { engine }?.onNetworkCapabilitiesChanged(hasWifi = true, wifiJustConnected = true)
        }

        override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
            val hasWifi = networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
            synchronized(lock) { engine }?.onNetworkCapabilitiesChanged(hasWifi = hasWifi, wifiJustConnected = false)
        }

        override fun onLost(network: Network) {
            val ctx = appContext
            val stillHasWifi = ctx != null && LanDiscoveryHelper.isWifiTransportActive(ctx)
            synchronized(lock) { engine }?.onNetworkCapabilitiesChanged(hasWifi = stillHasWifi, wifiJustConnected = false)
        }
    }

    private fun ensureEngine(context: Context): SyncEngine = synchronized(lock) {
        val app = context.applicationContext
        appContext = app
        if (engine == null) {
            engine = SyncEngine(app)
        }
        if (!listenersRegistered) {
            listenersRegistered = true
            clipboardManager = app.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            runCatching { clipboardManager?.addPrimaryClipChangedListener(primaryClipListener) }
            connectivityManager = app.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            runCatching { connectivityManager?.registerDefaultNetworkCallback(networkCallback) }
            runCatching {
                val wifiReq = NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .build()
                connectivityManager?.registerNetworkCallback(wifiReq, wifiNetworkCallback)
            }
        }
        engine!!
    }

    private fun syncLocalHostLifecycleLocked(app: Context, prefs: SyncPrefs) {
        if (prefs.isEnabled && prefs.localHostEnabled && prefs.passphrase.isNotBlank()) {
            val keys = AnShotCrypto.deriveKeys(prefs.passphrase)
            val srv = lanRelayServer ?: LocalLanRelayServer.createForAndroid(app).also { lanRelayServer = it }
            activeLocalHostPort = srv.start(prefs.localHostPort, keys.roomID, keys.authToken)
        } else {
            lanRelayServer?.stop()
            lanRelayServer = null
            activeLocalHostPort = 0
        }
    }

    fun getLocalHostInfo(context: Context): LocalHostRuntimeInfo {
        val prefs = SyncPrefs(context.applicationContext)
        val running = synchronized(lock) { lanRelayServer?.isRunning == true }
        val port = activeLocalHostPort.takeIf { it > 0 } ?: prefs.localHostPort
        val lanUrl = if (prefs.localHostEnabled) LocalLanRelayServer.resolvePrimaryLanUrl(port) else ""
        return LocalHostRuntimeInfo(
            enabled = prefs.localHostEnabled,
            running = running,
            port = port,
            lanUrl = lanUrl
        )
    }

    fun startIfNeeded(context: Context) {
        val app = context.applicationContext
        val prefs = SyncPrefs(app)
        if (!prefs.isEnabled || !prefs.isConfigured) return
        synchronized(lock) {
            syncLocalHostLifecycleLocked(app, prefs)
        }
        ensureEngine(app).start()
        if (prefs.keepAliveNotification) {
            SyncForegroundService.startNotificationKeeper(app)
        } else {
            SyncForegroundService.stopNotificationKeeper(app)
        }
    }

    fun startOrRestart(context: Context) {
        val app = context.applicationContext
        val prefs = SyncPrefs(app)
        if (!prefs.isEnabled || !prefs.isConfigured) {
            stop(app)
            return
        }
        synchronized(lock) {
            syncLocalHostLifecycleLocked(app, prefs)
        }
        ensureEngine(app).start()
        if (prefs.keepAliveNotification) {
            SyncForegroundService.startNotificationKeeper(app)
        } else {
            SyncForegroundService.stopNotificationKeeper(app)
        }
    }

    fun stop(context: Context) {
        val app = context.applicationContext
        synchronized(lock) {
            engine?.stop()
            lanRelayServer?.stop()
            lanRelayServer = null
            activeLocalHostPort = 0
            if (listenersRegistered) {
                listenersRegistered = false
                runCatching { clipboardManager?.removePrimaryClipChangedListener(primaryClipListener) }
                runCatching { connectivityManager?.unregisterNetworkCallback(networkCallback) }
                runCatching { connectivityManager?.unregisterNetworkCallback(wifiNetworkCallback) }
            }
        }
        SyncForegroundService.stopNotificationKeeper(app)
    }

    fun syncNow(context: Context) {
        val app = context.applicationContext
        val prefs = SyncPrefs(app)
        if (!prefs.isEnabled || !prefs.isConfigured) return
        ensureEngine(app).triggerSyncNow()
    }

    fun pushText(
        context: Context,
        text: String,
        isManual: Boolean = false,
        onResult: ((SyncEngine.PushStatus) -> Unit)? = null
    ): SyncDeduplicator.OutgoingDecision {
        if (text.isBlank()) {
            onResult?.invoke(SyncEngine.PushStatus.DUPLICATE)
            return SyncDeduplicator.OutgoingDecision.SKIP_DUPLICATE
        }
        return ensureEngine(context.applicationContext).pushLocalText(text, isManual = isManual, onResult = onResult)
    }

    fun pushImage(
        context: Context,
        uri: Uri,
        isManual: Boolean = false,
        rawClipboardDigest: String = "",
        onResult: ((SyncEngine.PushStatus) -> Unit)? = null
    ) {
        ensureEngine(context.applicationContext).pushLocalImageUri(
            uri = uri,
            isManual = isManual,
            rawClipboardDigest = rawClipboardDigest,
            onResult = onResult
        )
    }

    fun deleteItem(context: Context, itemId: String) {
        if (itemId.isBlank()) return
        ensureEngine(context.applicationContext).deleteItem(itemId)
    }

    fun deleteItems(context: Context, itemIds: List<String>) {
        if (itemIds.isEmpty()) return
        ensureEngine(context.applicationContext).deleteItems(itemIds)
    }

    fun togglePinFavorite(context: Context, item: SyncedItem): SyncedItem {
        return ensureEngine(context.applicationContext).togglePinFavorite(item)
    }

    /**
     * 应用进入后台或收到系统低内存回调时调用，主动释放可回收缓冲与空闲连接。
     */
    fun trimBackgroundMemory() {
        synchronized(lock) { engine }?.trimMemory()
    }
}
