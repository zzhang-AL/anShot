package com.anshot.sync

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * 运行于独立无界面后台进程（:sync）的单一数据源跨进程桥接器：
 *
 * - 将所有同步配置（SyncPrefs）、历史记录（SyncRepository）、去重指纹（SyncDeduplicator）与 WebSocket 引擎（SyncRuntime）
 *   100% 收口在 :sync 纯后台进程内，彻底避免多进程 SharedPreferences/去重脑裂；
 * - 主 UI 进程（MainActivity）、瞬时抓剪贴板进程（ClipboardCaptureActivity）与扫码进程（:scanner）退出后零后台常驻负担，
 *   让手机 24 小时常驻的只有 0 View / 0 GL / 0 Material 的极轻 :sync 进程。
 */
class SyncBridgeProvider : ContentProvider() {

    companion object {
        const val AUTHORITY = "com.anshot.sync.syncbridge"
        val STATE_URI: Uri = Uri.parse("content://$AUTHORITY/state")

        const val METHOD_GET_SNAPSHOT = "get_snapshot"
        const val METHOD_UPDATE_PREFS = "update_prefs"
        const val METHOD_APPLY_PAIRING = "apply_pairing"
        const val METHOD_CLEAR_PAIRING = "clear_pairing"
        const val METHOD_START_IF_NEEDED = "start_if_needed"
        const val METHOD_SYNC_NOW = "sync_now"
        const val METHOD_TRIM_MEMORY = "trim_memory"
        const val METHOD_PUSH_TEXT = "push_text"
        const val METHOD_PUSH_IMAGE = "push_image"
        const val METHOD_DELETE_ITEM = "delete_item"
        const val METHOD_DELETE_ITEMS = "delete_items"
        const val METHOD_CLEAR_HISTORY = "clear_history"
        const val METHOD_TOGGLE_PIN = "toggle_pin"
        const val METHOD_MARK_CLIP_DIGEST = "mark_clip_digest"
        const val METHOD_SET_LOCAL_HOST = "set_local_host"
        const val METHOD_REGENERATE_PASSPHRASE = "regenerate_passphrase"

        fun notifyStateChanged(context: Context) {
            runCatching {
                context.applicationContext.contentResolver.notifyChange(STATE_URI, null)
            }
        }
    }

    private val repoBridgeListener: () -> Unit = {
        context?.let { notifyStateChanged(it) }
    }

    override fun onCreate(): Boolean {
        val appCtx = context?.applicationContext
        if (appCtx != null) {
            // 进程冷启动第一时间从本机私有 filesDir 恢复持久化同步历史，避免覆盖更新/重启后记录丢失
            SyncRepository.attachStorage(File(appCtx.filesDir, "sync_history.json"))
        }
        SyncRepository.addListener(repoBridgeListener)
        // :sync 进程冷启动时自动检查持久化配对配置并静默恢复 WebSocket 长连接
        if (appCtx != null) {
            Handler(Looper.getMainLooper()).post {
                val prefs = SyncPrefs(appCtx)
                if (prefs.isEnabled && prefs.isConfigured) {
                    SyncRuntime.startIfNeeded(appCtx)
                }
            }
        }
        return true
    }

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        val ctx = context?.applicationContext ?: return Bundle.EMPTY
        val prefs = SyncPrefs(ctx)
        val out = Bundle()

        when (method) {
            METHOD_GET_SNAPSHOT -> {
                prefs.normalizeServerCentricIfNeeded()
                val st = SyncRepository.status
                out.putBoolean("connected", st.connected)
                out.putString("status_label", st.label)
                out.putInt("peers", st.peers)
                out.putLong("rtt_ms", st.rttMs ?: -1L)
                out.putString("status_state", st.state.name)
                out.putString("status_error_code", st.errorCode.name)
                out.putLong("status_retry_in_sec", st.retryInSec)
                out.putString("status_channel", st.channel.name)

                out.putBoolean("is_enabled", prefs.isEnabled)
                out.putBoolean("is_configured", prefs.isConfigured)
                out.putString("server_url", prefs.serverUrl)
                out.putString("fallback_server_url", prefs.fallbackServerUrl)
                out.putString("passphrase", prefs.passphrase)
                out.putString("access_key", prefs.accessKey)
                out.putString("fallback_access_key", prefs.fallbackAccessKey)
                out.putString("device_name", prefs.deviceName)
                val forceRefreshIp = extras?.getBoolean("force_refresh_ip", false) == true
                val hostInfo = SyncRuntime.getLocalHostInfo(ctx, forceRefresh = forceRefreshIp)
                out.putBoolean("auto_write_clipboard", prefs.autoWriteClipboard)
                out.putBoolean("keep_alive_notification", prefs.keepAliveNotification)
                out.putBoolean("hide_from_recents", prefs.hideFromRecents)
                out.putBoolean("local_host_enabled", hostInfo.enabled)
                out.putBoolean("local_host_running", hostInfo.running)
                out.putInt("local_host_port", hostInfo.port)
                out.putString("local_host_lan_url", hostInfo.lanUrl)
                out.putBoolean("decentralized_lan_mode", hostInfo.decentralizedLanMode)
                out.putBoolean("allow_shortcut_latest_sync", prefs.allowShortcutLatestSync)
                out.putBoolean("sync_images", prefs.syncImages)

                val currentItemsVersion = SyncRepository.itemsVersion
                out.putLong("items_version", currentItemsVersion)
                val knownItemsVersion = extras?.getLong("known_items_version", -1L) ?: -1L
                if (knownItemsVersion >= 0L && knownItemsVersion == currentItemsVersion) {
                    // 列表数据版本未变（如心跳 RTT/状态跳变）：跳过全量 50 条 JSON 序列化与大块 Binder 拷贝
                    out.putBoolean("items_unchanged", true)
                } else {
                    out.putBoolean("items_unchanged", false)
                    val arr = JSONArray()
                    SyncRepository.snapshot().forEach { item ->
                        arr.put(
                            JSONObject()
                                .put("id", item.id)
                                .put("seq", item.seq)
                                .put("kind", item.kind)
                                .put("title", item.title)
                                .put("textContent", item.textContent)
                                .put("sourceAppName", item.sourceAppName)
                                .put("colorHex", item.colorHex)
                                .put("blobId", item.blobId)
                                .put("imageMime", item.imageMime)
                                .put("localImagePath", item.localImagePath ?: "")
                                .put("isPinned", item.isPinned)
                                .put("isFavorite", item.isFavorite)
                                .put("createdAtMs", item.createdAtMs)
                                .put("lastUsedAtMs", item.lastUsedAtMs)
                                .put("contentDigest", item.contentDigest)
                        )
                    }
                    out.putString("items_json", arr.toString())
                }
            }

            METHOD_UPDATE_PREFS -> {
                val b = extras ?: Bundle.EMPTY
                var changedEnabled = false
                if (b.containsKey("is_enabled")) {
                    prefs.isEnabled = b.getBoolean("is_enabled")
                    changedEnabled = true
                }
                if (b.containsKey("auto_write_clipboard")) {
                    prefs.autoWriteClipboard = b.getBoolean("auto_write_clipboard")
                }
                if (b.containsKey("keep_alive_notification")) {
                    val keep = b.getBoolean("keep_alive_notification")
                    prefs.keepAliveNotification = keep
                    if (keep && prefs.isEnabled && prefs.isConfigured) {
                        SyncForegroundService.startNotificationKeeper(ctx)
                    } else if (!keep) {
                        SyncForegroundService.stopNotificationKeeper(ctx)
                    }
                }
                if (b.containsKey("hide_from_recents")) {
                    prefs.hideFromRecents = b.getBoolean("hide_from_recents")
                }
                if (b.containsKey("allow_shortcut_latest_sync")) {
                    prefs.allowShortcutLatestSync = b.getBoolean("allow_shortcut_latest_sync")
                }
                if (b.containsKey("device_name")) {
                    val name = b.getString("device_name")?.trim().orEmpty()
                    if (name.isNotEmpty() && name != prefs.deviceName) {
                        prefs.deviceName = name
                    }
                }
                if (b.containsKey("sync_images")) {
                    prefs.syncImages = b.getBoolean("sync_images")
                }
                if (changedEnabled) {
                    if (prefs.isEnabled && prefs.isConfigured) {
                        SyncRuntime.startOrRestart(ctx)
                    } else {
                        SyncRuntime.stop(ctx)
                    }
                }
                notifyStateChanged(ctx)
            }

            METHOD_APPLY_PAIRING -> {
                val b = extras ?: Bundle.EMPTY
                val url = b.getString("server_url").orEmpty()
                val pass = b.getString("passphrase").orEmpty()
                val key = b.getString("access_key").orEmpty()
                val fallbackUrl = b.getString("fallback_server_url").orEmpty()
                val fallbackKey = b.getString("fallback_access_key").orEmpty()
                if (url.isNotBlank() && pass.isNotBlank()) {
                    val shouldClearHistory = prefs.applyPairing(
                        AnShotCrypto.PairingConfig(url, pass, key, fallbackUrl, fallbackKey)
                    )
                    if (shouldClearHistory) {
                        SyncRepository.clear()
                    }
                    SyncRuntime.startOrRestart(ctx)
                    out.putBoolean("ok", true)
                    out.putBoolean("history_cleared", shouldClearHistory)
                } else {
                    out.putBoolean("ok", false)
                }
                notifyStateChanged(ctx)
            }

            METHOD_CLEAR_PAIRING -> {
                prefs.clearPairing()
                SyncRepository.clear()
                SyncRuntime.stop(ctx)
                notifyStateChanged(ctx)
            }

            METHOD_START_IF_NEEDED -> {
                SyncRuntime.startIfNeeded(ctx)
            }

            METHOD_SYNC_NOW -> {
                val forceRestart = extras?.getBoolean("restart", false) == true
                if (forceRestart) {
                    prefs.isEnabled = true
                    SyncRuntime.startOrRestart(ctx)
                }
                SyncRuntime.syncNow(ctx)
            }

            METHOD_TRIM_MEMORY -> {
                SyncRuntime.trimBackgroundMemory()
            }

            METHOD_PUSH_TEXT -> {
                val b = extras ?: Bundle.EMPTY
                val text = b.getString("text").orEmpty()
                val isManual = b.getBoolean("is_manual", false)
                val fromClipboard = b.getBoolean("from_clipboard", false)
                val clipTs = b.getLong("clip_ts", 0L)

                if (text.isBlank()) {
                    out.putString("status", SyncEngine.PushStatus.DUPLICATE.name)
                    return out
                }
                if (fromClipboard && !isManual) {
                    val norm = SyncDeduplicator.normalizeText(text)
                    val digest = SyncDeduplicator.textDigest(norm)
                    if (norm.isEmpty() || !SyncDeduplicator.shouldAutoPushClipboard(digest, clipTs)) {
                        out.putString("status", SyncEngine.PushStatus.DUPLICATE.name)
                        return out
                    }
                }
                SyncRuntime.startIfNeeded(ctx)
                var resultStatus = SyncEngine.PushStatus.SENT
                val latch = CountDownLatch(1)
                SyncRuntime.pushText(ctx, text, isManual = isManual) { st ->
                    resultStatus = st
                    latch.countDown()
                }
                latch.await(5, TimeUnit.SECONDS)
                out.putString("status", resultStatus.name)
            }

            METHOD_PUSH_IMAGE -> {
                val b = extras ?: Bundle.EMPTY
                val uriStr = b.getString("uri").orEmpty()
                val isManual = b.getBoolean("is_manual", false)
                val fromClipboard = b.getBoolean("from_clipboard", false)
                val clipTs = b.getLong("clip_ts", 0L)
                val preDigest = b.getString("digest").orEmpty()

                if (uriStr.isBlank()) {
                    out.putString("status", SyncEngine.PushStatus.FAILED.name)
                    return out
                }
                if (fromClipboard && !isManual && preDigest.isNotEmpty()) {
                    if (!SyncDeduplicator.shouldAutoPushClipboard(preDigest, clipTs)) {
                        out.putString("status", SyncEngine.PushStatus.DUPLICATE.name)
                        return out
                    }
                }
                SyncRuntime.startIfNeeded(ctx)
                var resultStatus = SyncEngine.PushStatus.SENT
                val latch = CountDownLatch(1)
                SyncRuntime.pushImage(ctx, Uri.parse(uriStr), isManual = isManual, rawClipboardDigest = preDigest) { st ->
                    resultStatus = st
                    latch.countDown()
                }
                latch.await(15, TimeUnit.SECONDS)
                out.putString("status", resultStatus.name)
            }

            METHOD_DELETE_ITEM -> {
                val id = extras?.getString("item_id").orEmpty()
                if (id.isNotEmpty()) {
                    SyncRuntime.deleteItem(ctx, id)
                }
            }

            METHOD_DELETE_ITEMS -> {
                val ids = extras?.getString("item_ids").orEmpty()
                    .split(',')
                    .map { it.trim() }
                    .filter { it.isNotEmpty() }
                if (ids.isNotEmpty()) {
                    SyncRuntime.deleteItems(ctx, ids)
                }
            }

            METHOD_CLEAR_HISTORY -> {
                // 只清本机记录：不解除配对、不改口令、不影响其他设备
                SyncRepository.clear()
                notifyStateChanged(ctx)
            }

            METHOD_TOGGLE_PIN -> {
                val id = extras?.getString("item_id").orEmpty()
                val existing = SyncRepository.snapshot().firstOrNull { it.id == id }
                if (existing != null) {
                    val updated = SyncRuntime.togglePinFavorite(ctx, existing)
                    out.putBoolean("is_favorite", updated.isFavorite)
                }
            }

            METHOD_MARK_CLIP_DIGEST -> {
                val digest = extras?.getString("digest").orEmpty()
                if (digest.isNotEmpty()) {
                    SyncDeduplicator.markRemoteWrittenToClipboard(digest)
                }
            }

            METHOD_SET_LOCAL_HOST -> {
                val enable = extras?.getBoolean("enabled", false) == true
                if (enable) {
                    prefs.enableLocalHost()
                    SyncRuntime.startOrRestart(ctx)
                    out.putBoolean("ok", true)
                } else {
                    prefs.disableLocalHost()
                    if (prefs.isEnabled && prefs.isConfigured) {
                        SyncRuntime.startOrRestart(ctx)
                    } else {
                        SyncRuntime.stop(ctx)
                    }
                    out.putBoolean("ok", true)
                }
                notifyStateChanged(ctx)
            }

            METHOD_REGENERATE_PASSPHRASE -> {
                val nextPass = prefs.regeneratePassphrase()
                SyncRepository.clear()
                if (prefs.isEnabled && prefs.isConfigured) {
                    SyncRuntime.startOrRestart(ctx)
                }
                out.putString("passphrase", nextPass)
                notifyStateChanged(ctx)
            }
        }
        return out
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?
    ): Cursor? = null

    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}

/**
 * UI 进程及瞬时抓剪贴板窗口使用的轻量跨进程客户端：
 * 所有操作透明路由至 :sync 纯后台进程，彻底消除 UI 进程内对 OkHttp / WebSocket / SyncEngine 的类加载与常驻开销。
 */
internal object SyncBridgeClient {

    data class Snapshot(
        val status: SyncStatus,
        val items: List<SyncedItem>,
        val isEnabled: Boolean,
        val isConfigured: Boolean,
        val serverUrl: String,
        val passphrase: String,
        val accessKey: String,
        val deviceName: String,
        val autoWriteClipboard: Boolean,
        val keepAliveNotification: Boolean,
        val hideFromRecents: Boolean,
        val fallbackServerUrl: String = "",
        val fallbackAccessKey: String = "",
        val localHostEnabled: Boolean = false,
        val localHostRunning: Boolean = false,
        val localHostPort: Int = 8787,
        val localHostLanUrl: String = "",
        val allowShortcutLatestSync: Boolean = true,
        val syncImages: Boolean = true,
        val decentralizedLanMode: Boolean = false
    )

    val STATE_URI: Uri = SyncBridgeProvider.STATE_URI

    @Volatile
    private var lastValidSnapshot: Snapshot? = null

    @Volatile
    private var lastKnownItemsVersion: Long = -1L

    private fun callProvider(context: Context, method: String, extras: Bundle? = null, retryOnce: Boolean = true): Bundle? {
        val appCtx = context.applicationContext
        val first = runCatching {
            appCtx.contentResolver.call(SyncBridgeProvider.STATE_URI, method, null, extras)
        }.getOrNull()
        if (first != null || !retryOnce) return first
        // 严禁在 UI 主线程执行 Thread.sleep 阻塞渲染，仅后台线程允许短暂退避重试
        if (Looper.myLooper() == Looper.getMainLooper()) return null
        runCatching { Thread.sleep(80L) }
        return runCatching {
            appCtx.contentResolver.call(SyncBridgeProvider.STATE_URI, method, null, extras)
        }.getOrNull()
    }

    fun fetchSnapshot(context: Context, forceRefreshIp: Boolean = false): Snapshot {
        val reqExtras = Bundle().apply {
            if (lastValidSnapshot != null && lastKnownItemsVersion >= 0L) {
                putLong("known_items_version", lastKnownItemsVersion)
            }
            if (forceRefreshIp) {
                putBoolean("force_refresh_ip", true)
            }
        }
        val b = callProvider(context, SyncBridgeProvider.METHOD_GET_SNAPSHOT, reqExtras)
        if (b == null) {
            // 严禁因跨进程 Binder 偶发超时返回 isConfigured=false 而把用户误踢回扫码引导页！
            lastValidSnapshot?.let { cached ->
                return cached.copy(
                    status = SyncStatus(false, "同步服务恢复中…", state = SyncState.RECONNECTING)
                )
            }
            val diskPrefs = SyncPrefs(context.applicationContext)
            diskPrefs.normalizeServerCentricIfNeeded()
            val decentralized = diskPrefs.isDecentralizedLanMode()
            return Snapshot(
                status = SyncStatus(
                    connected = false,
                    label = if (diskPrefs.isConfigured) "正在唤醒同步服务…" else "未连接",
                    state = if (diskPrefs.isConfigured) SyncState.CONNECTING else SyncState.IDLE
                ),
                items = emptyList(),
                isEnabled = diskPrefs.isEnabled,
                isConfigured = diskPrefs.isConfigured,
                serverUrl = diskPrefs.serverUrl,
                passphrase = diskPrefs.passphrase,
                accessKey = diskPrefs.accessKey,
                deviceName = diskPrefs.deviceName,
                autoWriteClipboard = diskPrefs.autoWriteClipboard,
                keepAliveNotification = diskPrefs.keepAliveNotification,
                hideFromRecents = diskPrefs.hideFromRecents,
                fallbackServerUrl = diskPrefs.fallbackServerUrl,
                fallbackAccessKey = diskPrefs.fallbackAccessKey,
                localHostEnabled = diskPrefs.localHostEnabled,
                localHostRunning = false,
                localHostPort = diskPrefs.localHostPort,
                localHostLanUrl = if (decentralized) LocalLanRelayServer.resolvePrimaryLanUrl(diskPrefs.localHostPort, forceRefresh = forceRefreshIp) else "",
                allowShortcutLatestSync = diskPrefs.allowShortcutLatestSync,
                syncImages = diskPrefs.syncImages,
                decentralizedLanMode = decentralized
            )
        }
        val rttRaw = b.getLong("rtt_ms", -1L)
        val label = b.getString("status_label") ?: "未连接"
        val connected = b.getBoolean("connected", false)
        val status = SyncStatus(
            connected = connected,
            label = label,
            peers = b.getInt("peers", 1),
            rttMs = if (rttRaw >= 0L) rttRaw else null,
            // :sync 进程与 UI 进程可能版本不同步（覆盖升级中途），缺键时回落 label 推断
            state = if (b.containsKey("status_state")) {
                parseEnum(b.getString("status_state"), SyncState.IDLE)
            } else {
                inferStateFromLabel(label, connected)
            },
            errorCode = if (b.containsKey("status_error_code")) {
                parseEnum(b.getString("status_error_code"), SyncErrorCode.NONE)
            } else if (label.contains("403")) {
                SyncErrorCode.AUTH_403
            } else {
                SyncErrorCode.NONE
            },
            retryInSec = b.getLong("status_retry_in_sec", 0L),
            channel = if (b.containsKey("status_channel")) {
                parseEnum(b.getString("status_channel"), SyncChannel.UNKNOWN)
            } else {
                SyncChannel.UNKNOWN
            }
        )
        val itemsVersion = b.getLong("items_version", -1L)
        val cachedSnapshot = lastValidSnapshot
        val items = if (b.getBoolean("items_unchanged", false) && cachedSnapshot != null) {
            cachedSnapshot.items
        } else {
            parseItemsJson(b.getString("items_json").orEmpty())
        }
        if (itemsVersion >= 0L) {
            lastKnownItemsVersion = itemsVersion
        }
        return Snapshot(
            status = status,
            items = items,
            isEnabled = b.getBoolean("is_enabled", false),
            isConfigured = b.getBoolean("is_configured", false),
            serverUrl = b.getString("server_url").orEmpty(),
            passphrase = b.getString("passphrase").orEmpty(),
            accessKey = b.getString("access_key").orEmpty(),
            deviceName = b.getString("device_name").orEmpty(),
            autoWriteClipboard = b.getBoolean("auto_write_clipboard", true),
            keepAliveNotification = b.getBoolean("keep_alive_notification", false),
            hideFromRecents = b.getBoolean("hide_from_recents", false),
            fallbackServerUrl = b.getString("fallback_server_url").orEmpty(),
            fallbackAccessKey = b.getString("fallback_access_key").orEmpty(),
            localHostEnabled = b.getBoolean("local_host_enabled", false),
            localHostRunning = b.getBoolean("local_host_running", false),
            localHostPort = b.getInt("local_host_port", 8787),
            localHostLanUrl = b.getString("local_host_lan_url").orEmpty(),
            allowShortcutLatestSync = b.getBoolean("allow_shortcut_latest_sync", true),
            syncImages = b.getBoolean("sync_images", true),
            decentralizedLanMode = b.getBoolean("decentralized_lan_mode", false)
        ).also { lastValidSnapshot = it }
    }

    fun updatePrefs(
        context: Context,
        isEnabled: Boolean? = null,
        autoWriteClipboard: Boolean? = null,
        keepAliveNotification: Boolean? = null,
        hideFromRecents: Boolean? = null,
        allowShortcutLatestSync: Boolean? = null,
        deviceName: String? = null,
        syncImages: Boolean? = null
    ) {
        val extras = Bundle().apply {
            isEnabled?.let { putBoolean("is_enabled", it) }
            autoWriteClipboard?.let { putBoolean("auto_write_clipboard", it) }
            keepAliveNotification?.let { putBoolean("keep_alive_notification", it) }
            hideFromRecents?.let { putBoolean("hide_from_recents", it) }
            allowShortcutLatestSync?.let { putBoolean("allow_shortcut_latest_sync", it) }
            deviceName?.let { putString("device_name", it) }
            syncImages?.let { putBoolean("sync_images", it) }
        }
        callProvider(context, SyncBridgeProvider.METHOD_UPDATE_PREFS, extras)
    }

    fun setLocalHostEnabled(context: Context, enabled: Boolean): Boolean {
        val extras = Bundle().apply { putBoolean("enabled", enabled) }
        return callProvider(context, SyncBridgeProvider.METHOD_SET_LOCAL_HOST, extras)?.getBoolean("ok", false) == true
    }

    fun regeneratePassphrase(context: Context): String {
        return callProvider(context, SyncBridgeProvider.METHOD_REGENERATE_PASSPHRASE)?.getString("passphrase").orEmpty()
    }

    fun applyPairing(context: Context, cfg: AnShotCrypto.PairingConfig): Boolean {
        val extras = Bundle().apply {
            putString("server_url", cfg.serverUrl)
            putString("passphrase", cfg.passphrase)
            putString("access_key", cfg.accessKey)
            putString("fallback_server_url", cfg.fallbackUrl)
            putString("fallback_access_key", cfg.fallbackAccessKey)
        }
        return callProvider(context, SyncBridgeProvider.METHOD_APPLY_PAIRING, extras)?.getBoolean("ok", false) == true
    }

    fun clearPairing(context: Context) {
        lastValidSnapshot = null
        lastKnownItemsVersion = -1L
        callProvider(context, SyncBridgeProvider.METHOD_CLEAR_PAIRING)
    }

    fun startIfNeeded(context: Context) {
        callProvider(context, SyncBridgeProvider.METHOD_START_IF_NEEDED)
    }

    fun syncNow(context: Context, restart: Boolean = false) {
        val extras = Bundle().apply { putBoolean("restart", restart) }
        callProvider(context, SyncBridgeProvider.METHOD_SYNC_NOW, extras)
    }

    fun trimRemoteMemory(context: Context) {
        callProvider(context, SyncBridgeProvider.METHOD_TRIM_MEMORY)
    }

    fun pushTextSync(
        context: Context,
        text: String,
        isManual: Boolean,
        fromClipboard: Boolean = false,
        clipTs: Long = 0L
    ): SyncEngine.PushStatus {
        val extras = Bundle().apply {
            putString("text", text)
            putBoolean("is_manual", isManual)
            putBoolean("from_clipboard", fromClipboard)
            putLong("clip_ts", clipTs)
        }
        val raw = callProvider(context, SyncBridgeProvider.METHOD_PUSH_TEXT, extras)?.getString("status")
        return runCatching { SyncEngine.PushStatus.valueOf(raw ?: "") }.getOrDefault(SyncEngine.PushStatus.FAILED)
    }

    fun pushImageSync(
        context: Context,
        uri: Uri,
        isManual: Boolean,
        fromClipboard: Boolean = false,
        clipTs: Long = 0L,
        digest: String = ""
    ): SyncEngine.PushStatus {
        val extras = Bundle().apply {
            putString("uri", uri.toString())
            putBoolean("is_manual", isManual)
            putBoolean("from_clipboard", fromClipboard)
            putLong("clip_ts", clipTs)
            putString("digest", digest)
        }
        val raw = callProvider(context, SyncBridgeProvider.METHOD_PUSH_IMAGE, extras)?.getString("status")
        return runCatching { SyncEngine.PushStatus.valueOf(raw ?: "") }.getOrDefault(SyncEngine.PushStatus.FAILED)
    }

    fun deleteItem(context: Context, itemId: String) {
        val extras = Bundle().apply { putString("item_id", itemId) }
        callProvider(context, SyncBridgeProvider.METHOD_DELETE_ITEM, extras)
    }

    fun deleteItems(context: Context, itemIds: List<String>) {
        val ids = itemIds.filter { it.isNotBlank() }
        if (ids.isEmpty()) return
        val extras = Bundle().apply { putString("item_ids", ids.joinToString(",")) }
        callProvider(context, SyncBridgeProvider.METHOD_DELETE_ITEMS, extras)
    }

    /** 只清空本机同步记录（不解除配对、不改口令、不影响其他设备）。 */
    fun clearHistory(context: Context) {
        callProvider(context, SyncBridgeProvider.METHOD_CLEAR_HISTORY)
    }

    fun togglePin(context: Context, itemId: String): Boolean {
        val extras = Bundle().apply { putString("item_id", itemId) }
        return callProvider(context, SyncBridgeProvider.METHOD_TOGGLE_PIN, extras)?.getBoolean("is_favorite", false) == true
    }

    fun markClipboardWritten(context: Context, text: String) {
        val norm = SyncDeduplicator.normalizeText(text)
        if (norm.isEmpty()) return
        val digest = SyncDeduplicator.textDigest(norm)
        val extras = Bundle().apply { putString("digest", digest) }
        callProvider(context, SyncBridgeProvider.METHOD_MARK_CLIP_DIGEST, extras)
    }

    fun markClipboardImageWritten(context: Context, file: File, precomputedDigest: String?) {
        val digest = precomputedDigest?.takeIf { it.isNotEmpty() }
            ?: runCatching { file.inputStream().use { SyncDeduplicator.imageStreamDigest(it) } }.getOrDefault("")
        if (digest.isEmpty()) return
        val extras = Bundle().apply { putString("digest", digest) }
        callProvider(context, SyncBridgeProvider.METHOD_MARK_CLIP_DIGEST, extras)
    }

    private inline fun <reified T : Enum<T>> parseEnum(raw: String?, fallback: T): T {
        if (raw.isNullOrBlank()) return fallback
        return runCatching { enumValueOf<T>(raw) }.getOrDefault(fallback)
    }

    /** 旧版 :sync 进程未提供结构化状态时的兜底推断（仅用于跨版本兼容，正常路径不依赖 label）。 */
    private fun inferStateFromLabel(label: String, connected: Boolean): SyncState = when {
        connected -> SyncState.CONNECTED
        label.contains("寻找") -> SyncState.SEARCHING
        label.contains("切换") || label.contains("切至") -> SyncState.SWITCHING
        label.contains("重连") -> SyncState.RECONNECTING
        label.contains("已停止") -> SyncState.PAUSED
        label.contains("连接中") || label.contains("正在连接") -> SyncState.CONNECTING
        else -> SyncState.IDLE
    }

    private fun parseItemsJson(raw: String): List<SyncedItem> {
        if (raw.isBlank()) return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            val list = ArrayList<SyncedItem>(arr.length())
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val localPath = o.optString("localImagePath", "").takeIf { it.isNotEmpty() }
                list.add(
                    SyncedItem(
                        id = o.optString("id", ""),
                        seq = o.optLong("seq", 0L),
                        kind = o.optString("kind", "text"),
                        title = o.optString("title", ""),
                        textContent = o.optString("textContent", ""),
                        sourceAppName = o.optString("sourceAppName", ""),
                        colorHex = o.optString("colorHex", ""),
                        blobId = o.optString("blobId", ""),
                        imageMime = o.optString("imageMime", ""),
                        localImagePath = localPath,
                        isPinned = o.optBoolean("isPinned", false),
                        isFavorite = o.optBoolean("isFavorite", false),
                        createdAtMs = o.optLong("createdAtMs", 0L),
                        lastUsedAtMs = o.optLong("lastUsedAtMs", 0L),
                        contentDigest = o.optString("contentDigest", "")
                    )
                )
            }
            list
        }.getOrDefault(emptyList())
    }
}
