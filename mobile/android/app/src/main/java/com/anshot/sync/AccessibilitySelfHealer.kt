package com.anshot.sync

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.provider.Settings
import androidx.core.content.ContextCompat

/**
 * GKD 同款 `WRITE_SECURE_SETTINGS` 无障碍自愈重启引擎：
 *
 * 当用户通过 ADB / Shizuku 一次性授予 `android.permission.WRITE_SECURE_SETTINGS` 后，
 * 若厂商 ROM（ColorOS / HyperOS / OriginOS / HarmonyOS）在后台悄然杀掉无障碍进程造成「开关亮着但服务已死」的僵尸态，
 * 本引擎自动执行「先从 `ENABLED_ACCESSIBILITY_SERVICES` 移除旧项 → 再追加回列表并置 `ACCESSIBILITY_ENABLED=1`」，
 * 触发 Android `AccessibilityManagerService` 200ms 内重新绑定，同时完整保留用户已开启的其他无障碍服务。
 */
internal object AccessibilitySelfHealer {

    private const val MIN_AUTO_HEAL_INTERVAL_MS = 30_000L

    @Volatile
    private var lastAutoHealAtMs: Long = 0L

    fun hasWriteSecureSettingsPermission(context: Context): Boolean =
        ContextCompat.checkSelfPermission(
            context.applicationContext,
            Manifest.permission.WRITE_SECURE_SETTINGS
        ) == PackageManager.PERMISSION_GRANTED

    /**
     * 若已持有 `WRITE_SECURE_SETTINGS` 且当前无障碍服务未连接，自动按冷却节流尝试重启拉活。
     */
    fun tryAutoHealIfNeeded(context: Context, force: Boolean = false): Boolean {
        val appCtx = context.applicationContext
        if (ClipboardAccessibilityService.isConnected) return false
        if (!hasWriteSecureSettingsPermission(appCtx)) return false
        val prefs = SyncPrefs(appCtx)
        if (!prefs.isEnabled || !prefs.isConfigured) return false
        val now = System.currentTimeMillis()
        if (!force && (now - lastAutoHealAtMs) < MIN_AUTO_HEAL_INTERVAL_MS) return false
        lastAutoHealAtMs = now
        return restartAccessibilityService(appCtx)
    }

    /**
     * 主动重启/开启本应用无障碍服务（需已授予 `WRITE_SECURE_SETTINGS`）。
     */
    fun restartAccessibilityService(context: Context): Boolean {
        val appCtx = context.applicationContext
        if (!hasWriteSecureSettingsPermission(appCtx)) return false
        val cr = appCtx.contentResolver
        val fullName = ComponentName(appCtx, ClipboardAccessibilityService::class.java).flattenToString()
        val shortName = ComponentName(appCtx, ClipboardAccessibilityService::class.java).flattenToShortString()
        return runCatching {
            val existing = Settings.Secure.getString(cr, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES).orEmpty()
            val stripped = removeComponentFromEnabledList(existing, fullName, shortName)
            // 先移除旧条目再重新写回，强制系统解除可能已僵死的旧 Binder 绑定
            if (stripped != existing) {
                Settings.Secure.putString(cr, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, stripped)
            }
            val updated = appendComponentToEnabledList(stripped, fullName, shortName)
            Settings.Secure.putString(cr, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, updated)
            Settings.Secure.putInt(cr, Settings.Secure.ACCESSIBILITY_ENABLED, 1)
            true
        }.getOrDefault(false)
    }

    /** 判断系统 `ENABLED_ACCESSIBILITY_SERVICES` 字符串是否包含本服务（同时兼容全路径与 `.Class` 简写）。 */
    fun containsComponentInEnabledList(raw: String, fullName: String, shortName: String): Boolean {
        if (raw.isBlank()) return false
        return raw.split(':').any { token ->
            val t = token.trim()
            t.equals(fullName, ignoreCase = true) || t.equals(shortName, ignoreCase = true)
        }
    }

    /** 安全移除指定组件（保留其余所有其他应用的无障碍服务与原始顺序）。 */
    fun removeComponentFromEnabledList(raw: String, fullName: String, shortName: String): String {
        if (raw.isBlank()) return ""
        return raw.split(':')
            .map { it.trim() }
            .filter {
                it.isNotEmpty() &&
                    !it.equals(fullName, ignoreCase = true) &&
                    !it.equals(shortName, ignoreCase = true)
            }
            .joinToString(":")
    }

    /** 安全追加指定组件到末尾（去重，同时兼容简写与全路径）。 */
    fun appendComponentToEnabledList(raw: String, fullName: String, shortName: String): String {
        val cleaned = removeComponentFromEnabledList(raw, fullName, shortName)
        return if (cleaned.isEmpty()) fullName else "$cleaned:$fullName"
    }
}
