package com.anshot.sync

import android.content.BroadcastReceiver
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import androidx.core.content.ContextCompat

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
        val lanUrl: String,
        val decentralizedLanMode: Boolean = false
    )

    private val lock = Any()
    private var engine: SyncEngine? = null
    @Volatile
    private var lanRelayServer: LocalLanRelayServer? = null
    private var appContext: Context? = null
    private var cachedPrefs: SyncPrefs? = null
    private var clipboardManager: ClipboardManager? = null
    private var connectivityManager: ConnectivityManager? = null
    private var listenersRegistered = false
    private var wakeReceiverRegistered = false

    private val wakeReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val ctx = appContext ?: context?.applicationContext ?: return
            when (intent?.action) {
                Intent.ACTION_SCREEN_OFF -> {
                    synchronized(lock) { engine }?.onScreenStateChanged(interactive = false)
                }
                Intent.ACTION_SCREEN_ON,
                Intent.ACTION_USER_PRESENT -> {
                    synchronized(lock) { engine }?.onScreenStateChanged(interactive = true)
                    onDeviceAwake(ctx, probeClipboard = true)
                }
                PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED -> {
                    val pm = ctx.getSystemService(Context.POWER_SERVICE) as? PowerManager
                    if (pm == null || !pm.isDeviceIdleMode) {
                        onDeviceAwake(ctx, probeClipboard = false)
                    }
                }
            }
        }
    }

    @Volatile
    var activeLocalHostPort: Int = 0
        private set

    @Volatile
    private var failoverLanRelayActive: Boolean = false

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
        BackgroundClipboardCaptureCoordinator.onSystemPrimaryClipChanged(ctx)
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
            if (!wakeReceiverRegistered) {
                val filter = IntentFilter().apply {
                    addAction(Intent.ACTION_SCREEN_OFF)
                    addAction(Intent.ACTION_SCREEN_ON)
                    addAction(Intent.ACTION_USER_PRESENT)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
                    }
                }
                val regOk = runCatching {
                    ContextCompat.registerReceiver(app, wakeReceiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
                    true
                }.getOrDefault(false)
                wakeReceiverRegistered = regOk
            }
        }
        engine!!
    }

    private fun syncLocalHostLifecycleLocked(app: Context, prefs: SyncPrefs) {
        val shouldRunRelay = prefs.isEnabled &&
            prefs.passphrase.isNotBlank() &&
            (prefs.isDecentralizedLanMode() || failoverLanRelayActive)
        if (shouldRunRelay) {
            val keys = AnShotCrypto.deriveKeys(prefs.passphrase)
            val srv = lanRelayServer ?: LocalLanRelayServer.createForAndroid(app).also { lanRelayServer = it }
            activeLocalHostPort = srv.start(prefs.localHostPort, keys.roomID, keys.authToken)
        } else {
            lanRelayServer?.onExternalEnvelope = null
            lanRelayServer?.onPeersChanged = null
            lanRelayServer?.stop()
            lanRelayServer = null
            activeLocalHostPort = 0
        }
    }

    /**
     * 服务器中心模式下按需启停「断网局域网兜底中继」：
     * - 服务器在线时严格保持关闭（0 端口、0 监听线程、省电）；
     * - 服务器不可达且手机处于 Wi-Fi 时自动拉起，服务器恢复后立即释放。
     */
    internal fun setFailoverLanRelayActive(context: Context, active: Boolean): Int {
        val app = context.applicationContext
        val prefs = SyncPrefs(app)
        synchronized(lock) {
            if (prefs.isDecentralizedLanMode()) {
                failoverLanRelayActive = false
                syncLocalHostLifecycleLocked(app, prefs)
                return activeLocalHostPort
            }
            val desired = active && prefs.isEnabled && prefs.passphrase.isNotBlank()
            if (failoverLanRelayActive == desired && (!desired || lanRelayServer?.isRunning == true)) {
                return activeLocalHostPort
            }
            failoverLanRelayActive = desired
            syncLocalHostLifecycleLocked(app, prefs)
            return activeLocalHostPort
        }
    }

    internal fun isFailoverLanRelayActive(): Boolean = failoverLanRelayActive

    internal fun getLocalRelayServer(): LocalLanRelayServer? = lanRelayServer

    fun getLocalHostInfo(context: Context, forceRefresh: Boolean = false): LocalHostRuntimeInfo {
        val prefs = SyncPrefs(context.applicationContext)
        val decentralized = prefs.isDecentralizedLanMode()
        val running = lanRelayServer?.isRunning == true
        val port = activeLocalHostPort.takeIf { it > 0 } ?: prefs.localHostPort
        val lanUrl = if (decentralized || running) {
            LocalLanRelayServer.resolvePrimaryLanUrl(port, forceRefresh = forceRefresh)
        } else {
            ""
        }
        return LocalHostRuntimeInfo(
            enabled = prefs.localHostEnabled,
            running = running,
            port = port,
            lanUrl = lanUrl,
            decentralizedLanMode = decentralized
        )
    }

    fun startIfNeeded(context: Context) {
        val app = context.applicationContext
        val prefs = SyncPrefs(app)
        prefs.normalizeServerCentricIfNeeded()
        if (!prefs.isEnabled || !prefs.isConfigured) return
        synchronized(lock) {
            syncLocalHostLifecycleLocked(app, prefs)
        }
        ensureEngine(app).start(forceRestart = false)
        SyncWatchdog.ensureScheduled(app)
        if (prefs.keepAliveNotification) {
            SyncForegroundService.startNotificationKeeper(app)
        } else {
            SyncForegroundService.stopNotificationKeeper(app)
        }
    }

    fun startOrRestart(context: Context) {
        val app = context.applicationContext
        val prefs = SyncPrefs(app)
        prefs.normalizeServerCentricIfNeeded()
        if (!prefs.isEnabled || !prefs.isConfigured) {
            stop(app)
            return
        }
        synchronized(lock) {
            syncLocalHostLifecycleLocked(app, prefs)
        }
        ensureEngine(app).start(forceRestart = true)
        SyncWatchdog.ensureScheduled(app)
        if (prefs.keepAliveNotification) {
            SyncForegroundService.startNotificationKeeper(app)
        } else {
            SyncForegroundService.stopNotificationKeeper(app)
        }
    }

    fun stop(context: Context) {
        val app = context.applicationContext
        BackgroundClipboardCaptureCoordinator.cancelPending()
        SyncWatchdog.cancel(app)
        // 先在锁外停止 SyncEngine，彻底杜绝 SyncRuntime.lock ↔ SyncEngine @Synchronized AB-BA 死锁
        val engineToStop = synchronized(lock) { engine }
        engineToStop?.stop()
        synchronized(lock) {
            failoverLanRelayActive = false
            lanRelayServer?.onExternalEnvelope = null
            lanRelayServer?.onPeersChanged = null
            lanRelayServer?.stop()
            lanRelayServer = null
            activeLocalHostPort = 0
            if (listenersRegistered) {
                listenersRegistered = false
                runCatching { clipboardManager?.removePrimaryClipChangedListener(primaryClipListener) }
                runCatching { connectivityManager?.unregisterNetworkCallback(networkCallback) }
                runCatching { connectivityManager?.unregisterNetworkCallback(wifiNetworkCallback) }
                if (wakeReceiverRegistered) {
                    wakeReceiverRegistered = false
                    runCatching { app.unregisterReceiver(wakeReceiver) }
                }
            }
        }
        SyncForegroundService.stopNotificationKeeper(app)
    }

    /**
     * 亮屏 / 解锁 / Doze 退出 / 看门狗巡检时触发：
     * 立刻以 4 秒探活检测半开僵尸 WebSocket，断线秒重连并补发离线待发队列。
     */
    fun onDeviceAwake(context: Context, probeClipboard: Boolean = true) {
        val app = context.applicationContext
        val prefs = SyncPrefs(app)
        if (!prefs.isEnabled || !prefs.isConfigured) return
        ensureEngine(app).onDeviceAwake()
        AccessibilitySelfHealer.tryAutoHealIfNeeded(app)
        if (probeClipboard && prefs.autoCaptureOnAppSwitch) {
            // 仅零窗口直读（有 ADB/Shizuku 权限或前台焦点时 0ms 补采；时间戳未变直接短路不弹粘贴提示）
            val payload = ClipboardBridge.readRawClipboardLightweight(
                app,
                skipOwnFileProvider = true,
                allowTimestampShortCircuit = true
            )
            if (payload != null) {
                BackgroundClipboardCaptureCoordinator.dispatchPayloadOffMain(app, payload, isManual = false)
            }
        }
    }

    fun pendingOutboxCount(): Int = PendingOutbox.size()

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
