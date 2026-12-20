package com.anshot.sync

import android.Manifest
import android.accessibilityservice.AccessibilityServiceInfo
import android.app.Activity
import android.app.AppOpsManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.Process
import android.provider.Settings
import android.view.accessibility.AccessibilityManager
import androidx.core.content.ContextCompat
import java.util.Locale

/**
 * 后台常驻与自动同步全链路体检中心（吸收 GKD 保活实践，纯 Android 原生 API）：
 *
 * - 准确区分无障碍「运行中 / 开关已亮但被系统挂起(僵尸态) / 未开启」三态；
 * - 检测常驻前台通知、忽略电池优化、悬浮窗焦点增强、`WRITE_SECURE_SETTINGS` 无障碍自愈与 `READ_CLIPBOARD_IN_BACKGROUND` 原生直读；
 * - 针对 OPPO/一加/真我 ColorOS、小米/红米 HyperOS/MIUI、vivo/iQOO OriginOS、华为/荣耀、三星提供厂商自启动直达 Intent。
 */
internal object BackgroundHealthChecker {

    enum class AccessibilityState {
        RUNNING,
        ZOMBIE_ENABLED_NOT_RUNNING,
        DISABLED
    }

    enum class OemFamily {
        XIAOMI,
        OPPO_COLOROS,
        VIVO_ORIGINOS,
        HUAWEI_HONOR,
        SAMSUNG,
        GENERIC
    }

    data class Report(
        val accessibilityState: AccessibilityState,
        val keepAliveEnabled: Boolean,
        val foregroundServiceRunning: Boolean,
        val notificationPermissionGranted: Boolean,
        val batteryOptimizationIgnored: Boolean,
        val overlayPermissionGranted: Boolean,
        val writeSecureSettingsGranted: Boolean,
        val directBgClipboardGranted: Boolean,
        val pendingOutboxCount: Int,
        val oemFamily: OemFamily
    ) {
        val clipboardAutoCaptureReady: Boolean
            get() = accessibilityState == AccessibilityState.RUNNING || directBgClipboardGranted

        val missingEssentialCount: Int
            get() {
                var missing = 0
                if (!batteryOptimizationIgnored) missing++
                if (!clipboardAutoCaptureReady) missing++
                if (!keepAliveEnabled || !notificationPermissionGranted) missing++
                return missing
            }

        val isFullyReady: Boolean
            get() = missingEssentialCount == 0
    }

    fun inspect(context: Context): Report {
        val appCtx = context.applicationContext
        val prefs = SyncPrefs(appCtx)
        val axState = resolveAccessibilityState(appCtx)
        val notifGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(appCtx, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val pm = appCtx.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val batteryIgnored = pm?.isIgnoringBatteryOptimizations(appCtx.packageName) ?: true
        val overlayGranted = Settings.canDrawOverlays(appCtx)
        val writeSecureGranted = AccessibilitySelfHealer.hasWriteSecureSettingsPermission(appCtx)
        val directBgClip = checkDirectBackgroundClipboardOp(appCtx)
        val oem = detectOemFamily(Build.MANUFACTURER.orEmpty(), Build.BRAND.orEmpty())

        return Report(
            accessibilityState = axState,
            keepAliveEnabled = prefs.keepAliveNotification,
            foregroundServiceRunning = SyncForegroundService.isRunning,
            notificationPermissionGranted = notifGranted,
            batteryOptimizationIgnored = batteryIgnored,
            overlayPermissionGranted = overlayGranted,
            writeSecureSettingsGranted = writeSecureGranted,
            directBgClipboardGranted = directBgClip,
            pendingOutboxCount = PendingOutbox.size(),
            oemFamily = oem
        )
    }

    fun resolveAccessibilityState(context: Context): AccessibilityState {
        if (ClipboardAccessibilityService.isConnected) {
            return AccessibilityState.RUNNING
        }
        val appCtx = context.applicationContext
        val fullName = ComponentName(appCtx, ClipboardAccessibilityService::class.java).flattenToString()
        val shortName = ComponentName(appCtx, ClipboardAccessibilityService::class.java).flattenToShortString()

        val am = appCtx.getSystemService(Context.ACCESSIBILITY_SERVICE) as? AccessibilityManager
        val enabledByManager = runCatching {
            am?.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK).orEmpty().any { info ->
                val si = info.resolveInfo?.serviceInfo
                si != null && si.packageName == appCtx.packageName && si.name == ClipboardAccessibilityService::class.java.name
            }
        }.getOrDefault(false)

        val enabledBySettings = runCatching {
            val raw = Settings.Secure.getString(appCtx.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES).orEmpty()
            AccessibilitySelfHealer.containsComponentInEnabledList(raw, fullName, shortName)
        }.getOrDefault(false)

        return if (enabledByManager || enabledBySettings) {
            AccessibilityState.ZOMBIE_ENABLED_NOT_RUNNING
        } else {
            AccessibilityState.DISABLED
        }
    }

    /** 检测是否已通过 ADB / Shizuku 授予 `READ_CLIPBOARD_IN_BACKGROUND` AppOp（零弹窗原生后台读取剪贴板）。 */
    fun checkDirectBackgroundClipboardOp(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return true
        val appOps = context.applicationContext.getSystemService(Context.APP_OPS_SERVICE) as? AppOpsManager
            ?: return false
        return runCatching {
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                @Suppress("DEPRECATION")
                appOps.unsafeCheckOpNoThrow(
                    "android:read_clipboard_in_background",
                    Process.myUid(),
                    context.packageName
                )
            } else {
                AppOpsManager.MODE_IGNORED
            }
            mode == AppOpsManager.MODE_ALLOWED
        }.getOrDefault(false)
    }

    fun detectOemFamily(manufacturer: String, brand: String): OemFamily {
        val combined = "$manufacturer $brand".lowercase(Locale.ROOT)
        return when {
            combined.contains("xiaomi") || combined.contains("redmi") || combined.contains("poco") -> OemFamily.XIAOMI
            combined.contains("oppo") || combined.contains("oneplus") || combined.contains("realme") || combined.contains("oplus") -> OemFamily.OPPO_COLOROS
            combined.contains("vivo") || combined.contains("iqoo") -> OemFamily.VIVO_ORIGINOS
            combined.contains("huawei") || combined.contains("honor") -> OemFamily.HUAWEI_HONOR
            combined.contains("samsung") -> OemFamily.SAMSUNG
            else -> OemFamily.GENERIC
        }
    }

    fun oemDisplayName(context: Context, oem: OemFamily): String = when (oem) {
        OemFamily.XIAOMI -> context.getString(R.string.bg_oem_xiaomi)
        OemFamily.OPPO_COLOROS -> context.getString(R.string.bg_oem_oppo)
        OemFamily.VIVO_ORIGINOS -> context.getString(R.string.bg_oem_vivo)
        OemFamily.HUAWEI_HONOR -> context.getString(R.string.bg_oem_huawei)
        OemFamily.SAMSUNG -> context.getString(R.string.bg_oem_samsung)
        OemFamily.GENERIC -> context.getString(R.string.bg_oem_generic)
    }

    fun oemGuideText(context: Context, oem: OemFamily): String = when (oem) {
        OemFamily.XIAOMI -> context.getString(R.string.bg_oem_guide_xiaomi)
        OemFamily.OPPO_COLOROS -> context.getString(R.string.bg_oem_guide_oppo)
        OemFamily.VIVO_ORIGINOS -> context.getString(R.string.bg_oem_guide_vivo)
        OemFamily.HUAWEI_HONOR -> context.getString(R.string.bg_oem_guide_huawei)
        OemFamily.SAMSUNG -> context.getString(R.string.bg_oem_guide_samsung)
        OemFamily.GENERIC -> context.getString(R.string.bg_oem_guide_generic)
    }

    fun adbPowerSetupCommand(packageName: String): String =
        "adb shell pm grant $packageName android.permission.WRITE_SECURE_SETTINGS && adb shell appops set $packageName READ_CLIPBOARD_IN_BACKGROUND allow"

    fun buildBatteryOptimizationIntent(context: Context): Intent {
        val direct = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
            data = Uri.parse("package:${context.packageName}")
        }
        return if (direct.resolveActivity(context.packageManager) != null) {
            direct
        } else {
            Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
        }
    }

    fun buildOverlayPermissionIntent(context: Context): Intent =
        Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:${context.packageName}"))

    fun buildAppDetailsIntent(context: Context): Intent =
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}"))

    fun openOemBackgroundSettings(activity: Activity, oem: OemFamily): Boolean {
        val candidates: List<Intent> = when (oem) {
            OemFamily.XIAOMI -> listOf(
                Intent().setComponent(ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity")),
                Intent().setComponent(ComponentName("com.miui.powerkeeper", "com.miui.powerkeeper.ui.HiddenAppsConfigActivity"))
                    .putExtra("package_name", activity.packageName)
                    .putExtra("package_label", activity.getString(R.string.app_name))
            )

            OemFamily.OPPO_COLOROS -> listOf(
                Intent().setComponent(ComponentName("com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity")),
                Intent().setComponent(ComponentName("com.oplus.battery", "com.oplus.powermanager.fuelgaue.PowerUsageModelActivity")),
                Intent().setComponent(ComponentName("com.oppo.safe", "com.oppo.safe.permission.startup.StartupAppListActivity"))
            )

            OemFamily.VIVO_ORIGINOS -> listOf(
                Intent().setComponent(ComponentName("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity")),
                Intent().setComponent(ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager"))
            )

            OemFamily.HUAWEI_HONOR -> listOf(
                Intent().setComponent(ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity")),
                Intent().setComponent(ComponentName("com.hihonor.systemmanager", "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity"))
            )

            OemFamily.SAMSUNG -> listOf(
                Intent().setComponent(ComponentName("com.samsung.android.lool", "com.samsung.android.sm.battery.ui.BatteryActivity")),
                Intent().setComponent(ComponentName("com.samsung.android.sm", "com.samsung.android.sm.battery.ui.BatteryActivity"))
            )

            OemFamily.GENERIC -> emptyList()
        }

        for (intent in candidates) {
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (runCatching { activity.startActivity(intent); true }.getOrDefault(false)) {
                return true
            }
        }
        return runCatching {
            activity.startActivity(buildAppDetailsIntent(activity))
            true
        }.getOrDefault(false)
    }
}
