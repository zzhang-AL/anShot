package com.anshot.sync

import android.content.ClipboardManager
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri

/**
 * 零通知、零状态栏常驻图标的进程内同步运行时。
 *
 * - 默认全程静默运行单一 WebSocket 长连接与网络重连监听，绝不在手机状态栏常驻任何图标；
 * - 若用户开启了轻量无障碍「后台自动接管复制」，Android 系统会自动保活本进程，实现零状态栏图标的后台实时互通；
 * - 仅当用户在设置中手动开启「通知栏保活（可选）」时，才额外挂载 SyncForegroundService 通知。
 */
object SyncRuntime {

    private val lock = Any()
    private var engine: SyncEngine? = null
    private var appContext: Context? = null
    private var cachedPrefs: SyncPrefs? = null
    private var clipboardManager: ClipboardManager? = null
    private var connectivityManager: ConnectivityManager? = null
    private var listenersRegistered = false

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
            val hasWifi = networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
            synchronized(lock) { engine }?.onNetworkCapabilitiesChanged(hasWifi)
        }

        override fun onLost(network: Network) {
            synchronized(lock) { engine }?.onNetworkChanged()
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
        }
        engine!!
    }

    fun startIfNeeded(context: Context) {
        val app = context.applicationContext
        val prefs = SyncPrefs(app)
        if (!prefs.isEnabled || !prefs.isConfigured) return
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
            if (listenersRegistered) {
                listenersRegistered = false
                runCatching { clipboardManager?.removePrimaryClipChangedListener(primaryClipListener) }
                runCatching { connectivityManager?.unregisterNetworkCallback(networkCallback) }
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
