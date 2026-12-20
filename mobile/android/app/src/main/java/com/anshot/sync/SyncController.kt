package com.anshot.sync

import android.content.Context
import android.net.Uri
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 单进程直接内存态同步控制器（取代历史 726 行跨进程 `SyncBridgeProvider` + Binder JSON 拷贝）：
 *
 * - UI、扫码、剪贴板捕获、无障碍与同步引擎共享同一进程与唯一数据源（`SyncPrefs` / `SyncRepository` / `SyncRuntime`）；
 * - 快照读取零序列化、零 Binder 拷贝，状态变更通过进程内观察者列表直接推送，彻底根治多进程状态分叉与 `TransactionTooLargeException`。
 */
internal object SyncController {

    data class Snapshot(
        val status: SyncStatus,
        val items: List<SyncedItem>,
        val itemsVersion: Long = 0L,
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
        val decentralizedLanMode: Boolean = false,
        val autoCaptureOnAppSwitch: Boolean = true,
        val pendingOutboxCount: Int = 0
    )

    private val stateListeners = CopyOnWriteArrayList<() -> Unit>()
    private val attached = AtomicBoolean(false)

    private val repositoryListener: () -> Unit = {
        notifyStateChanged()
    }

    fun ensureAttached() {
        if (attached.compareAndSet(false, true)) {
            SyncRepository.addListener(repositoryListener)
            PendingOutbox.addListener(repositoryListener)
        }
    }

    fun addStateListener(listener: () -> Unit) {
        ensureAttached()
        if (!stateListeners.contains(listener)) {
            stateListeners.add(listener)
        }
    }

    fun removeStateListener(listener: () -> Unit) {
        stateListeners.remove(listener)
    }

    fun notifyStateChanged() {
        stateListeners.forEach { runCatching { it.invoke() } }
    }

    fun fetchSnapshot(context: Context, forceRefreshIp: Boolean = false): Snapshot {
        ensureAttached()
        val ctx = context.applicationContext
        val prefs = SyncPrefs(ctx)
        prefs.normalizeServerCentricIfNeeded()
        val hostInfo = SyncRuntime.getLocalHostInfo(ctx, forceRefresh = forceRefreshIp)
        return Snapshot(
            status = SyncRepository.status,
            items = SyncRepository.snapshot(),
            itemsVersion = SyncRepository.itemsVersion,
            isEnabled = prefs.isEnabled,
            isConfigured = prefs.isConfigured,
            serverUrl = prefs.serverUrl,
            passphrase = prefs.passphrase,
            accessKey = prefs.accessKey,
            deviceName = prefs.deviceName,
            autoWriteClipboard = prefs.autoWriteClipboard,
            keepAliveNotification = prefs.keepAliveNotification,
            hideFromRecents = prefs.hideFromRecents,
            fallbackServerUrl = prefs.fallbackServerUrl,
            fallbackAccessKey = prefs.fallbackAccessKey,
            localHostEnabled = hostInfo.enabled,
            localHostRunning = hostInfo.running,
            localHostPort = hostInfo.port,
            localHostLanUrl = hostInfo.lanUrl,
            allowShortcutLatestSync = prefs.allowShortcutLatestSync,
            syncImages = prefs.syncImages,
            decentralizedLanMode = hostInfo.decentralizedLanMode,
            autoCaptureOnAppSwitch = prefs.autoCaptureOnAppSwitch,
            pendingOutboxCount = PendingOutbox.size()
        )
    }

    fun updatePrefs(
        context: Context,
        isEnabled: Boolean? = null,
        autoWriteClipboard: Boolean? = null,
        keepAliveNotification: Boolean? = null,
        hideFromRecents: Boolean? = null,
        allowShortcutLatestSync: Boolean? = null,
        deviceName: String? = null,
        syncImages: Boolean? = null,
        autoCaptureOnAppSwitch: Boolean? = null
    ) {
        val ctx = context.applicationContext
        val prefs = SyncPrefs(ctx)
        var changedEnabled = false
        if (isEnabled != null) {
            prefs.isEnabled = isEnabled
            changedEnabled = true
        }
        if (autoWriteClipboard != null) {
            prefs.autoWriteClipboard = autoWriteClipboard
        }
        if (keepAliveNotification != null) {
            prefs.keepAliveNotification = keepAliveNotification
            if (keepAliveNotification && prefs.isEnabled && prefs.isConfigured) {
                SyncForegroundService.startNotificationKeeper(ctx)
            } else if (!keepAliveNotification) {
                SyncForegroundService.stopNotificationKeeper(ctx)
            }
        }
        if (hideFromRecents != null) {
            prefs.hideFromRecents = hideFromRecents
        }
        if (allowShortcutLatestSync != null) {
            prefs.allowShortcutLatestSync = allowShortcutLatestSync
        }
        if (deviceName != null) {
            val trimmed = deviceName.trim()
            if (trimmed.isNotEmpty() && trimmed != prefs.deviceName) {
                prefs.deviceName = trimmed
            }
        }
        if (syncImages != null) {
            prefs.syncImages = syncImages
        }
        if (autoCaptureOnAppSwitch != null) {
            prefs.autoCaptureOnAppSwitch = autoCaptureOnAppSwitch
        }
        if (changedEnabled) {
            if (prefs.isEnabled && prefs.isConfigured) {
                SyncRuntime.startOrRestart(ctx)
            } else {
                SyncRuntime.stop(ctx)
            }
        }
        notifyStateChanged()
    }

    fun setLocalHostEnabled(context: Context, enabled: Boolean): Boolean {
        val ctx = context.applicationContext
        val prefs = SyncPrefs(ctx)
        if (enabled) {
            prefs.enableLocalHost()
            SyncRuntime.startOrRestart(ctx)
        } else {
            prefs.disableLocalHost()
            if (prefs.isEnabled && prefs.isConfigured) {
                SyncRuntime.startOrRestart(ctx)
            } else {
                SyncRuntime.stop(ctx)
            }
        }
        notifyStateChanged()
        return true
    }

    fun regeneratePassphrase(context: Context): String {
        val ctx = context.applicationContext
        val prefs = SyncPrefs(ctx)
        val nextPass = prefs.regeneratePassphrase()
        SyncRepository.clear()
        PendingOutbox.clear()
        if (prefs.isEnabled && prefs.isConfigured) {
            SyncRuntime.startOrRestart(ctx)
        }
        notifyStateChanged()
        return nextPass
    }

    fun applyPairing(context: Context, cfg: AnShotCrypto.PairingConfig): Boolean {
        val ctx = context.applicationContext
        val prefs = SyncPrefs(ctx)
        val ok = if (cfg.serverUrl.isNotBlank() && cfg.passphrase.isNotBlank()) {
            val shouldClearHistory = prefs.applyPairing(cfg)
            if (shouldClearHistory) {
                SyncRepository.clear()
                PendingOutbox.clear()
            }
            SyncRuntime.startOrRestart(ctx)
            true
        } else {
            false
        }
        notifyStateChanged()
        return ok
    }

    fun clearPairing(context: Context) {
        val ctx = context.applicationContext
        val prefs = SyncPrefs(ctx)
        prefs.clearPairing()
        SyncRepository.clear()
        PendingOutbox.clear()
        SyncRuntime.stop(ctx)
        notifyStateChanged()
    }

    fun startIfNeeded(context: Context) {
        SyncRuntime.startIfNeeded(context.applicationContext)
    }

    fun syncNow(context: Context, restart: Boolean = false) {
        val ctx = context.applicationContext
        if (restart) {
            SyncPrefs(ctx).isEnabled = true
            SyncRuntime.startOrRestart(ctx)
        }
        SyncRuntime.syncNow(ctx)
    }

    fun trimBackgroundMemory() {
        SyncRuntime.trimBackgroundMemory()
    }

    fun pushTextSync(
        context: Context,
        text: String,
        isManual: Boolean,
        fromClipboard: Boolean = false,
        clipTs: Long = 0L
    ): SyncEngine.PushStatus {
        val ctx = context.applicationContext
        if (text.isBlank()) return SyncEngine.PushStatus.DUPLICATE
        if (fromClipboard && !isManual) {
            val norm = SyncDeduplicator.normalizeText(text)
            val digest = SyncDeduplicator.textDigest(norm)
            if (norm.isEmpty() || !SyncDeduplicator.shouldAutoPushClipboard(digest, clipTs)) {
                return SyncEngine.PushStatus.DUPLICATE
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
        return resultStatus
    }

    fun pushImageSync(
        context: Context,
        uri: Uri,
        isManual: Boolean,
        fromClipboard: Boolean = false,
        clipTs: Long = 0L,
        digest: String = ""
    ): SyncEngine.PushStatus {
        val ctx = context.applicationContext
        if (fromClipboard && !isManual && digest.isNotEmpty()) {
            if (!SyncDeduplicator.shouldAutoPushClipboard(digest, clipTs)) {
                return SyncEngine.PushStatus.DUPLICATE
            }
        }
        SyncRuntime.startIfNeeded(ctx)
        var resultStatus = SyncEngine.PushStatus.SENT
        val latch = CountDownLatch(1)
        SyncRuntime.pushImage(ctx, uri, isManual = isManual, rawClipboardDigest = digest) { st ->
            resultStatus = st
            latch.countDown()
        }
        latch.await(15, TimeUnit.SECONDS)
        return resultStatus
    }

    fun deleteItem(context: Context, itemId: String) {
        if (itemId.isNotEmpty()) {
            SyncRuntime.deleteItem(context.applicationContext, itemId)
        }
    }

    fun deleteItems(context: Context, itemIds: List<String>) {
        val ids = itemIds.filter { it.isNotBlank() }
        if (ids.isNotEmpty()) {
            SyncRuntime.deleteItems(context.applicationContext, ids)
        }
    }

    /** 只清空本机同步记录（不解除配对、不改口令、不影响其他设备）。 */
    fun clearHistory() {
        SyncRepository.clear()
        notifyStateChanged()
    }

    fun togglePin(context: Context, itemId: String): Boolean {
        val existing = SyncRepository.findById(itemId) ?: return false
        return SyncRuntime.togglePinFavorite(context.applicationContext, existing).isFavorite
    }

    fun markClipboardWritten(text: String) {
        val norm = SyncDeduplicator.normalizeText(text)
        if (norm.isEmpty()) return
        SyncDeduplicator.markRemoteWrittenToClipboard(SyncDeduplicator.textDigest(norm))
    }

    fun markClipboardImageWritten(file: File, precomputedDigest: String?) {
        val digest = precomputedDigest?.takeIf { it.isNotEmpty() }
            ?: runCatching { file.inputStream().use { SyncDeduplicator.imageStreamDigest(it) } }.getOrDefault("")
        if (digest.isNotEmpty()) {
            SyncDeduplicator.markRemoteWrittenToClipboard(digest)
        }
    }
}
