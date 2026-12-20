package com.anshot.sync

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Outline
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.Editable
import android.text.InputType
import android.text.TextUtils
import android.text.TextWatcher
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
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
import androidx.activity.OnBackPressedCallback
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
import androidx.recyclerview.widget.StaggeredGridLayoutManager
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import java.io.File
import java.lang.ref.WeakReference
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * anShot 同步 · Android 原生旗舰客户端主界面：
 *
 * - 完整 Edge-to-Edge 屏幕适配（含全面屏隐藏小白条的兜底底部安全缓冲、状态栏/挖孔屏/软键盘精准避让、宽屏居中限宽）；
 * - 顶部自研悬浮胶囊轻提示（彻底替代中置黑砖 Snackbar，永不与系统剪贴板提示和输入法打架）；
 * - 完整去重与相册/弹窗防误触，支持卡片置顶收藏同步、长按全文查看、全屏沉浸大图预览与自定义横竖屏自适应扫码。
 */
class MainActivity : AppCompatActivity() {

    companion object {
        private const val PAYLOAD_SELECTION = "selection_only"
    }

    private enum class FilterTab(val labelRes: Int) {
        ALL(R.string.filter_all),
        TEXT(R.string.filter_text),
        IMAGE(R.string.filter_image),
        FAVORITE(R.string.filter_favorite)
    }

    private var latestSnapshot: SyncController.Snapshot = SyncController.Snapshot(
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
    private lateinit var axBannerText: TextView
    private lateinit var filterBar: LinearLayout
    private lateinit var searchBar: LinearLayout
    private lateinit var searchInput: EditText
    private lateinit var selectToggleBtn: TextView
    private lateinit var selectionBar: LinearLayout
    private lateinit var selectionCountView: TextView
    private lateinit var selectAllBtn: TextView
    private lateinit var deleteSelectedBtn: TextView
    private lateinit var listFooter: TextView
    private val filterChipViews = LinkedHashMap<FilterTab, TextView>()
    private lateinit var countBadge: TextView
    private lateinit var recyclerView: RecyclerView
    private lateinit var emptyStateScroll: ScrollView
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
    private var stateListenerRegistered: Boolean = false

    private val bridgeIo = ThreadPoolExecutor(
        0,
        1,
        10L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ).apply { allowCoreThreadTimeOut(true) }

    private val stateListener: () -> Unit = {
        toastHandler.post { scheduleAsyncSnapshotRefresh() }
    }
    private var pendingSnapshotRefreshRunnable: Runnable? = null
    private var lastRenderedStatusTone: StatusPresenter.Tone? = null
    private var lastRenderedFilterTab: FilterTab? = null
    private var lastComposerHasText: Boolean? = null
    private var lastRenderedItemsVersion: Long = -1L
    private var lastRenderedListFilter: FilterTab? = null
    private var lastRenderedSearchQuery: String = ""

    private var activeFilter: FilterTab = FilterTab.ALL
    private var axBannerDismissed: Boolean = false
    @Volatile
    private var cachedHealthReport: BackgroundHealthChecker.Report? = null
    private val healthRefreshInFlight = AtomicBoolean(false)
    private val healthRefreshPending = AtomicBoolean(false)
    private var lastHealthKeepAlive: Boolean? = null
    private var lastHealthAxConnected: Boolean? = null
    private var searchQuery: String = ""
    private var selectionMode: Boolean = false
    private var lastRenderedSelectionMode: Boolean = false
    private var lastRenderedDeviceName: String = ""
    private val selectedIds = LinkedHashSet<String>()
    private lateinit var backInterceptCallback: OnBackPressedCallback
    private var didShowGestureHint: Boolean = false
    private var lastStatusBarTopPx: Int = 0
    private var lastSafeLeftPx: Int = 0
    private var lastSafeRightPx: Int = 0
    private var hasWindowInsetsApplied: Boolean = false
    private var wasImeVisible: Boolean = false
    // 冷启动首次获焦也自动检测一次手机剪贴板（尤其开启「在后台隐藏」UI 进程退出后再次点开 App 时立即同步刚复制的内容）
    private var pendingExternalResumeSync: Boolean = true
    private var suppressNextResumeClipboardSync: Boolean = false
    private var lastForegroundWakeSyncAtMs: Long = 0L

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
                    SyncEngine.PushStatus.SENT -> showFeedback(getString(R.string.push_image_sent))
                    SyncEngine.PushStatus.QUEUED -> showFeedback(getString(R.string.push_queued))
                    SyncEngine.PushStatus.DUPLICATE -> showFeedback(getString(R.string.push_image_duplicate))
                    SyncEngine.PushStatus.OFFLINE -> showFeedback(getString(R.string.push_offline))
                    SyncEngine.PushStatus.FAILED -> showFeedback(getString(R.string.push_image_failed))
                }
            }
        }
    }

    private val notifPermLauncher = registerForActivityResult(ActivityResultContracts.RequestPermission()) { _ ->
        refreshHealthReportAsync()
    }

    private val installPermLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        val pending = pendingInstallApk
        if (pending != null && pending.isFile && AppUpdateManager.canInstallPackages(this)) {
            pendingInstallApk = null
            launchApkInstaller(pending)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        configureEdgeToEdge()
        latestSnapshot = SyncController.fetchSnapshot(this)
        UiKit.applyExcludeFromRecents(this, latestSnapshot.hideFromRecents)
        if (savedInstanceState != null) {
            val savedIdx = savedInstanceState.getInt("active_filter", 0)
            activeFilter = FilterTab.entries.getOrElse(savedIdx) { FilterTab.ALL }
        }
        axBannerDismissed = UiPrefs.isAxBannerDismissed(this)
        buildContentView()
        if (savedInstanceState != null) {
            val draft = savedInstanceState.getString("composer_draft").orEmpty()
            if (draft.isNotEmpty()) composerInput.setText(draft)
            val savedQuery = savedInstanceState.getString("search_query").orEmpty()
            if (savedQuery.isNotEmpty()) {
                searchQuery = savedQuery
                searchBar.visibility = View.VISIBLE
                searchInput.setText(savedQuery)
                searchInput.setSelection(savedQuery.length)
            }
        }

        // 返回键优先退出多选或搜索态；常规态保持禁用以原生支持 Android 14+ 预测性返回手势
        backInterceptCallback = object : OnBackPressedCallback(false) {
            override fun handleOnBackPressed() {
                when {
                    selectionMode -> exitSelectionMode()
                    ::searchBar.isInitialized && searchBar.visibility == View.VISIBLE -> closeSearchBar()
                }
            }
        }
        onBackPressedDispatcher.addCallback(this, backInterceptCallback)
        syncBackInterceptState()

        handleIncomingIntent(intent)
        if (latestSnapshot.isEnabled && latestSnapshot.isConfigured) {
            val appCtx = applicationContext
            bridgeIo.execute { runCatching { SyncController.startIfNeeded(appCtx) } }
        }
        renderSnapshot(latestSnapshot)

        AppUpdateManager.pruneStaleApkCache(this)
        val actRef = WeakReference(this)
        val appCtx = applicationContext
        toastHandler.postDelayed({
            val act = actRef.get() ?: return@postDelayed
            if (!act.isFinishing && !act.isDestroyed) {
                AppUpdateManager.checkForUpdateIfDue(appCtx) { release ->
                    val target = actRef.get() ?: return@checkForUpdateIfDue
                    if (!target.isFinishing && !target.isDestroyed) {
                        target.refreshUpdateBadge(AppUpdateManager.currentState)
                        target.maybePromptAvailableUpdate(release)
                    }
                }
            }
        }, 1500L)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putInt("active_filter", activeFilter.ordinal)
        if (::composerInput.isInitialized) {
            outState.putString("composer_draft", composerInput.text?.toString().orEmpty())
        }
        if (searchQuery.isNotEmpty()) {
            outState.putString("search_query", searchQuery)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingIntent(intent)
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent?): Boolean {
        if (keyCode == KeyEvent.KEYCODE_ESCAPE) {
            when {
                selectionMode -> {
                    exitSelectionMode()
                    return true
                }
                ::searchBar.isInitialized && searchBar.visibility == View.VISIBLE -> {
                    closeSearchBar()
                    return true
                }
            }
        }
        return super.onKeyUp(keyCode, event)
    }

    override fun onKeyShortcut(keyCode: Int, event: KeyEvent?): Boolean {
        if (keyCode == KeyEvent.KEYCODE_F && event?.isCtrlPressed == true) {
            if (::workspaceContainer.isInitialized && workspaceContainer.visibility == View.VISIBLE) {
                toggleSearchBar()
                return true
            }
        }
        return super.onKeyShortcut(keyCode, event)
    }

    override fun onStart() {
        super.onStart()
        releaseUiInBackgroundRunnable?.let { toastHandler.removeCallbacks(it) }
        releaseUiInBackgroundRunnable = null
        if (!stateListenerRegistered) {
            stateListenerRegistered = true
            SyncController.addStateListener(stateListener)
        }
        AppUpdateManager.addListener(updateBadgeListener)
        refreshUpdateBadge(AppUpdateManager.currentState)
        refreshSnapshotAsync(wakeIfDisconnected = true)
    }

    override fun onResume() {
        super.onResume()
        UiKit.applyExcludeFromRecents(this, latestSnapshot.hideFromRecents)
        refreshHealthReportAsync()
        if (latestSnapshot.isEnabled && latestSnapshot.isConfigured) {
            val appCtx = applicationContext
            bridgeIo.execute { runCatching { SyncRuntime.onDeviceAwake(appCtx, probeClipboard = false) } }
        }
    }

    override fun onStop() {
        val snap = latestSnapshot
        UiKit.applyExcludeFromRecents(this, snap.hideFromRecents)
        pendingSnapshotRefreshRunnable?.let { toastHandler.removeCallbacks(it) }
        pendingSnapshotRefreshRunnable = null
        if (stateListenerRegistered) {
            stateListenerRegistered = false
            SyncController.removeStateListener(stateListener)
        }
        AppUpdateManager.removeListener(updateBadgeListener)
        pendingExternalResumeSync = !suppressNextResumeClipboardSync

        // 退到后台立刻释放缩略图缓存、RecyclerView 离屏缓存池并清理闲置连接池
        if (!isChangingConfigurations) {
            ThumbnailLoader.clearMemory()
            if (::recyclerView.isInitialized) {
                recyclerView.recycledViewPool.clear()
            }
            runCatching { bridgeIo.execute { SyncController.trimBackgroundMemory() } }

            // 开启「在后台隐藏」且非临时跳转时，静置 4 秒后仅销毁前台 Activity 与视图树（绝不杀进程，后台同步保持常驻）
            if (snap.hideFromRecents && !suppressNextResumeClipboardSync && !isFinishing && !AppUpdateManager.isBusy && pendingInstallApk == null) {
                releaseUiInBackgroundRunnable?.let { toastHandler.removeCallbacks(it) }
                val actRef = WeakReference(this)
                val task = Runnable {
                    val act = actRef.get() ?: return@Runnable
                    if (!act.isFinishing && !act.isDestroyed && !act.hasWindowFocus() && !AppUpdateManager.isBusy && act.pendingInstallApk == null) {
                        if (act.latestSnapshot.hideFromRecents) {
                            runCatching { act.finishAndRemoveTask() }.onFailure { act.finish() }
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
        toastHandler.removeCallbacksAndMessages(null)
        hideToastRunnable = null
        releaseUiInBackgroundRunnable = null
        pendingSnapshotRefreshRunnable = null
        if (stateListenerRegistered) {
            stateListenerRegistered = false
            SyncController.removeStateListener(stateListener)
        }
        AppUpdateManager.removeListener(updateBadgeListener)
        bridgeIo.shutdownNow()
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus) return
        if (suppressNextResumeClipboardSync) {
            suppressNextResumeClipboardSync = false
            pendingExternalResumeSync = false
            refreshSnapshotAsync()
            return
        }
        if (pendingExternalResumeSync) {
            pendingExternalResumeSync = false
            val snap = latestSnapshot
            if (snap.isEnabled && snap.isConfigured) {
                // 主线程只轻量读取 primaryClip（先用时间戳零副作用短路，未复制新内容时不触发系统粘贴提示），图片流暂存与 SHA-256 全部放入后台单次流完成
                when (
                    val payload = ClipboardBridge.readRawClipboardLightweight(
                        this,
                        skipOwnFileProvider = true,
                        allowTimestampShortCircuit = true
                    )
                ) {
                    is ClipboardBridge.LocalClipboardPayload.Text ->
                        pushTextViaBridge(payload.value, isManual = false, fromClipboard = true, clipTs = payload.clipTimestamp)
                    is ClipboardBridge.LocalClipboardPayload.ImageUri ->
                        pushImageViaBridge(payload.uri, isManual = false, fromClipboard = true, clipTs = payload.clipTimestamp, digest = payload.digest)
                    null -> Unit
                }
            }
        }
        refreshSnapshotAsync()
    }

    private fun pushTextViaBridge(
        text: String,
        isManual: Boolean,
        fromClipboard: Boolean = false,
        clipTs: Long = 0L,
        onResult: ((SyncEngine.PushStatus) -> Unit)? = null
    ) {
        val appCtx = applicationContext
        val actRef = WeakReference(this)
        bridgeIo.execute {
            val status = SyncController.pushTextSync(appCtx, text, isManual, fromClipboard, clipTs)
            if (onResult != null) {
                val act = actRef.get() ?: return@execute
                act.runOnUiThread {
                    if (!act.isDestroyed && !act.isFinishing) onResult(status)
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
        val actRef = WeakReference(this)
        bridgeIo.execute {
            // 后台单次流完成图片暂存与 SHA-256 计算，杜绝主线程读大图与重复读盘两遍
            val (staged, resolvedDigest) = ClipboardBridge.stageImageUriAndComputeDigest(appCtx, uri, digest)
            val targetUri = staged?.let { Uri.fromFile(it) } ?: uri
            val status = try {
                SyncController.pushImageSync(appCtx, targetUri, isManual, fromClipboard, clipTs, resolvedDigest)
            } finally {
                staged?.let { runCatching { it.delete() } }
            }
            if (onResult != null) {
                val act = actRef.get() ?: return@execute
                act.runOnUiThread {
                    if (!act.isDestroyed && !act.isFinishing) onResult(status)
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
                    MaterialAlertDialogBuilder(this)
                        .setTitle(R.string.share_need_pair_title)
                        .setMessage(R.string.share_need_pair_body)
                        .setPositiveButton(R.string.settings_scan_pair) { _, _ -> startQRScanner() }
                        .setNeutralButton(R.string.settings_manual_title) { _, _ -> openManualConfigSheet() }
                        .setNegativeButton(R.string.common_cancel, null)
                        .show()
                    return
                }
                if (type.startsWith("text/")) {
                    val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim().orEmpty()
                    if (sharedText.isNotEmpty()) {
                        pushTextViaBridge(sharedText, isManual = true) { status ->
                            showPushStatusFeedback(status, getString(R.string.push_text_sent))
                        }
                    }
                } else if (type.startsWith("image/")) {
                    if (!latestSnapshot.syncImages) {
                        showFeedback(getString(R.string.push_images_disabled))
                        return
                    }
                    @Suppress("DEPRECATION")
                    val uri = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                    if (uri != null) {
                        pushImageViaBridge(uri, isManual = true) { status ->
                            showPushStatusFeedback(status, getString(R.string.push_image_sent_connected))
                        }
                    }
                }
            }
        }
    }

    private fun applyScannedPairing(raw: String) {
        val cfg = AnShotCrypto.parsePairingString(raw)
        if (cfg == null) {
            showFeedback(getString(R.string.pair_not_recognized))
            return
        }
        if (latestSnapshot.isConfigured) {
            // 覆盖已有配对会清空本机全部同步记录，必须先展示目标地址并二次确认
            MaterialAlertDialogBuilder(this)
                .setTitle(R.string.dialog_repair_title)
                .setMessage(getString(R.string.dialog_repair_body, displayHost(cfg.serverUrl)))
                .setPositiveButton(R.string.dialog_repair_ok) { _, _ -> commitPairing(cfg) }
                .setNegativeButton(R.string.common_cancel, null)
                .show()
            return
        }
        commitPairing(cfg)
    }

    private fun commitPairing(cfg: AnShotCrypto.PairingConfig) {
        val ok = SyncController.applyPairing(this, cfg)
        renderState()
        if (ok) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                latestSnapshot.keepAliveNotification &&
                ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                notifPermLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            }
            showFeedback(getString(R.string.pair_success))
        } else {
            showFeedback(getString(R.string.pair_save_failed))
        }
    }

    private fun displayHost(url: String): String =
        url.removePrefix("https://").removePrefix("http://").ifEmpty { url }

    private fun showPushStatusFeedback(status: SyncEngine.PushStatus, successMsg: String) {
        when (status) {
            SyncEngine.PushStatus.SENT -> showFeedback(successMsg)
            SyncEngine.PushStatus.QUEUED -> showFeedback(getString(R.string.push_queued))
            SyncEngine.PushStatus.DUPLICATE -> showFeedback(getString(R.string.push_duplicate))
            SyncEngine.PushStatus.OFFLINE -> showFeedback(getString(R.string.push_offline))
            SyncEngine.PushStatus.FAILED -> showFeedback(getString(R.string.push_failed))
        }
    }

    private fun startQRScanner() {
        suppressNextResumeClipboardSync = true
        scanLauncher.launch(Intent(this, QRScannerActivity::class.java))
    }

    /**
     * 将配对码/口令等敏感配置写入系统剪贴板，同时登记指纹防止被后台自动反向同步进剪贴板记录。
     */
    private fun copyConfigTextLocally(text: String, feedback: String, silent: Boolean = false) {
        SyncController.markClipboardWritten(text)
        ClipboardBridge.writeRemoteText(this, text)
        if (!silent) {
            showFeedback(feedback)
        }
    }

    private fun toggleLocalHostMode(enable: Boolean, openQRAfterEnable: Boolean = false): SyncController.Snapshot {
        SyncController.setLocalHostEnabled(this, enable)
        renderState()
        val fresh = SyncController.fetchSnapshot(this)
        latestSnapshot = fresh
        if (enable) {
            showFeedback(
                if (fresh.localHostLanUrl.isNotEmpty()) {
                    getString(R.string.local_host_ready)
                } else {
                    getString(R.string.local_host_wait_wifi)
                }
            )
            if (openQRAfterEnable) {
                openShareQRSheet()
            }
        } else {
            showFeedback(getString(R.string.local_host_off))
        }
        return fresh
    }

    private fun openShareQRSheet() {
        latestSnapshot = SyncController.fetchSnapshot(this, forceRefreshIp = true)
        SyncSheets.showShareQRSheet(
            activity = this,
            initialSnapshot = latestSnapshot,
            onRefreshSnapshot = { forceRefreshIp ->
                val snap = SyncController.fetchSnapshot(this, forceRefreshIp = forceRefreshIp)
                latestSnapshot = snap
                renderSnapshot(snap)
                snap
            },
            onToggleLocalHost = { enable ->
                toggleLocalHostMode(enable, openQRAfterEnable = false)
            },
            onRegeneratePassphrase = {
                SyncController.regeneratePassphrase(this)
                renderState()
                SyncController.fetchSnapshot(this).also { latestSnapshot = it }
            },
            onOpenManualConfig = { openManualConfigSheet() },
            onCopyText = { text, msg -> copyConfigTextLocally(text, msg, silent = true) },
            onFeedback = { showFeedback(it) }
        )
    }

    private fun openSettingsSheet(
        autoStartDownload: AppUpdateManager.ReleaseInfo? = null,
        openBackgroundGroup: Boolean = false
    ) {
        latestSnapshot = SyncController.fetchSnapshot(this)
        SettingsSheet.show(
            activity = this,
            snapshot = latestSnapshot,
            isAccessibilityEnabled = { isAccessibilityEnabled() },
            onRefreshSnapshot = {
                val snap = SyncController.fetchSnapshot(this)
                latestSnapshot = snap
                renderSnapshot(snap)
                snap
            },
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
            onOpenManualConfig = { focusAccessKey -> openManualConfigSheet(focusAccessKey = focusAccessKey) },
            onRegeneratePassphrase = {
                SyncController.regeneratePassphrase(this)
                renderState()
            },
            onClearHistory = {
                SyncController.clearHistory()
                renderState()
                showFeedback(getString(R.string.list_cleared_history))
            },
            onStateChanged = { scheduleAsyncSnapshotRefresh() },
            onFeedback = { showFeedback(it) },
            autoStartDownload = autoStartDownload,
            openBackgroundGroup = openBackgroundGroup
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
            if (it.isNotEmpty()) getString(R.string.update_size_part, it) else ""
        }
        MaterialAlertDialogBuilder(this)
            .setTitle(getString(R.string.update_found_title, release.displayTitle))
            .setMessage(getString(R.string.update_found_body, AppUpdateManager.currentVersionLabel, sizePart))
            .setPositiveButton(getString(R.string.update_now)) { _, _ ->
                openSettingsSheet(autoStartDownload = release)
            }
            .setNegativeButton(getString(R.string.update_later), null)
            .setNeutralButton(getString(R.string.update_skip)) { _, _ ->
                AppUpdateManager.skipRelease(this, release)
                refreshUpdateBadge(AppUpdateManager.UpdateState.Idle)
            }
            .show()
    }

    private fun requestInstallApk(apkFile: File) {
        if (!apkFile.isFile) {
            showFeedback(getString(R.string.install_apk_missing))
            return
        }
        if (!AppUpdateManager.canInstallPackages(this)) {
            pendingInstallApk = apkFile
            MaterialAlertDialogBuilder(this)
                .setTitle(getString(R.string.install_perm_title))
                .setMessage(getString(R.string.install_perm_body))
                .setPositiveButton(getString(R.string.install_perm_go)) { _, _ ->
                    suppressNextResumeClipboardSync = true
                    runCatching {
                        installPermLauncher.launch(AppUpdateManager.buildInstallPermissionSettingsIntent(this))
                    }.onFailure {
                        showFeedback(getString(R.string.install_perm_failed))
                    }
                }
                .setNegativeButton(getString(R.string.common_cancel)) { _, _ ->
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
            showFeedback(getString(R.string.install_launch_failed, it.localizedMessage ?: getString(R.string.install_manual_hint)))
        }
    }

    private fun openManualConfigSheet(focusAccessKey: Boolean = false) {
        latestSnapshot = SyncController.fetchSnapshot(this)
        SyncSheets.showManualConfigSheet(
            activity = this,
            snapshot = latestSnapshot,
            focusAccessKey = focusAccessKey,
            onSaved = { renderState() },
            onCopyText = { text, msg -> copyConfigTextLocally(text, msg, silent = true) },
            onFeedback = { showFeedback(it) }
        )
    }

    private fun isAccessibilityEnabled(): Boolean =
        cachedHealthReport?.clipboardAutoCaptureReady ?: ClipboardAccessibilityService.isConnected

    /**
     * 在后台单线程执行系统权限/无障碍健康体检（避免在 UI 渲染热路径触发多次跨进程 Binder/ContentProvider IPC），
     * 合并高频触发后将结果缓存至 `cachedHealthReport` 并轻刷新顶部提醒横幅。
     */
    private fun refreshHealthReportAsync() {
        if (isFinishing || isDestroyed) return
        if (!healthRefreshInFlight.compareAndSet(false, true)) {
            healthRefreshPending.set(true)
            return
        }
        val appCtx = applicationContext
        val actRef = WeakReference(this)
        runCatching {
            bridgeIo.execute {
                try {
                    do {
                        healthRefreshPending.set(false)
                        val report = BackgroundHealthChecker.inspect(appCtx)
                        val act = actRef.get() ?: break
                        act.cachedHealthReport = report
                        act.toastHandler.post { act.onHealthReportReady(report) }
                    } while (healthRefreshPending.get() && actRef.get()?.let { !it.isFinishing && !it.isDestroyed } == true)
                } finally {
                    healthRefreshInFlight.set(false)
                    if (healthRefreshPending.getAndSet(false)) {
                        actRef.get()?.toastHandler?.post { actRef.get()?.refreshHealthReportAsync() }
                    }
                }
            }
        }.onFailure {
            healthRefreshInFlight.set(false)
            healthRefreshPending.set(false)
        }
    }

    private fun onHealthReportReady(report: BackgroundHealthChecker.Report) {
        if (isFinishing || isDestroyed || !::axBanner.isInitialized) return
        applyHealthBanner(latestSnapshot, report)
    }

    private fun applyHealthBanner(snap: SyncController.Snapshot, healthReport: BackgroundHealthChecker.Report?) {
        if (!snap.isConfigured || !snap.isEnabled || healthReport == null) {
            axBanner.visibility = View.GONE
            return
        }
        val isZombieAx = healthReport.accessibilityState == BackgroundHealthChecker.AccessibilityState.ZOMBIE_ENABLED_NOT_RUNNING &&
            !healthReport.directBgClipboardGranted
        // 僵尸无障碍异常态即便用户曾关闭横幅也要提醒修复；常规未配置态遵循用户暂不提醒偏好
        val showHealthBanner = isZombieAx || (!axBannerDismissed && !healthReport.isFullyReady)
        axBanner.visibility = if (showHealthBanner) View.VISIBLE else View.GONE
        if (showHealthBanner) {
            axBannerText.text = if (isZombieAx) {
                getString(R.string.bg_banner_zombie)
            } else {
                getString(R.string.bg_banner_missing, healthReport.missingEssentialCount)
            }
        }
    }

    /**
     * 清除底部输入框焦点（并按需收起软键盘），避免键盘收起或点击列表后仍滞留蓝色聚焦外框。
     */
    private fun clearComposerFocus(hideKeyboard: Boolean = false) {
        val focused = currentFocus
        if (::composerInput.isInitialized && composerInput.hasFocus()) {
            composerInput.clearFocus()
            rootContainer.requestFocus()
        }
        if (::searchInput.isInitialized && searchInput.hasFocus()) {
            searchInput.clearFocus()
            rootContainer.requestFocus()
        }
        if (hideKeyboard) {
            val token = focused?.windowToken ?: if (::composerInput.isInitialized) composerInput.windowToken else null
            if (token != null) {
                val imm = getSystemService(INPUT_METHOD_SERVICE) as? InputMethodManager
                imm?.hideSoftInputFromWindow(token, 0)
            }
        }
    }

    private fun applyFloatingToastMargins() {
        if (!::floatingToast.isInitialized) return
        val (safeTop, safeLeft, safeRight) = if (hasWindowInsetsApplied) {
            Triple(lastStatusBarTopPx, lastSafeLeftPx, lastSafeRightPx)
        } else {
            UiKit.resolveSafeTopLeftRight(rootContainer, this)
        }
        val isCompactH = WindowLayout.isCompactHeight(this)
        val lp = floatingToast.layoutParams as FrameLayout.LayoutParams
        val targetTop = safeTop + UiKit.dp(this, if (isCompactH) 8 else 12)
        val targetStart = safeLeft + UiKit.dp(this, 20)
        val targetEnd = safeRight + UiKit.dp(this, 20)
        if (lp.topMargin != targetTop || lp.marginStart != targetStart || lp.marginEnd != targetEnd) {
            lp.topMargin = targetTop
            lp.marginStart = targetStart
            lp.marginEnd = targetEnd
            floatingToast.layoutParams = lp
        }
    }

    /**
     * 自研灵动顶部悬浮胶囊轻提示：
     * 严格避让状态栏与前置挖孔摄像头（含冷启动首帧兜底与横屏左右挖孔避让），
     * 附带柔和翠绿成功微标，彻底告别中置黑砖 Snackbar。
     *
     * 显示时长按字数计算（`1800 + 60 × 字数`，上限 6 秒），且胶囊可点击立即关闭。
     */
    private fun showFeedback(message: String) {
        hideToastRunnable?.let { toastHandler.removeCallbacks(it) }
        floatingToastText.text = message
        applyFloatingToastMargins()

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
        val durationMs = (1800L + 60L * message.length).coerceAtMost(6000L)
        toastHandler.postDelayed(hideTask, durationMs)
    }

    private fun pushCurrentClipboardManually() {
        when (val p = ClipboardBridge.readRawClipboardLightweight(this, skipOwnFileProvider = false)) {
            is ClipboardBridge.LocalClipboardPayload.Text -> {
                pushTextViaBridge(p.value, isManual = true, fromClipboard = true, clipTs = p.clipTimestamp) { status ->
                    showPushStatusFeedback(status, getString(R.string.clip_text_sent))
                }
            }
            is ClipboardBridge.LocalClipboardPayload.ImageUri -> {
                if (!latestSnapshot.syncImages) {
                    showFeedback(getString(R.string.push_images_disabled))
                    return
                }
                pushImageViaBridge(p.uri, isManual = true, fromClipboard = true, clipTs = p.clipTimestamp, digest = p.digest) { status ->
                    showPushStatusFeedback(status, getString(R.string.clip_image_sent))
                }
            }
            null -> showFeedback(getString(R.string.clip_empty))
        }
    }

    private fun copyItemToClipboard(item: SyncedItem) {
        val appCtx = applicationContext
        if (item.kind == "image" && !item.localImagePath.isNullOrEmpty()) {
            val file = File(item.localImagePath)
            val preDigest = item.contentDigest
            bridgeIo.execute {
                val digest = preDigest.takeIf { it.isNotEmpty() }
                    ?: runCatching { file.inputStream().use { SyncDeduplicator.imageStreamDigest(it) } }.getOrDefault("")
                SyncController.markClipboardImageWritten(file, digest)
                ClipboardBridge.writeRemoteImage(appCtx, file, digest)
            }
            showFeedback(getString(R.string.copy_image_done))
        } else {
            val text = item.textContent.ifEmpty { item.title }
            SyncController.markClipboardWritten(text)
            ClipboardBridge.writeRemoteText(appCtx, text)
            showFeedback(getString(R.string.copy_text_done))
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
        startActivity(Intent.createChooser(share, getString(R.string.share_image_chooser)))
    }

    // ==================== 响应式状态渲染 ====================

    /** 60ms 合并防抖，把后台 STATE_URI 连发通知合并为单次异步快照拉取，避免主线程 IPC 风暴。 */
    private fun scheduleAsyncSnapshotRefresh() {
        pendingSnapshotRefreshRunnable?.let { toastHandler.removeCallbacks(it) }
        val task = Runnable {
            pendingSnapshotRefreshRunnable = null
            refreshSnapshotAsync()
        }
        pendingSnapshotRefreshRunnable = task
        toastHandler.postDelayed(task, 60L)
    }

    /** 在后台 bridgeIo 线程跨进程拉取最新快照，回主线程纯内存渲染（零主线程 Binder 阻塞）。 */
    private fun refreshSnapshotAsync(wakeIfDisconnected: Boolean = false) {
        if (isFinishing || isDestroyed) return
        val appCtx = applicationContext
        val actRef = WeakReference(this)
        runCatching {
            bridgeIo.execute {
                val snap = SyncController.fetchSnapshot(appCtx)
                if (wakeIfDisconnected &&
                    snap.isEnabled &&
                    snap.isConfigured &&
                    !snap.status.connected &&
                    snap.status.state != SyncState.SEARCHING &&
                    snap.status.state != SyncState.CONNECTING &&
                    snap.status.errorCode != SyncErrorCode.AUTH_403
                ) {
                    val act = actRef.get()
                    val nowMs = System.currentTimeMillis()
                    if (act != null && (nowMs - act.lastForegroundWakeSyncAtMs) >= 3_000L) {
                        act.lastForegroundWakeSyncAtMs = nowMs
                        runCatching { SyncController.syncNow(appCtx) }
                    }
                }
                val act = actRef.get() ?: return@execute
                act.runOnUiThread {
                    if (!act.isFinishing && !act.isDestroyed) {
                        act.renderSnapshot(snap)
                    }
                }
            }
        }
    }

    private fun renderState() {
        val snap = SyncController.fetchSnapshot(this)
        renderSnapshot(snap)
    }

    /** 纯内存视图渲染：绝不发起跨进程 Binder IPC，供搜索/筛选/多选等本地交互零延迟重绘。 */
    private fun renderSnapshot(snap: SyncController.Snapshot) {
        latestSnapshot = snap
        val configured = snap.isConfigured
        onboardingScroll.visibility = if (configured) View.GONE else View.VISIBLE
        workspaceContainer.visibility = if (configured) View.VISIBLE else View.GONE
        if (!configured) return

        val st = snap.status
        val pres = StatusPresenter.present(st, snap.isEnabled, snap.isConfigured)
        val toneColor = UiKit.toneColor(this, pres.tone)
        if (lastRenderedStatusTone != pres.tone) {
            lastRenderedStatusTone = pres.tone
            statusDot.background = UiKit.roundedBg(this, toneColor, 4f)
            statusPill.background = UiKit.rippleRounded(this, UiKit.toneSoftColor(this, pres.tone), 99f)
            statusText.setTextColor(toneColor)
        }
        statusText.text = StatusPresenter.resolve(this, pres.pill)

        applyHealthBanner(snap, cachedHealthReport)
        val axConnectedNow = ClipboardAccessibilityService.isConnected
        if (cachedHealthReport == null ||
            lastHealthKeepAlive != snap.keepAliveNotification ||
            lastHealthAxConnected != axConnectedNow
        ) {
            lastHealthKeepAlive = snap.keepAliveNotification
            lastHealthAxConnected = axConnectedNow
            refreshHealthReportAsync()
        }

        if (lastRenderedFilterTab != activeFilter) {
            lastRenderedFilterTab = activeFilter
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
                chip.typeface = if (selected) Typography.mediumBold else Typeface.DEFAULT
            }
        }

        val allItems = snap.items
        val listInputsUnchanged =
            snap.itemsVersion == lastRenderedItemsVersion &&
                activeFilter == lastRenderedListFilter &&
                searchQuery == lastRenderedSearchQuery &&
                selectionMode == lastRenderedSelectionMode &&
                snap.deviceName == lastRenderedDeviceName &&
                allItems.isNotEmpty()
        if (listInputsUnchanged) {
            return
        }
        lastRenderedItemsVersion = snap.itemsVersion
        lastRenderedListFilter = activeFilter
        lastRenderedSearchQuery = searchQuery

        val byFilter = when (activeFilter) {
            FilterTab.ALL -> allItems
            FilterTab.TEXT -> allItems.filter { it.kind != "image" }
            FilterTab.IMAGE -> allItems.filter { it.kind == "image" }
            FilterTab.FAVORITE -> allItems.filter { it.isPinned || it.isFavorite }
        }
        val q = searchQuery
        val filtered = if (q.isEmpty()) {
            byFilter
        } else {
            byFilter.filter { item ->
                item.title.contains(q, ignoreCase = true) ||
                    item.textContent.contains(q, ignoreCase = true) ||
                    item.sourceAppName.contains(q, ignoreCase = true)
            }
        }
        var forceRebind = false
        if (selectionMode) {
            val visibleIds = filtered.map { it.id }.toSet()
            if (selectedIds.retainAll(visibleIds)) forceRebind = true
        }
        // 多选态或本机设备名变化必须强制重绑：DiffUtil 只比较条目自身字段，不会因外部展示态变化而重绘
        if (selectionMode != lastRenderedSelectionMode) {
            lastRenderedSelectionMode = selectionMode
            forceRebind = true
        }
        if (snap.deviceName != lastRenderedDeviceName) {
            lastRenderedDeviceName = snap.deviceName
            forceRebind = true
        }
        countBadge.text = if (filtered.isEmpty()) "" else getString(R.string.list_count, filtered.size)
        selectToggleBtn.visibility = if (allItems.isEmpty()) View.GONE else View.VISIBLE
        if (forceRebind) {
            // 直接替换数据并执行单次重绑，避免先 notifyDataSetChanged 又立刻跑 DiffUtil 造成双重刷新
            adapter.replaceDataAndRebind(filtered)
        } else {
            adapter.submitList(filtered)
        }
        renderSelectionBar()
        listFooter.visibility = if (filtered.isEmpty()) View.GONE else View.VISIBLE

        val isEmpty = filtered.isEmpty()
        emptyStateScroll.visibility = if (isEmpty) View.VISIBLE else View.GONE
        recyclerView.visibility = if (isEmpty) View.GONE else View.VISIBLE
        if (isEmpty) {
            if (allItems.isEmpty()) {
                if (snap.localHostEnabled) {
                    emptyTitleView.text = if (st.peers > 1) getString(R.string.empty_local_host_peers, st.peers) else getString(R.string.empty_local_host_ready)
                    emptyDescView.text = getString(R.string.empty_local_host_desc)
                    emptyShowQRBtn.visibility = View.VISIBLE
                } else {
                    emptyTitleView.text = if (st.connected) getString(R.string.empty_ready) else getString(R.string.empty_waiting)
                    emptyDescView.text = getString(R.string.empty_waiting_desc)
                    emptyShowQRBtn.visibility = View.VISIBLE
                }
                emptyQuickSendBtn.visibility = View.VISIBLE
            } else if (q.isNotEmpty()) {
                emptyTitleView.text = getString(R.string.list_search_empty_title)
                emptyDescView.text = getString(R.string.list_search_empty_desc)
                emptyShowQRBtn.visibility = View.GONE
                emptyQuickSendBtn.visibility = View.GONE
            } else {
                emptyTitleView.text = getString(R.string.empty_filter_title)
                emptyDescView.text = getString(R.string.empty_filter_desc, allItems.size)
                emptyShowQRBtn.visibility = View.GONE
                emptyQuickSendBtn.visibility = View.GONE
            }
        }

        if (!didShowGestureHint && filtered.isNotEmpty() && !UiPrefs.isGestureHintShown(this)) {
            didShowGestureHint = true
            UiPrefs.setGestureHintShown(this, true)
            showFeedback(getString(R.string.list_gesture_hint))
        }
    }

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
                strokeColor = UiKit.color(this@MainActivity, R.color.on_scrim_fill)
            )
        }
    }

    private fun buildContentView() {
        val isCompactH = WindowLayout.isCompactHeight(this)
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
        floatingToastText = TextView(this).apply {
            textSize = 13.5f
            typeface = Typography.medium
            setTextColor(UiKit.color(this@MainActivity, R.color.text_toast))
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
        }
        val toastCheckDot = FrameLayout(this).apply {
            val s = UiKit.dp(this@MainActivity, 18)
            layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(this@MainActivity, 8) }
            background = UiKit.roundedBg(this@MainActivity, UiKit.color(this@MainActivity, R.color.toast_check), 9f)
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
                UiKit.color(this@MainActivity, R.color.bg_toast),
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
            // 轻点胶囊立即关闭，长文案不必等计时结束
            setOnClickListener {
                hideToastRunnable?.let { r -> toastHandler.removeCallbacks(r) }
                hideToastRunnable = null
                animate().alpha(0f).setDuration(140L)
                    .withEndAction { visibility = View.GONE }
                    .start()
            }
        }
        rootContainer.addView(floatingToast)

        // 全场景 Edge-to-Edge 安全区适配（含隐藏小白条兜底安全缓冲 + 键盘收起自动清焦）
        ViewCompat.setOnApplyWindowInsetsListener(rootContainer) { _, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            val ime = insets.getInsets(WindowInsetsCompat.Type.ime())
            lastStatusBarTopPx = sys.top
            lastSafeLeftPx = sys.left
            lastSafeRightPx = sys.right
            hasWindowInsetsApplied = true
            applyFloatingToastMargins()

            val imeVisible = ime.bottom > 0
            if (wasImeVisible && !imeVisible) {
                clearComposerFocus()
            }
            wasImeVisible = imeVisible

            val composerMinBottom = if (isCompactH) 14 else 22
            val composerBottom = if (imeVisible) {
                ime.bottom + UiKit.dp(this, if (isCompactH) 6 else 10)
            } else {
                maxOf(sys.bottom + UiKit.dp(this, 10), UiKit.dp(this, composerMinBottom))
            }
            val onboardingBottom = maxOf(maxOf(sys.bottom, ime.bottom) + UiKit.dp(this, 24), UiKit.dp(this, 36))

            onboardingScroll.setPadding(
                sys.left + UiKit.dp(this, 24),
                sys.top + UiKit.dp(this, if (isCompactH) 16 else 28),
                sys.right + UiKit.dp(this, 24),
                onboardingBottom
            )

            topBar.setPadding(
                sys.left,
                sys.top + UiKit.dp(this, if (isCompactH) 6 else 10),
                sys.right,
                UiKit.dp(this, if (isCompactH) 6 else 10)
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
        val useTwoPane = WindowLayout.useTwoPane(this)
        val mediumWide = WindowLayout.widthDp(this) >= 600

        val featureCard = UiKit.makeCard(this, cornerDp = 20f, elevated = true).apply {
            setPadding(UiKit.dp(this@MainActivity, 20), UiKit.dp(this@MainActivity, 18), UiKit.dp(this@MainActivity, 20), UiKit.dp(this@MainActivity, 18))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                if (!useTwoPane) bottomMargin = UiKit.dp(this@MainActivity, 24)
            }
        }
        val features = listOf(
            getString(R.string.onboarding_f1_title) to getString(R.string.onboarding_f1_desc),
            getString(R.string.onboarding_f2_title) to getString(R.string.onboarding_f2_desc),
            getString(R.string.onboarding_f3_title) to getString(R.string.onboarding_f3_desc)
        )
        features.forEachIndexed { idx, (head, desc) ->
            if (idx > 0) featureCard.addView(UiKit.spaceY(this, if (useTwoPane) 18 else 14))
            featureCard.addView(TextView(this).apply {
                text = head
                textSize = if (useTwoPane) 15.5f else 14.5f
                typeface = Typography.mediumBold
                setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
            })
            featureCard.addView(TextView(this).apply {
                text = desc
                textSize = if (useTwoPane) 13.5f else 13f
                setLineSpacing(UiKit.dpF(this@MainActivity, 3f), 1f)
                setTextColor(UiKit.color(this@MainActivity, R.color.text_secondary))
                setPadding(0, UiKit.dp(this@MainActivity, 3), 0, 0)
            })
        }

        val ctaBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            addView(
                UiKit.makeActionButton(
                    this@MainActivity,
                    label = getString(R.string.onboarding_scan_cta),
                    primary = true,
                    iconRes = R.drawable.ic_qr_scan,
                    heightDp = 52,
                    cornerDp = 16f
                ) { startQRScanner() }.apply {
                    layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                }
            )
            addView(UiKit.spaceY(this@MainActivity, 10))
            addView(
                UiKit.makeActionButton(
                    this@MainActivity,
                    label = getString(R.string.onboarding_local_host_cta),
                    primary = false,
                    iconRes = R.drawable.ic_wifi_host,
                    heightDp = 48,
                    cornerDp = 15f
                ) { toggleLocalHostMode(enable = true, openQRAfterEnable = true) }.apply {
                    layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                }
            )
            addView(UiKit.spaceY(this@MainActivity, 10))
            addView(
                UiKit.makeActionButton(
                    this@MainActivity,
                    label = getString(R.string.onboarding_manual_cta),
                    primary = false,
                    heightDp = 46,
                    cornerDp = 15f
                ) { openManualConfigSheet() }.apply {
                    layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                }
            )
        }

        val contentRoot: View = if (useTwoPane) {
            // 大屏平板/折叠屏横屏：左右双栏居中排布（左栏品牌与行动按钮，右栏功能说明卡片）
            val maxTwoPaneWidth = WindowLayout.resolvedPxOrMatch(this, 940)
            LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                layoutParams = FrameLayout.LayoutParams(
                    maxTwoPaneWidth,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    Gravity.CENTER
                )
                val leftCol = LinearLayout(this@MainActivity).apply {
                    orientation = LinearLayout.VERTICAL
                    gravity = Gravity.START
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                    addView(makeBrandLogoView(sizeDp = 72, cornerDp = 18f).apply {
                        layoutParams = LinearLayout.LayoutParams(UiKit.dp(this@MainActivity, 72), UiKit.dp(this@MainActivity, 72)).apply {
                            bottomMargin = UiKit.dp(this@MainActivity, 16)
                        }
                        elevation = UiKit.dpF(this@MainActivity, 8f)
                    })
                    addView(TextView(this@MainActivity).apply {
                        text = getString(R.string.app_name)
                        textSize = 28f
                        typeface = Typography.mediumBold
                        setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
                    })
                    addView(TextView(this@MainActivity).apply {
                        text = getString(R.string.onboarding_sub)
                        textSize = 15f
                        setLineSpacing(UiKit.dpF(this@MainActivity, 4f), 1f)
                        setTextColor(UiKit.color(this@MainActivity, R.color.text_secondary))
                        setPadding(0, UiKit.dp(this@MainActivity, 8), 0, UiKit.dp(this@MainActivity, 24))
                    })
                    addView(ctaBox)
                }
                val rightCol = LinearLayout(this@MainActivity).apply {
                    orientation = LinearLayout.VERTICAL
                    gravity = Gravity.CENTER_VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.05f)
                    addView(featureCard)
                }
                addView(leftCol)
                addView(UiKit.spaceX(this@MainActivity, 36))
                addView(rightCol)
            }
        } else {
            val innerWidth = if (mediumWide) WindowLayout.resolvedPxOrMatch(this, 560) else ViewGroup.LayoutParams.MATCH_PARENT
            LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER_HORIZONTAL
                layoutParams = FrameLayout.LayoutParams(innerWidth, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL)
                addView(UiKit.spaceY(this@MainActivity, 28))
                addView(makeBrandLogoView(sizeDp = 74, cornerDp = 18f).apply {
                    layoutParams = LinearLayout.LayoutParams(UiKit.dp(this@MainActivity, 74), UiKit.dp(this@MainActivity, 74)).apply {
                        bottomMargin = UiKit.dp(this@MainActivity, 18)
                    }
                    elevation = UiKit.dpF(this@MainActivity, 8f)
                })
                addView(TextView(this@MainActivity).apply {
                    text = getString(R.string.app_name)
                    textSize = 25f
                    typeface = Typography.mediumBold
                    setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
                    gravity = Gravity.CENTER
                })
                addView(TextView(this@MainActivity).apply {
                    text = getString(R.string.onboarding_sub)
                    textSize = 14.5f
                    setLineSpacing(UiKit.dpF(this@MainActivity, 3f), 1f)
                    setTextColor(UiKit.color(this@MainActivity, R.color.text_secondary))
                    gravity = Gravity.CENTER
                    setPadding(UiKit.dp(this@MainActivity, 12), UiKit.dp(this@MainActivity, 8), UiKit.dp(this@MainActivity, 12), UiKit.dp(this@MainActivity, 28))
                })
                addView(featureCard)
                addView(ctaBox)
            }
        }

        return ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            isFillViewport = true
            clipToPadding = false
            isVerticalScrollBarEnabled = false
            addView(contentRoot)
        }
    }

    private fun buildWorkspaceView(): LinearLayout {
        val widthDp = WindowLayout.widthDp(this)
        val isCompactH = WindowLayout.isCompactHeight(this)
        val innerColWidth = WindowLayout.resolvedPxOrMatch(this, WindowLayout.workspaceMaxWidthDp(widthDp))
        val composerColWidth = WindowLayout.resolvedPxOrMatch(this, WindowLayout.composerMaxWidthDp(widthDp))
        val spanCount = WindowLayout.listSpanCount(widthDp)

        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        }

        // ── ① 轻盈一体化通栏顶栏（大屏下内部按内容区自适应居中限宽，背景铺满通栏；360dp 窄屏自动收紧防胶囊被裁断） ──
        val compactTopBar = widthDp < 390
        val topBtnSizeDp = if (compactTopBar) 36 else 38
        val topBtnIconDp = if (compactTopBar) 17 else 18
        val topBtnGapDp = if (compactTopBar) 6 else 8
        topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_HORIZONTAL
            setBackgroundColor(UiKit.color(this@MainActivity, R.color.bg_canvas))
        }
        val topBarInner = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            val hPad = UiKit.dp(this@MainActivity, if (compactTopBar) 14 else 16)
            setPadding(hPad, 0, hPad, 0)
            layoutParams = LinearLayout.LayoutParams(innerColWidth, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        val logoSizeDp = if (compactTopBar) 26 else 28
        val brandIcon = makeBrandLogoView(sizeDp = logoSizeDp, cornerDp = 7f).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(this@MainActivity, logoSizeDp), UiKit.dp(this@MainActivity, logoSizeDp)).apply {
                marginEnd = UiKit.dp(this@MainActivity, if (compactTopBar) 7 else 9)
            }
        }
        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(this@MainActivity, 8)
            }
        }
        titleCol.addView(TextView(this).apply {
            text = "anShot"
            textSize = if (compactTopBar) 18.5f else 19.5f
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
            maxLines = 1
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = UiKit.dp(this@MainActivity, if (compactTopBar) 7 else 9)
            }
        })
        statusDot = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(this@MainActivity, 7), UiKit.dp(this@MainActivity, 7)).apply {
                marginEnd = UiKit.dp(this@MainActivity, 5)
            }
        }
        statusText = TextView(this).apply {
            textSize = 12f
            fontFeatureSettings = "tnum"
            typeface = Typography.mediumBold
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        statusPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            val pillH = UiKit.dp(this@MainActivity, if (compactTopBar) 8 else 10)
            setPadding(pillH, UiKit.dp(this@MainActivity, 5), pillH, UiKit.dp(this@MainActivity, 5))
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.START or Gravity.CENTER_VERTICAL
            )
            addView(statusDot)
            addView(statusText)
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                clearComposerFocus(hideKeyboard = true)
                // 状态胶囊 = 「现在怎么了、该点哪里」：统一进入设置首屏的连接状态卡
                openSettingsSheet()
            }
        }
        // 外包一层 weight=1 容器，胶囊内容短时紧贴文字，长时在安全宽度内优雅省略而不顶破右侧按钮
        val statusPillHost = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            addView(statusPill)
        }
        titleCol.addView(statusPillHost)

        val showQrBtn = UiKit.makeCircleIconButton(
            this, R.drawable.ic_qr_code, getString(R.string.qr_show),
            sizeDp = topBtnSizeDp, iconSizeDp = topBtnIconDp,
            fillColor = UiKit.color(this, R.color.bg_surface),
            bordered = true
        ) {
            clearComposerFocus(hideKeyboard = true)
            openShareQRSheet()
        }

        val qrBtn = UiKit.makeCircleIconButton(
            this, R.drawable.ic_qr_scan, getString(R.string.qr_scan),
            sizeDp = topBtnSizeDp, iconSizeDp = topBtnIconDp,
            fillColor = UiKit.color(this, R.color.bg_surface),
            bordered = true
        ) {
            clearComposerFocus(hideKeyboard = true)
            startQRScanner()
        }

        val settingsBtn = UiKit.makeCircleIconButton(
            this, R.drawable.ic_settings, getString(R.string.settings_title),
            sizeDp = topBtnSizeDp, iconSizeDp = topBtnIconDp,
            fillColor = UiKit.color(this, R.color.bg_surface),
            bordered = true
        ) {
            clearComposerFocus(hideKeyboard = true)
            openSettingsSheet()
        }
        val settingsWrap = FrameLayout(this).apply {
            val s = UiKit.dp(this@MainActivity, topBtnSizeDp)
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
        topBarInner.addView(UiKit.spaceX(this, topBtnGapDp))
        topBarInner.addView(qrBtn)
        topBarInner.addView(UiKit.spaceX(this, topBtnGapDp))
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
                UiKit.dp(this@MainActivity, if (isCompactH) 6 else 9),
                UiKit.dp(this@MainActivity, 6),
                UiKit.dp(this@MainActivity, if (isCompactH) 6 else 9)
            )
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginStart = UiKit.dp(this@MainActivity, 16)
                marginEnd = UiKit.dp(this@MainActivity, 16)
                bottomMargin = UiKit.dp(this@MainActivity, if (isCompactH) 5 else 8)
            }
            background = UiKit.rippleRounded(
                this@MainActivity,
                UiKit.statusWarnSoft(this@MainActivity),
                14f
            )
            addView(ImageView(this@MainActivity).apply {
                val s = UiKit.dp(this@MainActivity, 16)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(this@MainActivity, 8) }
                setImageResource(R.drawable.ic_bolt)
                imageTintList = ColorStateList.valueOf(UiKit.color(this@MainActivity, R.color.status_warn))
            })
            axBannerText = TextView(this@MainActivity).apply {
                text = getString(R.string.settings_auto_copy_sub)
                textSize = 12.5f
                typeface = Typography.medium
                setTextColor(UiKit.color(this@MainActivity, R.color.status_warn))
                maxLines = 2
                ellipsize = TextUtils.TruncateAt.END
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                    marginEnd = UiKit.dp(this@MainActivity, 8)
                }
            }
            addView(axBannerText)
            addView(
                UiKit.makeCircleIconButton(
                    this@MainActivity,
                    iconRes = R.drawable.ic_close,
                    contentDesc = getString(R.string.banner_dismiss),
                    sizeDp = 36,
                    iconSizeDp = 15,
                    fillColor = Color.TRANSPARENT,
                    tintColor = UiKit.color(this@MainActivity, R.color.status_warn)
                ) {
                    axBannerDismissed = true
                    UiPrefs.setAxBannerDismissed(this@MainActivity, true)
                    axBanner.visibility = View.GONE
                }
            )
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                clearComposerFocus(hideKeyboard = true)
                openSettingsSheet(openBackgroundGroup = true)
            }
        }
        middleCol.addView(axBanner)

        // ── ③ 分段筛选胶囊条（横屏紧凑垂直间距，扩大列表视口） ──
        filterBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(
                UiKit.dp(this@MainActivity, 16),
                UiKit.dp(this@MainActivity, if (isCompactH) 0 else 2),
                UiKit.dp(this@MainActivity, 16),
                UiKit.dp(this@MainActivity, if (isCompactH) 6 else 10)
            )
        }
        val chipsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        FilterTab.entries.forEachIndexed { idx, tab ->
            if (idx > 0) chipsRow.addView(UiKit.spaceX(this, 8))
            val chip = TextView(this).apply {
                text = getString(tab.labelRes)
                textSize = 13f
                setPadding(
                    UiKit.dp(this@MainActivity, 15),
                    UiKit.dp(this@MainActivity, if (isCompactH) 5 else 7),
                    UiKit.dp(this@MainActivity, 15),
                    UiKit.dp(this@MainActivity, if (isCompactH) 5 else 7)
                )
                setOnClickListener {
                    it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    clearComposerFocus(hideKeyboard = true)
                    if (activeFilter != tab) {
                        activeFilter = tab
                        renderSnapshot(latestSnapshot)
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
        val searchBtn = UiKit.makeCircleIconButton(
            this,
            R.drawable.ic_search,
            getString(R.string.list_search),
            sizeDp = 36,
            iconSizeDp = 17,
            fillColor = UiKit.color(this, R.color.bg_surface),
            bordered = true
        ) {
            clearComposerFocus(hideKeyboard = true)
            toggleSearchBar()
        }
        selectToggleBtn = TextView(this).apply {
            text = getString(R.string.list_select)
            textSize = 13f
            typeface = Typography.mediumBold
            gravity = Gravity.CENTER
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            minHeight = UiKit.dp(this@MainActivity, 36)
            setTextColor(UiKit.color(this@MainActivity, R.color.brand_accent))
            setPadding(UiKit.dp(this@MainActivity, 10), UiKit.dp(this@MainActivity, 6), UiKit.dp(this@MainActivity, 8), UiKit.dp(this@MainActivity, 6))
            background = UiKit.rippleRounded(this@MainActivity, Color.TRANSPARENT, 10f)
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                clearComposerFocus(hideKeyboard = true)
                enterSelectionMode()
            }
        }
        filterBar.addView(chipScroller)
        filterBar.addView(countBadge)
        filterBar.addView(UiKit.spaceX(this, 6))
        filterBar.addView(searchBtn)
        filterBar.addView(UiKit.spaceX(this, 4))
        filterBar.addView(selectToggleBtn)
        middleCol.addView(filterBar)

        // ── ③.5 搜索栏（默认隐藏，点放大镜展开；纯本地过滤，无需 Bridge 方法） ──
        fun searchInputBg(focused: Boolean) = UiKit.roundedBg(
            this,
            UiKit.color(this, R.color.bg_surface),
            18f,
            strokeWidthPx = maxOf(1, UiKit.dp(this, if (focused) 2 else 1)),
            strokeColor = UiKit.color(this, if (focused) R.color.brand_accent else R.color.stroke_subtle)
        )
        searchInput = EditText(this).apply {
            hint = getString(R.string.list_search_hint)
            setHintTextColor(UiKit.color(this@MainActivity, R.color.text_tertiary))
            setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
            textSize = 14.5f
            inputType = InputType.TYPE_CLASS_TEXT
            isSingleLine = true
            minHeight = UiKit.dp(this@MainActivity, 38)
            imeOptions = EditorInfo.IME_ACTION_SEARCH
            setPadding(UiKit.dp(this@MainActivity, 14), UiKit.dp(this@MainActivity, 8), UiKit.dp(this@MainActivity, 14), UiKit.dp(this@MainActivity, 8))
            background = searchInputBg(focused = false)
            setOnFocusChangeListener { _, hasFocus -> background = searchInputBg(hasFocus) }
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            setOnEditorActionListener { _, actionId, _ ->
                if (actionId == EditorInfo.IME_ACTION_SEARCH) {
                    clearComposerFocus(hideKeyboard = true)
                    true
                } else {
                    false
                }
            }
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
                override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
                override fun afterTextChanged(s: Editable?) {
                    val q = s?.toString()?.trim().orEmpty()
                    if (q != searchQuery) {
                        searchQuery = q
                        renderSnapshot(latestSnapshot)
                    }
                }
            })
        }
        searchBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(
                UiKit.dp(this@MainActivity, 16),
                0,
                UiKit.dp(this@MainActivity, 12),
                UiKit.dp(this@MainActivity, 8)
            )
            addView(searchInput)
            addView(UiKit.spaceX(this@MainActivity, 4))
            addView(TextView(this@MainActivity).apply {
                text = getString(R.string.common_cancel)
                textSize = 13.5f
                gravity = Gravity.CENTER
                maxLines = 1
                minHeight = UiKit.dp(this@MainActivity, 36)
                setTextColor(UiKit.color(this@MainActivity, R.color.brand_accent))
                setPadding(UiKit.dp(this@MainActivity, 10), UiKit.dp(this@MainActivity, 6), UiKit.dp(this@MainActivity, 10), UiKit.dp(this@MainActivity, 6))
                background = UiKit.rippleRounded(this@MainActivity, Color.TRANSPARENT, 10f)
                setOnClickListener {
                    it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    closeSearchBar()
                }
            })
            visibility = View.GONE
        }
        middleCol.addView(searchBar)

        // ── ③.6 多选操作条（进入多选后顶替筛选条） ──
        selectionCountView = TextView(this).apply {
            textSize = 13.5f
            fontFeatureSettings = "tnum"
            typeface = Typography.mediumBold
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(UiKit.color(this@MainActivity, R.color.text_primary))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(this@MainActivity, 6)
            }
        }
        val selActionPadH = UiKit.dp(this, if (widthDp < 390) 7 else 10)
        selectAllBtn = TextView(this).apply {
            text = getString(R.string.list_select_all)
            textSize = 13f
            gravity = Gravity.CENTER
            maxLines = 1
            minHeight = UiKit.dp(this@MainActivity, 36)
            setTextColor(UiKit.color(this@MainActivity, R.color.brand_accent))
            setPadding(selActionPadH, UiKit.dp(this@MainActivity, 6), selActionPadH, UiKit.dp(this@MainActivity, 6))
            background = UiKit.rippleRounded(this@MainActivity, Color.TRANSPARENT, 10f)
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                selectAllVisible()
            }
        }
        deleteSelectedBtn = TextView(this).apply {
            text = getString(R.string.list_delete_selected)
            textSize = 13f
            typeface = Typography.mediumBold
            gravity = Gravity.CENTER
            maxLines = 1
            minHeight = UiKit.dp(this@MainActivity, 36)
            setTextColor(UiKit.color(this@MainActivity, R.color.status_danger))
            setPadding(selActionPadH, UiKit.dp(this@MainActivity, 6), selActionPadH, UiKit.dp(this@MainActivity, 6))
            background = UiKit.rippleRounded(this@MainActivity, Color.TRANSPARENT, 10f)
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                confirmDeleteSelected()
            }
        }
        selectionBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(
                UiKit.dp(this@MainActivity, 16),
                UiKit.dp(this@MainActivity, 2),
                UiKit.dp(this@MainActivity, 10),
                UiKit.dp(this@MainActivity, 10)
            )
            addView(selectionCountView)
            addView(selectAllBtn)
            addView(deleteSelectedBtn)
            addView(TextView(this@MainActivity).apply {
                text = getString(R.string.common_cancel)
                textSize = 13f
                gravity = Gravity.CENTER
                maxLines = 1
                minHeight = UiKit.dp(this@MainActivity, 36)
                setTextColor(UiKit.color(this@MainActivity, R.color.text_secondary))
                setPadding(selActionPadH, UiKit.dp(this@MainActivity, 6), selActionPadH, UiKit.dp(this@MainActivity, 6))
                background = UiKit.rippleRounded(this@MainActivity, Color.TRANSPARENT, 10f)
                setOnClickListener {
                    it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    exitSelectionMode()
                }
            })
            visibility = View.GONE
        }
        middleCol.addView(selectionBar)

        // ── ④ 主内容舞台：历史卡片列表 + 轻盈行动空状态 ──
        val stage = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        }

        adapter = ItemAdapter(
            listSpanCount = spanCount,
            onCopy = { item ->
                clearComposerFocus(hideKeyboard = true)
                copyItemToClipboard(item)
            },
            onPreviewImage = { item ->
                clearComposerFocus(hideKeyboard = true)
                SyncSheets.showImagePreview(
                    activity = this,
                    item = item,
                    onCopyImage = { copyItemToClipboard(item) },
                    onShareImage = { shareItemImage(item) }
                )
            }
        )

        recyclerView = RecyclerView(this).apply {
            layoutManager = if (spanCount > 1) {
                StaggeredGridLayoutManager(spanCount, StaggeredGridLayoutManager.VERTICAL).apply {
                    gapStrategy = StaggeredGridLayoutManager.GAP_HANDLING_NONE
                }
            } else {
                LinearLayoutManager(this@MainActivity)
            }
            adapter = this@MainActivity.adapter
            clipToPadding = false
            // 多列瀑布流下每张卡片左右各有 6dp 半间距，外缘补偿至 10dp 与顶栏 16dp 视觉齐平
            val sidePadDp = if (spanCount > 1) 10 else 16
            setPadding(
                UiKit.dp(this@MainActivity, sidePadDp),
                UiKit.dp(this@MainActivity, 2),
                UiKit.dp(this@MainActivity, sidePadDp),
                UiKit.dp(this@MainActivity, 12)
            )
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
            setPadding(
                UiKit.dp(this@MainActivity, 32),
                UiKit.dp(this@MainActivity, if (isCompactH) 14 else 24),
                UiKit.dp(this@MainActivity, 32),
                UiKit.dp(this@MainActivity, if (isCompactH) 18 else 32)
            )
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER)
        }
        // 柔和品牌淡蓝光晕托底徽章
        val emptyIconWrap = FrameLayout(this).apply {
            val s = UiKit.dp(this@MainActivity, 72)
            layoutParams = LinearLayout.LayoutParams(s, s).apply { bottomMargin = UiKit.dp(this@MainActivity, 16) }
            background = UiKit.roundedBg(this@MainActivity, UiKit.brandAccentSoft(this@MainActivity), 24f)
            addView(ImageView(this@MainActivity).apply {
                val innerS = UiKit.dp(this@MainActivity, 34)
                layoutParams = FrameLayout.LayoutParams(innerS, innerS, Gravity.CENTER)
                setImageResource(R.drawable.ic_sync_tile)
                imageTintList = ColorStateList.valueOf(UiKit.color(this@MainActivity, R.color.brand_accent))
            })
        }
        emptyTitleView = TextView(this).apply {
            textSize = 16.5f
            typeface = Typography.mediumBold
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
            minimumHeight = UiKit.dp(this@MainActivity, 44)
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
                text = getString(R.string.qr_show)
                textSize = 13.5f
                typeface = Typography.mediumBold
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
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
            minimumHeight = UiKit.dp(this@MainActivity, 44)
            setPadding(UiKit.dp(this@MainActivity, 18), UiKit.dp(this@MainActivity, 11), UiKit.dp(this@MainActivity, 18), UiKit.dp(this@MainActivity, 11))
            background = UiKit.rippleRounded(
                this@MainActivity,
                UiKit.brandAccentSoft(this@MainActivity),
                99f
            )
            addView(ImageView(this@MainActivity).apply {
                val s = UiKit.dp(this@MainActivity, 17)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(this@MainActivity, 7) }
                setImageResource(R.drawable.ic_clipboard_send)
                imageTintList = ColorStateList.valueOf(UiKit.color(this@MainActivity, R.color.brand_accent))
            })
            addView(TextView(this@MainActivity).apply {
                text = getString(R.string.send_clipboard)
                textSize = 13.5f
                typeface = Typography.mediumBold
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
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

        // 外包 ScrollView，防止横屏、弹起软键盘或大字体时操作按钮被底部输入栏截断
        emptyStateScroll = ScrollView(this).apply {
            isFillViewport = true
            isVerticalScrollBarEnabled = false
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            addView(emptyStateBox)
        }

        stage.addView(recyclerView)
        stage.addView(emptyStateScroll)
        listFooter = TextView(this).apply {
            text = getString(R.string.list_footer_limit, SyncRepository.MAX_ITEMS)
            textSize = 12f
            gravity = Gravity.CENTER
            setTextColor(UiKit.color(this@MainActivity, R.color.text_tertiary))
            setBackgroundColor(UiKit.color(this@MainActivity, R.color.bg_canvas))
            setPadding(UiKit.dp(this@MainActivity, 16), UiKit.dp(this@MainActivity, 6), UiKit.dp(this@MainActivity, 16), UiKit.dp(this@MainActivity, 6))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
            visibility = View.GONE
        }
        middleCol.addView(stage)
        middleCol.addView(listFooter)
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
                UiKit.dp(this@MainActivity, if (isCompactH) 7 else 10),
                UiKit.dp(this@MainActivity, 14),
                0
            )
            layoutParams = LinearLayout.LayoutParams(composerColWidth, ViewGroup.LayoutParams.WRAP_CONTENT)
        }

        val pushClipBtn = UiKit.makeCircleIconButton(
            this,
            iconRes = R.drawable.ic_clipboard_send,
            contentDesc = getString(R.string.send_clipboard),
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
            contentDesc = getString(R.string.pick_image),
            sizeDp = 40,
            iconSizeDp = 20,
            fillColor = UiKit.color(this, R.color.bg_surface_variant),
            tintColor = UiKit.color(this, R.color.text_primary)
        ) {
            clearComposerFocus(hideKeyboard = true)
            if (!latestSnapshot.syncImages) {
                showFeedback(getString(R.string.push_images_disabled))
                return@makeCircleIconButton
            }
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
            hint = getString(R.string.composer_hint)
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
            // 平板外接物理键盘：Enter 或 Ctrl/Meta+Enter 直接发送，Shift+Enter 换行
            setOnKeyListener { _, keyCode, keyEvent ->
                if (keyCode == KeyEvent.KEYCODE_ENTER && keyEvent.action == KeyEvent.ACTION_DOWN) {
                    if (!keyEvent.isShiftPressed || keyEvent.isCtrlPressed || keyEvent.isMetaPressed) {
                        sendComposerText()
                        return@setOnKeyListener true
                    }
                }
                false
            }
        }
        applyComposerFocusVisual(false)

        fun updateSendButtonState(hasText: Boolean) {
            if (lastComposerHasText == hasText) return
            lastComposerHasText = hasText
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
            contentDesc = getString(R.string.send_text),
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

    // ==================== 搜索 / 多选 / 清空 ====================

    private fun syncBackInterceptState() {
        if (::backInterceptCallback.isInitialized) {
            val searchOpen = ::searchBar.isInitialized && searchBar.visibility == View.VISIBLE
            backInterceptCallback.isEnabled = selectionMode || searchOpen
        }
    }

    private fun toggleSearchBar() {
        if (searchBar.visibility == View.VISIBLE) {
            closeSearchBar()
        } else {
            exitSelectionMode()
            searchBar.visibility = View.VISIBLE
            syncBackInterceptState()
            searchInput.requestFocus()
            val imm = getSystemService(INPUT_METHOD_SERVICE) as? InputMethodManager
            imm?.showSoftInput(searchInput, InputMethodManager.SHOW_IMPLICIT)
        }
    }

    private fun closeSearchBar() {
        searchBar.visibility = View.GONE
        syncBackInterceptState()
        if (searchInput.text?.isNotEmpty() == true) searchInput.setText("")
        if (searchQuery.isNotEmpty()) {
            searchQuery = ""
            renderSnapshot(latestSnapshot)
        }
        clearComposerFocus(hideKeyboard = true)
    }

    private fun enterSelectionMode() {
        if (adapter.itemCount == 0) {
            showFeedback(getString(R.string.list_nothing_to_select))
            return
        }
        closeSearchBar()
        selectionMode = true
        selectedIds.clear()
        renderSnapshot(latestSnapshot)
    }

    private fun exitSelectionMode() {
        if (!selectionMode && selectedIds.isEmpty()) return
        selectionMode = false
        selectedIds.clear()
        renderSnapshot(latestSnapshot)
    }

    private fun selectAllVisible() {
        val visible = adapter.currentItems()
        val allSelected = visible.isNotEmpty() && visible.all { it.id in selectedIds }
        selectedIds.clear()
        if (!allSelected) {
            visible.forEach { selectedIds.add(it.id) }
        }
        adapter.notifyItemRangeChanged(0, visible.size, PAYLOAD_SELECTION)
        renderSelectionBar()
    }

    private fun confirmDeleteSelected() {
        val ids = selectedIds.toList()
        if (ids.isEmpty()) {
            showFeedback(getString(R.string.list_nothing_selected))
            return
        }
        MaterialAlertDialogBuilder(this)
            .setTitle(getString(R.string.dialog_delete_selected_title, ids.size))
            .setMessage(R.string.dialog_delete_selected_body)
            .setPositiveButton(R.string.list_delete_selected) { _, _ ->
                SyncController.deleteItems(this, ids)
                selectionMode = false
                selectedIds.clear()
                renderState()
                showFeedback(getString(R.string.list_deleted_selected, ids.size))
            }
            .setNegativeButton(R.string.common_cancel, null)
            .show()
    }

    private fun renderSelectionBar() {
        syncBackInterceptState()
        if (!selectionMode) {
            selectionBar.visibility = View.GONE
            filterBar.visibility = View.VISIBLE
            return
        }
        filterBar.visibility = View.GONE
        searchBar.visibility = View.GONE
        selectionBar.visibility = View.VISIBLE
        selectionCountView.text = getString(R.string.list_selected_count, selectedIds.size)
        val visible = adapter.currentItems()
        val allSelected = visible.isNotEmpty() && visible.all { it.id in selectedIds }
        selectAllBtn.text = getString(if (allSelected) R.string.list_deselect_all else R.string.list_select_all)
        deleteSelectedBtn.setTextColor(
            UiKit.color(this, if (selectedIds.isNotEmpty()) R.color.status_danger else R.color.on_disabled)
        )
    }

    private fun sendComposerText() {
        val text = composerInput.text?.toString()?.trim().orEmpty()
        if (text.isEmpty()) {
            showFeedback(getString(R.string.composer_empty))
            return
        }
        pushTextViaBridge(text, isManual = true) { status ->
            if (status == SyncEngine.PushStatus.SENT ||
                status == SyncEngine.PushStatus.QUEUED ||
                status == SyncEngine.PushStatus.DUPLICATE
            ) {
                composerInput.setText("")
            }
            renderState()
            showPushStatusFeedback(status, getString(R.string.text_sent))
        }
    }

    // ==================== 旗舰剪贴板卡片列表（统一操作材质 + 设备图标 + 置顶收藏 + 零重复文案） ====================

    private inner class ItemAdapter(
        private val listSpanCount: Int,
        private val onCopy: (SyncedItem) -> Unit,
        private val onPreviewImage: (SyncedItem) -> Unit
    ) : RecyclerView.Adapter<ItemAdapter.VH>() {

        private var data: List<SyncedItem> = emptyList()

        fun replaceDataAndRebind(newData: List<SyncedItem>) {
            data = newData
            notifyDataSetChanged()
        }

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
            val cardBg: GradientDrawable,
            val checkView: ImageView,
            val sourcePill: LinearLayout,
            val sourcePillBg: GradientDrawable,
            val sourceIcon: ImageView,
            val sourceLabel: TextView,
            val pinBadge: TextView,
            val timeView: TextView,
            val colorRow: LinearLayout,
            val colorSwatch: View,
            val colorSwatchBg: GradientDrawable,
            val colorLabel: TextView,
            val bodyView: TextView,
            val imageFrame: FrameLayout,
            val imageView: ImageView,
            val metaDetailView: TextView,
            val copyBtn: ImageButton,
            val moreBtn: ImageButton
        ) : RecyclerView.ViewHolder(card)

        override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): VH {
            val ctx = parent.context
            val cardBg = UiKit.roundedBg(
                ctx,
                UiKit.color(ctx, R.color.bg_surface),
                18f,
                strokeWidthPx = maxOf(1, UiKit.dp(ctx, 1)),
                strokeColor = UiKit.color(ctx, R.color.stroke_subtle)
            )
            val card = UiKit.makeCard(ctx, cornerDp = 18f, clickable = true, elevated = true).apply {
                background = RippleDrawable(
                    ColorStateList.valueOf(UiKit.color(ctx, R.color.ripple_color)),
                    cardBg,
                    UiKit.roundedBg(ctx, Color.WHITE, 18f)
                )
                setPadding(UiKit.dp(ctx, 16), UiKit.dp(ctx, 14), UiKit.dp(ctx, 16), UiKit.dp(ctx, 10))
                layoutParams = if (listSpanCount > 1) {
                    val halfGap = UiKit.dp(ctx, 6)
                    StaggeredGridLayoutManager.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT
                    ).apply {
                        setMargins(halfGap, 0, halfGap, UiKit.dp(ctx, 12))
                    }
                } else {
                    RecyclerView.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT
                    ).apply {
                        bottomMargin = UiKit.dp(ctx, 10)
                    }
                }
            }

            // 顶行：多选勾选框（仅多选态可见）+ 带设备图标的来源徽标 + 置顶星标 + 相对时间
            val metaRow = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            val checkView = ImageView(ctx).apply {
                val s = UiKit.dp(ctx, 20)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(ctx, 8) }
                setImageResource(R.drawable.ic_checkbox_outline)
                imageTintList = ColorStateList.valueOf(UiKit.color(ctx, R.color.text_tertiary))
                visibility = View.GONE
            }
            metaRow.addView(checkView)
            val sourceIcon = ImageView(ctx).apply {
                val s = UiKit.dp(ctx, 13)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(ctx, 5) }
            }
            val sourceLabel = TextView(ctx).apply {
                textSize = 11.5f
                typeface = Typography.medium
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
                maxWidth = UiKit.dp(ctx, 144)
            }
            val sourcePillBg = UiKit.roundedBg(ctx, UiKit.color(ctx, R.color.bg_surface_variant), 99f)
            val sourcePill = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(UiKit.dp(ctx, 8), UiKit.dp(ctx, 4), UiKit.dp(ctx, 9), UiKit.dp(ctx, 4))
                background = sourcePillBg
                addView(sourceIcon)
                addView(sourceLabel)
            }
            val pinBadge = TextView(ctx).apply {
                textSize = 11f
                typeface = Typography.mediumBold
                maxLines = 1
                setTextColor(UiKit.color(ctx, R.color.star_active))
                setPadding(UiKit.dp(ctx, 8), UiKit.dp(ctx, 3), UiKit.dp(ctx, 8), UiKit.dp(ctx, 3))
                background = UiKit.roundedBg(ctx, UiKit.starActiveSoft(ctx), 99f)
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                    marginStart = UiKit.dp(ctx, 6)
                }
                visibility = View.GONE
            }
            val timeView = TextView(ctx).apply {
                textSize = 11.5f
                fontFeatureSettings = "tnum"
                maxLines = 1
                setTextColor(UiKit.color(ctx, R.color.text_tertiary))
                gravity = Gravity.END
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                    marginStart = UiKit.dp(ctx, 8)
                }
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
            val colorSwatchBg = UiKit.roundedBg(
                ctx,
                Color.TRANSPARENT,
                9f,
                strokeWidthPx = maxOf(1, UiKit.dp(ctx, 1)),
                strokeColor = UiKit.color(ctx, R.color.stroke_strong)
            )
            val colorSwatch = View(ctx).apply {
                val s = UiKit.dp(ctx, 30)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(ctx, 10) }
                background = colorSwatchBg
            }
            val colorLabel = TextView(ctx).apply {
                textSize = 16f
                typeface = Typography.mono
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
                maxHeight = UiKit.dp(ctx, if (listSpanCount > 1) 240 else 224)
                scaleType = ImageView.ScaleType.FIT_CENTER
            }
            imageFrame.addView(imageView)

            // 底部极简克制操作行：左侧真实元数据，右侧只留「复制 + 更多」（其余操作收进更多菜单）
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
                    sizeDp = 38, iconSizeDp = 17,
                    fillColor = Color.TRANSPARENT,
                    tintColor = UiKit.color(ctx, tintRes)
                ) {}

            val copyBtn = cardActionIcon(R.drawable.ic_copy, getString(R.string.action_copy), R.color.text_secondary)
            val moreBtn = cardActionIcon(R.drawable.ic_more_vert, getString(R.string.action_more), R.color.text_secondary).apply {
                // 视觉右边缘向右侧略作 8dp 补偿对齐右上角时间文字
                (layoutParams as LinearLayout.LayoutParams).marginEnd = -UiKit.dp(ctx, 8)
            }

            actionRow.addView(metaDetailView)
            actionRow.addView(copyBtn)
            actionRow.addView(UiKit.spaceX(ctx, 4))
            actionRow.addView(moreBtn)

            card.addView(metaRow)
            card.addView(colorRow)
            card.addView(bodyView)
            card.addView(imageFrame)
            card.addView(actionRow)

            return VH(
                card, cardBg, checkView, sourcePill, sourcePillBg, sourceIcon, sourceLabel, pinBadge, timeView,
                colorRow, colorSwatch, colorSwatchBg, colorLabel,
                bodyView, imageFrame, imageView,
                metaDetailView, copyBtn, moreBtn
            )
        }

        fun currentItems(): List<SyncedItem> = data

        override fun getItemCount(): Int = data.size

        private fun bindSelectionVisual(holder: VH, item: SyncedItem) {
            val ctx = holder.card.context
            val selected = selectionMode && selectedIds.contains(item.id)
            holder.checkView.visibility = if (selectionMode) View.VISIBLE else View.GONE
            holder.checkView.setImageResource(
                if (selected) R.drawable.ic_checkbox_checked else R.drawable.ic_checkbox_outline
            )
            // 选中态图标自带蓝底白勾，禁止叠加 SRC_IN 着色以免把对勾染糊成纯色方块
            holder.checkView.imageTintList = if (selected) {
                null
            } else {
                ColorStateList.valueOf(UiKit.color(ctx, R.color.text_tertiary))
            }
            // 原地修改复用的 GradientDrawable，避免每次绑定分配新 RippleDrawable 或打断点击水波纹
            holder.cardBg.setColor(
                if (selected) UiKit.brandAccentSoft(ctx) else UiKit.color(ctx, R.color.bg_surface)
            )
            holder.cardBg.setStroke(
                maxOf(1, UiKit.dp(ctx, if (selected) 2 else 1)),
                UiKit.color(ctx, if (selected) R.color.brand_accent else R.color.stroke_subtle)
            )
            holder.copyBtn.visibility = if (selectionMode) View.GONE else View.VISIBLE
            holder.moreBtn.visibility = if (selectionMode) View.GONE else View.VISIBLE
        }

        override fun onBindViewHolder(holder: VH, position: Int, payloads: MutableList<Any>) {
            if (payloads.contains(PAYLOAD_SELECTION)) {
                bindSelectionVisual(holder, data[position])
                return
            }
            super.onBindViewHolder(holder, position, payloads)
        }

        override fun onBindViewHolder(holder: VH, position: Int) {
            val item = data[position]
            val ctx = holder.card.context

            // 设备来源语义区分（本机按平板/手机自动匹配图标，远端按平板/手机/电脑三分类匹配）
            val isLocalDevice = item.sourceAppName.equals(latestSnapshot.deviceName, ignoreCase = true) ||
                item.sourceAppName.contains(Build.MODEL, ignoreCase = true)
            if (isLocalDevice) {
                val localForm = if (WindowLayout.isTabletDevice(ctx)) {
                    WindowLayout.DeviceForm.TABLET
                } else {
                    WindowLayout.DeviceForm.PHONE
                }
                holder.sourceIcon.setImageResource(WindowLayout.iconResFor(localForm))
                holder.sourceIcon.imageTintList = ColorStateList.valueOf(UiKit.color(ctx, R.color.text_secondary))
                holder.sourceLabel.text = getString(R.string.source_local)
                holder.sourceLabel.setTextColor(UiKit.color(ctx, R.color.text_secondary))
                holder.sourcePillBg.setColor(UiKit.color(ctx, R.color.bg_surface_variant))
            } else {
                val srcName = item.sourceAppName.ifEmpty { getString(R.string.source_remote) }
                val remoteForm = WindowLayout.classifyRemoteDevice(srcName)
                holder.sourceIcon.setImageResource(WindowLayout.iconResFor(remoteForm))
                holder.sourceIcon.imageTintList = ColorStateList.valueOf(UiKit.color(ctx, R.color.brand_accent))
                holder.sourceLabel.text = srcName
                holder.sourceLabel.setTextColor(UiKit.color(ctx, R.color.brand_accent))
                holder.sourcePillBg.setColor(UiKit.brandAccentSoft(ctx))
            }

            holder.timeView.text = UiKit.formatRelativeTime(ctx, item.lastUsedAtMs.takeIf { it > 0 } ?: item.createdAtMs)

            val starred = item.isPinned || item.isFavorite
            if (starred) {
                holder.pinBadge.text = getString(R.string.badge_pinned)
                holder.pinBadge.visibility = View.VISIBLE
            } else {
                holder.pinBadge.visibility = View.GONE
            }

            // 多选态：勾选框 + 选中描边；普通态：整卡点击即复制
            bindSelectionVisual(holder, item)

            holder.colorRow.visibility = View.GONE
            holder.bodyView.visibility = View.GONE
            holder.imageFrame.visibility = View.GONE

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
                    holder.metaDetailView.text = item.title.ifEmpty { getString(R.string.meta_image) }
                    val path = item.localImagePath
                    if (!path.isNullOrEmpty()) {
                        // 不在主线程执行 File(path).exists() 磁盘 stat()，由后台解码缺失回调温和回退占位文案
                        holder.imageFrame.visibility = View.VISIBLE
                        val stageW = recyclerView.width.takeIf { it > 0 } ?: ctx.resources.displayMetrics.widthPixels
                        val reqW = (stageW / listSpanCount).coerceAtLeast(UiKit.dp(ctx, 180))
                        val reqH = UiKit.dp(ctx, if (listSpanCount > 1) 240 else 224)
                        ThumbnailLoader.load(path, holder.imageView, reqW, reqH) {
                            holder.imageFrame.visibility = View.GONE
                            holder.bodyView.visibility = View.VISIBLE
                            holder.bodyView.setTextColor(UiKit.color(ctx, R.color.text_secondary))
                            holder.bodyView.text = getString(R.string.image_loading)
                        }
                        holder.imageFrame.setOnClickListener {
                            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                            if (selectionMode) {
                                toggleSelection(item.id)
                            } else {
                                onPreviewImage(item)
                            }
                        }
                    } else {
                        holder.bodyView.visibility = View.VISIBLE
                        holder.bodyView.setTextColor(UiKit.color(ctx, R.color.text_secondary))
                        holder.bodyView.text = getString(R.string.image_loading)
                    }
                }

                parsedColor != null -> {
                    holder.metaDetailView.text = getString(R.string.meta_color)
                    holder.colorRow.visibility = View.VISIBLE
                    holder.colorSwatchBg.setColor(parsedColor)
                    holder.colorLabel.text = item.colorHex.ifEmpty { rawText.trim() }.uppercase()
                }

                else -> {
                    holder.metaDetailView.text = getString(if (isLink) R.string.meta_link else R.string.meta_text, rawText.length)
                    holder.bodyView.visibility = View.VISIBLE
                    holder.bodyView.text = rawText
                    holder.bodyView.setTextColor(
                        UiKit.color(ctx, if (isLink) R.color.brand_accent else R.color.text_primary)
                    )
                }
            }

            holder.card.setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
                if (selectionMode) {
                    toggleSelection(item.id)
                } else {
                    onCopy(item)
                }
            }
            holder.card.setOnLongClickListener {
                if (selectionMode) {
                    toggleSelection(item.id)
                } else if (item.kind == "image") {
                    onPreviewImage(item)
                } else {
                    inspectTextItem(item)
                }
                true
            }
            holder.copyBtn.setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
                onCopy(item)
            }
            holder.moreBtn.setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                showItemMenu(item)
            }
        }
    }

    private fun toggleSelection(itemId: String) {
        if (!selectedIds.remove(itemId)) selectedIds.add(itemId)
        val idx = adapter.currentItems().indexOfFirst { it.id == itemId }
        if (idx >= 0) {
            adapter.notifyItemChanged(idx, PAYLOAD_SELECTION)
        } else {
            adapter.notifyDataSetChanged()
        }
        renderSelectionBar()
    }

    /** 卡片「更多」菜单：置顶 / 打开链接 / 保存分享 / 查看全文 / 删除。 */
    private fun showItemMenu(item: SyncedItem) {
        val rawText = item.textContent.ifEmpty { item.title }
        val isLink = item.kind == "link" ||
            rawText.startsWith("http://", ignoreCase = true) ||
            rawText.startsWith("https://", ignoreCase = true)
        val starred = item.isPinned || item.isFavorite
        val labels = ArrayList<String>()
        val actions = ArrayList<() -> Unit>()

        labels.add(getString(if (starred) R.string.menu_unpin else R.string.menu_pin))
        actions.add { onToggleFavoriteItem(item) }
        if (isLink) {
            labels.add(getString(R.string.menu_open_link))
            actions.add { onOpenLinkItem(rawText.trim()) }
        }
        if (item.kind == "image") {
            labels.add(getString(R.string.menu_save_share))
            actions.add { shareItemImage(item) }
        } else {
            labels.add(getString(R.string.menu_view_full))
            actions.add { inspectTextItem(item) }
        }
        labels.add(getString(R.string.menu_delete))
        actions.add { deleteItemWithConfirm(item) }

        MaterialAlertDialogBuilder(this)
            .setItems(labels.toTypedArray()) { _, which -> actions[which]() }
            .show()
    }

    private fun onToggleFavoriteItem(item: SyncedItem) {
        clearComposerFocus(hideKeyboard = true)
        val isFav = SyncController.togglePin(this, item.id)
        renderState()
        showFeedback(if (isFav) getString(R.string.pin_on) else getString(R.string.pin_off))
    }

    private fun onOpenLinkItem(url: String) {
        clearComposerFocus(hideKeyboard = true)
        suppressNextResumeClipboardSync = true
        runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
            .onFailure { showFeedback(getString(R.string.open_link_failed)) }
    }

    private fun inspectTextItem(item: SyncedItem) {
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
                startActivity(Intent.createChooser(share, getString(R.string.share_text_chooser)))
            }
        )
    }

    private fun deleteItemWithConfirm(item: SyncedItem) {
        clearComposerFocus(hideKeyboard = true)
        MaterialAlertDialogBuilder(this)
            .setTitle(getString(R.string.delete_item_title))
            .setMessage(getString(R.string.delete_item_body))
            .setPositiveButton(getString(R.string.delete_item_ok)) { _, _ ->
                SyncController.deleteItem(this, item.id)
                renderState()
                showFeedback(getString(R.string.delete_item_done))
            }
            .setNegativeButton(getString(R.string.common_cancel), null)
            .show()
    }
}
