package com.anshot.sync

import android.content.Context
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.text.Editable
import android.text.InputFilter
import android.text.TextUtils
import android.text.TextWatcher
import android.transition.TransitionManager
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.view.accessibility.AccessibilityNodeInfo
import android.view.inputmethod.EditorInfo
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import androidx.core.widget.NestedScrollView
import android.widget.TextView
import androidx.activity.OnBackPressedCallback
import androidx.annotation.ColorInt
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import com.google.android.material.bottomsheet.BottomSheetDialog
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import java.io.File
import java.lang.ref.WeakReference

/**
 * 同步设置抽屉（两级信息架构）：
 *
 * - 首屏只留「连接状态卡 + 5 个分组入口」，把术语密度压到最低；
 * - 组内详情在同一 BottomSheet 内切换（返回按钮回到首屏），不新增 Activity；
 * - 所有技术概念改用人话表达（见 docs/mobile-ux/model.md §3 术语表），原理类说明收进可折叠区；
 * - 危险操作（更换口令 / 清空记录 / 解除配对）一律先弹与实际行为一致的确认。
 */
internal object SettingsSheet {

    private enum class Group(val titleRes: Int) {
        SYNC_MODE(R.string.settings_group_sync_mode),
        AUTO_SYNC(R.string.settings_group_auto_sync),
        BACKGROUND(R.string.settings_group_background),
        ADVANCED(R.string.settings_group_advanced),
        ABOUT(R.string.settings_group_about)
    }

    private class Callbacks(
        val isAccessibilityEnabled: () -> Boolean,
        val onRefreshSnapshot: () -> SyncController.Snapshot,
        val onRequestNotificationPermission: () -> Unit,
        val onBeforeOpenSystemSettings: () -> Unit,
        val onInstallApk: (File) -> Unit,
        val onShowQRCode: () -> Unit,
        val onRescanQR: () -> Unit,
        val onToggleLocalHost: (Boolean) -> Unit,
        val onOpenManualConfig: (focusAccessKey: Boolean) -> Unit,
        val onRegeneratePassphrase: () -> Unit,
        val onClearHistory: (() -> Unit)?,
        val onStateChanged: () -> Unit,
        val onFeedback: (String) -> Unit,
        val onMutateSnap: ((SyncController.Snapshot) -> SyncController.Snapshot) -> Unit,
        val onRerender: () -> Unit,
        val onDismiss: () -> Unit
    )

    private class NavRowRefs(
        val row: LinearLayout,
        val titleView: TextView,
        val summaryView: TextView,
        val chevronView: ImageView
    )

    fun show(
        activity: AppCompatActivity,
        snapshot: SyncController.Snapshot,
        isAccessibilityEnabled: () -> Boolean,
        onRefreshSnapshot: () -> SyncController.Snapshot,
        onRequestNotificationPermission: () -> Unit,
        onBeforeOpenSystemSettings: () -> Unit,
        onInstallApk: (File) -> Unit,
        onShowQRCode: () -> Unit,
        onRescanQR: () -> Unit,
        onToggleLocalHost: (Boolean) -> Unit,
        onOpenManualConfig: (focusAccessKey: Boolean) -> Unit,
        onRegeneratePassphrase: () -> Unit,
        onClearHistory: (() -> Unit)? = null,
        onStateChanged: () -> Unit,
        onFeedback: (String) -> Unit,
        autoStartDownload: AppUpdateManager.ReleaseInfo? = null,
        openBackgroundGroup: Boolean = false
    ) {
        val dialog = BottomSheetDialog(activity)
        val twoPane = WindowLayout.useTwoPane(activity)
        val root = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(UiKit.dp(activity, 18), UiKit.dp(activity, 10), UiKit.dp(activity, 18), UiKit.dp(activity, 32))
        }
        val scroll = NestedScrollView(activity).apply {
            isVerticalScrollBarEnabled = false
            isFillViewport = true
            addView(root)
        }

        var snap = snapshot
        // 从更新弹窗进入直达「关于」，从后台体检横幅进入直达「后台与通知」；大屏双栏默认展示首项「同步方式」
        var currentGroup: Group? = when {
            autoStartDownload != null -> Group.ABOUT
            openBackgroundGroup -> Group.BACKGROUND
            twoPane -> Group.SYNC_MODE
            else -> null
        }
        val showSheetFeedback: (String) -> Unit = { msg ->
            if (!UiKit.showDialogFeedback(dialog, activity, msg)) {
                onFeedback(msg)
            }
        }
        val updateRenderer = UpdateCardRenderer(activity, onInstallApk, showSheetFeedback)
        var rerenderHolder: () -> Unit = {}
        var mutateSnapHolder: ((SyncController.Snapshot) -> SyncController.Snapshot) -> Unit = {}

        val cb = Callbacks(
            isAccessibilityEnabled = isAccessibilityEnabled,
            onRefreshSnapshot = onRefreshSnapshot,
            onRequestNotificationPermission = onRequestNotificationPermission,
            onBeforeOpenSystemSettings = onBeforeOpenSystemSettings,
            onInstallApk = onInstallApk,
            onShowQRCode = onShowQRCode,
            onRescanQR = onRescanQR,
            onToggleLocalHost = onToggleLocalHost,
            onOpenManualConfig = onOpenManualConfig,
            onRegeneratePassphrase = onRegeneratePassphrase,
            onClearHistory = onClearHistory,
            onStateChanged = onStateChanged,
            onFeedback = showSheetFeedback,
            onMutateSnap = { transform -> mutateSnapHolder(transform) },
            onRerender = { rerenderHolder() },
            onDismiss = { dialog.dismiss() }
        )

        var lastRootSignature: String = rootRenderSignature(snap, cb.isAccessibilityEnabled())
        var activeStatusHost: LinearLayout? = null
        var twoPaneDetailHost: LinearLayout? = null
        val navSummaryViews = HashMap<Group, TextView>()
        val navRowRefs = HashMap<Group, NavRowRefs>()
        val mainHandler = Handler(Looper.getMainLooper())
        var pendingRefreshTask: Runnable? = null
        lateinit var sheetBackCallback: OnBackPressedCallback

        fun syncNavSummaries() {
            if (navSummaryViews.isEmpty()) return
            val summaries = groupSummaries(activity, snap, cb.isAccessibilityEnabled())
            navSummaryViews.forEach { (g, tv) ->
                val text = summaries[g].orEmpty()
                if (tv.text?.toString() != text) {
                    tv.text = text
                }
                tv.visibility = if (text.isNotEmpty()) View.VISIBLE else View.GONE
            }
        }

        fun renderTwoPaneDetail(activeGroup: Group) {
            val host = twoPaneDetailHost ?: return
            host.removeAllViews()
            host.addView(TextView(activity).apply {
                text = activity.getString(activeGroup.titleRes)
                textSize = 15.5f
                typeface = Typography.mediumBold
                setTextColor(UiKit.color(activity, R.color.text_primary))
                setPadding(UiKit.dp(activity, 4), UiKit.dp(activity, 2), 0, UiKit.dp(activity, 10))
            })
            val detailCard = UiKit.makeCard(activity, cornerDp = 18f).apply {
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT
                )
            }
            host.addView(detailCard)
            when (activeGroup) {
                Group.SYNC_MODE -> buildSyncModeGroup(activity, detailCard, snap, cb)
                Group.AUTO_SYNC -> buildAutoSyncGroup(activity, detailCard, snap, cb)
                Group.BACKGROUND -> buildBackgroundGroup(activity, detailCard, snap, cb)
                Group.ADVANCED -> buildAdvancedGroup(activity, detailCard, snap, cb)
                Group.ABOUT -> buildAboutGroup(activity, host, detailCard, snap, cb, updateRenderer)
            }
        }

        fun selectTwoPaneGroup(target: Group) {
            if (currentGroup == target) return
            currentGroup = target
            navRowRefs.forEach { (g, refs) ->
                applyNavRowSelected(activity, refs, selected = g == target)
            }
            renderTwoPaneDetail(target)
        }

        fun renderPage() {
            val group = currentGroup
            sheetBackCallback.isEnabled = !twoPane && group != null
            root.removeAllViews()
            activeStatusHost = null
            twoPaneDetailHost = null
            navSummaryViews.clear()
            navRowRefs.clear()
            if (twoPane) {
                val activeGroup = group ?: Group.SYNC_MODE
                currentGroup = activeGroup
                lastRootSignature = rootRenderSignature(snap, cb.isAccessibilityEnabled())
                val hosts = buildTwoPanePage(
                    activity = activity,
                    root = root,
                    selectedGroup = activeGroup,
                    snap = snap,
                    cb = cb,
                    navSummaryViews = navSummaryViews,
                    navRowRefs = navRowRefs
                ) { target ->
                    selectTwoPaneGroup(target)
                }
                activeStatusHost = hosts.first
                twoPaneDetailHost = hosts.second
                renderTwoPaneDetail(activeGroup)
            } else if (group == null) {
                lastRootSignature = rootRenderSignature(snap, cb.isAccessibilityEnabled())
                activeStatusHost = buildRootPage(activity, root, snap, cb, navSummaryViews) { target ->
                    currentGroup = target
                    renderPage()
                }
            } else {
                buildGroupPage(activity, root, group, snap, cb, updateRenderer) {
                    currentGroup = null
                    snap = cb.onRefreshSnapshot()
                    renderPage()
                }
            }
            scroll.scrollTo(0, 0)
        }

        /** 本地增量乐观更新当前快照：多次连续拨动开关不互相覆盖，同时实时同步双栏左栏分组摘要。 */
        mutateSnapHolder = { transform ->
            snap = transform(snap)
            syncNavSummaries()
        }

        /** 重新拉取快照并重绘当前页（结构变动类操作后调用）。 */
        rerenderHolder = {
            snap = cb.onRefreshSnapshot()
            renderPage()
        }

        // 单栏二级分组页内按系统返回键优先退回首屏，首屏与双栏模式放行系统默认关闭与预测性返回手势
        sheetBackCallback = object : OnBackPressedCallback(!twoPane && currentGroup != null) {
            override fun handleOnBackPressed() {
                currentGroup = null
                snap = cb.onRefreshSnapshot()
                renderPage()
            }
        }
        dialog.onBackPressedDispatcher.addCallback(dialog, sheetBackCallback)

        // 抽屉停留在首屏或双栏左栏时实时跟随连接状态变化，内置 60ms 合并防抖并仅局部更新状态卡（绝不重置滚动或打断开关动画）
        val stateListener: () -> Unit = {
            mainHandler.post {
                if (!dialog.isShowing || activity.isFinishing || activity.isDestroyed) return@post
                pendingRefreshTask?.let { mainHandler.removeCallbacks(it) }
                val task = Runnable {
                    pendingRefreshTask = null
                    if (!dialog.isShowing || activity.isFinishing || activity.isDestroyed) return@Runnable
                    val fresh = cb.onRefreshSnapshot()
                    val prevRtt = snap.status.rttMs
                    snap = fresh
                    val sig = rootRenderSignature(fresh, cb.isAccessibilityEnabled())
                    val host = activeStatusHost
                    if (sig != lastRootSignature) {
                        lastRootSignature = sig
                        if (host != null && (twoPane || currentGroup == null)) {
                            host.removeAllViews()
                            host.addView(buildStatusCard(activity, fresh, cb))
                            syncNavSummaries()
                        }
                    } else if (fresh.status.rttMs != prevRtt && host != null && (twoPane || currentGroup == null)) {
                        // 仅 RTT 延迟数值变动时就地更新文本，避免每 25s 心跳整卡销毁重建。
                        val pres = StatusPresenter.present(fresh.status, fresh.isEnabled, fresh.isConfigured)
                        host.findViewWithTag<TextView>("anshot_status_title")?.let { tv ->
                            val nextTitle = StatusPresenter.resolve(activity, pres.title)
                            if (tv.text?.toString() != nextTitle) tv.text = nextTitle
                        }
                        host.findViewWithTag<TextView>("anshot_status_detail")?.let { tv ->
                            val nextDetail = StatusPresenter.resolve(activity, pres.detail)
                            if (tv.text?.toString() != nextDetail) tv.text = nextDetail
                        }
                    }
                }
                pendingRefreshTask = task
                mainHandler.postDelayed(task, 60L)
            }
        }
        SyncController.addStateListener(stateListener)

        val updateListener: (AppUpdateManager.UpdateState) -> Unit = { state ->
            if (dialog.isShowing && !activity.isFinishing && !activity.isDestroyed && currentGroup == Group.ABOUT) {
                updateRenderer.render(state)
            }
        }
        AppUpdateManager.addListener(updateListener)
        UiKit.bindDialogToLifecycle(dialog, activity) {
            pendingRefreshTask?.let { mainHandler.removeCallbacks(it) }
            pendingRefreshTask = null
            SyncController.removeStateListener(stateListener)
            AppUpdateManager.removeListener(updateListener)
            updateRenderer.dispose()
        }

        renderPage()

        applySheetBottomInsets(root, activity, minBottomDp = 32)
        dialog.setContentView(scroll)
        val sheetMaxW = if (twoPane) {
            WindowLayout.twoPaneSettingsMaxWidthDp(WindowLayout.widthDp(activity))
        } else {
            560
        }
        UiKit.styleBottomSheetWindow(dialog, activity, maxWidthDp = sheetMaxW)
        dialog.show()

        if (autoStartDownload != null) {
            val activityRef = WeakReference(activity)
            val appCtx = activity.applicationContext
            AppUpdateManager.downloadRelease(appCtx, autoStartDownload) { apkFile ->
                val act = activityRef.get() ?: return@downloadRelease
                if (!act.isFinishing && !act.isDestroyed) {
                    onInstallApk(apkFile)
                }
            }
        }
    }

    // ==================== 首屏：状态卡 + 分组入口 ====================

    private fun groupSummaries(
        activity: AppCompatActivity,
        snap: SyncController.Snapshot,
        axOn: Boolean
    ): Map<Group, String> {
        val report = BackgroundHealthChecker.inspect(activity)
        val autoSyncSummary = when {
            report.directBgClipboardGranted -> activity.getString(R.string.settings_auto_copy_direct_sub)
            report.accessibilityState == BackgroundHealthChecker.AccessibilityState.RUNNING || axOn ->
                activity.getString(R.string.settings_auto_copy_on_sub)
            report.accessibilityState == BackgroundHealthChecker.AccessibilityState.ZOMBIE_ENABLED_NOT_RUNNING ->
                activity.getString(R.string.settings_auto_copy_zombie_sub)
            else -> activity.getString(R.string.settings_auto_copy_sub)
        }
        return mapOf(
            Group.SYNC_MODE to syncModeSummary(activity, snap),
            Group.AUTO_SYNC to autoSyncSummary,
            Group.BACKGROUND to backgroundSummary(activity, snap, report),
            Group.ADVANCED to activity.getString(R.string.settings_manual_title),
            Group.ABOUT to snap.deviceName.ifEmpty { activity.getString(R.string.settings_device_name_sub) }
        )
    }

    private fun buildRootPage(
        activity: AppCompatActivity,
        root: LinearLayout,
        snap: SyncController.Snapshot,
        cb: Callbacks,
        navSummaryViews: MutableMap<Group, TextView>,
        onOpenGroup: (Group) -> Unit
    ): LinearLayout {
        root.addView(makeDragHandle(activity))
        root.addView(makeHeader(activity, activity.getString(R.string.settings_title), showBack = false, onBack = {}, onClose = cb.onDismiss))
        val statusHost = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
            addView(buildStatusCard(activity, snap, cb))
        }
        root.addView(statusHost)
        root.addView(UiKit.spaceY(activity, 12))

        val navCard = UiKit.makeCard(activity, cornerDp = 18f).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }
        val summaries = groupSummaries(activity, snap, cb.isAccessibilityEnabled())
        Group.entries.forEachIndexed { idx, group ->
            if (idx > 0) navCard.addView(UiKit.insetDivider(activity))
            val refs = makeNavRow(activity, activity.getString(group.titleRes), summaries[group].orEmpty()) { onOpenGroup(group) }
            navSummaryViews[group] = refs.summaryView
            navCard.addView(refs.row)
        }
        root.addView(navCard)
        return statusHost
    }

    /** 大屏平板双栏 Master-Detail 设置页：左栏固定状态卡 + 分组导航，右栏独立容器局部切换分组内容。 */
    private fun buildTwoPanePage(
        activity: AppCompatActivity,
        root: LinearLayout,
        selectedGroup: Group,
        snap: SyncController.Snapshot,
        cb: Callbacks,
        navSummaryViews: MutableMap<Group, TextView>,
        navRowRefs: MutableMap<Group, NavRowRefs>,
        onSelectGroup: (Group) -> Unit
    ): Pair<LinearLayout, LinearLayout> {
        root.addView(makeDragHandle(activity))
        root.addView(makeHeader(activity, activity.getString(R.string.settings_title), showBack = false, onBack = {}, onClose = cb.onDismiss))

        val columns = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }

        val leftPane = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                UiKit.dp(activity, 310),
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply {
                marginEnd = UiKit.dp(activity, 18)
            }
        }
        val statusHost = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
            addView(buildStatusCard(activity, snap, cb))
        }
        leftPane.addView(statusHost)
        leftPane.addView(UiKit.spaceY(activity, 12))

        val navCard = UiKit.makeCard(activity, cornerDp = 18f).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }
        val summaries = groupSummaries(activity, snap, cb.isAccessibilityEnabled())
        Group.entries.forEachIndexed { idx, group ->
            if (idx > 0) navCard.addView(UiKit.insetDivider(activity))
            val refs = makeNavRow(
                activity = activity,
                title = activity.getString(group.titleRes),
                summary = summaries[group].orEmpty(),
                selected = group == selectedGroup
            ) { onSelectGroup(group) }
            navSummaryViews[group] = refs.summaryView
            navRowRefs[group] = refs
            navCard.addView(refs.row)
        }
        leftPane.addView(navCard)

        val rightPane = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }

        columns.addView(leftPane)
        columns.addView(rightPane)
        root.addView(columns)
        return statusHost to rightPane
    }

    private fun rootRenderSignature(snap: SyncController.Snapshot, axOn: Boolean): String =
        listOf(
            snap.isConfigured,
            snap.isEnabled,
            snap.localHostEnabled,
            snap.localHostLanUrl,
            snap.serverUrl,
            snap.fallbackServerUrl,
            snap.keepAliveNotification,
            snap.hideFromRecents,
            snap.deviceName,
            axOn,
            snap.status.connected,
            snap.status.state,
            snap.status.errorCode,
            snap.status.retryInSec,
            snap.status.channel,
            snap.status.peers
        ).joinToString("|")

    private fun backgroundSummary(
        activity: AppCompatActivity,
        snap: SyncController.Snapshot,
        report: BackgroundHealthChecker.Report = BackgroundHealthChecker.inspect(activity)
    ): String = when {
        report.isFullyReady ->
            activity.getString(R.string.settings_bg_summary_ready)
        report.missingEssentialCount > 0 ->
            activity.getString(R.string.settings_bg_summary_missing, report.missingEssentialCount)
        snap.keepAliveNotification && snap.hideFromRecents ->
            activity.getString(R.string.settings_bg_summary_both)
        snap.keepAliveNotification ->
            activity.getString(R.string.settings_bg_summary_keep_alive)
        snap.hideFromRecents ->
            activity.getString(R.string.settings_bg_summary_hide_recents)
        else ->
            activity.getString(R.string.settings_bg_summary_off)
    }

    private fun syncModeSummary(activity: AppCompatActivity, snap: SyncController.Snapshot): String {
        if (!snap.isEnabled) return activity.getString(R.string.settings_status_paused)
        return if (snap.localHostEnabled) {
            val addr = snap.localHostLanUrl.removePrefix("http://").removePrefix("https://")
            if (addr.isNotEmpty()) {
                activity.getString(R.string.settings_sync_center_on, addr)
            } else {
                activity.getString(R.string.settings_sync_center_waiting)
            }
        } else {
            activity.getString(R.string.settings_sync_center_sub)
        }
    }

    private fun buildStatusCard(activity: AppCompatActivity, snap: SyncController.Snapshot, cb: Callbacks): View {
        val card = UiKit.makeCard(activity, cornerDp = 18f).apply {
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 15), UiKit.dp(activity, 16), UiKit.dp(activity, 15))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }
        val pres = StatusPresenter.present(snap.status, snap.isEnabled, snap.isConfigured)
        val toneColor = UiKit.toneColor(activity, pres.tone)
        val titleRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.TOP
        }
        titleRow.addView(View(activity).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(activity, 8), UiKit.dp(activity, 8)).apply {
                marginEnd = UiKit.dp(activity, 8)
                topMargin = UiKit.dp(activity, 6)
            }
            background = UiKit.roundedBg(activity, toneColor, 4f)
        })
        titleRow.addView(TextView(activity).apply {
            tag = "anshot_status_title"
            text = StatusPresenter.resolve(activity, pres.title)
            textSize = 15f
            fontFeatureSettings = "tnum"
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(activity, R.color.text_primary))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        card.addView(titleRow)

        card.addView(TextView(activity).apply {
            tag = "anshot_status_detail"
            text = StatusPresenter.resolve(activity, pres.detail)
            textSize = 12.5f
            setLineSpacing(UiKit.dpF(activity, 3f), 1f)
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 4), 0, UiKit.dp(activity, 12))
        })

        if (snap.isConfigured && snap.isEnabled) {
            val addrText = when {
                snap.localHostEnabled -> {
                    val lan = snap.localHostLanUrl.removePrefix("http://").removePrefix("https://")
                    if (lan.isNotEmpty()) {
                        activity.getString(R.string.settings_sync_center_on, lan)
                    } else {
                        activity.getString(R.string.settings_sync_center_waiting)
                    }
                }
                else -> {
                    val primary = snap.serverUrl.removePrefix("https://").removePrefix("http://")
                    val fallback = snap.fallbackServerUrl.removePrefix("https://").removePrefix("http://")
                    if (fallback.isNotEmpty()) {
                        activity.getString(R.string.status_addr_both, primary, fallback)
                    } else {
                        activity.getString(R.string.status_addr_primary, primary)
                    }
                }
            }
            card.addView(TextView(activity).apply {
                text = addrText
                textSize = 12.5f
                typeface = Typography.mono
                setTextColor(UiKit.color(activity, R.color.text_tertiary))
                maxLines = 2
                ellipsize = TextUtils.TruncateAt.END
                setPadding(UiKit.dp(activity, 16), 0, 0, UiKit.dp(activity, 14))
            })
        }

        if (pres.needsKeyFix) {
            card.addView(
                UiKit.makeActionButton(
                    activity,
                    label = activity.getString(R.string.status_action_fix_key),
                    primary = true,
                    iconRes = R.drawable.ic_keyboard,
                    heightDp = 42,
                    cornerDp = 12f
                ) {
                    cb.onDismiss()
                    cb.onOpenManualConfig(true)
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT
                    ).apply { bottomMargin = UiKit.dp(activity, 8) }
                }
            )
        }

        if (snap.isConfigured) {
            val btnRow = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
            btnRow.addView(
                UiKit.makeActionButton(
                    activity,
                    label = activity.getString(R.string.settings_show_qr),
                    primary = true,
                    iconRes = R.drawable.ic_qr_code,
                    heightDp = 42,
                    cornerDp = 12f
                ) {
                    cb.onDismiss()
                    cb.onShowQRCode()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f).apply {
                        marginEnd = UiKit.dp(activity, 10)
                    }
                }
            )
            btnRow.addView(
                UiKit.makeActionButton(
                    activity,
                    label = activity.getString(R.string.settings_scan_pair),
                    primary = false,
                    iconRes = R.drawable.ic_qr_scan,
                    heightDp = 42,
                    cornerDp = 12f
                ) {
                    cb.onDismiss()
                    cb.onRescanQR()
                }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f) }
            )
            card.addView(btnRow)
            card.addView(UiKit.spaceY(activity, 8))
            card.addView(
                UiKit.makeActionButton(
                    activity,
                    label = activity.getString(R.string.settings_refresh_connection),
                    primary = false,
                    iconRes = R.drawable.ic_refresh,
                    heightDp = 40,
                    cornerDp = 12f
                ) {
                    SyncController.syncNow(activity, restart = true)
                    cb.onStateChanged()
                    cb.onDismiss()
                    cb.onFeedback(activity.getString(R.string.settings_refreshing))
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT
                    )
                }
            )
        } else {
            // 未配对时第二项文案较长，改为纵向全宽双按钮避免在 310dp 双栏左栏与窄屏/英文下折成多行
            card.addView(
                UiKit.makeActionButton(
                    activity,
                    label = activity.getString(R.string.settings_scan_pair),
                    primary = true,
                    iconRes = R.drawable.ic_qr_scan,
                    heightDp = 44,
                    cornerDp = 12f
                ) {
                    cb.onDismiss()
                    cb.onRescanQR()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT
                    )
                }
            )
            card.addView(UiKit.spaceY(activity, 8))
            card.addView(
                UiKit.makeActionButton(
                    activity,
                    label = activity.getString(R.string.settings_local_host),
                    primary = false,
                    iconRes = R.drawable.ic_wifi_host,
                    heightDp = 42,
                    cornerDp = 12f
                ) {
                    cb.onDismiss()
                    cb.onToggleLocalHost(true)
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT
                    )
                }
            )
        }
        return card
    }

    // ==================== 组内详情页 ====================

    private fun buildGroupPage(
        activity: AppCompatActivity,
        root: LinearLayout,
        group: Group,
        snap: SyncController.Snapshot,
        cb: Callbacks,
        updateRenderer: UpdateCardRenderer,
        onBack: () -> Unit
    ) {
        root.addView(makeDragHandle(activity))
        root.addView(makeHeader(activity, activity.getString(group.titleRes), showBack = true, onBack = onBack, onClose = cb.onDismiss))

        val card = UiKit.makeCard(activity, cornerDp = 18f).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }
        root.addView(card)

        when (group) {
            Group.SYNC_MODE -> buildSyncModeGroup(activity, card, snap, cb)
            Group.AUTO_SYNC -> buildAutoSyncGroup(activity, card, snap, cb)
            Group.BACKGROUND -> buildBackgroundGroup(activity, card, snap, cb)
            Group.ADVANCED -> buildAdvancedGroup(activity, card, snap, cb)
            Group.ABOUT -> buildAboutGroup(activity, root, card, snap, cb, updateRenderer)
        }
    }

    private fun buildSyncModeGroup(
        activity: AppCompatActivity,
        card: LinearLayout,
        snap: SyncController.Snapshot,
        cb: Callbacks
    ) {
        card.addView(
            makeSwitchRow(
                activity,
                title = activity.getString(R.string.settings_sync_enable_title),
                subtitle = activity.getString(R.string.settings_sync_enable_sub),
                checked = snap.isEnabled
            ) { checked ->
                if (checked && !snap.isConfigured) {
                    cb.onDismiss()
                    cb.onRescanQR()
                    return@makeSwitchRow
                }
                SyncController.updatePrefs(activity, isEnabled = checked)
                cb.onMutateSnap { it.copy(isEnabled = checked) }
            }
        )
        card.addView(UiKit.insetDivider(activity))

        val centerSub = if (snap.localHostEnabled) {
            val addr = snap.localHostLanUrl.removePrefix("http://").removePrefix("https://")
            if (addr.isNotEmpty()) {
                activity.getString(R.string.settings_sync_center_on, addr)
            } else {
                activity.getString(R.string.settings_sync_center_waiting)
            }
        } else {
            activity.getString(R.string.settings_sync_center_sub)
        }
        card.addView(
            makeSwitchRow(
                activity,
                title = activity.getString(R.string.settings_sync_center_title),
                subtitle = centerSub,
                checked = snap.localHostEnabled
            ) { checked ->
                cb.onDismiss()
                cb.onToggleLocalHost(checked)
            }
        )
        card.addView(
            ExpandableSection(
                activity,
                title = activity.getString(R.string.common_learn_more),
                body = TextView(activity).apply {
                    text = activity.getString(R.string.settings_sync_center_principle)
                    textSize = 12.5f
                    setLineSpacing(UiKit.dpF(activity, 3f), 1f)
                    setTextColor(UiKit.color(activity, R.color.text_secondary))
                    setPadding(UiKit.dp(activity, 16), 0, UiKit.dp(activity, 16), UiKit.dp(activity, 14))
                }
            )
        )
        card.addView(UiKit.insetDivider(activity))
        card.addView(
            makeSimpleLinkRow(
                activity,
                title = activity.getString(R.string.settings_connect_mac_entry),
                subtitle = activity.getString(R.string.settings_manual_sub),
                danger = false
            ) {
                cb.onDismiss()
                cb.onOpenManualConfig(false)
            }
        )
        if (snap.localHostEnabled) {
            card.addView(
                TextView(activity).apply {
                    text = activity.getString(R.string.settings_sync_center_off_hint)
                    textSize = 12f
                    setTextColor(UiKit.color(activity, R.color.text_tertiary))
                    setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 2), UiKit.dp(activity, 16), UiKit.dp(activity, 14))
                }
            )
        }
    }

    private fun buildAutoSyncGroup(
        activity: AppCompatActivity,
        card: LinearLayout,
        snap: SyncController.Snapshot,
        cb: Callbacks
    ) {
        val report = BackgroundHealthChecker.inspect(activity)
        card.addView(buildAccessibilityRow(activity, report, cb))
        card.addView(UiKit.insetDivider(activity))
        card.addView(
            makeSwitchRow(
                activity,
                title = activity.getString(R.string.settings_app_switch_capture_title),
                subtitle = activity.getString(R.string.settings_app_switch_capture_sub),
                checked = snap.autoCaptureOnAppSwitch
            ) { checked ->
                SyncController.updatePrefs(activity, autoCaptureOnAppSwitch = checked)
                cb.onMutateSnap { it.copy(autoCaptureOnAppSwitch = checked) }
            }
        )
        card.addView(UiKit.insetDivider(activity))
        card.addView(
            makeSwitchRow(
                activity,
                title = activity.getString(R.string.settings_auto_write_title),
                subtitle = activity.getString(R.string.settings_auto_write_sub),
                checked = snap.autoWriteClipboard
            ) { checked ->
                SyncController.updatePrefs(activity, autoWriteClipboard = checked)
                cb.onMutateSnap { it.copy(autoWriteClipboard = checked) }
            }
        )
        card.addView(UiKit.insetDivider(activity))
        card.addView(
            makeSwitchRow(
                activity,
                title = activity.getString(R.string.settings_ios_title),
                subtitle = activity.getString(R.string.settings_ios_sub),
                checked = snap.allowShortcutLatestSync
            ) { checked ->
                SyncController.updatePrefs(activity, allowShortcutLatestSync = checked)
                cb.onMutateSnap { it.copy(allowShortcutLatestSync = checked) }
            }
        )
        card.addView(UiKit.insetDivider(activity))
        card.addView(
            makeSwitchRow(
                activity,
                title = activity.getString(R.string.settings_images_title),
                subtitle = activity.getString(R.string.settings_images_sub),
                checked = snap.syncImages
            ) { checked ->
                SyncController.updatePrefs(activity, syncImages = checked)
                cb.onMutateSnap { it.copy(syncImages = checked) }
            }
        )
    }

    private fun buildAccessibilityRow(
        activity: AppCompatActivity,
        report: BackgroundHealthChecker.Report,
        cb: Callbacks
    ): View {
        val state = report.accessibilityState
        val isReady = state == BackgroundHealthChecker.AccessibilityState.RUNNING || report.directBgClipboardGranted
        val isZombie = state == BackgroundHealthChecker.AccessibilityState.ZOMBIE_ENABLED_NOT_RUNNING && !report.directBgClipboardGranted
        val subText = when {
            report.directBgClipboardGranted -> activity.getString(R.string.settings_auto_copy_direct_sub)
            state == BackgroundHealthChecker.AccessibilityState.RUNNING -> activity.getString(R.string.settings_auto_copy_on_sub)
            isZombie -> activity.getString(R.string.settings_auto_copy_zombie_sub)
            else -> activity.getString(R.string.settings_auto_copy_sub)
        }
        val badgeText = when {
            isReady -> activity.getString(R.string.settings_auto_copy_badge_on)
            isZombie -> activity.getString(R.string.settings_auto_copy_badge_zombie)
            else -> activity.getString(R.string.settings_auto_copy_badge_off)
        }
        val badgeFg = UiKit.color(
            activity,
            when {
                isReady -> R.color.status_online
                isZombie -> R.color.status_danger
                else -> R.color.status_warn
            }
        )
        val badgeBg = when {
            isReady -> UiKit.statusOnlineSoft(activity)
            isZombie -> UiKit.statusDangerSoft(activity)
            else -> UiKit.statusWarnSoft(activity)
        }
        return makeStatusLinkRow(
            activity = activity,
            title = activity.getString(R.string.settings_auto_copy_title),
            subtitle = subText,
            badgeText = badgeText,
            badgeFg = badgeFg,
            badgeBg = badgeBg
        ) {
            if (!isReady && report.writeSecureSettingsGranted) {
                if (AccessibilitySelfHealer.restartAccessibilityService(activity)) {
                    cb.onFeedback(activity.getString(R.string.bg_geek_heal_ok))
                    Handler(Looper.getMainLooper()).postDelayed({ cb.onRerender() }, 350L)
                    return@makeStatusLinkRow
                }
            }
            if (state == BackgroundHealthChecker.AccessibilityState.RUNNING) {
                cb.onBeforeOpenSystemSettings()
                runCatching { activity.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
                cb.onDismiss()
            } else {
                MaterialAlertDialogBuilder(activity)
                    .setTitle(R.string.settings_auto_copy_explain_title)
                    .setMessage(R.string.settings_auto_copy_explain_body)
                    .setPositiveButton(R.string.settings_auto_copy_explain_go) { _, _ ->
                        cb.onBeforeOpenSystemSettings()
                        runCatching { activity.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
                            .onFailure { cb.onFeedback(activity.getString(R.string.settings_open_accessibility_failed)) }
                        cb.onDismiss()
                    }
                    .setNeutralButton(R.string.settings_open_app_details) { _, _ ->
                        cb.onBeforeOpenSystemSettings()
                        runCatching { activity.startActivity(BackgroundHealthChecker.buildAppDetailsIntent(activity)) }
                        cb.onDismiss()
                    }
                    .setNegativeButton(R.string.common_cancel, null)
                    .show()
            }
        }
    }

    private fun buildBackgroundGroup(
        activity: AppCompatActivity,
        card: LinearLayout,
        snap: SyncController.Snapshot,
        cb: Callbacks
    ) {
        val report = BackgroundHealthChecker.inspect(activity)

        // 1) 顶部后台常驻体检概览条（一眼看清是否就绪或缺少哪几项关键授权）
        val headerBg = if (report.isFullyReady) UiKit.statusOnlineSoft(activity) else UiKit.statusWarnSoft(activity)
        val headerFg = UiKit.color(activity, if (report.isFullyReady) R.color.status_online else R.color.status_warn)
        val healthBanner = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(UiKit.dp(activity, 14), UiKit.dp(activity, 12), UiKit.dp(activity, 14), UiKit.dp(activity, 12))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply {
                setMargins(UiKit.dp(activity, 12), UiKit.dp(activity, 12), UiKit.dp(activity, 12), UiKit.dp(activity, 6))
            }
            background = UiKit.roundedBg(activity, headerBg, 14f)
        }
        healthBanner.addView(TextView(activity).apply {
            text = if (report.isFullyReady) {
                activity.getString(R.string.bg_health_ready_title)
            } else {
                activity.getString(R.string.bg_health_warn_title, report.missingEssentialCount)
            }
            textSize = 14f
            typeface = Typography.mediumBold
            setTextColor(headerFg)
        })
        healthBanner.addView(TextView(activity).apply {
            text = if (report.isFullyReady) {
                activity.getString(R.string.bg_health_ready_sub)
            } else {
                activity.getString(R.string.bg_health_warn_sub)
            }
            textSize = 12f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 3), 0, 0)
        })
        if (report.pendingOutboxCount > 0) {
            healthBanner.addView(TextView(activity).apply {
                text = activity.getString(R.string.bg_health_pending_outbox, report.pendingOutboxCount)
                textSize = 12f
                typeface = Typography.medium
                setTextColor(UiKit.color(activity, R.color.brand_accent))
                setPadding(0, UiKit.dp(activity, 4), 0, 0)
            })
        }
        card.addView(healthBanner)

        // 2) 常驻保活前台通知（specialUse + IMPORTANCE_LOW，默认开启）
        val keepAliveSub = if (snap.keepAliveNotification && !report.notificationPermissionGranted) {
            activity.getString(R.string.settings_keep_alive_need_perm)
        } else {
            activity.getString(R.string.settings_keep_alive_sub)
        }
        card.addView(
            makeSwitchRow(
                activity,
                title = activity.getString(R.string.settings_keep_alive_title),
                subtitle = keepAliveSub,
                checked = snap.keepAliveNotification
            ) { checked ->
                if (checked) cb.onRequestNotificationPermission()
                SyncController.updatePrefs(activity, keepAliveNotification = checked)
                cb.onMutateSnap { it.copy(keepAliveNotification = checked) }
            }
        )
        card.addView(UiKit.insetDivider(activity))

        // 3) 忽略电池优化（一键拉起系统白名单弹窗，防 Doze 冻结长连接）
        card.addView(
            makeStatusLinkRow(
                activity = activity,
                title = activity.getString(R.string.bg_battery_title),
                subtitle = activity.getString(
                    if (report.batteryOptimizationIgnored) R.string.bg_battery_on_sub else R.string.bg_battery_off_sub
                ),
                badgeText = activity.getString(
                    if (report.batteryOptimizationIgnored) R.string.bg_badge_ok else R.string.bg_badge_go
                ),
                badgeFg = UiKit.color(
                    activity,
                    if (report.batteryOptimizationIgnored) R.color.status_online else R.color.status_warn
                ),
                badgeBg = if (report.batteryOptimizationIgnored) {
                    UiKit.statusOnlineSoft(activity)
                } else {
                    UiKit.statusWarnSoft(activity)
                }
            ) {
                cb.onBeforeOpenSystemSettings()
                runCatching {
                    activity.startActivity(BackgroundHealthChecker.buildBatteryOptimizationIntent(activity))
                }
                cb.onDismiss()
            }
        )
        card.addView(UiKit.insetDivider(activity))

        // 4) 无障碍自动同步直达入口（同页一站式配齐）
        card.addView(buildAccessibilityRow(activity, report, cb))
        card.addView(UiKit.insetDivider(activity))

        // 5) 悬浮窗焦点增强（Android 12–16 后台读剪贴板 Tier 3/4 强力通道）
        card.addView(
            makeStatusLinkRow(
                activity = activity,
                title = activity.getString(R.string.bg_overlay_title),
                subtitle = activity.getString(
                    if (report.overlayPermissionGranted) R.string.bg_overlay_on_sub else R.string.bg_overlay_off_sub
                ),
                badgeText = activity.getString(
                    if (report.overlayPermissionGranted) R.string.bg_badge_ok else R.string.bg_badge_optional
                ),
                badgeFg = UiKit.color(
                    activity,
                    if (report.overlayPermissionGranted) R.color.status_online else R.color.brand_accent
                ),
                badgeBg = if (report.overlayPermissionGranted) {
                    UiKit.statusOnlineSoft(activity)
                } else {
                    UiKit.brandAccentSoft(activity)
                }
            ) {
                cb.onBeforeOpenSystemSettings()
                runCatching {
                    activity.startActivity(BackgroundHealthChecker.buildOverlayPermissionIntent(activity))
                }
                cb.onDismiss()
            }
        )
        card.addView(UiKit.insetDivider(activity))

        // 6) 厂商自启动与多任务加锁一键直达（自动识别 ColorOS / HyperOS / OriginOS / HarmonyOS / OneUI）
        val oemName = BackgroundHealthChecker.oemDisplayName(activity, report.oemFamily)
        card.addView(
            makeSimpleLinkRow(
                activity = activity,
                title = activity.getString(R.string.bg_oem_title, oemName),
                subtitle = BackgroundHealthChecker.oemGuideText(activity, report.oemFamily),
                danger = false
            ) {
                cb.onBeforeOpenSystemSettings()
                BackgroundHealthChecker.openOemBackgroundSettings(activity, report.oemFamily)
                cb.onDismiss()
            }
        )
        card.addView(UiKit.insetDivider(activity))

        // 7) 在多任务列表里隐藏
        card.addView(
            makeSwitchRow(
                activity,
                title = activity.getString(R.string.settings_hide_recents_title),
                subtitle = activity.getString(R.string.settings_hide_recents_sub),
                checked = snap.hideFromRecents
            ) { checked ->
                SyncController.updatePrefs(activity, hideFromRecents = checked)
                UiKit.applyExcludeFromRecents(activity, checked)
                cb.onMutateSnap { it.copy(hideFromRecents = checked) }
            }
        )
        card.addView(UiKit.insetDivider(activity))

        // 8) GKD 同款高级免打扰保活（ADB / Shizuku 一次性赋权：无障碍断线自愈 + 零浮窗后台直读）
        val geekBody = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(UiKit.dp(activity, 16), 0, UiKit.dp(activity, 16), UiKit.dp(activity, 14))
        }
        val secureLabel = activity.getString(
            if (report.writeSecureSettingsGranted) R.string.bg_geek_granted else R.string.bg_geek_ungranted
        )
        val clipOpLabel = activity.getString(
            if (report.directBgClipboardGranted) R.string.bg_geek_granted else R.string.bg_geek_ungranted
        )
        geekBody.addView(TextView(activity).apply {
            text = activity.getString(R.string.bg_geek_status, secureLabel, clipOpLabel)
            textSize = 12.5f
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(activity, R.color.text_primary))
            setPadding(0, 0, 0, UiKit.dp(activity, 6))
        })
        geekBody.addView(TextView(activity).apply {
            text = activity.getString(R.string.bg_geek_desc)
            textSize = 12f
            setLineSpacing(UiKit.dpF(activity, 3f), 1f)
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, 0, 0, UiKit.dp(activity, 8))
        })
        val adbCmd = BackgroundHealthChecker.adbPowerSetupCommand(activity.packageName)
        geekBody.addView(TextView(activity).apply {
            text = adbCmd
            textSize = 11.5f
            typeface = Typography.mono
            setTextColor(UiKit.color(activity, R.color.text_primary))
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 8), UiKit.dp(activity, 10), UiKit.dp(activity, 8))
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.bg_surface_variant), 10f)
        })
        geekBody.addView(UiKit.spaceY(activity, 8))
        geekBody.addView(
            UiKit.makeActionButton(
                activity,
                label = activity.getString(R.string.bg_geek_copy_adb),
                primary = false,
                iconRes = R.drawable.ic_copy,
                heightDp = 40,
                cornerDp = 12f
            ) {
                SyncController.markClipboardWritten(adbCmd)
                ClipboardBridge.writeRemoteText(activity, adbCmd)
                cb.onFeedback(activity.getString(R.string.bg_geek_adb_copied))
            }.apply {
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT
                )
            }
        )
        if (report.writeSecureSettingsGranted &&
            report.accessibilityState != BackgroundHealthChecker.AccessibilityState.RUNNING
        ) {
            geekBody.addView(UiKit.spaceY(activity, 8))
            geekBody.addView(
                UiKit.makeActionButton(
                    activity,
                    label = activity.getString(R.string.bg_geek_heal_now),
                    primary = true,
                    iconRes = R.drawable.ic_refresh,
                    heightDp = 40,
                    cornerDp = 12f
                ) {
                    val ok = AccessibilitySelfHealer.restartAccessibilityService(activity)
                    cb.onFeedback(
                        activity.getString(if (ok) R.string.bg_geek_heal_ok else R.string.bg_geek_heal_fail)
                    )
                    if (ok) {
                        Handler(Looper.getMainLooper()).postDelayed({ cb.onRerender() }, 350L)
                    }
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT
                    )
                }
            )
        }
        card.addView(
            ExpandableSection(
                activity,
                title = activity.getString(R.string.bg_geek_title),
                body = geekBody
            )
        )
    }

    private fun makeStatusLinkRow(
        activity: AppCompatActivity,
        title: String,
        subtitle: String,
        badgeText: String,
        @ColorInt badgeFg: Int,
        @ColorInt badgeBg: Int,
        onClick: () -> Unit
    ): View {
        val row = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            isClickable = true
            isFocusable = true
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 14), UiKit.dp(activity, 14))
            background = UiKit.rippleRounded(activity, Color.TRANSPARENT, 0f)
        }
        val textCol = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 10)
            }
        }
        textCol.addView(TextView(activity).apply {
            text = title
            textSize = 15f
            setTextColor(UiKit.color(activity, R.color.text_primary))
        })
        textCol.addView(TextView(activity).apply {
            text = subtitle
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 2), 0, 0)
        })
        row.addView(textCol)
        row.addView(TextView(activity).apply {
            text = badgeText
            textSize = 12f
            typeface = Typography.mediumBold
            setTextColor(badgeFg)
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 4), UiKit.dp(activity, 10), UiKit.dp(activity, 4))
            background = UiKit.roundedBg(activity, badgeBg, 99f)
        })
        row.addView(ImageView(activity).apply {
            val s = UiKit.dp(activity, 16)
            layoutParams = LinearLayout.LayoutParams(s, s).apply { marginStart = UiKit.dp(activity, 4) }
            setImageResource(R.drawable.ic_chevron_right)
            imageTintList = ColorStateList.valueOf(UiKit.color(activity, R.color.text_tertiary))
        })
        row.setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            onClick()
        }
        return row
    }

    private fun buildAdvancedGroup(
        activity: AppCompatActivity,
        card: LinearLayout,
        snap: SyncController.Snapshot,
        cb: Callbacks
    ) {
        card.addView(
            makeSimpleLinkRow(
                activity,
                title = activity.getString(R.string.settings_manual_title),
                subtitle = activity.getString(R.string.settings_manual_sub),
                danger = false
            ) {
                cb.onDismiss()
                cb.onOpenManualConfig(false)
            }
        )
        if (snap.isConfigured) {
            card.addView(UiKit.insetDivider(activity))
            card.addView(
                makeSimpleLinkRow(
                    activity,
                    title = activity.getString(R.string.settings_change_pass_title),
                    subtitle = activity.getString(R.string.settings_change_pass_sub),
                    danger = false
                ) {
                    MaterialAlertDialogBuilder(activity)
                        .setTitle(R.string.dialog_change_pass_title)
                        .setMessage(R.string.dialog_change_pass_body)
                        .setPositiveButton(R.string.dialog_change_pass_ok) { _, _ ->
                            cb.onRegeneratePassphrase()
                            cb.onStateChanged()
                            cb.onFeedback(activity.getString(R.string.settings_pass_changed))
                        }
                        .setNegativeButton(R.string.common_cancel, null)
                        .show()
                }
            )
        }
        val clearHistory = cb.onClearHistory
        if (clearHistory != null) {
            card.addView(UiKit.insetDivider(activity))
            card.addView(
                makeSimpleLinkRow(
                    activity,
                    title = activity.getString(R.string.settings_clear_history_title),
                    subtitle = activity.getString(R.string.settings_clear_history_sub),
                    danger = false
                ) {
                    MaterialAlertDialogBuilder(activity)
                        .setTitle(R.string.dialog_clear_history_title)
                        .setMessage(R.string.dialog_clear_history_body)
                        .setPositiveButton(R.string.dialog_clear_history_ok) { _, _ ->
                            clearHistory()
                            cb.onStateChanged()
                        }
                        .setNegativeButton(R.string.common_cancel, null)
                        .show()
                }
            )
        }
        if (snap.isConfigured) {
            card.addView(UiKit.insetDivider(activity))
            card.addView(
                makeSimpleLinkRow(
                    activity,
                    title = activity.getString(R.string.settings_unpair_title),
                    subtitle = activity.getString(R.string.settings_unpair_sub),
                    danger = true
                ) {
                    MaterialAlertDialogBuilder(activity)
                        .setTitle(R.string.dialog_unpair_title)
                        .setMessage(R.string.dialog_unpair_body)
                        .setPositiveButton(R.string.dialog_unpair_ok) { _, _ ->
                            SyncController.clearPairing(activity)
                            cb.onStateChanged()
                            cb.onDismiss()
                            cb.onFeedback(activity.getString(R.string.settings_unpaired))
                        }
                        .setNegativeButton(R.string.common_cancel, null)
                        .show()
                }
            )
        }
    }

    private fun buildAboutGroup(
        activity: AppCompatActivity,
        root: LinearLayout,
        card: LinearLayout,
        snap: SyncController.Snapshot,
        cb: Callbacks,
        updateRenderer: UpdateCardRenderer
    ) {
        card.addView(
            makeSimpleLinkRow(
                activity,
                title = activity.getString(R.string.settings_device_name_title),
                subtitle = snap.deviceName.ifEmpty { activity.getString(R.string.settings_device_name_sub) },
                danger = false
            ) {
                val errorView = TextView(activity).apply {
                    text = activity.getString(R.string.settings_device_name_empty)
                    textSize = 12f
                    setTextColor(UiKit.color(activity, R.color.status_danger))
                    setPadding(UiKit.dp(activity, 4), UiKit.dp(activity, 6), 0, 0)
                    visibility = View.GONE
                }
                fun inputBg(focused: Boolean, invalid: Boolean) = UiKit.roundedBg(
                    activity,
                    UiKit.color(activity, R.color.bg_surface_variant),
                    12f,
                    strokeWidthPx = maxOf(1, UiKit.dp(activity, if (focused || invalid) 2 else 1)),
                    strokeColor = UiKit.color(
                        activity,
                        when {
                            invalid -> R.color.status_danger
                            focused -> R.color.brand_accent
                            else -> R.color.stroke_subtle
                        }
                    )
                )
                val input = EditText(activity).apply {
                    hint = activity.getString(R.string.settings_device_name_hint)
                    setText(snap.deviceName)
                    setSelection(text?.length ?: 0)
                    setTextColor(UiKit.color(activity, R.color.text_primary))
                    setHintTextColor(UiKit.color(activity, R.color.text_tertiary))
                    textSize = 15f
                    isSingleLine = true
                    imeOptions = EditorInfo.IME_ACTION_DONE
                    filters = arrayOf(InputFilter.LengthFilter(40))
                    setPadding(UiKit.dp(activity, 14), UiKit.dp(activity, 12), UiKit.dp(activity, 14), UiKit.dp(activity, 12))
                    background = inputBg(focused = true, invalid = false)
                    setOnFocusChangeListener { _, hasFocus ->
                        background = inputBg(focused = hasFocus, invalid = errorView.visibility == View.VISIBLE)
                    }
                    addTextChangedListener(object : TextWatcher {
                        override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
                        override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
                        override fun afterTextChanged(s: Editable?) {
                            if (errorView.visibility == View.VISIBLE) {
                                errorView.visibility = View.GONE
                                background = inputBg(focused = isFocused, invalid = false)
                            }
                        }
                    })
                }
                val inputWrap = LinearLayout(activity).apply {
                    orientation = LinearLayout.VERTICAL
                    setPadding(UiKit.dp(activity, 20), UiKit.dp(activity, 12), UiKit.dp(activity, 20), UiKit.dp(activity, 4))
                    addView(input, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
                    addView(errorView)
                }
                val nameDialog = MaterialAlertDialogBuilder(activity)
                    .setTitle(R.string.settings_device_name_title)
                    .setView(inputWrap)
                    .setPositiveButton(R.string.settings_device_name_save, null)
                    .setNegativeButton(R.string.common_cancel, null)
                    .create()
                fun trySaveName() {
                    val name = input.text?.toString()?.trim().orEmpty()
                    if (name.isEmpty()) {
                        errorView.visibility = View.VISIBLE
                        input.background = inputBg(focused = input.isFocused, invalid = true)
                        input.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                        return
                    }
                    SyncController.updatePrefs(activity, deviceName = name)
                    cb.onStateChanged()
                    cb.onFeedback(activity.getString(R.string.settings_device_name_saved))
                    nameDialog.dismiss()
                    cb.onRerender()
                }
                input.setOnEditorActionListener { _, actionId, _ ->
                    if (actionId == EditorInfo.IME_ACTION_DONE) {
                        trySaveName()
                        true
                    } else {
                        false
                    }
                }
                nameDialog.window?.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_VISIBLE)
                nameDialog.setOnShowListener {
                    nameDialog.getButton(AlertDialog.BUTTON_POSITIVE)?.setOnClickListener { trySaveName() }
                    input.requestFocus()
                    input.setSelection(input.text?.length ?: 0)
                }
                UiKit.bindDialogToLifecycle(nameDialog, activity)
                nameDialog.show()
            }
        )

        root.addView(UiKit.spaceY(activity, 12))
        (updateRenderer.card.parent as? ViewGroup)?.removeView(updateRenderer.card)
        root.addView(updateRenderer.card)
        updateRenderer.render(AppUpdateManager.currentState)
    }

    // ==================== 通用控件 ====================

    private fun makeDragHandle(activity: AppCompatActivity): View = View(activity).apply {
        layoutParams = LinearLayout.LayoutParams(UiKit.dp(activity, 36), UiKit.dp(activity, 4)).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            bottomMargin = UiKit.dp(activity, 14)
        }
        background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.drag_handle), 2f)
    }

    private fun makeHeader(
        activity: AppCompatActivity,
        title: String,
        showBack: Boolean,
        onBack: () -> Unit,
        onClose: () -> Unit
    ): View {
        val header = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = UiKit.dp(activity, 14) }
        }
        if (showBack) {
            header.addView(
                UiKit.makeCircleIconButton(
                    activity,
                    iconRes = R.drawable.ic_back,
                    contentDesc = activity.getString(R.string.common_back),
                    sizeDp = 38,
                    iconSizeDp = 17,
                    fillColor = UiKit.color(activity, R.color.bg_surface_variant)
                ) { onBack() }.apply {
                    (layoutParams as LinearLayout.LayoutParams).marginEnd = UiKit.dp(activity, 10)
                }
            )
        }
        header.addView(TextView(activity).apply {
            text = title
            textSize = 20f
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(activity, R.color.text_primary))
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 8)
            }
        })
        header.addView(
            UiKit.makeCircleIconButton(
                activity,
                iconRes = R.drawable.ic_close,
                contentDesc = activity.getString(R.string.common_close),
                sizeDp = 38,
                iconSizeDp = 17,
                fillColor = UiKit.color(activity, R.color.bg_surface_variant)
            ) { onClose() }
        )
        return header
    }

    private fun makeSwitchRow(
        activity: AppCompatActivity,
        title: String,
        subtitle: String,
        checked: Boolean,
        onToggle: (Boolean) -> Unit
    ): LinearLayout {
        val sw = AnShotSwitch(activity).apply {
            isClickable = false
            isFocusable = false
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            setChecked(checked, animated = false, notify = false)
            setOnCheckedChanged { isChecked -> onToggle(isChecked) }
        }
        val row = object : LinearLayout(activity) {
            override fun onInitializeAccessibilityNodeInfo(info: AccessibilityNodeInfo) {
                super.onInitializeAccessibilityNodeInfo(info)
                info.className = android.widget.Switch::class.java.name
                info.isCheckable = true
                @Suppress("DEPRECATION")
                info.isChecked = sw.isChecked
            }
        }.apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            isClickable = true
            isFocusable = true
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 16), UiKit.dp(activity, 14))
            background = UiKit.rippleRounded(activity, Color.TRANSPARENT, 0f)
        }
        val textCol = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 14)
            }
        }
        textCol.addView(TextView(activity).apply {
            text = title
            textSize = 15f
            setTextColor(UiKit.color(activity, R.color.text_primary))
        })
        textCol.addView(TextView(activity).apply {
            text = subtitle
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 2), 0, 0)
        })
        row.setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            sw.setChecked(!sw.isChecked, animated = true, notify = true)
        }
        row.addView(textCol)
        row.addView(sw)
        return row
    }

    private fun applyNavRowSelected(activity: AppCompatActivity, refs: NavRowRefs, selected: Boolean) {
        val accent = UiKit.color(activity, R.color.brand_accent)
        val fillColor = if (selected) Color.argb(24, Color.red(accent), Color.green(accent), Color.blue(accent)) else Color.TRANSPARENT
        refs.row.background = UiKit.rippleRounded(activity, fillColor, 0f)
        refs.titleView.typeface = if (selected) Typography.mediumBold else Typeface.DEFAULT
        refs.titleView.setTextColor(if (selected) accent else UiKit.color(activity, R.color.text_primary))
        refs.chevronView.imageTintList = ColorStateList.valueOf(
            if (selected) accent else UiKit.color(activity, R.color.text_tertiary)
        )
    }

    private fun makeNavRow(
        activity: AppCompatActivity,
        title: String,
        summary: String,
        selected: Boolean = false,
        onClick: () -> Unit
    ): NavRowRefs {
        val titleView = TextView(activity).apply {
            text = title
            textSize = 15f
        }
        val summaryView = TextView(activity).apply {
            text = summary
            textSize = 12.5f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 2), 0, 0)
            visibility = if (summary.isNotEmpty()) View.VISIBLE else View.GONE
        }
        val chevronView = ImageView(activity).apply {
            val s = UiKit.dp(activity, 16)
            layoutParams = LinearLayout.LayoutParams(s, s)
            setImageResource(R.drawable.ic_chevron_right)
        }
        val row = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            isClickable = true
            isFocusable = true
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 14), UiKit.dp(activity, 14))
            val textCol = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                    marginEnd = UiKit.dp(activity, 10)
                }
                addView(titleView)
                addView(summaryView)
            }
            addView(textCol)
            addView(chevronView)
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                onClick()
            }
        }
        val refs = NavRowRefs(row, titleView, summaryView, chevronView)
        applyNavRowSelected(activity, refs, selected)
        return refs
    }

    private fun makeSimpleLinkRow(
        activity: AppCompatActivity,
        title: String,
        subtitle: String,
        danger: Boolean,
        onClick: () -> Unit
    ): LinearLayout = LinearLayout(activity).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        isClickable = true
        isFocusable = true
        setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 15), UiKit.dp(activity, 14), UiKit.dp(activity, 15))
        background = UiKit.rippleRounded(activity, Color.TRANSPARENT, 0f)
        val textCol = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 10)
            }
        }
        textCol.addView(TextView(activity).apply {
            text = title
            textSize = 15f
            setTextColor(UiKit.color(activity, if (danger) R.color.status_danger else R.color.text_primary))
        })
        if (subtitle.isNotEmpty()) {
            textCol.addView(TextView(activity).apply {
                text = subtitle
                textSize = 12.5f
                setTextColor(UiKit.color(activity, R.color.text_secondary))
                setPadding(0, UiKit.dp(activity, 2), 0, 0)
            })
        }
        addView(textCol)
        if (!danger) {
            addView(ImageView(activity).apply {
                val s = UiKit.dp(activity, 16)
                layoutParams = LinearLayout.LayoutParams(s, s)
                setImageResource(R.drawable.ic_chevron_right)
                imageTintList = ColorStateList.valueOf(UiKit.color(activity, R.color.text_tertiary))
            })
        }
        setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            onClick()
        }
    }

    private fun applySheetBottomInsets(contentView: View, activity: AppCompatActivity, minBottomDp: Int) {
        val left = contentView.paddingLeft
        val top = contentView.paddingTop
        val right = contentView.paddingRight
        ViewCompat.setOnApplyWindowInsetsListener(contentView) { v, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars())
            val safeBottom = maxOf(sys.bottom + UiKit.dp(activity, 18), UiKit.dp(activity, minBottomDp))
            v.setPadding(left, top, right, safeBottom)
            insets
        }
    }

    /**
     * 可折叠说明区：标题行点击展开/收起，右侧箭头旋转 90° 表达状态。
     */
    private class ExpandableSection(
        context: Context,
        title: String,
        body: View
    ) : LinearLayout(context) {

        private var expanded: Boolean = false
        private val chevron: ImageView
        private val bodyWrap: LinearLayout

        init {
            orientation = VERTICAL
            val header = LinearLayout(context).apply {
                orientation = HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                isClickable = true
                isFocusable = true
                setPadding(UiKit.dp(context, 16), UiKit.dp(context, 12), UiKit.dp(context, 14), UiKit.dp(context, 12))
                background = UiKit.rippleRounded(context, Color.TRANSPARENT, 0f)
            }
            header.addView(TextView(context).apply {
                text = title
                textSize = 12.5f
                typeface = Typography.mediumBold
                setTextColor(UiKit.color(context, R.color.brand_accent))
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            })
            chevron = ImageView(context).apply {
                val s = UiKit.dp(context, 16)
                layoutParams = LinearLayout.LayoutParams(s, s)
                setImageResource(R.drawable.ic_chevron_right)
                imageTintList = ColorStateList.valueOf(UiKit.color(context, R.color.brand_accent))
            }
            header.addView(chevron)
            header.setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                expanded = !expanded
                (parent as? ViewGroup ?: this@ExpandableSection).let { container ->
                    TransitionManager.beginDelayedTransition(container)
                }
                bodyWrap.visibility = if (expanded) VISIBLE else GONE
                chevron.animate().rotation(if (expanded) 90f else 0f).setDuration(160L).start()
            }
            bodyWrap = LinearLayout(context).apply {
                orientation = VERTICAL
                visibility = GONE
                addView(body)
            }
            addView(header)
            addView(bodyWrap)
        }
    }

    /**
     * 软件更新卡片渲染器：按状态机重建按钮区，下载态按钮按状态复用（不每 120ms 重建节点树）。
     * 实例在整个抽屉生命周期内只创建一次，状态更新只重绘自身，不触发整页重建。
     */
    private class UpdateCardRenderer(
        private val activity: AppCompatActivity,
        private val onInstallApk: (File) -> Unit,
        private val onFeedback: (String) -> Unit
    ) {
        val card: LinearLayout = UiKit.makeCard(activity, cornerDp = 18f).apply {
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 16), UiKit.dp(activity, 15))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }

        private val headerRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        private val badge = TextView(activity).apply {
            textSize = 11.5f
            fontFeatureSettings = "tnum"
            typeface = Typography.mediumBold
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(UiKit.dp(activity, 9), UiKit.dp(activity, 3), UiKit.dp(activity, 9), UiKit.dp(activity, 3))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { marginStart = UiKit.dp(activity, 8) }
        }
        private val subtitle = TextView(activity).apply {
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 4), 0, UiKit.dp(activity, 10))
        }
        private val progressBar = RoundedProgressBar(activity).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                UiKit.dp(activity, 5)
            ).apply { bottomMargin = UiKit.dp(activity, 12) }
            visibility = View.GONE
        }
        private val actionRow = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }

        private var renderedKind: String? = null
        private var downloadingStartedAtMs = 0L
        private var stopConfirmArmed = false
        private var stopButtonView: LinearLayout? = null
        private var stopButtonLabelView: TextView? = null
        private var resetStopConfirmRunnable: Runnable? = null

        init {
            headerRow.addView(TextView(activity).apply {
                text = activity.getString(R.string.settings_update_title)
                textSize = 15f
                typeface = Typography.mediumBold
                setTextColor(UiKit.color(activity, R.color.text_primary))
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            })
            headerRow.addView(badge)
            card.addView(headerRow)
            card.addView(subtitle)
            card.addView(progressBar)
            card.addView(actionRow)
        }

        fun dispose() {
            clearStopConfirmState()
            progressBar.stopIndeterminateAnimation()
        }

        private fun applyStopButtonStyle(armed: Boolean) {
            val btn = stopButtonView ?: return
            val label = stopButtonLabelView ?: return
            if (armed) {
                val danger = UiKit.color(activity, R.color.status_danger)
                btn.background = UiKit.rippleRounded(
                    activity,
                    UiKit.statusDangerSoft(activity),
                    12f,
                    strokeWidthPx = maxOf(1, UiKit.dp(activity, 1)),
                    strokeColor = danger
                )
                label.setTextColor(danger)
                label.text = activity.getString(R.string.settings_update_stop_confirm)
            } else {
                btn.background = UiKit.rippleRounded(activity, UiKit.color(activity, R.color.bg_surface_variant), 12f)
                label.setTextColor(UiKit.color(activity, R.color.text_primary))
                label.text = activity.getString(R.string.settings_update_stop)
            }
        }

        private fun clearStopConfirmState() {
            resetStopConfirmRunnable?.let { actionRow.removeCallbacks(it) }
            resetStopConfirmRunnable = null
            stopConfirmArmed = false
            applyStopButtonStyle(armed = false)
        }

        private fun updateProgressBar(pct: Int) {
            progressBar.setPercent(pct)
        }

        private fun styledBadge(text: String, @ColorInt textColor: Int, @ColorInt bgColor: Int) {
            badge.text = text
            badge.setTextColor(textColor)
            badge.background = UiKit.roundedBg(activity, bgColor, 99f)
        }

        fun render(state: AppUpdateManager.UpdateState) {
            val kind = when (state) {
                is AppUpdateManager.UpdateState.Idle -> "idle"
                is AppUpdateManager.UpdateState.Checking -> "checking"
                is AppUpdateManager.UpdateState.UpToDate -> "up_to_date"
                is AppUpdateManager.UpdateState.Available -> "available:${state.release.releaseKey}"
                is AppUpdateManager.UpdateState.Downloading -> "downloading:${state.release.releaseKey}"
                is AppUpdateManager.UpdateState.Verifying -> "verifying:${state.release.releaseKey}"
                is AppUpdateManager.UpdateState.ReadyToInstall -> "ready:${state.release.releaseKey}"
                is AppUpdateManager.UpdateState.Failed -> "failed:${state.release?.releaseKey.orEmpty()}"
            }
            val rebuild = kind != renderedKind
            if (rebuild) {
                clearStopConfirmState()
                stopButtonView = null
                stopButtonLabelView = null
                actionRow.removeAllViews()
                renderedKind = kind
            }

            when (state) {
                is AppUpdateManager.UpdateState.Idle -> {
                    styledBadge(AppUpdateManager.currentVersionLabel, UiKit.color(activity, R.color.text_secondary), UiKit.color(activity, R.color.bg_surface_variant))
                    subtitle.text = activity.getString(R.string.settings_update_idle)
                    progressBar.stopIndeterminateAnimation()
                    progressBar.visibility = View.GONE
                    if (rebuild) {
                        actionRow.addView(
                            UiKit.makeActionButton(
                                activity,
                                label = activity.getString(R.string.settings_update_check),
                                primary = false,
                                iconRes = R.drawable.ic_refresh,
                                heightDp = 40,
                                cornerDp = 12f
                            ) { AppUpdateManager.checkForUpdate(activity, manual = true) }
                                .apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                        )
                    }
                }

                is AppUpdateManager.UpdateState.Checking -> {
                    styledBadge(
                        activity.getString(R.string.settings_update_badge_checking),
                        UiKit.color(activity, R.color.brand_accent),
                        UiKit.brandAccentSoft(activity)
                    )
                    subtitle.text = activity.getString(R.string.settings_update_checking)
                    progressBar.stopIndeterminateAnimation()
                    progressBar.visibility = View.GONE
                    if (rebuild) {
                        actionRow.addView(
                            UiKit.makeActionButton(
                                activity,
                                label = activity.getString(R.string.settings_update_checking),
                                primary = false,
                                heightDp = 40,
                                cornerDp = 12f
                            ) { }.apply {
                                isEnabled = false
                                alpha = 0.65f
                                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                            }
                        )
                    }
                }

                is AppUpdateManager.UpdateState.UpToDate -> {
                    styledBadge(AppUpdateManager.currentVersionLabel, UiKit.color(activity, R.color.status_online), UiKit.statusOnlineSoft(activity))
                    subtitle.text = activity.getString(R.string.settings_update_up_to_date)
                    progressBar.stopIndeterminateAnimation()
                    progressBar.visibility = View.GONE
                    if (rebuild) {
                        actionRow.addView(
                            UiKit.makeActionButton(
                                activity,
                                label = activity.getString(R.string.settings_update_recheck),
                                primary = false,
                                iconRes = R.drawable.ic_refresh,
                                heightDp = 40,
                                cornerDp = 12f
                            ) { AppUpdateManager.checkForUpdate(activity, manual = true) }
                                .apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                        )
                    }
                }

                is AppUpdateManager.UpdateState.Available -> {
                    val rel = state.release
                    styledBadge(
                        activity.getString(R.string.settings_update_badge_new, rel.displayTitle),
                        UiKit.color(activity, R.color.brand_accent),
                        UiKit.brandAccentSoft(activity)
                    )
                    val sizePart = AppUpdateManager.formatFileSize(rel.apkSizeBytes)
                        .let { if (it.isNotEmpty()) activity.getString(R.string.update_size_part, it) else "" }
                    subtitle.text = activity.getString(
                        R.string.settings_update_available,
                        AppUpdateManager.currentVersionLabel,
                        sizePart
                    )
                    progressBar.stopIndeterminateAnimation()
                    progressBar.visibility = View.GONE
                    if (rebuild) {
                        actionRow.addView(
                            UiKit.makeActionButton(
                                activity,
                                label = activity.getString(R.string.settings_update_download_install),
                                primary = true,
                                heightDp = 40,
                                cornerDp = 12f
                            ) {
                                val actRef = WeakReference(activity)
                                val installCb = onInstallApk
                                AppUpdateManager.downloadRelease(activity.applicationContext, rel) { apkFile ->
                                    val act = actRef.get() ?: return@downloadRelease
                                    if (!act.isFinishing && !act.isDestroyed) installCb(apkFile)
                                }
                            }.apply {
                                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1.4f).apply {
                                    marginEnd = UiKit.dp(activity, 8)
                                }
                            }
                        )
                        actionRow.addView(
                            UiKit.makeActionButton(
                                activity,
                                label = activity.getString(R.string.settings_update_release_page),
                                primary = false,
                                iconRes = R.drawable.ic_open_link,
                                heightDp = 40,
                                cornerDp = 12f
                            ) { openReleaseInBrowser(rel.htmlUrl) }
                                .apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f) }
                        )
                    }
                }

                is AppUpdateManager.UpdateState.Downloading -> {
                    val rel = state.release
                    val pct = state.progressPercent
                    val badgeText = if (pct >= 0) "$pct%" else activity.getString(R.string.settings_update_badge_downloading)
                    if (rebuild) {
                        styledBadge(badgeText, UiKit.color(activity, R.color.brand_accent), UiKit.brandAccentSoft(activity))
                    } else {
                        badge.text = badgeText
                    }
                    val doneText = AppUpdateManager.formatFileSize(state.downloadedBytes).ifEmpty { "0 KB" }
                    val totalText = AppUpdateManager.formatFileSize(state.totalBytes)
                    subtitle.text = if (totalText.isNotEmpty()) {
                        activity.getString(R.string.settings_update_downloading, rel.displayTitle, doneText, totalText)
                    } else {
                        activity.getString(R.string.settings_update_downloading_unknown_total, rel.displayTitle, doneText)
                    }
                    progressBar.visibility = View.VISIBLE
                    updateProgressBar(pct)
                    if (rebuild) {
                        downloadingStartedAtMs = SystemClock.elapsedRealtime()
                        val stopBtn = UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.settings_update_stop),
                            primary = false,
                            heightDp = 40,
                            cornerDp = 12f
                        ) {
                            val elapsed = SystemClock.elapsedRealtime() - downloadingStartedAtMs
                            if (elapsed < 800L) return@makeActionButton
                            if (!stopConfirmArmed) {
                                stopConfirmArmed = true
                                applyStopButtonStyle(armed = true)
                                resetStopConfirmRunnable?.let { actionRow.removeCallbacks(it) }
                                val resetTask = Runnable {
                                    stopConfirmArmed = false
                                    applyStopButtonStyle(armed = false)
                                }
                                resetStopConfirmRunnable = resetTask
                                actionRow.postDelayed(resetTask, 3000L)
                            } else {
                                clearStopConfirmState()
                                AppUpdateManager.cancelDownload()
                                onFeedback(activity.getString(R.string.settings_update_stopped))
                            }
                        }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                        stopButtonView = stopBtn
                        for (i in 0 until stopBtn.childCount) {
                            val child = stopBtn.getChildAt(i)
                            if (child is TextView) {
                                stopButtonLabelView = child
                                break
                            }
                        }
                        actionRow.addView(stopBtn)
                    }
                }

                is AppUpdateManager.UpdateState.Verifying -> {
                    styledBadge(
                        activity.getString(R.string.settings_update_badge_verifying),
                        UiKit.color(activity, R.color.brand_accent),
                        UiKit.brandAccentSoft(activity)
                    )
                    subtitle.text = activity.getString(R.string.settings_update_verifying, state.release.displayTitle)
                    progressBar.visibility = View.VISIBLE
                    updateProgressBar(100)
                    if (rebuild) {
                        actionRow.addView(
                            UiKit.makeActionButton(
                                activity,
                                label = activity.getString(R.string.settings_update_badge_verifying),
                                primary = false,
                                heightDp = 40,
                                cornerDp = 12f
                            ) { }.apply {
                                isEnabled = false
                                alpha = 0.65f
                                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                            }
                        )
                    }
                }

                is AppUpdateManager.UpdateState.ReadyToInstall -> {
                    styledBadge(
                        activity.getString(R.string.settings_update_badge_ready),
                        UiKit.color(activity, R.color.status_online),
                        UiKit.statusOnlineSoft(activity)
                    )
                    subtitle.text = activity.getString(R.string.settings_update_ready, state.release.displayTitle)
                    progressBar.stopIndeterminateAnimation()
                    progressBar.visibility = View.GONE
                    if (rebuild) {
                        actionRow.addView(
                            UiKit.makeActionButton(
                                activity,
                                label = activity.getString(R.string.settings_update_install_now),
                                primary = true,
                                heightDp = 40,
                                cornerDp = 12f
                            ) { onInstallApk(state.apkFile) }
                                .apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                        )
                    }
                }

                is AppUpdateManager.UpdateState.Failed -> {
                    styledBadge(AppUpdateManager.currentVersionLabel, UiKit.color(activity, R.color.status_danger), UiKit.statusDangerSoft(activity))
                    subtitle.text = state.message
                    progressBar.stopIndeterminateAnimation()
                    progressBar.visibility = View.GONE
                    if (rebuild) {
                        val rel = state.release
                        if (rel != null) {
                            actionRow.addView(
                                UiKit.makeActionButton(
                                    activity,
                                    label = activity.getString(R.string.settings_update_retry),
                                    primary = true,
                                    heightDp = 40,
                                    cornerDp = 12f
                                ) {
                                    val actRef = WeakReference(activity)
                                    val installCb = onInstallApk
                                    AppUpdateManager.downloadRelease(activity.applicationContext, rel) { apkFile ->
                                        val act = actRef.get() ?: return@downloadRelease
                                        if (!act.isFinishing && !act.isDestroyed) installCb(apkFile)
                                    }
                                }.apply {
                                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1.3f).apply {
                                        marginEnd = UiKit.dp(activity, 8)
                                    }
                                }
                            )
                            actionRow.addView(
                                UiKit.makeActionButton(
                                    activity,
                                    label = activity.getString(R.string.settings_update_browser_download),
                                    primary = false,
                                    iconRes = R.drawable.ic_open_link,
                                    heightDp = 40,
                                    cornerDp = 12f
                                ) { openReleaseInBrowser(rel.htmlUrl) }
                                    .apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f) }
                            )
                        } else {
                            actionRow.addView(
                                UiKit.makeActionButton(
                                    activity,
                                    label = activity.getString(R.string.settings_update_recheck),
                                    primary = false,
                                    iconRes = R.drawable.ic_refresh,
                                    heightDp = 40,
                                    cornerDp = 12f
                                ) { AppUpdateManager.checkForUpdate(activity, manual = true) }
                                    .apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                            )
                        }
                    }
                }
            }
        }

        private fun openReleaseInBrowser(url: String) {
            runCatching {
                activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
            }.onFailure {
                onFeedback(activity.getString(R.string.settings_update_open_browser_failed))
            }
        }
    }
}
