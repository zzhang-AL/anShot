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
        set(value) = sp.edit().putString("device_name", value.trim()).apply()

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

    /** 可选通知栏保活开关（默认关闭，绝不在状态栏常驻图标；仅易杀后台机型按需开启）。 */
    var keepAliveNotification: Boolean
        get() = sp.getBoolean("keep_alive_notification", false)
        set(value) {
            sp.edit().putBoolean("keep_alive_notification", value).commit()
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

    val isConfigured: Boolean
        get() = (serverUrl.isNotBlank() || localHostEnabled) && passphrase.isNotBlank()

    fun applyPairing(cfg: AnShotCrypto.PairingConfig) {
        val normPrimary = AnShotCrypto.normalizeServerUrl(cfg.serverUrl)
        val normFallbackRaw = AnShotCrypto.normalizeServerUrl(cfg.fallbackUrl)
        val normFallback = if (normFallbackRaw.isNotEmpty() && normFallbackRaw != normPrimary) normFallbackRaw else ""
        val normFallbackKey = if (normFallback.isNotEmpty()) cfg.fallbackAccessKey.trim() else ""
        // 单事务同步 commit 落盘，彻底杜绝配对后杀进程/退后台导致的配置丢失
        sp.edit()
            .putBoolean("local_host_enabled", false)
            .putString("server_url", normPrimary)
            .putString("passphrase", cfg.passphrase.trim())
            .putString("access_key", cfg.accessKey.trim())
            .putString("fallback_server_url", normFallback)
            .putString("fallback_access_key", normFallbackKey)
            .putLong("last_seq", 0L)
            .putLong("fallback_last_seq", 0L)
            .putBoolean("enabled", true)
            .commit()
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
        if (curFallback.isEmpty() && curPrimary.isNotEmpty() && !LanDiscoveryHelper.isPrivateLanUrl(curPrimary)) {
            editor
                .putString("fallback_server_url", curPrimary)
                .putString("fallback_access_key", accessKey)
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
            .commit()
    }
}
