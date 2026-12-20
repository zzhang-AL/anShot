package com.anshot.sync

import android.content.Context
import android.os.Build
import java.util.UUID

/**
 * Android 端同步配置持久化（轻量 SharedPreferences，密钥仅存于本机私有空间）。
 */
class SyncPrefs(context: Context) {

    private val sp = context.applicationContext.getSharedPreferences("anshot_sync_prefs", Context.MODE_PRIVATE)

    var isEnabled: Boolean
        get() = sp.getBoolean("enabled", false)
        set(value) {
            sp.edit().putBoolean("enabled", value).commit()
        }

    var serverUrl: String
        get() = sp.getString("server_url", "") ?: ""
        set(value) {
            val norm = AnShotCrypto.normalizeServerUrl(value)
            val editor = sp.edit().putString("server_url", norm)
            if (norm != serverUrl) {
                editor.putLong("last_seq", 0L)
            }
            editor.commit()
        }

    var passphrase: String
        get() = sp.getString("passphrase", "") ?: ""
        set(value) {
            val trimmed = value.trim()
            val editor = sp.edit().putString("passphrase", trimmed)
            if (trimmed != passphrase) {
                editor.putLong("last_seq", 0L)
            }
            editor.commit()
        }

    var accessKey: String
        get() = sp.getString("access_key", "") ?: ""
        set(value) {
            sp.edit().putString("access_key", value.trim()).commit()
        }

    /** 可选跨网兜底服务器地址（自部署 HTTPS 或 Tailscale `100.x.y.z`），用于切出局域网不断连。 */
    var fallbackServerUrl: String
        get() = sp.getString("fallback_server_url", "") ?: ""
        set(value) {
            val norm = AnShotCrypto.normalizeServerUrl(value)
            val editor = sp.edit().putString("fallback_server_url", norm)
            if (norm != fallbackServerUrl) {
                editor.putLong("fallback_last_seq", 0L)
            }
            editor.commit()
        }

    /** 兜底服务器可选访问密钥（对应自部署 `ANSHOT_SERVER_ACCESS_KEY`；Tailscale 兜底通常留空）。 */
    var fallbackAccessKey: String
        get() = sp.getString("fallback_access_key", "") ?: ""
        set(value) {
            sp.edit().putString("fallback_access_key", value.trim()).commit()
        }

    var fallbackLastSeq: Long
        get() = sp.getLong("fallback_last_seq", 0L)
        set(value) = sp.edit().putLong("fallback_last_seq", maxOf(0L, value)).apply()

    fun lastSeqFor(useFallback: Boolean): Long = if (useFallback) fallbackLastSeq else lastSeq

    fun updateLastSeqFor(useFallback: Boolean, seq: Long) {
        if (useFallback) {
            if (seq > fallbackLastSeq) fallbackLastSeq = seq
        } else {
            if (seq > lastSeq) lastSeq = seq
        }
    }

    var deviceName: String
        get() = sp.getString("device_name", null)?.takeIf { it.isNotBlank() }
            ?: "${Build.MANUFACTURER} ${Build.MODEL}".trim()
        set(value) {
            sp.edit().putString("device_name", value.trim()).commit()
        }

    val deviceId: String
        get() {
            val existing = sp.getString("device_id", null)
            if (!existing.isNullOrBlank()) return existing
            val created = "android-${UUID.randomUUID().toString().lowercase()}"
            sp.edit().putString("device_id", created).apply()
            return created
        }

    /** 收到 Mac / 其他端复制内容时，立即写入手机系统剪贴板（直接长按粘贴即最新）。 */
    var autoWriteClipboard: Boolean
        get() = sp.getBoolean("auto_write_clipboard", true)
        set(value) {
            sp.edit().putBoolean("auto_write_clipboard", value).commit()
        }

    /** 是否开启同步图片（独立加密 Blob 落盘，低内存）。 */
    var syncImages: Boolean
        get() = sp.getBoolean("sync_images", true)
        set(value) {
            sp.edit().putBoolean("sync_images", value).commit()
        }

    /** 常驻保活前台通知开关（默认开启，使用静默低打扰渠道防止系统冻结或清理后台同步进程）。 */
    var keepAliveNotification: Boolean
        get() = sp.getBoolean("keep_alive_notification", true)
        set(value) {
            sp.edit().putBoolean("keep_alive_notification", value).commit()
        }

    /** 切换应用时是否静默补采一次剪贴板（专治无「复制」文字按钮的自定义 WebView/Flutter/小程序）。 */
    var autoCaptureOnAppSwitch: Boolean
        get() = sp.getBoolean("auto_capture_on_app_switch", true)
        set(value) {
            sp.edit().putBoolean("auto_capture_on_app_switch", value).commit()
        }

    /** 是否在系统最近任务（后台多任务列表）中隐藏本应用卡片。 */
    var hideFromRecents: Boolean
        get() = sp.getBoolean("hide_from_recents", false)
        set(value) {
            sp.edit().putBoolean("hide_from_recents", value).commit()
        }

    /** 是否启用本机内置局域网主机（免 Mac、免服务器，同一 Wi-Fi/热点下扫码即连）。 */
    var localHostEnabled: Boolean
        get() = sp.getBoolean("local_host_enabled", false)
        set(value) {
            sp.edit().putBoolean("local_host_enabled", value).commit()
        }

    /** 本机局域网主机偏好端口（默认 8787，占用时自动顺延）。 */
    var localHostPort: Int
        get() = sp.getInt("local_host_port", 8787).coerceIn(1024, 65535)
        set(value) {
            sp.edit().putInt("local_host_port", value.coerceIn(1024, 65535)).commit()
        }

    /** 允许向服务端/本机中继同步 iOS 快捷指令最新快照（无 Mac 时 Android ↔ iPhone 也能双向互传图文）。 */
    var allowShortcutLatestSync: Boolean
        get() = sp.getBoolean("allow_shortcut_latest_sync", true)
        set(value) {
            sp.edit().putBoolean("allow_shortcut_latest_sync", value).commit()
        }

    var lastSeq: Long
        get() = sp.getLong("last_seq", 0L)
        set(value) = sp.edit().putLong("last_seq", maxOf(0L, value)).apply()

    /**
     * 从 Mac / 主机学习到的局域网多网卡直连路由池（参考 T3 Code `learnRoutes`，最多 6 条私有局域网 URL）。
     * 当 Mac 在 Wi-Fi / 有线网卡间切换或重连路由换了旧 IP 时，可第 0ms 并发秒连无需盲扫。
     */
    var learnedLanUrls: List<String>
        get() {
            val raw = sp.getString("learned_lan_urls", "").orEmpty()
            if (raw.isBlank()) return emptyList()
            return LanDiscoveryHelper.mergeLearnedLanUrls(
                existing = emptyList(),
                incoming = raw.split('\n'),
                currentPrimary = null
            )
        }
        set(value) {
            val cleaned = LanDiscoveryHelper.mergeLearnedLanUrls(
                existing = emptyList(),
                incoming = value,
                currentPrimary = null
            )
            sp.edit().putString("learned_lan_urls", cleaned.joinToString("\n")).apply()
        }

    /** 从 Mac 学习到的 `.local` mDNS 主机名（如 `MacBook-Pro.local`），供系统 mDNS 直解新 DHCP IP。 */
    var learnedLanHostName: String
        get() = LanDiscoveryHelper.normalizeLocalHostName(sp.getString("learned_lan_host_name", "").orEmpty()).orEmpty()
        set(value) {
            val norm = LanDiscoveryHelper.normalizeLocalHostName(value).orEmpty()
            sp.edit().putString("learned_lan_host_name", norm).apply()
        }

    /** 合并并持久化主机通过 WebSocket `hello`/`presence` 下发的多网卡直连地址与 `.local` 主机名。 */
    fun recordLearnedLanEndpoints(
        endpoints: List<String>,
        hostName: String? = null,
        activeUrl: String? = null
    ) {
        val merged = LanDiscoveryHelper.mergeLearnedLanUrls(
            existing = learnedLanUrls,
            incoming = endpoints,
            currentPrimary = activeUrl
        )
        val editor = sp.edit().putString("learned_lan_urls", merged.joinToString("\n"))
        val normHost = LanDiscoveryHelper.normalizeLocalHostName(hostName.orEmpty())
        if (!normHost.isNullOrEmpty()) {
            editor.putString("learned_lan_host_name", normHost)
        }
        editor.apply()
    }

    val isConfigured: Boolean
        get() = (serverUrl.isNotBlank() || localHostEnabled) && passphrase.isNotBlank()

    /** 是否配置了公网自部署服务器（有服务器即为服务器中心模式，服务器作为所有设备的统一同步中心）。 */
    fun hasExternalPublicServer(): Boolean =
        !localHostEnabled && (AnShotCrypto.isPublicInternetUrl(serverUrl) || AnShotCrypto.isPublicInternetUrl(fallbackServerUrl))

    /** 自动将旧版「局域网为主 + 公网服务器为兜底」的本地配置无损升级为「服务器中心 + 可选局域网备用」。 */
    fun normalizeServerCentricIfNeeded() {
        if (localHostEnabled) return
        val p = serverUrl
        val f = fallbackServerUrl
        if (AnShotCrypto.isPrivateLanOrLoopback(p) && AnShotCrypto.isPublicInternetUrl(f)) {
            val pKey = accessKey
            val fKey = fallbackAccessKey
            val pSeq = lastSeq
            val fSeq = fallbackLastSeq
            sp.edit()
                .putString("server_url", f)
                .putString("access_key", fKey)
                .putString("fallback_server_url", p)
                .putString("fallback_access_key", pKey)
                .putLong("last_seq", fSeq)
                .putLong("fallback_last_seq", pSeq)
                .commit()
        }
    }

    /**
     * 是否处于纯局域网去中心化模式：
     * - 只要配置了公网服务器即进入「服务器中心」模式，本机不再作为局域网中继；
     * - 未配置公网服务器且处于局域网直连或本机房间模式时，自动以去中心化对等节点运行。
     */
    fun isDecentralizedLanMode(): Boolean {
        if (!isConfigured || passphrase.isBlank()) return false
        if (hasExternalPublicServer()) return false
        if (localHostEnabled) return true
        val primary = serverUrl
        return primary.isNotBlank() && AnShotCrypto.isPrivateLanOrLoopback(primary)
    }

    /**
     * 更新配对配置并返回是否需要清空本机同步历史：
     * - 若主地址是私网局域网而备用地址是公网服务器（兼容旧版双通道二维码），自动提升公网服务器为主中心；
     * - 仅修改门禁码或备用地址（主地址、房间口令均未变）时保留本机历史与主游标；
     * - 更换主地址、更换房间口令或从独立本机房间切出时重置游标并返回 true。
     */
    fun applyPairing(cfg: AnShotCrypto.PairingConfig): Boolean {
        var normPrimary = AnShotCrypto.normalizeServerUrl(cfg.serverUrl)
        var primaryKey = cfg.accessKey.trim()
        var normFallbackRaw = AnShotCrypto.normalizeServerUrl(cfg.fallbackUrl)
        var fallbackKey = cfg.fallbackAccessKey.trim()

        // 服务器中心归一化：只要配对配置里包含公网服务器，自动提升为主中心，可选局域网降为辅助
        if (AnShotCrypto.isPrivateLanOrLoopback(normPrimary) && AnShotCrypto.isPublicInternetUrl(normFallbackRaw)) {
            val oldLan = normPrimary
            val oldLanKey = primaryKey
            normPrimary = normFallbackRaw
            primaryKey = fallbackKey
            normFallbackRaw = oldLan
            fallbackKey = oldLanKey
        }

        val normFallback = if (normFallbackRaw.isNotEmpty() && normFallbackRaw != normPrimary) normFallbackRaw else ""
        val normFallbackKey = if (normFallback.isNotEmpty()) fallbackKey else ""
        val trimmedPass = cfg.passphrase.trim()
        val sameRoom = !localHostEnabled &&
            serverUrl.isNotEmpty() &&
            serverUrl == normPrimary &&
            passphrase == trimmedPass
        val fallbackChanged = fallbackServerUrl != normFallback
        // 单事务同步 commit 落盘，彻底杜绝配对后杀进程/退后台导致的配置丢失
        val editor = sp.edit()
            .putBoolean("local_host_enabled", false)
            .putString("server_url", normPrimary)
            .putString("passphrase", trimmedPass)
            .putString("access_key", primaryKey)
            .putString("fallback_server_url", normFallback)
            .putString("fallback_access_key", normFallbackKey)
            .putBoolean("enabled", true)
        if (!sameRoom) {
            editor.putLong("last_seq", 0L)
            editor.putLong("fallback_last_seq", 0L)
            // 更换房间或更换目标主机时清空旧房间的已学局域网路由池，防止串房
            editor.remove("learned_lan_urls")
            editor.remove("learned_lan_host_name")
        } else if (fallbackChanged) {
            editor.putLong("fallback_last_seq", 0L)
        }
        editor.commit()
        return !sameRoom
    }

    /**
     * 开启本机局域网主机模式：若尚无同步口令则自动生成高强度随机口令，
     * 原本配置的非私网自部署服务器地址将自动保留为跨网兜底信息，关闭本机主机时无损恢复。
     */
    fun enableLocalHost(passphraseOverride: String? = null): String {
        val finalPass = passphraseOverride?.trim()?.takeIf { it.isNotEmpty() }
            ?: passphrase.trim().takeIf { it.isNotEmpty() }
            ?: AnShotCrypto.generateStrongPassphrase()
        val curPrimary = serverUrl
        val curFallback = fallbackServerUrl
        val editor = sp.edit()
            .putBoolean("local_host_enabled", true)
            .putBoolean("enabled", true)
            .putString("passphrase", finalPass)
            .putLong("last_seq", 0L)
        if (curPrimary.isNotEmpty() && !LanDiscoveryHelper.isPrivateLanUrl(curPrimary)) {
            if (curFallback.isEmpty()) {
                editor
                    .putString("fallback_server_url", curPrimary)
                    .putString("fallback_access_key", accessKey)
            }
            editor
                .putString("server_url", "")
                .putString("access_key", "")
        }
        editor.commit()
        return finalPass
    }

    fun disableLocalHost() {
        val curPrimary = serverUrl
        val curFallback = fallbackServerUrl
        val editor = sp.edit().putBoolean("local_host_enabled", false)
        var hasRemote = curPrimary.isNotBlank()
        if (!hasRemote && curFallback.isNotBlank()) {
            editor
                .putString("server_url", curFallback)
                .putString("access_key", fallbackAccessKey)
                .putString("fallback_server_url", "")
                .putString("fallback_access_key", "")
                .putLong("last_seq", 0L)
                .putLong("fallback_last_seq", 0L)
            hasRemote = true
        }
        if (!hasRemote) {
            editor.putBoolean("enabled", false)
        }
        editor.commit()
    }

    fun regeneratePassphrase(): String {
        val created = AnShotCrypto.generateStrongPassphrase()
        sp.edit()
            .putString("passphrase", created)
            .putLong("last_seq", 0L)
            .putLong("fallback_last_seq", 0L)
            .commit()
        return created
    }

    fun loadDeduplicatorState(): SyncDeduplicator.PersistedState = SyncDeduplicator.PersistedState(
        lastClipboardDigest = sp.getString("dedup_last_clip_digest", "") ?: "",
        lastClipboardTimestampMs = sp.getLong("dedup_last_clip_ts", 0L),
        lastRemoteWrittenDigest = sp.getString("dedup_last_remote_digest", "") ?: "",
        lastRemoteWrittenAtMs = sp.getLong("dedup_last_remote_at", 0L),
        latestKnownDigest = sp.getString("dedup_latest_known_digest", "") ?: ""
    )

    fun saveDeduplicatorState(state: SyncDeduplicator.PersistedState) {
        sp.edit()
            .putString("dedup_last_clip_digest", state.lastClipboardDigest)
            .putLong("dedup_last_clip_ts", state.lastClipboardTimestampMs)
            .putString("dedup_last_remote_digest", state.lastRemoteWrittenDigest)
            .putLong("dedup_last_remote_at", state.lastRemoteWrittenAtMs)
            .putString("dedup_latest_known_digest", state.latestKnownDigest)
            .apply()
    }

    fun clearPairing() {
        sp.edit()
            .putBoolean("enabled", false)
            .putBoolean("local_host_enabled", false)
            .putString("server_url", "")
            .putString("passphrase", "")
            .putString("access_key", "")
            .putString("fallback_server_url", "")
            .putString("fallback_access_key", "")
            .putLong("last_seq", 0L)
            .putLong("fallback_last_seq", 0L)
            .remove("dedup_last_clip_digest")
            .remove("dedup_last_clip_ts")
            .remove("dedup_last_remote_digest")
            .remove("dedup_last_remote_at")
            .remove("dedup_latest_known_digest")
            .remove("learned_lan_urls")
            .remove("learned_lan_host_name")
            .commit()
    }
}
