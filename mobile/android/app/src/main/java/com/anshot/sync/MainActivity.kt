package com.anshot.sync

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.database.ContentObserver
import android.graphics.Color
import android.graphics.Outline
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.provider.Settings
import android.text.Editable
import android.text.TextUtils
import android.text.TextWatcher
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.recyclerview.widget.DiffUtil
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import java.io.File
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * anShot 同步 · Android 原生旗舰客户端主界面：
 *
 * - 完整 Edge-to-Edge 屏幕适配（含全面屏隐藏小白条的兜底底部安全缓冲、状态栏/挖孔屏/软键盘精准避让、宽屏居中限宽）；
 * - 顶部自研悬浮胶囊轻提示（彻底替代中置黑砖 Snackbar，永不与系统剪贴板提示和输入法打架）；
 * - 完整去重与相册/弹窗防误触，支持卡片置顶收藏同步、长按全文查看、全屏沉浸大图预览与自定义横竖屏自适应扫码。
 */
class MainActivity : AppCompatActivity() {

    companion object {
        // 保护退后台延迟释放 UI 进程时不误杀用户重新点开的新 Activity 实例
        private val activeActivityCount = AtomicInteger(0)
    }

    private enum class FilterTab(val label: String) {
        ALL("全部"),
        TEXT("文字"),
        IMAGE("图片"),
        FAVORITE("置顶收藏")
    }

    private var latestSnapshot: SyncBridgeClient.Snapshot = SyncBridgeClient.Snapshot(
        status = SyncStatus(false, "未连接"),
        items = emptyList(),
        isEnabled = false,
        isConfigured = false,
        serverUrl = "",
        passphrase = "",
        accessKey = "",
        deviceName = "",
        autoWriteClipboard = true,
        keepAliveNotification = false,
        hideFromRecents = false
    )
    private lateinit var rootContainer: FrameLayout
    private lateinit var contentColumn: LinearLayout

    // 视图区域
    private lateinit var onboardingScroll: ScrollView
    private lateinit var workspaceContainer: LinearLayout
    private lateinit var topBar: LinearLayout
    private var updateBadgeDot: View? = null
    private var pendingInstallApk: File? = null
    private var didPromptUpdateThisSession: Boolean = false
    private val updateBadgeListener: (AppUpdateManager.UpdateState) -> Unit = { state ->
        refreshUpdateBadge(state)
    }
    private lateinit var statusPill: LinearLayout
    private lateinit var statusDot: View
    private lateinit var statusText: TextView
    private lateinit var axBanner: LinearLayout
    private lateinit var filterBar: LinearLayout
    private val filterChipViews = LinkedHashMap<FilterTab, TextView>()
    private lateinit var countBadge: TextView
    private lateinit var recyclerView: RecyclerView
    private lateinit var emptyStateBox: LinearLayout
    private lateinit var emptyTitleView: TextView
    private lateinit var emptyDescView: TextView
    private lateinit var emptyShowQRBtn: LinearLayout
    private lateinit var emptyQuickSendBtn: LinearLayout
    private lateinit var composerDock: LinearLayout
    private lateinit var composerInput: EditText
    private lateinit var sendButton: ImageButton
    private lateinit var middleWrap: FrameLayout
    private lateinit var floatingToast: LinearLayout
    private lateinit var floatingToastText: TextView
    private lateinit var adapter: ItemAdapter

    private val toastHandler = Handler(Looper.getMainLooper())
    private var hideToastRunnable: Runnable? = null
    private var releaseUiInBackgroundRunnable: Runnable? = null
    private var killUiProcessAfterDestroy: Boolean = false
    private var stateObserverRegistered: Boolean = false

    private val bridgeIo = ThreadPoolExecutor(
        0,
        1,
        10L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ).apply { allowCoreThreadTimeOut(true) }

    private val stateObserver = object : ContentObserver(Handler(Looper.getMainLooper())) {
        override fun onChange(selfChange: Boolean) {
            renderState()
        }
    }

    private var activeFilter: FilterTab = FilterTab.ALL
    private var axBannerDismissed: Boolean = false
    private var lastStatusBarTopPx: Int = 0
    private var wasImeVisible: Boolean = false
    // 冷启动首次获焦也自动检测一次手机剪贴板（尤其开启「在后台隐藏」UI 进程退出后再次点开 App 时立即同步刚复制的内容）
    private var pendingExternalResumeSync: Boolean = true
    private var suppressNextResumeClipboardSync: Boolean = false

    private val scanLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode != RESULT_OK) return@registerForActivityResult
        val data = result.data ?: return@registerForActivityResult
        if (data.getBooleanExtra(QRScannerActivity.EXTRA_OPEN_MANUAL, false)) {
            openManualConfigSheet()
            return@registerForActivityResult
        }
        val raw = data.getStringExtra(QRScannerActivity.EXTRA_QR_RESULT) ?: return@registerForActivityResult
        applyScannedPairing(raw)
    }

    private val pickImageLauncher = registerForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
        if (uri != null) {
            pushImageViaBridge(uri, isManual = true, fromClipboard = false) { status ->
                when (status) {
                    SyncEngine.PushStatus.SENT -> showFeedback("图片已同步到其他设备")
                    SyncEngine.PushStatus.DUPLICATE -> showFeedback("相同图片已同步，无需重复发送")
                    SyncEngine.PushStatus.OFFLINE -> showFeedback("尚未建立同步连接，请检查开关或网络")
                    SyncEngine.PushStatus.FAILED -> showFeedback("图片同步失败，请检查网络连接")
                }
            }
        }
    }

    private val notifPermLauncher = registerForActivityResult(ActivityResultContracts.RequestPermission()) { _ -> }

    private val installPermLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        val pending = pendingInstallApk
        if (pending != null && pending.isFile && AppUpdateManager.canInstallPackages(this)) {
            pendingInstallApk = null
            launchApkInstaller(pending)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        activeActivityCount.incrementAndGet()
        configureEdgeToEdge()
        latestSnapshot = SyncBridgeClient.fetchSnapshot(this)
        UiKit.applyExcludeFromRecents(this, latestSnapshot.hideFromRecents)
        if (savedInstanceState != null) {
            val savedIdx = savedInstanceState.getInt("active_filter", 0)
            activeFilter = FilterTab.entries.getOrElse(savedIdx) { FilterTab.ALL }
            axBannerDismissed = savedInstanceState.getBoolean("ax_banner_dismissed", false)
        }
        buildContentView()
        if (savedInstanceState != null) {
            val draft = savedInstanceState.getString("composer_draft").orEmpty()
            if (draft.isNotEmpty()) composerInput.setText(draft)
        }

        handleIncomingIntent(intent)
        if (latestSnapshot.isEnabled && latestSnapshot.isConfigured) {
            SyncBridgeClient.startIfNeeded(this)
        }
        renderState()

        AppUpdateManager.pruneStaleApkCache(this)
        toastHandler.postDelayed({
            if (!isFinishing && !isDestroyed) {
                AppUpdateManager.checkForUpdateIfDue(this) { release ->
                    refreshUpdateBadge(AppUpdateManager.currentState)
                    maybePromptAvailableUpdate(release)
                }
            }
        }, 1500L)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putInt("active_filter", activeFilter.ordinal)
        outState.putBoolean("ax_banner_dismissed", axBannerDismissed)
        if (::composerInput.isInitialized) {
            outState.putString("composer_draft", composerInput.text?.toString().orEmpty())
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingIntent(intent)
    }

    override fun onStart() {
        super.onStart()
        killUiProcessAfterDestroy = false
        releaseUiInBackgroundRunnable?.let { toastHandler.removeCallbacks(it) }
        releaseUiInBackgroundRunnable = null
        if (!stateObserverRegistered) {
            stateObserverRegistered = true
            runCatching {
                contentResolver.registerContentObserver(SyncBridgeClient.STATE_URI, false, stateObserver)
            }
        }
        AppUpdateManager.addListener(updateBadgeListener)
        refreshUpdateBadge(AppUpdateManager.currentState)
        renderState()
    }

    override fun onResume() {
        super.onResume()
        UiKit.applyExcludeFromRecents(this, latestSnapshot.hideFromRecents)
        renderState()
    }

    override fun onStop() {
        val snap = SyncBridgeClient.fetchSnapshot(this)
        latestSnapshot = snap
        UiKit.applyExcludeFromRecents(this, snap.hideFromRecents)
        if (stateObserverRegistered) {
            stateObserverRegistered = false
            runCatching { contentResolver.unregisterContentObserver(stateObserver) }
        }
        AppUpdateManager.removeListener(updateBadgeListener)
        pendingExternalResumeSync = !suppressNextResumeClipboardSync

        // 退到后台立刻释放缩略图缓存、RecyclerView 离屏缓存池并通知 :sync 清理闲置连接
        if (!isChangingConfigurations) {
            ThumbnailLoader.clearMemory()
            if (::recyclerView.isInitialized) {
                recyclerView.recycledViewPool.clear()
            }
            SyncBridgeClient.trimRemoteMemory(this)

            // 开启「在后台隐藏」且非跳转相册/扫码/设置/正在下载更新等临时离开时，静置 4 秒后销毁前台 Activity 并退出空载 UI 进程，
            // 让手机后台真正只保留零界面极轻的 :sync 同步进程（0 View / 0 GL mtrack）
            if (snap.hideFromRecents && !suppressNextResumeClipboardSync && !isFinishing && !AppUpdateManager.isBusy && pendingInstallApk == null) {
                releaseUiInBackgroundRunnable?.let { toastHandler.removeCallbacks(it) }
                val task = Runnable {
                    if (!isFinishing && !isDestroyed && !hasWindowFocus() && !AppUpdateManager.isBusy && pendingInstallApk == null) {
                        val fresh = SyncBridgeClient.fetchSnapshot(this)
                        if (fresh.hideFromRecents) {
                            killUiProcessAfterDestroy = true
                            runCatching { finishAndRemoveTask() }.onFailure { finish() }
                        }
                    }
                }
                releaseUiInBackgroundRunnable = task
                toastHandler.postDelayed(task, 4000L)
            }
        }
        super.onStop()
    }

    override fun onDestroy() {
        hideToastRunnable?.let { toastHandler.removeCallbacks(it) }
        releaseUiInBackgroundRunnable?.let { toastHandler.removeCallbacks(it) }
        hideToastRunnable = null
        releaseUiInBackgroundRunnable = null
        if (stateObserverRegistered) {
            stateObserverRegistered = false
            runCatching { contentResolver.unregisterContentObserver(stateObserver) }
        }
        AppUpdateManager.removeListener(updateBadgeListener)
        bridgeIo.shutdownNow()
        val remaining = activeActivityCount.decrementAndGet()
        val shouldKillUiProcess = killUiProcessAfterDestroy && !isChangingConfigurations && remaining <= 0
        super.onDestroy()
        if (shouldKillUiProcess) {
            Handler(Looper.getMainLooper()).postDelayed({
                if (activeActivityCount.get() <= 0) {
                    Process.killProcess(Process.myPid())
                }
            }, 300L)
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus) return
        if (suppressNextResumeClipboardSync) {
            suppressNextResumeClipboardSync = false
            pendingExternalResumeSync = false
            renderState()
            return
        }
        if (pendingExternalResumeSync) {
            pendingExternalResumeSync = false
            val snap = SyncBridgeClient.fetchSnapshot(this)
            latestSnapshot = snap
            if (snap.isEnabled && snap.isConfigured) {
                when (val payload = ClipboardBridge.readRawClipboard(this, skipOwnFileProvider = true)) {
                    is ClipboardBridge.LocalClipboardPayload.Text ->
                        pushTextViaBridge(payload.value, isManual = false, fromClipboard = true, clipTs = payload.clipTimestamp)
                    is ClipboardBridge.LocalClipboardPayload.ImageUri ->
                        pushImageViaBridge(payload.uri, isManual = false, fromClipboard = true, clipTs = payload.clipTimestamp, digest = payload.digest)
                    null -> Unit
                }
            }
        }
        renderState()
    }

    private fun pushTextViaBridge(
        text: String,
        isManual: Boolean,
        fromClipboard: Boolean = false,
        clipTs: Long = 0L,
        onResult: ((SyncEngine.PushStatus) -> Unit)? = null
    ) {
        val appCtx = applicationContext
        bridgeIo.execute {
            val status = SyncBridgeClient.pushTextSync(appCtx, text, isManual, fromClipboard, clipTs)
            if (onResult != null) {
                runOnUiThread {
                    if (!isDestroyed) onResult(status)
                }
            }
        }
    }

    private fun pushImageViaBridge(
        uri: Uri,
        isManual: Boolean,
        fromClipboard: Boolean = false,
        clipTs: Long = 0L,
        digest: String = "",
        onResult: ((SyncEngine.PushStatus) -> Unit)? = null
    ) {
        val appCtx = applicationContext
        bridgeIo.execute {
            // 相册选图或剪贴板 content:// 临时权限绑定在主 UI 进程，跨进程发往 :sync 前先转存至共享 cacheDir 防止 SecurityException
            val staged = if (uri.scheme != "file") {
                runCatching {
                    val dir = File(appCtx.cacheDir, "clip_stage").apply { mkdirs() }
                    val tmp = File(dir, "img_${System.currentTimeMillis()}.bin")
                    appCtx.contentResolver.openInputStream(uri)?.use { input ->
                        tmp.outputStream().use { output -> input.copyTo(output) }
                    }
                    tmp.takeIf { it.exists() && it.length() > 0L }
                }.getOrNull()
            } else {
                null
            }
            val targetUri = staged?.let { Uri.fromFile(it) } ?: uri
            val status = try {
                SyncBridgeClient.pushImageSync(appCtx, targetUri, isManual, fromClipboard, clipTs, digest)
            } finally {
                staged?.let { runCatching { it.delete() } }
            }
            if (onResult != null) {
                runOnUiThread {
                    if (!isDestroyed) onResult(status)
                }
            }
        }
    }

    private fun configureEdgeToEdge() {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        @Suppress("DEPRECATION")
        window.statusBarColor = Color.TRANSPARENT
        @Suppress("DEPRECATION")
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
        }
        val dark = UiKit.isDarkMode(this)
        WindowInsetsControllerCompat(window, window.decorView).apply {
            isAppearanceLightStatusBars = !dark
            isAppearanceLightNavigationBars = !dark
        }
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        when (intent.action) {
            Intent.ACTION_VIEW -> {
                suppressNextResumeClipboardSync = true
                val uri = intent.data?.toString() ?: return
                applyScannedPairing(uri)
            }

            Intent.ACTION_SEND -> {
                suppressNextResumeClipboardSync = true
                val type = intent.type ?: return
                if (!latestSnapshot.isConfigured) {
                    showFeedback("请先扫码配对或开启本机局域网主机")
                    return
                }
                if (type.startsWith("text/")) {
                    val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim().orEmpty()
                    if (sharedText.isNotEmpty()) {
                        pushTextViaBridge(sharedText, isManual = true) { status ->
                            showPushStatusFeedback(status, "已同步到已连接设备")
                        }
                    }
                } else if (type.startsWith("image/")) {
                    @Suppress("DEPRECATION")
                    val uri = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                    if (uri != null) {
                        pushImageViaBridge(uri, isManual = true) { status ->
                            showPushStatusFeedback(status, "图片已同步到已连接设备")
                        }
                    }
                }
            }
        }
    }

    private fun applyScannedPairing(raw: String) {
        val cfg = AnShotCrypto.parsePairingString(raw)
        if (cfg == null) {
            showFeedback("未识别配对二维码，请扫描 anShot 配对二维码")
            return
        }
        val ok = SyncBridgeClient.applyPairing(this, cfg)
        renderState()
        if (ok) {
            showFeedback("配对成功，已开启实时同步")
        } else {
            showFeedback("保存配对配置失败，请重试")
        }
    }

    private fun showPushStatusFeedback(status: SyncEngine.PushStatus, successMsg: String) {
        when (status) {
            SyncEngine.PushStatus.SENT -> showFeedback(successMsg)
            SyncEngine.PushStatus.DUPLICATE -> showFeedback("相同内容已同步，无需重复发送")
            SyncEngine.PushStatus.OFFLINE -> showFeedback("尚未建立同步连接，请检查开关或网络")
            SyncEngine.PushStatus.FAILED -> showFeedback("发送失败，请检查网络连接")
        }
    }

    private fun startQRScanner() {
        suppressNextResumeClipboardSync = true
        scanLauncher.launch(Intent(this, QRScannerActivity::class.java))
    }

    /**
     * 将配对码/口令等敏感配置写入系统剪贴板，同时登记指纹防止被后台自动反向同步进剪贴板记录。
     */
    private fun copyConfigTextLocally(text: String, feedback: String) {
        SyncBridgeClient.markClipboardWritten(this, text)
        ClipboardBridge.writeRemoteText(this, text)
        showFeedback(feedback)
    }

    private fun toggleLocalHostMode(enable: Boolean, openQRAfterEnable: Boolean = false): SyncBridgeClient.Snapshot {
        SyncBridgeClient.setLocalHostEnabled(this, enable)
        renderState()
        val fresh = SyncBridgeClient.fetchSnapshot(this)
        latestSnapshot = fresh
        if (enable) {
            showFeedback(
                if (fresh.localHostLanUrl.isNotEmpty()) {
                    "本机局域网主机已就绪，扫码即可同步"
                } else {
                    "本机主机已开启，连接 Wi-Fi 或热点后可扫码"
                }
            )
            if (openQRAfterEnable) {
                openShareQRSheet()
            }
        } else {
            showFeedback("已关闭本机局域网主机")
        }
        return fresh
    }

    private fun openShareQRSheet() {
        latestSnapshot = SyncBridgeClient.fetchSnapshot(this)
        SyncSheets.showShareQRSheet(
            activity = this,
            initialSnapshot = latestSnapshot,
            onRefreshSnapshot = {
                val snap = SyncBridgeClient.fetchSnapshot(this)
                latestSnapshot = snap
                renderState()
                snap
            },
            onToggleLocalHost = { enable ->
                toggleLocalHostMode(enable, openQRAfterEnable = false)
            },
            onRegeneratePassphrase = {
                SyncBridgeClient.regeneratePassphrase(this)
                renderState()
                SyncBridgeClient.fetchSnapshot(this).also { latestSnapshot = it }
            },
            onOpenManualConfig = { openManualConfigSheet() },
            onCopyText = { text, msg -> copyConfigTextLocally(text, msg) },
            onFeedback = { showFeedback(it) }
        )
    }

    private fun openSettingsSheet(autoStartDownload: AppUpdateManager.ReleaseInfo? = null) {
        latestSnapshot = SyncBridgeClient.fetchSnapshot(this)
        SyncSheets.showSettingsSheet(
            activity = this,
            snapshot = latestSnapshot,
            isAccessibilityEnabled = { isAccessibilityEnabled() },
            onRequestNotificationPermission = {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                    ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                ) {
                    notifPermLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                }
            },
            onBeforeOpenSystemSettings = { suppressNextResumeClipboardSync = true },
            onInstallApk = { apkFile -> requestInstallApk(apkFile) },
            onShowQRCode = { openShareQRSheet() },
            onRescanQR = { startQRScanner() },
            onToggleLocalHost = { enable ->
                toggleLocalHostMode(enable, openQRAfterEnable = enable)
            },
            onOpenManualConfig = { openManualConfigSheet() },
            onStateChanged = { renderState() },
            onFeedback = { showFeedback(it) },
            autoStartDownload = autoStartDownload
        )
    }

    private fun refreshUpdateBadge(state: AppUpdateManager.UpdateState) {
        val hasBadge = state is AppUpdateManager.UpdateState.Available ||
            state is AppUpdateManager.UpdateState.ReadyToInstall
        updateBadgeDot?.visibility = if (hasBadge) View.VISIBLE else View.GONE
    }

    private fun maybePromptAvailableUpdate(release: AppUpdateManager.ReleaseInfo) {
        if (didPromptUpdateThisSession || isFinishing || isDestroyed) return
        if (AppUpdateManager.isReleaseSkipped(this, release)) return
        didPromptUpdateThisSession = true
        val sizePart = AppUpdateManager.formatFileSize(release.apkSizeBytes).let {
            if (it.isNotEmpty()) "（约 $it）" else ""
        }
        MaterialAlertDialogBuilder(this)
            .setTitle("发现新版本 ${release.displayTitle}")
            .setMessage("当前版本 ${AppUpdateManager.currentVersionLabel}，可直接在应用内下载校验并覆盖升级$sizePart。")
            .setPositiveButton("立即更新") { _, _ ->
                openSettingsSheet(autoStartDownload = release)
            }
            .setNegativeButton("稍后再说", null)
            .setNeutralButton("忽略此版本") { _, _ ->
                AppUpdateManager.skipRelease(this, release)
                refreshUpdateBadge(AppUpdateManager.UpdateState.Idle)
            }
            .show()
    }

    private fun requestInstallApk(apkFile: File) {
        if (!apkFile.isFile) {
            showFeedback("安装包不存在，请重新下载")
            return
        }
        if (!AppUpdateManager.canInstallPackages(this)) {
            pendingInstallApk = apkFile
            MaterialAlertDialogBuilder(this)
                .setTitle("允许安装更新")
                .setMessage("请在系统设置中允许「anShot 同步」安装未知应用，开启后将自动继续覆盖安装。")
                .setPositiveButton("前往开启") { _, _ ->
                    suppressNextResumeClipboardSync = true
                    runCatching {
                        installPermLauncher.launch(AppUpdateManager.buildInstallPermissionSettingsIntent(this))
                    }.onFailure {
                        showFeedback("无法打开安装授权页面")
                    }
                }
                .setNegativeButton("取消") { _, _ ->
                    pendingInstallApk = null
                }
                .show()
            return
        }
        launchApkInstaller(apkFile)
    }

    private fun launchApkInstaller(apkFile: File) {
        suppressNextResumeClipboardSync = true
        runCatching {
            startActivity(AppUpdateManager.buildInstallApkIntent(this, apkFile))
        }.onFailure {
            showFeedback("无法调起系统安装器：${it.localizedMessage ?: "请前往发布页手动安装"}")
        }
    }

    private fun openManualConfigSheet() {
        latestSnapshot = SyncBridgeClient.fetchSnapshot(this)
        SyncSheets.showManualConfigSheet(
            activity = this,
            snapshot = latestSnapshot,
            onSaved = { renderState() },
            onCopyText = { text, msg -> copyConfigTextLocally(text, msg) },
            onFeedback = { showFeedback(it) }
        )
    }

    private fun isAccessibilityEnabled(): Boolean {
        val expected = "$packageName/${ClipboardAccessibilityService::class.java.name}"
        val enabledServices = Settings.Secure.getString(contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)
            ?: return false
        return enabledServices.split(':').any { it.equals(expected, ignoreCase = true) }
    }

    /**
     * 清除底部输入框焦点（并按需收起软键盘），避免键盘收起或点击列表后仍滞留蓝色聚焦外框。
     */
    private fun clearComposerFocus(hideKeyboard: Boolean = false) {
        if (::composerInput.isInitialized && composerInput.hasFocus()) {
            composerInput.clearFocus()
            rootContainer.requestFocus()
        }
        if (hideKeyboard && ::composerInput.isInitialized) {
            val imm = getSystemService(INPUT_METHOD_SERVICE) as? InputMethodManager
            imm?.hideSoftInputFromWindow(composerInput.windowToken, 0)
        }
    }

    /**
     * 自研灵动顶部悬浮胶囊轻提示：
     * 精准悬浮于顶栏正中区域（避让下方橙色引导 Banner，不再与横幅文字叠层打架），
     * 附带柔和翠绿成功微标，彻底告别中置黑砖 Snackbar。
     */
    private fun showFeedback(message: String) {
        hideToastRunnable?.let { toastHandler.removeCallbacks(it) }
        floatingToastText.text = message
        val lp = floatingToast.layoutParams as FrameLayout.LayoutParams
        val isLand = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
        val topAnchor = lastStatusBarTopPx + UiKit.dp(this, if (isLand) 6 else 10)
        lp.topMargin = topAnchor
        floatingToast.layoutParams = lp

        floatingToast.animate().cancel()
        if (floatingToast.visibility != View.VISIBLE) {
            floatingToast.alpha = 0f
            floatingToast.translationY = -UiKit.dpF(this, 8f)
            floatingToast.visibility = View.VISIBLE
        }
        floatingToast.animate()
            .alpha(1f)
            .translationY(0f)
            .setDuration(180L)
            .start()

        val hideTask = Runnable {
            floatingToast.animate()
                .alpha(0f)
                .translationY(-UiKit.dpF(this, 6f))
                .setDuration(200L)
                .withEndAction { floatingToast.visibility = View.GONE }
                .start()
        }
        hideToastRunnable = hideTask
        toastHandler.postDelayed(hideTask, 1900L)
    }

    private fun pushCurrentClipboardManually() {
        when (val p = ClipboardBridge.readRawClipboard(this, skipOwnFileProvider = false)) {
            is ClipboardBridge.LocalClipboardPayload.Text -> {
                pushTextViaBridge(p.value, isManual = true, fromClipboard = true, clipTs = p.clipTimestamp) { status ->
                    showPushStatusFeedback(status, "已将手机剪贴板同步发出")
                }
            }
            is ClipboardBridge.LocalClipboardPayload.ImageUri -> {
                pushImageViaBridge(p.uri, isManual = true, fromClipboard = true, clipTs = p.clipTimestamp, digest = p.digest) { status ->
                    showPushStatusFeedback(status, "已将剪贴板图片同步发出")
                }
            }
            null -> showFeedback("当前手机剪贴板为空")
        }
    }

    private fun copyItemToClipboard(item: SyncedItem) {
        if (item.kind == "image" && !item.localImagePath.isNullOrEmpty()) {
            val file = File(item.localImagePath)
            SyncBridgeClient.markClipboardImageWritten(this, file, item.contentDigest)
            ClipboardBridge.writeRemoteImage(this, file, item.contentDigest)
            showFeedback("图片已复制，可直接粘贴")
        } else {
            val text = item.textContent.ifEmpty { item.title }
            SyncBridgeClient.markClipboardWritten(this, text)
            ClipboardBridge.writeRemoteText(this, text)
            showFeedback("已复制到系统剪贴板")
        }
    }

    private fun shareItemImage(item: SyncedItem) {
        val path = item.localImagePath ?: return
        val file = File(path)
        if (!file.exists()) return
        val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        val share = Intent(Intent.ACTION_SEND).apply {
            type = item.imageMime.ifEmpty { "image/jpeg" }
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        suppressNextResumeClipboardSync = true
        startActivity(Intent.createChooser(share, "保存或分享图片"))
    }

    // ==================== 响应式状态渲染 ====================

    private fun renderState() {
        val snap = SyncBridgeClient.fetchSnapshot(this)
        latestSnapshot = snap
        val configured = snap.isConfigured
        onboardingScroll.visibility = if (configured) View.GONE else View.VISIBLE
        workspaceContainer.visibility = if (configured) View.VISIBLE else View.GONE
        if (!configured) return

        val st = snap.status
        val (dotColorRes, pillBgRes, textColorRes, shortLabel) = when {
            !snap.isEnabled -> Quad(R.color.status_offline, R.color.status_offline_soft, R.color.text_secondary, "已暂停")
            snap.localHostEnabled && st.connected -> {
                val peerPart = if (st.peers > 1) " · ${st.peers}台" else ""
                Quad(R.color.status_online, R.color.status_online_soft, R.color.status_online, "本机主机$peerPart")
            }
            st.connected -> {
                val rtt = st.rttMs?.let { " · ${it}ms" }.orEmpty()
                Quad(R.color.status_online, R.color.status_online_soft, R.color.status_online, "已连接$rtt")
            }
            st.label.contains("寻找") -> Quad(R.color.status_warn, R.color.status_warn_soft, R.color.status_warn, "寻找设备…")
            else -> Quad(R.color.status_warn, R.color.status_warn_soft, R.color.status_warn, "连接中…")
        }
        statusDot.background = UiKit.roundedBg(this, UiKit.color(this, dotColorRes), 4f)
        statusPill.background = UiKit.rippleRounded(this, UiKit.color(this, pillBgRes), 99f)
        statusText.text = shortLabel
        statusText.setTextColor(UiKit.color(this, textColorRes))

        val showAx = snap.isEnabled && !axBannerDismissed && !isAccessibilityEnabled()
        axBanner.visibility = if (showAx) View.VISIBLE else View.GONE

        filterChipViews.forEach { (tab, chip) ->
            val selected = tab == activeFilter
            chip.background = UiKit.rippleRounded(
                this,
                UiKit.color(this, if (selected) R.color.brand_accent else R.color.bg_surface),
                99f,
                strokeWidthPx = if (selected) 0 else maxOf(1, UiKit.dp(this, 1)),
                strokeColor = UiKit.color(this, R.color.stroke_subtle)
            )
            chip.setTextColor(UiKit.color(this, if (selected) R.color.brand_on_accent else R.color.text_secondary))
            chip.typeface = if (selected) Typeface.create("sans-serif-medium", Typeface.BOLD) else Typeface.DEFAULT
        }

        val allItems = snap.items
        val filtered = when (activeFilter) {
            FilterTab.ALL -> allItems
            FilterTab.TEXT -> allItems.filter { it.kind != "image" }
            FilterTab.IMAGE -> allItems.filter { it.kind == "image" }
            FilterTab.FAVORITE -> allItems.filter { it.isPinned || it.isFavorite }
        }
        countBadge.text = if (filtered.isEmpty()) "" else "${filtered.size} 条"
        adapter.submitList(filtered)

        val isEmpty = filtered.isEmpty()
        emptyStateBox.visibility = if (isEmpty) View.VISIBLE else View.GONE
        recyclerView.visibility = if (isEmpty) View.GONE else View.VISIBLE
        if (isEmpty) {
            if (allItems.isEmpty()) {
                if (snap.localHostEnabled) {
                    emptyTitleView.text = if (st.peers > 1) "本机主机 · ${st.peers} 台设备在线" else "本机局域网主机已就绪"
                    emptyDescView.text = "点击下方出示二维码，让另一台手机、iPhone 或电脑扫码\n即可免服务器实时互通文字与图片"
                    emptyShowQRBtn.visibility = View.VISIBLE
                } else {
                    emptyTitleView.text = if (st.connected) "同步已就绪" else "等待同步记录"
                    emptyDescView.text = "在任意已配对设备复制文字或截图\n将实时同步并写入手机剪贴板"
                    emptyShowQRBtn.visibility = View.VISIBLE
                }
                emptyQuickSendBtn.visibility = View.VISIBLE
            } else {
                emptyTitleView.text = "当前分类暂无记录"
                emptyDescView.text = "切换到「全部」可查看其余 ${allItems.size} 条已同步内容。"
                emptyShowQRBtn.visibility = View.GONE
                emptyQuickSendBtn.visibility = View.GONE
            }
        }
    }

    private data class Quad<A, B, C, D>(val a: A, val b: B, val c: C, val d: D)

    // ==================== 主界面构建与全面屏安全区适配 ====================

    private fun makeBrandLogoView(sizeDp: Int, cornerDp: Float): View {
        val dark = UiKit.isDarkMode(this)
        val s = UiKit.dp(this, sizeDp)
        val icon = ImageView(this).apply {
            layoutParams = FrameLayout.LayoutParams(s, s)
            setImageResource(R.drawable.ic_brand_badge)
        }
        if (!dark) return icon
        // 深色模式下为深底 Logo 补一圈极细微亮轮廓，避免融入纯黑底板隐身
        return FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(s, s)
            addView(icon)
            foreground = UiKit.roundedBg(
                this@MainActivity,
                Color.TRANSPARENT,
                cornerDp,
                strokeWidthPx = maxOf(1, UiKit.dp(this@MainActivity, 1)),
                strokeColor = Color.parseColor("#28FFFFFF")
            )
        }
    }

    private fun buildContentView() {
        val isLandscape = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
        rootContainer = FrameLayout(this).apply {
            setBackgroundColor(UiKit.color(this@MainActivity, R.color.bg_canvas))
            isFocusable = true
            isFocusableInTouchMode = true
        }

        // 外层全宽铺开，由顶栏/内容区/底栏内部按屏幕宽度自适应居中限宽，根治横屏底栏齐边硬断
        contentColumn = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        }

        onboardingScroll = buildOnboardingView()
        workspaceContainer = buildWorkspaceView()

        contentColumn.addView(onboardingScroll)
        contentColumn.addView(workspaceContainer)
        rootContainer.addView(contentColumn)

        // 顶层灵动悬浮胶囊轻提示（带柔和翠绿成功微标，悬于顶栏正中避开橙色 Banner）
        val dark = UiKit.isDarkMode(this)
        floatingToastText = TextView(this).apply {
            textSize = 13.5f
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setTextColor(if (dark) Color.parseColor("#0F172A") else Color.WHITE)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
        }
        val toastCheckDot = FrameLayout(this).apply {
            val s = UiKit.dp(this@MainActivity, 18)
            layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(this@MainActivity, 8) }
            background = UiKit.roundedBg(this@MainActivity, Color.parseColor(if (dark) "#16A34A" else "#22C55E"), 9f)
            addView(ImageView(this@MainActivity).apply {
                val inner = UiKit.dp(this@MainActivity, 11)
                layoutParams = FrameLayout.LayoutParams(inner, inner, Gravity.CENTER)
                setImageResource(R.drawable.ic_check)
                imageTintList = ColorStateList.valueOf(Color.WHITE)
            })
        }
        floatingToast = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(UiKit.dp(this@MainActivity, 12), UiKit.dp(this@MainActivity, 8), UiKit.dp(this@MainActivity, 16), UiKit.dp(this@MainActivity, 8))
            background = UiKit.roundedBg(
                this@MainActivity,
                if (dark) Color.parseColor("#F2F1F5F9") else Color.parseColor("#EC161E2E"),
                99f
            )
            elevation = UiKit.dpF(this@MainActivity, 10f)
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.CENTER_HORIZONTAL).apply {
                marginStart = UiKit.dp(this@MainActivity, 24)
                marginEnd = UiKit.dp(this@MainActivity, 24)
            }
            addView(toastCheckDot)
            addView(floatingToastText)
            visibility = View.GONE
        }
        rootContainer.addView(floatingToast)

        // 全场景 Edge-to-Edge 安全区适配（含隐藏小白条兜底安全缓冲 + 键盘收起自动清焦）
        ViewCompat.setOnApplyWindowInsetsListener(rootContainer) { _, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            val ime = insets.getInsets(WindowInsetsCompat.Type.ime())
            lastStatusBarTopPx = sys.top

            val imeVisible = ime.bottom > 0
            if (wasImeVisible && !imeVisible) {
                clearComposerFocus()
            }
            wasImeVisible = imeVisible

            val composerMinBottom = if (isLandscape) 14 else 22
            val composerBottom = if (imeVisible) {
                ime.bottom + UiKit.dp(this, if (isLandscape) 6 else 10)
            } else {
                maxOf(sys.bottom + UiKit.dp(this, 10), UiKit.dp(this, composerMinBottom))
            }
            val onboardingBottom = maxOf(maxOf(sys.bottom, ime.bottom) + UiKit.dp(this, 24), UiKit.dp(this, 36))

            onboardingScroll.setPadding(
                sys.left + UiKit.dp(this, 24),
                sys.top + UiKit.dp(this, if (isLandscape) 16 else 28),
                sys.right + UiKit.dp(this, 24),
                onboardingBottom
            )

            topBar.setPadding(
                sys.left,
                sys.top + UiKit.dp(this, if (isLandscape) 6 else 10),
                sys.right,
                UiKit.dp(this, if (isLandscape) 6 else 10)
            )

            middleWrap.setPadding(sys.left, 0, sys.right, 0)

            composerDock.setPadding(
                sys.left,
                0,
                sys.right,
                composerBottom
            )

            insets
        }

        setContentView(rootContainer)
    }

    private fun buildOnboardingView(): ScrollView {
        val wide = resources.configuration.screenWidthDp >= 640
        val innerWidth = if (wide) UiKit.dp(this, 560) else ViewGroup.LayoutParams.MATCH_PARENT
        val inner = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            layoutParams = FrameLayout.LayoutParams(innerWidth, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL)
        }

        inner.addView(UiKit.spaceY(this, 28))

        inner.addView(makeBrandLogoView(sizeDp = 74, cornerDp = 18f).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(this@MainActivity, 74), UiKit.dp(this@MainActivity, 74)).apply {
                bottomMargin = UiKit.dp(this@MainActivity, 18)
            }
            elevation = UiKit.dpF(this@MainActivity, 8f)
        })

        inner.addView(TextView(this).apply {
            text = "anShot 同步"
            textSize = 25f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
            gravity = Gravity.CENTER
        })

        inner.addView(TextView(this).apply {
            text = "跨设备实时互通剪贴板与截图\n手机、iPhone 与 Mac 一端复制，多端粘贴"
            textSize = 14.5f
            setLineSpacing(UiKit.dpF(this@MainActivity, 3f), 1f)
            setTextColor(UiKit.color(this@MainActivity, R.color.text_secondary))
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(this@MainActivity, 12), UiKit.dp(this@MainActivity, 8), UiKit.dp(this@MainActivity, 12), UiKit.dp(this@MainActivity, 28))
        })

        val featureCard = UiKit.makeCard(this, cornerDp = 20f, elevated = true).apply {
            setPadding(UiKit.dp(this@MainActivity, 18), UiKit.dp(this@MainActivity, 16), UiKit.dp(this@MainActivity, 18), UiKit.dp(this@MainActivity, 16))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(this@MainActivity, 24)
            }
        }
        val features = listOf(
            "① 扫一扫即刻加入同步" to "支持扫描 Mac 或另一台手机出示的配对二维码，1 秒完成加密配对",
            "② 无需 Mac 也能独立使用" to "开启「本机局域网主机」或填写自部署服务器，亮出二维码让其他手机/iPhone 扫码直连",
            "③ 全平台端到端加密互通" to "文字、链接、色值与高清图片双向实时同步，自动写入剪贴板"
        )
        features.forEachIndexed { idx, (head, desc) ->
            if (idx > 0) featureCard.addView(UiKit.spaceY(this, 14))
            featureCard.addView(TextView(this).apply {
                text = head
                textSize = 14.5f
                typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
                setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
            })
            featureCard.addView(TextView(this).apply {
                text = desc
                textSize = 13f
                setTextColor(UiKit.color(this@MainActivity, R.color.text_secondary))
                setPadding(0, UiKit.dp(this@MainActivity, 2), 0, 0)
            })
        }
        inner.addView(featureCard)

        inner.addView(
            UiKit.makeActionButton(
                this,
                label = "扫一扫加入同步",
                primary = true,
                iconRes = R.drawable.ic_qr_scan,
                heightDp = 52,
                cornerDp = 16f
            ) { startQRScanner() }.apply {
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            }
        )

        inner.addView(UiKit.spaceY(this, 10))

        inner.addView(
            UiKit.makeActionButton(
                this,
                label = "本机作为局域网主机（免 Mac / 免服务器）",
                primary = false,
                iconRes = R.drawable.ic_wifi_host,
                heightDp = 48,
                cornerDp = 15f
            ) { toggleLocalHostMode(enable = true, openQRAfterEnable = true) }.apply {
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            }
        )

        inner.addView(UiKit.spaceY(this, 10))

        inner.addView(
            UiKit.makeActionButton(
                this,
                label = "手动连接自部署服务器 / 输入配对码",
                primary = false,
                heightDp = 46,
                cornerDp = 15f
            ) { openManualConfigSheet() }.apply {
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            }
        )

        return ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            isFillViewport = true
            clipToPadding = false
            isVerticalScrollBarEnabled = false
            addView(inner)
        }
    }

    private fun buildWorkspaceView(): LinearLayout {
        val isLandscape = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
        val wide = resources.configuration.screenWidthDp >= 640
        val innerColWidth = if (wide) UiKit.dp(this, 600) else ViewGroup.LayoutParams.MATCH_PARENT

        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        }

        // ── ① 轻盈一体化通栏顶栏（宽屏下内部居中限宽 600dp，背景铺满通栏） ──
        topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_HORIZONTAL
            setBackgroundColor(UiKit.color(this@MainActivity, R.color.bg_canvas))
        }
        val topBarInner = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(UiKit.dp(this@MainActivity, 16), 0, UiKit.dp(this@MainActivity, 16), 0)
            layoutParams = LinearLayout.LayoutParams(innerColWidth, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        val brandIcon = makeBrandLogoView(sizeDp = 28, cornerDp = 7f).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(this@MainActivity, 28), UiKit.dp(this@MainActivity, 28)).apply {
                marginEnd = UiKit.dp(this@MainActivity, 9)
            }
        }
        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        titleCol.addView(TextView(this).apply {
            text = "anShot"
            textSize = 19.5f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = UiKit.dp(this@MainActivity, 9)
            }
        })
        statusDot = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(this@MainActivity, 7), UiKit.dp(this@MainActivity, 7)).apply {
                marginEnd = UiKit.dp(this@MainActivity, 6)
            }
        }
        statusText = TextView(this).apply {
            textSize = 12f
            fontFeatureSettings = "tnum"
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        statusPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(UiKit.dp(this@MainActivity, 10), UiKit.dp(this@MainActivity, 5), UiKit.dp(this@MainActivity, 10), UiKit.dp(this@MainActivity, 5))
            addView(statusDot)
            addView(statusText)
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                clearComposerFocus(hideKeyboard = true)
                if (latestSnapshot.isEnabled) {
                    SyncBridgeClient.syncNow(this@MainActivity)
                    showFeedback("已刷新连接与最新记录")
                } else {
                    openSettingsSheet()
                }
            }
        }
        titleCol.addView(statusPill)

        val showQrBtn = UiKit.makeCircleIconButton(
            this, R.drawable.ic_qr_code, "出示配对二维码",
            sizeDp = 38, iconSizeDp = 18,
            fillColor = UiKit.color(this, R.color.bg_surface),
            bordered = true
        ) {
            clearComposerFocus(hideKeyboard = true)
            openShareQRSheet()
        }

        val qrBtn = UiKit.makeCircleIconButton(
            this, R.drawable.ic_qr_scan, "扫码配对",
            sizeDp = 38, iconSizeDp = 18,
            fillColor = UiKit.color(this, R.color.bg_surface),
            bordered = true
        ) {
            clearComposerFocus(hideKeyboard = true)
            startQRScanner()
        }

        val settingsBtn = UiKit.makeCircleIconButton(
            this, R.drawable.ic_settings, "同步设置",
            sizeDp = 38, iconSizeDp = 18,
            fillColor = UiKit.color(this, R.color.bg_surface),
            bordered = true
        ) {
            clearComposerFocus(hideKeyboard = true)
            openSettingsSheet()
        }
        val settingsWrap = FrameLayout(this).apply {
            val s = UiKit.dp(this@MainActivity, 38)
            layoutParams = LinearLayout.LayoutParams(s, s)
            clipChildren = false
            addView(settingsBtn, FrameLayout.LayoutParams(s, s))
            val dotSize = UiKit.dp(this@MainActivity, 8)
            val dot = View(this@MainActivity).apply {
                layoutParams = FrameLayout.LayoutParams(dotSize, dotSize, Gravity.TOP or Gravity.END).apply {
                    topMargin = UiKit.dp(this@MainActivity, 2)
                    marginEnd = UiKit.dp(this@MainActivity, 2)
                }
                background = UiKit.roundedBg(this@MainActivity, UiKit.color(this@MainActivity, R.color.brand_accent), 4f)
                visibility = View.GONE
            }
            updateBadgeDot = dot
            addView(dot)
        }

        topBarInner.addView(brandIcon)
        topBarInner.addView(titleCol)
        topBarInner.addView(showQrBtn)
        topBarInner.addView(UiKit.spaceX(this, 8))
        topBarInner.addView(qrBtn)
        topBarInner.addView(UiKit.spaceX(this, 8))
        topBarInner.addView(settingsWrap)
        topBar.addView(topBarInner)
        col.addView(topBar)

        // 中间主体区（横屏居中限宽 600dp，竖屏铺满）
        middleWrap = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        }
        val middleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = FrameLayout.LayoutParams(innerColWidth, ViewGroup.LayoutParams.MATCH_PARENT, Gravity.CENTER_HORIZONTAL)
        }

        // ── ② 精致可关闭的无障碍引导横幅（整条可点，右侧独立大热区关闭键，去掉紧挨的冗余右箭头防误触） ──
        axBanner = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(
                UiKit.dp(this@MainActivity, 12),
                UiKit.dp(this@MainActivity, if (isLandscape) 6 else 9),
                UiKit.dp(this@MainActivity, 6),
                UiKit.dp(this@MainActivity, if (isLandscape) 6 else 9)
            )
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginStart = UiKit.dp(this@MainActivity, 16)
                marginEnd = UiKit.dp(this@MainActivity, 16)
                bottomMargin = UiKit.dp(this@MainActivity, if (isLandscape) 5 else 8)
            }
            background = UiKit.rippleRounded(
                this@MainActivity,
                UiKit.color(this@MainActivity, R.color.status_warn_soft),
                14f
            )
            addView(ImageView(this@MainActivity).apply {
                val s = UiKit.dp(this@MainActivity, 16)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(this@MainActivity, 8) }
                setImageResource(R.drawable.ic_bolt)
                imageTintList = ColorStateList.valueOf(UiKit.color(this@MainActivity, R.color.status_warn))
            })
            addView(TextView(this@MainActivity).apply {
                text = "开启「后台自动接管」，其他应用复制即同步"
                textSize = 12.5f
                typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
                setTextColor(UiKit.color(this@MainActivity, R.color.status_warn))
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                    marginEnd = UiKit.dp(this@MainActivity, 8)
                }
            })
            addView(
                UiKit.makeCircleIconButton(
                    this@MainActivity,
                    iconRes = R.drawable.ic_close,
                    contentDesc = "暂不提醒",
                    sizeDp = 32,
                    iconSizeDp = 14,
                    fillColor = Color.TRANSPARENT,
                    tintColor = UiKit.color(this@MainActivity, R.color.status_warn)
                ) {
                    axBannerDismissed = true
                    axBanner.visibility = View.GONE
                }
            )
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                clearComposerFocus(hideKeyboard = true)
                suppressNextResumeClipboardSync = true
                runCatching { startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
            }
        }
        middleCol.addView(axBanner)

        // ── ③ 分段筛选胶囊条（横屏紧凑垂直间距，扩大列表视口） ──
        filterBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(
                UiKit.dp(this@MainActivity, 16),
                UiKit.dp(this@MainActivity, if (isLandscape) 0 else 2),
                UiKit.dp(this@MainActivity, 16),
                UiKit.dp(this@MainActivity, if (isLandscape) 6 else 10)
            )
        }
        val chipsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        FilterTab.entries.forEachIndexed { idx, tab ->
            if (idx > 0) chipsRow.addView(UiKit.spaceX(this, 8))
            val chip = TextView(this).apply {
                text = tab.label
                textSize = 13f
                setPadding(
                    UiKit.dp(this@MainActivity, 15),
                    UiKit.dp(this@MainActivity, if (isLandscape) 5 else 7),
                    UiKit.dp(this@MainActivity, 15),
                    UiKit.dp(this@MainActivity, if (isLandscape) 5 else 7)
                )
                setOnClickListener {
                    it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    clearComposerFocus(hideKeyboard = true)
                    if (activeFilter != tab) {
                        activeFilter = tab
                        renderState()
                    }
                }
            }
            filterChipViews[tab] = chip
            chipsRow.addView(chip)
        }
        val chipScroller = HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            addView(chipsRow)
        }
        countBadge = TextView(this).apply {
            textSize = 12f
            fontFeatureSettings = "tnum"
            setTextColor(UiKit.color(this@MainActivity, R.color.text_tertiary))
            setPadding(UiKit.dp(this@MainActivity, 12), 0, 0, 0)
        }
        filterBar.addView(chipScroller)
        filterBar.addView(countBadge)
        middleCol.addView(filterBar)

        // ── ④ 主内容舞台：历史卡片列表 + 轻盈行动空状态 ──
        val stage = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        }

        adapter = ItemAdapter(
            onCopy = { item ->
                clearComposerFocus(hideKeyboard = true)
                copyItemToClipboard(item)
            },
            onToggleFavorite = { item ->
                clearComposerFocus(hideKeyboard = true)
                val isFav = SyncBridgeClient.togglePin(this, item.id)
                renderState()
                showFeedback(if (isFav) "已置顶收藏并同步" else "已取消置顶收藏")
            },
            onInspectText = { item ->
                clearComposerFocus(hideKeyboard = true)
                SyncSheets.showTextDetailSheet(
                    activity = this,
                    item = item,
                    onCopyAll = { copyItemToClipboard(item) },
                    onShareText = {
                        suppressNextResumeClipboardSync = true
                        val share = Intent(Intent.ACTION_SEND).apply {
                            type = "text/plain"
                            putExtra(Intent.EXTRA_TEXT, item.textContent.ifEmpty { item.title })
                        }
                        startActivity(Intent.createChooser(share, "分享文本"))
                    }
                )
            },
            onPreviewImage = { item ->
                clearComposerFocus(hideKeyboard = true)
                SyncSheets.showImagePreview(
                    activity = this,
                    item = item,
                    onCopyImage = { copyItemToClipboard(item) },
                    onShareImage = { shareItemImage(item) }
                )
            },
            onOpenLink = { url ->
                clearComposerFocus(hideKeyboard = true)
                suppressNextResumeClipboardSync = true
                runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                    .onFailure { showFeedback("无法打开该链接") }
            },
            onShareImage = { item ->
                clearComposerFocus(hideKeyboard = true)
                shareItemImage(item)
            },
            onDelete = { item ->
                clearComposerFocus(hideKeyboard = true)
                MaterialAlertDialogBuilder(this)
                    .setTitle("删除该条同步记录？")
                    .setMessage("将同时从本机与已配对设备的同步记录中移除。")
                    .setPositiveButton("删除") { _, _ ->
                        SyncBridgeClient.deleteItem(this, item.id)
                        renderState()
                        showFeedback("已删除该条记录")
                    }
                    .setNegativeButton("取消", null)
                    .show()
            }
        )

        recyclerView = RecyclerView(this).apply {
            layoutManager = LinearLayoutManager(this@MainActivity)
            adapter = this@MainActivity.adapter
            clipToPadding = false
            setPadding(UiKit.dp(this@MainActivity, 16), UiKit.dp(this@MainActivity, 2), UiKit.dp(this@MainActivity, 16), UiKit.dp(this@MainActivity, 16))
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            addOnScrollListener(object : RecyclerView.OnScrollListener() {
                override fun onScrollStateChanged(recyclerView: RecyclerView, newState: Int) {
                    if (newState == RecyclerView.SCROLL_STATE_DRAGGING) {
                        clearComposerFocus(hideKeyboard = true)
                    }
                }
            })
        }

        emptyStateBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(this@MainActivity, 32), UiKit.dp(this@MainActivity, 24), UiKit.dp(this@MainActivity, 32), UiKit.dp(this@MainActivity, 36))
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        }
        // 柔和品牌淡蓝光晕托底徽章
        val emptyIconWrap = FrameLayout(this).apply {
            val s = UiKit.dp(this@MainActivity, 72)
            layoutParams = LinearLayout.LayoutParams(s, s).apply { bottomMargin = UiKit.dp(this@MainActivity, 16) }
            background = UiKit.roundedBg(this@MainActivity, UiKit.color(this@MainActivity, R.color.brand_accent_soft), 24f)
            addView(ImageView(this@MainActivity).apply {
                val innerS = UiKit.dp(this@MainActivity, 34)
                layoutParams = FrameLayout.LayoutParams(innerS, innerS, Gravity.CENTER)
                setImageResource(R.drawable.ic_sync_tile)
                imageTintList = ColorStateList.valueOf(UiKit.color(this@MainActivity, R.color.brand_accent))
            })
        }
        emptyTitleView = TextView(this).apply {
            textSize = 16.5f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
            gravity = Gravity.CENTER
        }
        emptyDescView = TextView(this).apply {
            textSize = 13.5f
            setLineSpacing(UiKit.dpF(this@MainActivity, 3.5f), 1f)
            setTextColor(UiKit.color(this@MainActivity, R.color.text_secondary))
            gravity = Gravity.CENTER
            setPadding(0, UiKit.dp(this@MainActivity, 6), 0, UiKit.dp(this@MainActivity, 20))
        }
        emptyShowQRBtn = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            isClickable = true
            isFocusable = true
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(this@MainActivity, 10)
            }
            setPadding(UiKit.dp(this@MainActivity, 18), UiKit.dp(this@MainActivity, 11), UiKit.dp(this@MainActivity, 18), UiKit.dp(this@MainActivity, 11))
            background = UiKit.rippleRounded(
                this@MainActivity,
                UiKit.color(this@MainActivity, R.color.brand_accent),
                99f
            )
            addView(ImageView(this@MainActivity).apply {
                val s = UiKit.dp(this@MainActivity, 17)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(this@MainActivity, 7) }
                setImageResource(R.drawable.ic_qr_code)
                imageTintList = ColorStateList.valueOf(UiKit.color(this@MainActivity, R.color.brand_on_accent))
            })
            addView(TextView(this@MainActivity).apply {
                text = "出示配对二维码"
                textSize = 13.5f
                typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
                setTextColor(UiKit.color(this@MainActivity, R.color.brand_on_accent))
            })
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                clearComposerFocus(hideKeyboard = true)
                openShareQRSheet()
            }
        }
        emptyQuickSendBtn = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            isClickable = true
            isFocusable = true
            setPadding(UiKit.dp(this@MainActivity, 18), UiKit.dp(this@MainActivity, 11), UiKit.dp(this@MainActivity, 18), UiKit.dp(this@MainActivity, 11))
            background = UiKit.rippleRounded(
                this@MainActivity,
                UiKit.color(this@MainActivity, R.color.brand_accent_soft),
                99f
            )
            addView(ImageView(this@MainActivity).apply {
                val s = UiKit.dp(this@MainActivity, 17)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(this@MainActivity, 7) }
                setImageResource(R.drawable.ic_clipboard_send)
                imageTintList = ColorStateList.valueOf(UiKit.color(this@MainActivity, R.color.brand_accent))
            })
            addView(TextView(this@MainActivity).apply {
                text = "发送当前剪贴板"
                textSize = 13.5f
                typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
                setTextColor(UiKit.color(this@MainActivity, R.color.brand_accent))
            })
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                clearComposerFocus(hideKeyboard = true)
                pushCurrentClipboardManually()
            }
        }
        emptyStateBox.addView(emptyIconWrap)
        emptyStateBox.addView(emptyTitleView)
        emptyStateBox.addView(emptyDescView)
        emptyStateBox.addView(emptyShowQRBtn)
        emptyStateBox.addView(emptyQuickSendBtn)

        stage.addView(recyclerView)
        stage.addView(emptyStateBox)
        middleCol.addView(stage)
        middleWrap.addView(middleCol)
        col.addView(middleWrap)

        // ── ⑤ 通栏沉浸式底部快捷输入栏（全宽纯白/深灰底板 + 内部居中限宽 600dp，彻底告别横屏齐边硬断） ──
        composerDock = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setBackgroundColor(UiKit.color(this@MainActivity, R.color.bg_composer))
            elevation = UiKit.dpF(this@MainActivity, 6f)
        }
        composerDock.addView(View(this).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, maxOf(1, UiKit.dp(this@MainActivity, 1)))
            setBackgroundColor(UiKit.color(this@MainActivity, R.color.stroke_subtle))
        })
        val composerRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.BOTTOM
            setPadding(
                UiKit.dp(this@MainActivity, 14),
                UiKit.dp(this@MainActivity, if (isLandscape) 7 else 10),
                UiKit.dp(this@MainActivity, 14),
                0
            )
            layoutParams = LinearLayout.LayoutParams(innerColWidth, ViewGroup.LayoutParams.WRAP_CONTENT)
        }

        val pushClipBtn = UiKit.makeCircleIconButton(
            this,
            iconRes = R.drawable.ic_clipboard_send,
            contentDesc = "发送当前剪贴板",
            sizeDp = 40,
            iconSizeDp = 20,
            fillColor = UiKit.color(this, R.color.bg_surface_variant),
            tintColor = UiKit.color(this, R.color.text_primary)
        ) {
            clearComposerFocus(hideKeyboard = true)
            pushCurrentClipboardManually()
        }

        val pickImgBtn = UiKit.makeCircleIconButton(
            this,
            iconRes = R.drawable.ic_image_add,
            contentDesc = "选择图片同步发送",
            sizeDp = 40,
            iconSizeDp = 20,
            fillColor = UiKit.color(this, R.color.bg_surface_variant),
            tintColor = UiKit.color(this, R.color.text_primary)
        ) {
            clearComposerFocus(hideKeyboard = true)
            suppressNextResumeClipboardSync = true
            pickImageLauncher.launch("image/*")
        }

        fun applyComposerFocusVisual(focused: Boolean) {
            composerInput.background = if (focused) {
                UiKit.roundedBg(
                    this,
                    UiKit.color(this, R.color.bg_surface),
                    20f,
                    strokeWidthPx = maxOf(2, UiKit.dp(this, 1) + 1),
                    strokeColor = UiKit.color(this, R.color.brand_accent)
                )
            } else {
                UiKit.roundedBg(
                    this,
                    UiKit.color(this, R.color.bg_surface_variant),
                    20f
                )
            }
        }

        composerInput = EditText(this).apply {
            hint = "发送文字到其他设备…"
            setHintTextColor(UiKit.color(this@MainActivity, R.color.text_tertiary))
            setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
            textSize = 15f
            minHeight = UiKit.dp(this@MainActivity, 40)
            maxLines = 4
            imeOptions = EditorInfo.IME_ACTION_SEND
            setPadding(UiKit.dp(this@MainActivity, 14), UiKit.dp(this@MainActivity, 9), UiKit.dp(this@MainActivity, 14), UiKit.dp(this@MainActivity, 9))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = UiKit.dp(this@MainActivity, 8)
                marginEnd = UiKit.dp(this@MainActivity, 8)
            }
            setOnFocusChangeListener { _, hasFocus -> applyComposerFocusVisual(hasFocus) }
            setOnEditorActionListener { _, actionId, _ ->
                if (actionId == EditorInfo.IME_ACTION_SEND) {
                    sendComposerText()
                    true
                } else {
                    false
                }
            }
        }
        applyComposerFocusVisual(false)

        fun updateSendButtonState(hasText: Boolean) {
            sendButton.background = UiKit.rippleRounded(
                this,
                UiKit.color(this, if (hasText) R.color.brand_accent else R.color.bg_surface_variant),
                20f
            )
            sendButton.imageTintList = ColorStateList.valueOf(
                UiKit.color(this, if (hasText) R.color.brand_on_accent else R.color.text_tertiary)
            )
        }

        sendButton = UiKit.makeCircleIconButton(
            this,
            iconRes = R.drawable.ic_send_arrow,
            contentDesc = "发送文本",
            sizeDp = 40,
            iconSizeDp = 20,
            fillColor = UiKit.color(this, R.color.bg_surface_variant),
            tintColor = UiKit.color(this, R.color.text_tertiary)
        ) { sendComposerText() }
        updateSendButtonState(false)

        composerInput.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                updateSendButtonState(!s.isNullOrBlank())
            }
        })

        composerRow.addView(pushClipBtn)
        composerRow.addView(UiKit.spaceX(this, 6))
        composerRow.addView(pickImgBtn)
        composerRow.addView(composerInput)
        composerRow.addView(sendButton)
        composerDock.addView(composerRow)
        col.addView(composerDock)

        return col
    }

    private fun sendComposerText() {
        val text = composerInput.text?.toString()?.trim().orEmpty()
        if (text.isEmpty()) {
            showFeedback("输入文字，或点左侧图标发送剪贴板")
            return
        }
        pushTextViaBridge(text, isManual = true) { status ->
            if (status == SyncEngine.PushStatus.SENT || status == SyncEngine.PushStatus.DUPLICATE) {
                composerInput.setText("")
            }
            renderState()
            showPushStatusFeedback(status, "已同步发出")
        }
    }

    // ==================== 旗舰剪贴板卡片列表（统一操作材质 + 设备图标 + 置顶收藏 + 零重复文案） ====================

    private inner class ItemAdapter(
        private val onCopy: (SyncedItem) -> Unit,
        private val onToggleFavorite: (SyncedItem) -> Unit,
        private val onInspectText: (SyncedItem) -> Unit,
        private val onPreviewImage: (SyncedItem) -> Unit,
        private val onOpenLink: (String) -> Unit,
        private val onShareImage: (SyncedItem) -> Unit,
        private val onDelete: (SyncedItem) -> Unit
    ) : RecyclerView.Adapter<ItemAdapter.VH>() {

        private var data: List<SyncedItem> = emptyList()

        fun submitList(newData: List<SyncedItem>) {
            val old = data
            val diff = DiffUtil.calculateDiff(object : DiffUtil.Callback() {
                override fun getOldListSize(): Int = old.size
                override fun getNewListSize(): Int = newData.size
                override fun areItemsTheSame(o: Int, n: Int): Boolean = old[o].id == newData[n].id
                override fun areContentsTheSame(o: Int, n: Int): Boolean = old[o] == newData[n]
            })
            data = newData
            diff.dispatchUpdatesTo(this)
        }

        inner class VH(
            val card: LinearLayout,
            val sourcePill: LinearLayout,
            val sourceIcon: ImageView,
            val sourceLabel: TextView,
            val pinBadge: TextView,
            val timeView: TextView,
            val colorRow: LinearLayout,
            val colorSwatch: View,
            val colorLabel: TextView,
            val bodyView: TextView,
            val imageFrame: FrameLayout,
            val imageView: ImageView,
            val metaDetailView: TextView,
            val favBtn: ImageButton,
            val openLinkBtn: ImageButton,
            val shareBtn: ImageButton,
            val copyBtn: ImageButton,
            val deleteBtn: ImageButton
        ) : RecyclerView.ViewHolder(card)

        override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): VH {
            val ctx = parent.context
            val card = UiKit.makeCard(ctx, cornerDp = 18f, clickable = true, elevated = true).apply {
                setPadding(UiKit.dp(ctx, 16), UiKit.dp(ctx, 14), UiKit.dp(ctx, 16), UiKit.dp(ctx, 10))
                layoutParams = RecyclerView.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                    bottomMargin = UiKit.dp(ctx, 10)
                }
            }

            // 顶行：带设备图标的来源徽标 + 置顶星标 + 相对时间
            val metaRow = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            val sourceIcon = ImageView(ctx).apply {
                val s = UiKit.dp(ctx, 13)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(ctx, 5) }
            }
            val sourceLabel = TextView(ctx).apply {
                textSize = 11.5f
                typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
            }
            val sourcePill = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(UiKit.dp(ctx, 8), UiKit.dp(ctx, 4), UiKit.dp(ctx, 9), UiKit.dp(ctx, 4))
                addView(sourceIcon)
                addView(sourceLabel)
            }
            val pinBadge = TextView(ctx).apply {
                textSize = 11f
                typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
                setTextColor(UiKit.color(ctx, R.color.star_active))
                setPadding(UiKit.dp(ctx, 8), UiKit.dp(ctx, 3), UiKit.dp(ctx, 8), UiKit.dp(ctx, 3))
                background = UiKit.roundedBg(ctx, UiKit.color(ctx, R.color.star_active_soft), 99f)
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                    marginStart = UiKit.dp(ctx, 6)
                }
                visibility = View.GONE
            }
            val timeView = TextView(ctx).apply {
                textSize = 11.5f
                fontFeatureSettings = "tnum"
                setTextColor(UiKit.color(ctx, R.color.text_tertiary))
                gravity = Gravity.END
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
            metaRow.addView(sourcePill)
            metaRow.addView(pinBadge)
            metaRow.addView(timeView)

            // 色值预览行
            val colorRow = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(0, UiKit.dp(ctx, 10), 0, UiKit.dp(ctx, 4))
                visibility = View.GONE
            }
            val colorSwatch = View(ctx).apply {
                val s = UiKit.dp(ctx, 30)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(ctx, 10) }
            }
            val colorLabel = TextView(ctx).apply {
                textSize = 16f
                typeface = Typeface.MONOSPACE
                setTextColor(UiKit.color(ctx, R.color.text_primary))
            }
            colorRow.addView(colorSwatch)
            colorRow.addView(colorLabel)

            // 主体文本 / 链接
            val bodyView = TextView(ctx).apply {
                textSize = 15f
                setLineSpacing(UiKit.dpF(ctx, 3.5f), 1f)
                setTextColor(UiKit.color(ctx, R.color.text_primary))
                setPadding(0, UiKit.dp(ctx, 10), 0, UiKit.dp(ctx, 4))
                maxLines = 5
                ellipsize = TextUtils.TruncateAt.END
            }

            // 圆角自适应图片容器
            val imageFrame = FrameLayout(ctx).apply {
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                    topMargin = UiKit.dp(ctx, 10)
                    bottomMargin = UiKit.dp(ctx, 4)
                }
                background = UiKit.roundedBg(ctx, UiKit.color(ctx, R.color.bg_surface_variant), 14f)
                clipToOutline = true
                outlineProvider = object : ViewOutlineProvider() {
                    override fun getOutline(view: View, outline: Outline) {
                        outline.setRoundRect(0, 0, view.width, view.height, UiKit.dpF(ctx, 14f))
                    }
                }
                visibility = View.GONE
            }
            val imageView = ImageView(ctx).apply {
                layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                adjustViewBounds = true
                minimumHeight = UiKit.dp(ctx, 88)
                maxHeight = UiKit.dp(ctx, 224)
                scaleType = ImageView.ScaleType.FIT_CENTER
            }
            imageFrame.addView(imageView)

            // 底部极简克制操作行：左侧真实元数据，右侧统一透明圆热区线性图标（右缘与时间对齐）
            val actionRow = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(0, UiKit.dp(ctx, 6), 0, 0)
            }
            val metaDetailView = TextView(ctx).apply {
                textSize = 11.5f
                fontFeatureSettings = "tnum"
                setTextColor(UiKit.color(ctx, R.color.text_tertiary))
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
            fun cardActionIcon(iconRes: Int, desc: String, tintRes: Int): ImageButton =
                UiKit.makeCircleIconButton(
                    ctx, iconRes, desc,
                    sizeDp = 34, iconSizeDp = 17,
                    fillColor = Color.TRANSPARENT,
                    tintColor = UiKit.color(ctx, tintRes)
                ) {}

            val favBtn = cardActionIcon(R.drawable.ic_star_outline, "置顶收藏", R.color.text_tertiary)
            val openLinkBtn = cardActionIcon(R.drawable.ic_open_link, "打开链接", R.color.brand_accent)
            val shareBtn = cardActionIcon(R.drawable.ic_share, "保存或分享", R.color.text_secondary)
            val copyBtn = cardActionIcon(R.drawable.ic_copy, "复制", R.color.text_secondary)
            val deleteBtn = cardActionIcon(R.drawable.ic_delete, "删除", R.color.text_tertiary).apply {
                // 视觉右边缘向右侧略作 6dp 补偿对齐右上角时间文字
                (layoutParams as LinearLayout.LayoutParams).marginEnd = -UiKit.dp(ctx, 6)
            }

            actionRow.addView(metaDetailView)
            actionRow.addView(favBtn)
            actionRow.addView(openLinkBtn)
            actionRow.addView(shareBtn)
            actionRow.addView(copyBtn)
            actionRow.addView(UiKit.spaceX(ctx, 4))
            actionRow.addView(deleteBtn)

            card.addView(metaRow)
            card.addView(colorRow)
            card.addView(bodyView)
            card.addView(imageFrame)
            card.addView(actionRow)

            return VH(
                card, sourcePill, sourceIcon, sourceLabel, pinBadge, timeView,
                colorRow, colorSwatch, colorLabel,
                bodyView, imageFrame, imageView,
                metaDetailView, favBtn, openLinkBtn, shareBtn, copyBtn, deleteBtn
            )
        }

        override fun getItemCount(): Int = data.size

        override fun onBindViewHolder(holder: VH, position: Int) {
            val item = data[position]
            val ctx = holder.card.context

            // 设备来源语义区分（本机显示「本机」，远端按手机/电脑自动匹配图标与淡蓝胶囊）
            val isLocalDevice = item.sourceAppName.equals(latestSnapshot.deviceName, ignoreCase = true) ||
                item.sourceAppName.contains(Build.MODEL, ignoreCase = true)
            if (isLocalDevice) {
                holder.sourceIcon.setImageResource(R.drawable.ic_phone_mini)
                holder.sourceIcon.imageTintList = ColorStateList.valueOf(UiKit.color(ctx, R.color.text_secondary))
                holder.sourceLabel.text = "本机"
                holder.sourceLabel.setTextColor(UiKit.color(ctx, R.color.text_secondary))
                holder.sourcePill.background = UiKit.roundedBg(ctx, UiKit.color(ctx, R.color.bg_surface_variant), 99f)
            } else {
                val srcName = item.sourceAppName.ifEmpty { "远端设备" }
                val lowerSrc = srcName.lowercase()
                val looksLikePhone = lowerSrc.contains("iphone") ||
                    lowerSrc.contains("ipad") ||
                    lowerSrc.contains("android") ||
                    lowerSrc.contains("pixel") ||
                    lowerSrc.contains("xiaomi") ||
                    lowerSrc.contains("redmi") ||
                    lowerSrc.contains("huawei") ||
                    lowerSrc.contains("honor") ||
                    lowerSrc.contains("oppo") ||
                    lowerSrc.contains("vivo") ||
                    lowerSrc.contains("oneplus") ||
                    lowerSrc.contains("samsung") ||
                    lowerSrc.contains("realme") ||
                    lowerSrc.contains("phone")
                holder.sourceIcon.setImageResource(if (looksLikePhone) R.drawable.ic_phone_mini else R.drawable.ic_laptop_mini)
                holder.sourceIcon.imageTintList = ColorStateList.valueOf(UiKit.color(ctx, R.color.brand_accent))
                holder.sourceLabel.text = srcName
                holder.sourceLabel.setTextColor(UiKit.color(ctx, R.color.brand_accent))
                holder.sourcePill.background = UiKit.roundedBg(ctx, UiKit.color(ctx, R.color.brand_accent_soft), 99f)
            }

            holder.timeView.text = UiKit.formatRelativeTime(item.lastUsedAtMs.takeIf { it > 0 } ?: item.createdAtMs)

            val starred = item.isPinned || item.isFavorite
            if (starred) {
                holder.pinBadge.text = "已置顶"
                holder.pinBadge.visibility = View.VISIBLE
                holder.favBtn.setImageResource(R.drawable.ic_star_filled)
                holder.favBtn.imageTintList = ColorStateList.valueOf(UiKit.color(ctx, R.color.star_active))
            } else {
                holder.pinBadge.visibility = View.GONE
                holder.favBtn.setImageResource(R.drawable.ic_star_outline)
                holder.favBtn.imageTintList = ColorStateList.valueOf(UiKit.color(ctx, R.color.text_tertiary))
            }

            holder.colorRow.visibility = View.GONE
            holder.bodyView.visibility = View.GONE
            holder.imageFrame.visibility = View.GONE
            holder.openLinkBtn.visibility = View.GONE
            holder.shareBtn.visibility = View.GONE

            val rawText = item.textContent.ifEmpty { item.title }
            val parsedColor = if (item.kind == "color" || item.colorHex.startsWith("#")) {
                runCatching { Color.parseColor(item.colorHex.ifEmpty { rawText.trim() }) }.getOrNull()
            } else {
                null
            }
            val isLink = item.kind == "link" ||
                rawText.startsWith("http://", ignoreCase = true) ||
                rawText.startsWith("https://", ignoreCase = true)

            when {
                item.kind == "image" -> {
                    holder.metaDetailView.text = item.title.ifEmpty { "图片" }
                    val path = item.localImagePath
                    if (!path.isNullOrEmpty() && File(path).exists()) {
                        holder.imageFrame.visibility = View.VISIBLE
                        holder.shareBtn.visibility = View.VISIBLE
                        val reqW = ctx.resources.displayMetrics.widthPixels
                        val reqH = UiKit.dp(ctx, 224)
                        ThumbnailLoader.load(path, holder.imageView, reqW, reqH)
                        holder.imageFrame.setOnClickListener {
                            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                            onPreviewImage(item)
                        }
                    } else {
                        holder.bodyView.visibility = View.VISIBLE
                        holder.bodyView.setTextColor(UiKit.color(ctx, R.color.text_secondary))
                        holder.bodyView.text = "正在加载同步图片…"
                    }
                }

                parsedColor != null -> {
                    holder.metaDetailView.text = "色值"
                    holder.colorRow.visibility = View.VISIBLE
                    holder.colorSwatch.background = UiKit.roundedBg(
                        ctx,
                        parsedColor,
                        9f,
                        strokeWidthPx = maxOf(1, UiKit.dp(ctx, 1)),
                        strokeColor = UiKit.color(ctx, R.color.stroke_strong)
                    )
                    holder.colorLabel.text = item.colorHex.ifEmpty { rawText.trim() }.uppercase()
                }

                else -> {
                    holder.metaDetailView.text = if (isLink) "链接 · ${rawText.length} 字" else "文本 · ${rawText.length} 字"
                    holder.bodyView.visibility = View.VISIBLE
                    holder.bodyView.text = rawText
                    holder.bodyView.setTextColor(
                        UiKit.color(ctx, if (isLink) R.color.brand_accent else R.color.text_primary)
                    )
                    if (isLink) {
                        holder.openLinkBtn.visibility = View.VISIBLE
                        holder.openLinkBtn.setOnClickListener {
                            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                            onOpenLink(rawText.trim())
                        }
                    }
                }
            }

            holder.card.setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
                onCopy(item)
            }
            holder.card.setOnLongClickListener {
                if (item.kind == "image") {
                    onPreviewImage(item)
                } else {
                    onInspectText(item)
                }
                true
            }
            holder.favBtn.setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                onToggleFavorite(item)
            }
            holder.copyBtn.setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
                onCopy(item)
            }
            holder.shareBtn.setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                onShareImage(item)
            }
            holder.deleteBtn.setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                onDelete(item)
            }
        }
    }
}
