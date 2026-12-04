package com.anshot.sync

import android.app.Dialog
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.os.SystemClock
import android.provider.Settings
import android.text.InputType
import android.text.TextUtils
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.View
import android.view.ViewGroup
import android.view.Window
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.google.android.material.bottomsheet.BottomSheetDialog
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import com.google.android.material.textfield.TextInputEditText
import com.google.android.material.textfield.TextInputLayout
import java.io.File

/**
 * 圆角底部抽屉（同步设置、手动连接、全文详情）与全屏大图查看器。
 *
 * 严格遵循 Edge-to-Edge 状态栏外观统一（浅色模式下不翻白失明）与大 R 角全面屏底部安全兜底间距。
 */
internal object SyncSheets {

    private fun applySheetBottomInsets(contentView: View, activity: AppCompatActivity, minBottomDp: Int = 30) {
        val left = contentView.paddingLeft
        val top = contentView.paddingTop
        val right = contentView.paddingRight
        ViewCompat.setOnApplyWindowInsetsListener(contentView) { v, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.ime())
            val safeBottom = maxOf(sys.bottom + UiKit.dp(activity, 18), UiKit.dp(activity, minBottomDp))
            v.setPadding(left, top, right, safeBottom)
            insets
        }
    }

    fun showSettingsSheet(
        activity: AppCompatActivity,
        snapshot: SyncBridgeClient.Snapshot,
        isAccessibilityEnabled: () -> Boolean,
        onRequestNotificationPermission: () -> Unit,
        onBeforeOpenSystemSettings: () -> Unit,
        onInstallApk: (File) -> Unit,
        onShowQRCode: () -> Unit,
        onRescanQR: () -> Unit,
        onToggleLocalHost: (Boolean) -> Unit,
        onOpenManualConfig: () -> Unit,
        onStateChanged: () -> Unit,
        onFeedback: (String) -> Unit,
        autoStartDownload: AppUpdateManager.ReleaseInfo? = null
    ) {
        val dialog = BottomSheetDialog(activity)
        val root = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(UiKit.dp(activity, 18), UiKit.dp(activity, 10), UiKit.dp(activity, 18), UiKit.dp(activity, 32))
        }

        // 顶部拖拽指示条
        root.addView(View(activity).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(activity, 36), UiKit.dp(activity, 4)).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                bottomMargin = UiKit.dp(activity, 14)
            }
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.drag_handle), 2f)
        })

        // 标题行（与下方卡片外缘严格对齐）
        val header = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 14)
            }
            setPadding(UiKit.dp(activity, 2), 0, 0, 0)
        }
        header.addView(TextView(activity).apply {
            text = "同步设置"
            textSize = 20f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_primary))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        header.addView(
            UiKit.makeCircleIconButton(
                activity,
                iconRes = R.drawable.ic_close,
                contentDesc = "关闭",
                sizeDp = 34,
                iconSizeDp = 16,
                fillColor = UiKit.color(activity, R.color.bg_surface_variant)
            ) { dialog.dismiss() }
        )
        root.addView(header)

        // ── 分组 1：连接状态摘要 ──
        val st = snapshot.status
        val connCard = UiKit.makeCard(activity, cornerDp = 18f, fillRes = R.color.bg_surface).apply {
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 15), UiKit.dp(activity, 16), UiKit.dp(activity, 15))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
        }
        val statusRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val dotColorRes = when {
            !snapshot.isEnabled -> R.color.status_offline
            st.connected -> R.color.status_online
            else -> R.color.status_warn
        }
        statusRow.addView(View(activity).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(activity, 8), UiKit.dp(activity, 8)).apply {
                marginEnd = UiKit.dp(activity, 8)
            }
            background = UiKit.roundedBg(activity, UiKit.color(activity, dotColorRes), 4f)
        })
        statusRow.addView(TextView(activity).apply {
            text = if (snapshot.isConfigured) st.label else "尚未配置同步"
            textSize = 15f
            fontFeatureSettings = "tnum"
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_primary))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        connCard.addView(statusRow)
        if (snapshot.isConfigured) {
            val summaryText = if (snapshot.localHostEnabled) {
                val lanClean = snapshot.localHostLanUrl.removePrefix("http://").removePrefix("https://")
                if (lanClean.isNotEmpty()) {
                    "本机主机：$lanClean"
                } else {
                    "本机主机端口：${snapshot.localHostPort}（请连 Wi-Fi 或开热点）"
                }
            } else {
                val cleanHost = snapshot.serverUrl.removePrefix("https://").removePrefix("http://")
                val fallbackHost = snapshot.fallbackServerUrl.removePrefix("https://").removePrefix("http://")
                if (fallbackHost.isNotEmpty()) {
                    "优先：$cleanHost\n兜底：$fallbackHost"
                } else {
                    cleanHost
                }
            }
            connCard.addView(TextView(activity).apply {
                text = summaryText
                textSize = 12.5f
                typeface = Typeface.MONOSPACE
                setTextColor(UiKit.color(activity, R.color.text_tertiary))
                maxLines = 2
                ellipsize = TextUtils.TruncateAt.MIDDLE
                setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 4), 0, UiKit.dp(activity, 14))
            })
        } else {
            connCard.addView(UiKit.spaceY(activity, 12))
        }

        val connBtns = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
        if (snapshot.isConfigured) {
            connBtns.addView(
                UiKit.makeActionButton(
                    activity,
                    label = "出示二维码",
                    primary = true,
                    iconRes = R.drawable.ic_qr_code,
                    heightDp = 42,
                    cornerDp = 12f
                ) {
                    dialog.dismiss()
                    onShowQRCode()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                }
            )
            connBtns.addView(UiKit.spaceX(activity, 10))
            connBtns.addView(
                UiKit.makeActionButton(
                    activity,
                    label = "扫码配对",
                    primary = false,
                    iconRes = R.drawable.ic_qr_scan,
                    heightDp = 42,
                    cornerDp = 12f
                ) {
                    dialog.dismiss()
                    onRescanQR()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                }
            )
            connCard.addView(connBtns)
            connCard.addView(UiKit.spaceY(activity, 8))
            connCard.addView(
                UiKit.makeActionButton(
                    activity,
                    label = "立即刷新连接",
                    primary = false,
                    iconRes = R.drawable.ic_refresh,
                    heightDp = 40,
                    cornerDp = 12f
                ) {
                    SyncBridgeClient.syncNow(activity, restart = true)
                    onStateChanged()
                    onFeedback("正在同步并检测连接…")
                    dialog.dismiss()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                }
            )
        } else {
            connBtns.addView(
                UiKit.makeActionButton(
                    activity,
                    label = "扫码配对",
                    primary = true,
                    iconRes = R.drawable.ic_qr_scan,
                    heightDp = 42,
                    cornerDp = 12f
                ) {
                    dialog.dismiss()
                    onRescanQR()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                }
            )
            connBtns.addView(UiKit.spaceX(activity, 10))
            connBtns.addView(
                UiKit.makeActionButton(
                    activity,
                    label = "本机局域网主机",
                    primary = false,
                    iconRes = R.drawable.ic_wifi_host,
                    heightDp = 42,
                    cornerDp = 12f
                ) {
                    dialog.dismiss()
                    onToggleLocalHost(true)
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                }
            )
            connCard.addView(connBtns)
        }
        root.addView(connCard)

        // ── 分组 2：开关与后台接管（全部采用统一等大圆球 AnShotSwitch，零风格割裂） ──
        val prefCard = UiKit.makeCard(activity, cornerDp = 18f, fillRes = R.color.bg_surface).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
        }

        prefCard.addView(
            makeSwitchRow(
                activity,
                title = "开启后台实时同步",
                subtitle = "与其他设备保持低功耗实时剪贴板互通",
                checked = snapshot.isEnabled
            ) { checked ->
                if (checked && !snapshot.isConfigured) {
                    dialog.dismiss()
                    onRescanQR()
                    return@makeSwitchRow
                }
                SyncBridgeClient.updatePrefs(activity, isEnabled = checked)
                onStateChanged()
            }
        )
        prefCard.addView(UiKit.insetDivider(activity))
        val localHostSub = if (snapshot.localHostEnabled) {
            val addr = snapshot.localHostLanUrl.ifEmpty { "端口 ${snapshot.localHostPort}（待连接 Wi-Fi 或开热点）" }
            "已开启 · $addr（免 Mac 免服务器直连）"
        } else {
            "不使用 Mac 与服务器时，让本机充当局域网同步中心"
        }
        prefCard.addView(
            makeSwitchRow(
                activity,
                title = "本机局域网主机（免服务器）",
                subtitle = localHostSub,
                checked = snapshot.localHostEnabled
            ) { checked ->
                dialog.dismiss()
                onToggleLocalHost(checked)
            }
        )
        prefCard.addView(UiKit.insetDivider(activity))
        prefCard.addView(
            makeSwitchRow(
                activity,
                title = "自动写入手机剪贴板",
                subtitle = "其他设备复制或截图后，手机可直接粘贴",
                checked = snapshot.autoWriteClipboard
            ) { checked ->
                SyncBridgeClient.updatePrefs(activity, autoWriteClipboard = checked)
                onStateChanged()
            }
        )
        prefCard.addView(UiKit.insetDivider(activity))
        prefCard.addView(
            makeSwitchRow(
                activity,
                title = "兼容 iOS 快捷指令互通",
                subtitle = "不使用 Mac 时也能与 iPhone 双向同步文字和图片",
                checked = snapshot.allowShortcutLatestSync
            ) { checked ->
                SyncBridgeClient.updatePrefs(activity, allowShortcutLatestSync = checked)
                onStateChanged()
            }
        )
        prefCard.addView(UiKit.insetDivider(activity))
        prefCard.addView(
            makeSwitchRow(
                activity,
                title = "通知栏保活",
                subtitle = "仅在系统频繁清理后台或作为局域网主机时按需开启",
                checked = snapshot.keepAliveNotification
            ) { checked ->
                if (checked) onRequestNotificationPermission()
                SyncBridgeClient.updatePrefs(activity, keepAliveNotification = checked)
                onStateChanged()
            }
        )
        prefCard.addView(UiKit.insetDivider(activity))
        prefCard.addView(
            makeSwitchRow(
                activity,
                title = "在后台隐藏",
                subtitle = "退到后台后不显示在多任务列表中",
                checked = snapshot.hideFromRecents
            ) { checked ->
                SyncBridgeClient.updatePrefs(activity, hideFromRecents = checked)
                UiKit.applyExcludeFromRecents(activity, checked)
                onStateChanged()
            }
        )
        prefCard.addView(UiKit.insetDivider(activity))

        val axOn = isAccessibilityEnabled()
        val axRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            isClickable = true
            isFocusable = true
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 14), UiKit.dp(activity, 14))
            background = UiKit.rippleRounded(activity, Color.TRANSPARENT, 18f)
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                onBeforeOpenSystemSettings()
                runCatching { activity.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
                dialog.dismiss()
            }
        }
        val axTextCol = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 10)
            }
        }
        axTextCol.addView(TextView(activity).apply {
            text = "后台自动接管复制"
            textSize = 15f
            setTextColor(UiKit.color(activity, R.color.text_primary))
        })
        axTextCol.addView(TextView(activity).apply {
            text = if (axOn) "其他应用点复制将自动同步到其他设备" else "开启无障碍，其他应用复制即自动同步"
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 2), 0, 0)
        })
        val axBadge = TextView(activity).apply {
            text = if (axOn) "已开启" else "去开启"
            textSize = 12f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, if (axOn) R.color.status_online else R.color.status_warn))
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 4), UiKit.dp(activity, 10), UiKit.dp(activity, 4))
            background = UiKit.roundedBg(
                activity,
                UiKit.color(activity, if (axOn) R.color.status_online_soft else R.color.status_warn_soft),
                99f
            )
        }
        val chevron = ImageView(activity).apply {
            val s = UiKit.dp(activity, 16)
            layoutParams = LinearLayout.LayoutParams(s, s).apply { marginStart = UiKit.dp(activity, 4) }
            setImageResource(R.drawable.ic_chevron_right)
            imageTintList = ColorStateList.valueOf(UiKit.color(activity, R.color.text_tertiary))
        }
        axRow.addView(axTextCol)
        axRow.addView(axBadge)
        axRow.addView(chevron)
        prefCard.addView(axRow)
        root.addView(prefCard)

        // ── 分组 3：应用更新与版本（对接 GitHub Releases + SHA-256 校验 + 固定签名覆盖安装） ──
        val updateCard = UiKit.makeCard(activity, cornerDp = 18f, fillRes = R.color.bg_surface).apply {
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 16), UiKit.dp(activity, 15))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
        }
        val updateHeader = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        updateHeader.addView(TextView(activity).apply {
            text = "软件更新"
            textSize = 15f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_primary))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        val updateBadge = TextView(activity).apply {
            textSize = 11.5f
            fontFeatureSettings = "tnum"
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setPadding(UiKit.dp(activity, 9), UiKit.dp(activity, 3), UiKit.dp(activity, 9), UiKit.dp(activity, 3))
        }
        updateHeader.addView(updateBadge)
        updateCard.addView(updateHeader)

        val updateSubtitle = TextView(activity).apply {
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 4), 0, UiKit.dp(activity, 10))
        }
        updateCard.addView(updateSubtitle)

        val progressTrack = FrameLayout(activity).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, UiKit.dp(activity, 5)).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.bg_surface_variant), 3f)
            visibility = View.GONE
        }
        val progressFill = View(activity).apply {
            layoutParams = FrameLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT)
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.brand_accent), 3f)
        }
        progressTrack.addView(progressFill)
        updateCard.addView(progressTrack)

        val updateActionRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
        }
        updateCard.addView(updateActionRow)
        root.addView(updateCard)

        fun openReleaseInBrowser(url: String) {
            onBeforeOpenSystemSettings()
            runCatching {
                activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
            }.onFailure {
                onFeedback("无法打开浏览器")
            }
        }

        var renderedStateKind: String? = null
        var downloadingStartedAtMs = 0L
        var stopConfirmArmed = false
        var stopButtonLabelView: TextView? = null
        var resetStopConfirmRunnable: Runnable? = null

        fun clearStopConfirmState() {
            resetStopConfirmRunnable?.let { updateActionRow.removeCallbacks(it) }
            resetStopConfirmRunnable = null
            stopConfirmArmed = false
            stopButtonLabelView?.text = "停止下载"
        }

        fun updateProgressBar(pct: Int) {
            val trackW = progressTrack.width
            if (trackW > 0) {
                val ratio = if (pct >= 0) pct / 100f else 0.25f
                val targetW = (trackW * ratio).toInt().coerceAtLeast(UiKit.dp(activity, 8))
                val lp = progressFill.layoutParams as? FrameLayout.LayoutParams
                if (lp == null || lp.width != targetW) {
                    progressFill.layoutParams = FrameLayout.LayoutParams(
                        targetW,
                        ViewGroup.LayoutParams.MATCH_PARENT
                    )
                }
            } else {
                progressTrack.post {
                    val w = progressTrack.width
                    if (w > 0) {
                        val ratio = if (pct >= 0) pct / 100f else 0.25f
                        progressFill.layoutParams = FrameLayout.LayoutParams(
                            (w * ratio).toInt().coerceAtLeast(UiKit.dp(activity, 8)),
                            ViewGroup.LayoutParams.MATCH_PARENT
                        )
                    }
                }
            }
        }

        fun renderUpdateCard(state: AppUpdateManager.UpdateState) {
            val stateKind = when (state) {
                is AppUpdateManager.UpdateState.Idle -> "idle"
                is AppUpdateManager.UpdateState.Checking -> "checking"
                is AppUpdateManager.UpdateState.UpToDate -> "up_to_date"
                is AppUpdateManager.UpdateState.Available -> "available:${state.release.releaseKey}"
                is AppUpdateManager.UpdateState.Downloading -> "downloading:${state.release.releaseKey}"
                is AppUpdateManager.UpdateState.Verifying -> "verifying:${state.release.releaseKey}"
                is AppUpdateManager.UpdateState.ReadyToInstall -> "ready:${state.release.releaseKey}"
                is AppUpdateManager.UpdateState.Failed -> "failed:${state.release?.releaseKey.orEmpty()}"
            }
            val needsRebuildButtons = (stateKind != renderedStateKind)
            if (needsRebuildButtons) {
                clearStopConfirmState()
                stopButtonLabelView = null
                updateActionRow.removeAllViews()
                renderedStateKind = stateKind
            }

            when (state) {
                is AppUpdateManager.UpdateState.Idle -> {
                    updateBadge.text = AppUpdateManager.currentVersionLabel
                    updateBadge.setTextColor(UiKit.color(activity, R.color.text_secondary))
                    updateBadge.background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.bg_surface_variant), 99f)
                    updateSubtitle.text = "点击检查 GitHub 最新版本并应用内更新"
                    progressTrack.visibility = View.GONE
                    if (needsRebuildButtons) {
                        updateActionRow.addView(
                            UiKit.makeActionButton(activity, label = "检查更新", primary = false, iconRes = R.drawable.ic_refresh, heightDp = 40, cornerDp = 12f) {
                                AppUpdateManager.checkForUpdate(activity, manual = true)
                            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                        )
                    }
                }
                is AppUpdateManager.UpdateState.Checking -> {
                    updateBadge.text = AppUpdateManager.currentVersionLabel
                    updateBadge.setTextColor(UiKit.color(activity, R.color.brand_accent))
                    updateBadge.background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.brand_accent_soft), 99f)
                    updateSubtitle.text = "正在连接 GitHub 检查最新版本…"
                    progressTrack.visibility = View.GONE
                    if (needsRebuildButtons) {
                        updateActionRow.addView(
                            UiKit.makeActionButton(activity, label = "检查中…", primary = false, heightDp = 40, cornerDp = 12f) { }.apply {
                                isEnabled = false
                                alpha = 0.65f
                                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                            }
                        )
                    }
                }
                is AppUpdateManager.UpdateState.UpToDate -> {
                    updateBadge.text = AppUpdateManager.currentVersionLabel
                    updateBadge.setTextColor(UiKit.color(activity, R.color.status_online))
                    updateBadge.background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.status_online_soft), 99f)
                    updateSubtitle.text = "当前已是最新版本"
                    progressTrack.visibility = View.GONE
                    if (needsRebuildButtons) {
                        updateActionRow.addView(
                            UiKit.makeActionButton(activity, label = "重新检查", primary = false, iconRes = R.drawable.ic_refresh, heightDp = 40, cornerDp = 12f) {
                                AppUpdateManager.checkForUpdate(activity, manual = true)
                            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                        )
                    }
                }
                is AppUpdateManager.UpdateState.Available -> {
                    val rel = state.release
                    updateBadge.text = "新版本 ${rel.displayTitle}"
                    updateBadge.setTextColor(UiKit.color(activity, R.color.brand_accent))
                    updateBadge.background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.brand_accent_soft), 99f)
                    val sizePart = AppUpdateManager.formatFileSize(rel.apkSizeBytes).let { if (it.isNotEmpty()) "（约 $it）" else "" }
                    updateSubtitle.text = "当前 ${AppUpdateManager.currentVersionLabel} · 可直接覆盖升级$sizePart"
                    progressTrack.visibility = View.GONE
                    if (needsRebuildButtons) {
                        updateActionRow.addView(
                            UiKit.makeActionButton(activity, label = "下载并安装", primary = true, heightDp = 40, cornerDp = 12f) {
                                AppUpdateManager.downloadRelease(activity, rel) { apkFile ->
                                    if (!activity.isFinishing && !activity.isDestroyed) {
                                        onInstallApk(apkFile)
                                    }
                                }
                            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.4f) }
                        )
                        updateActionRow.addView(UiKit.spaceX(activity, 8))
                        updateActionRow.addView(
                            UiKit.makeActionButton(activity, label = "发布页", primary = false, iconRes = R.drawable.ic_open_link, heightDp = 40, cornerDp = 12f) {
                                openReleaseInBrowser(rel.htmlUrl)
                            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                        )
                    }
                }
                is AppUpdateManager.UpdateState.Downloading -> {
                    val rel = state.release
                    val pct = state.progressPercent
                    updateBadge.text = if (pct >= 0) "$pct%" else "下载中"
                    if (needsRebuildButtons) {
                        updateBadge.setTextColor(UiKit.color(activity, R.color.brand_accent))
                        updateBadge.background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.brand_accent_soft), 99f)
                    }
                    val doneText = AppUpdateManager.formatFileSize(state.downloadedBytes).ifEmpty { "0 KB" }
                    val totalText = AppUpdateManager.formatFileSize(state.totalBytes)
                    updateSubtitle.text = if (totalText.isNotEmpty()) {
                        "正在下载 ${rel.displayTitle} · $doneText / $totalText"
                    } else {
                        "正在下载 ${rel.displayTitle} · $doneText"
                    }
                    progressTrack.visibility = View.VISIBLE
                    updateProgressBar(pct)
                    if (needsRebuildButtons) {
                        // 下载态防误触 + 避开无障碍通用“更新弹窗取消”规则误点：
                        // 1) 按钮按状态复用，不再每 120ms 重建节点树；
                        // 2) 启动后 800ms 冷却防原位替换连点；
                        // 3) 采用「停止下载 → 再次点击确认停止」两段轻确认，彻底杜绝自动误取消。
                        downloadingStartedAtMs = SystemClock.elapsedRealtime()
                        val stopBtn = UiKit.makeActionButton(activity, label = "停止下载", primary = false, heightDp = 40, cornerDp = 12f) {
                            val elapsed = SystemClock.elapsedRealtime() - downloadingStartedAtMs
                            if (elapsed < 800L) return@makeActionButton
                            if (!stopConfirmArmed) {
                                stopConfirmArmed = true
                                stopButtonLabelView?.text = "再次点击确认停止"
                                resetStopConfirmRunnable?.let { updateActionRow.removeCallbacks(it) }
                                val resetTask = Runnable {
                                    stopConfirmArmed = false
                                    stopButtonLabelView?.text = "停止下载"
                                }
                                resetStopConfirmRunnable = resetTask
                                updateActionRow.postDelayed(resetTask, 3000L)
                            } else {
                                clearStopConfirmState()
                                AppUpdateManager.cancelDownload()
                                onFeedback("已停止更新下载")
                            }
                        }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                        for (i in 0 until stopBtn.childCount) {
                            val child = stopBtn.getChildAt(i)
                            if (child is TextView) {
                                stopButtonLabelView = child
                                break
                            }
                        }
                        updateActionRow.addView(stopBtn)
                    }
                }
                is AppUpdateManager.UpdateState.Verifying -> {
                    updateBadge.text = "校验中"
                    updateBadge.setTextColor(UiKit.color(activity, R.color.brand_accent))
                    updateBadge.background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.brand_accent_soft), 99f)
                    updateSubtitle.text = "正在核验 ${state.release.displayTitle} 的 SHA-256 完整性…"
                    progressTrack.visibility = View.VISIBLE
                    updateProgressBar(100)
                    if (needsRebuildButtons) {
                        updateActionRow.addView(
                            UiKit.makeActionButton(activity, label = "校验中…", primary = false, heightDp = 40, cornerDp = 12f) { }.apply {
                                isEnabled = false
                                alpha = 0.65f
                                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                            }
                        )
                    }
                }
                is AppUpdateManager.UpdateState.ReadyToInstall -> {
                    val rel = state.release
                    updateBadge.text = "已就绪"
                    updateBadge.setTextColor(UiKit.color(activity, R.color.status_online))
                    updateBadge.background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.status_online_soft), 99f)
                    updateSubtitle.text = "${rel.displayTitle} 已校验完成，点击立即覆盖安装"
                    progressTrack.visibility = View.GONE
                    if (needsRebuildButtons) {
                        updateActionRow.addView(
                            UiKit.makeActionButton(activity, label = "立即安装", primary = true, heightDp = 40, cornerDp = 12f) {
                                onInstallApk(state.apkFile)
                            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                        )
                    }
                }
                is AppUpdateManager.UpdateState.Failed -> {
                    updateBadge.text = AppUpdateManager.currentVersionLabel
                    updateBadge.setTextColor(UiKit.color(activity, R.color.status_danger))
                    updateBadge.background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.status_danger_soft), 99f)
                    updateSubtitle.text = state.message
                    progressTrack.visibility = View.GONE
                    if (needsRebuildButtons) {
                        val rel = state.release
                        if (rel != null) {
                            updateActionRow.addView(
                                UiKit.makeActionButton(activity, label = "重试下载", primary = true, heightDp = 40, cornerDp = 12f) {
                                    AppUpdateManager.downloadRelease(activity, rel) { apkFile ->
                                        if (!activity.isFinishing && !activity.isDestroyed) {
                                            onInstallApk(apkFile)
                                        }
                                    }
                                }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.3f) }
                            )
                            updateActionRow.addView(UiKit.spaceX(activity, 8))
                            updateActionRow.addView(
                                UiKit.makeActionButton(activity, label = "浏览器下载", primary = false, iconRes = R.drawable.ic_open_link, heightDp = 40, cornerDp = 12f) {
                                    openReleaseInBrowser(rel.htmlUrl)
                                }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                            )
                        } else {
                            updateActionRow.addView(
                                UiKit.makeActionButton(activity, label = "重新检查", primary = false, iconRes = R.drawable.ic_refresh, heightDp = 40, cornerDp = 12f) {
                                    AppUpdateManager.checkForUpdate(activity, manual = true)
                                }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                            )
                        }
                    }
                }
            }
        }

        val updateListener: (AppUpdateManager.UpdateState) -> Unit = { stUpdate ->
            if (dialog.isShowing && !activity.isFinishing && !activity.isDestroyed) {
                renderUpdateCard(stUpdate)
            }
        }
        AppUpdateManager.addListener(updateListener)
        dialog.setOnDismissListener {
            clearStopConfirmState()
            AppUpdateManager.removeListener(updateListener)
        }
        renderUpdateCard(AppUpdateManager.currentState)

        // ── 分组 4：手动配置与解除配对 ──
        val advCard = UiKit.makeCard(activity, cornerDp = 18f, fillRes = R.color.bg_surface)
        advCard.addView(
            makeSimpleLinkRow(activity, "手动修改连接信息", danger = false) {
                dialog.dismiss()
                onOpenManualConfig()
            }
        )
        if (snapshot.isConfigured) {
            advCard.addView(UiKit.insetDivider(activity))
            advCard.addView(
                makeSimpleLinkRow(activity, "解除当前同步配对", danger = true) {
                    MaterialAlertDialogBuilder(activity)
                        .setTitle("解除配对？")
                        .setMessage("解除后将停止同步并清空本机缓存记录，可随时重新扫码或开启本机主机。")
                        .setPositiveButton("解除配对") { _, _ ->
                            SyncBridgeClient.clearPairing(activity)
                            onStateChanged()
                            onFeedback("已解除配对")
                            dialog.dismiss()
                        }
                        .setNegativeButton("取消", null)
                        .show()
                }
            )
        }
        root.addView(advCard)

        applySheetBottomInsets(root, activity, minBottomDp = 32)
        val scroll = ScrollView(activity).apply {
            isVerticalScrollBarEnabled = false
            addView(root)
        }
        dialog.setContentView(scroll)
        UiKit.styleBottomSheetWindow(dialog, activity)
        dialog.show()
        if (autoStartDownload != null) {
            AppUpdateManager.downloadRelease(activity, autoStartDownload) { apkFile ->
                if (!activity.isFinishing && !activity.isDestroyed) {
                    onInstallApk(apkFile)
                }
            }
        }
    }

    fun showManualConfigSheet(
        activity: AppCompatActivity,
        snapshot: SyncBridgeClient.Snapshot,
        onSaved: () -> Unit,
        onCopyText: (String, String) -> Unit,
        onFeedback: (String) -> Unit
    ) {
        val dialog = BottomSheetDialog(activity)
        val root = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(UiKit.dp(activity, 20), UiKit.dp(activity, 10), UiKit.dp(activity, 20), UiKit.dp(activity, 30))
        }

        root.addView(View(activity).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(activity, 36), UiKit.dp(activity, 4)).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                bottomMargin = UiKit.dp(activity, 14)
            }
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.drag_handle), 2f)
        })

        root.addView(TextView(activity).apply {
            text = "手动连接 / 独立建房"
            textSize = 20f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_primary))
            setPadding(0, 0, 0, UiKit.dp(activity, 4))
        })
        root.addView(TextView(activity).apply {
            text = "填写自部署服务器地址与口令即可独立同步，也可直接粘贴任意设备的配对码"
            textSize = 13f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, 0, 0, UiKit.dp(activity, 14))
        })

        val (urlLayout, urlEdit) = makeOutlinedField(
            activity,
            hint = "服务器地址（如 https://sync.xxx.com）或配对码",
            value = snapshot.serverUrl,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        )
        val (passLayout, passEdit) = makeOutlinedField(
            activity,
            hint = "加密同步口令（可点下方一键生成）",
            value = snapshot.passphrase,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
            passwordToggle = true
        )
        val (keyLayout, keyEdit) = makeOutlinedField(
            activity,
            hint = "主地址访问密钥（可选，无密钥留空）",
            value = snapshot.accessKey,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
            passwordToggle = true
        )
        val (fallbackUrlLayout, fallbackUrlEdit) = makeOutlinedField(
            activity,
            hint = "兜底地址（可选：自部署域名或 Tailscale 地址）",
            value = snapshot.fallbackServerUrl,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        )
        val (fallbackKeyLayout, fallbackKeyEdit) = makeOutlinedField(
            activity,
            hint = "兜底访问密钥（可选，自部署启用密钥时填写）",
            value = snapshot.fallbackAccessKey,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
            passwordToggle = true
        )

        val passHelperRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        passHelperRow.addView(
            UiKit.makeActionButton(
                activity,
                label = "随机生成强口令",
                primary = false,
                iconRes = R.drawable.ic_refresh,
                heightDp = 38,
                cornerDp = 11f
            ) {
                val generated = AnShotCrypto.generateStrongPassphrase()
                passEdit.setText(generated)
                onFeedback("已生成高强度同步口令")
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.3f)
            }
        )
        passHelperRow.addView(UiKit.spaceX(activity, 8))
        passHelperRow.addView(
            UiKit.makeActionButton(
                activity,
                label = "复制口令",
                primary = false,
                iconRes = R.drawable.ic_copy,
                heightDp = 38,
                cornerDp = 11f
            ) {
                val p = passEdit.text?.toString()?.trim().orEmpty()
                if (p.isEmpty()) {
                    onFeedback("请先填写或生成同步口令")
                } else {
                    onCopyText(p, "已复制同步口令")
                }
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
        )

        root.addView(urlLayout)
        root.addView(UiKit.spaceY(activity, 10))
        root.addView(passLayout)
        root.addView(UiKit.spaceY(activity, 8))
        root.addView(passHelperRow)
        root.addView(UiKit.spaceY(activity, 10))
        root.addView(keyLayout)
        root.addView(UiKit.spaceY(activity, 10))
        root.addView(fallbackUrlLayout)
        root.addView(UiKit.spaceY(activity, 10))
        root.addView(fallbackKeyLayout)
        root.addView(UiKit.spaceY(activity, 18))

        root.addView(
            UiKit.makeActionButton(activity, label = "保存并连接", primary = true) {
                val rawFirst = urlEdit.text?.toString()?.trim().orEmpty()
                val parsed = AnShotCrypto.parsePairingString(rawFirst)
                if (parsed != null) {
                    SyncBridgeClient.applyPairing(activity, parsed)
                    onSaved()
                    onFeedback("配对成功，正在连接…")
                    dialog.dismiss()
                    return@makeActionButton
                }
                val pass = passEdit.text?.toString()?.trim().orEmpty()
                if (rawFirst.isEmpty() || pass.isEmpty()) {
                    onFeedback("请填写同步地址和加密口令")
                    return@makeActionButton
                }
                val key = keyEdit.text?.toString()?.trim().orEmpty()
                val fbUrl = fallbackUrlEdit.text?.toString()?.trim().orEmpty()
                val fbKey = fallbackKeyEdit.text?.toString()?.trim().orEmpty()
                SyncBridgeClient.applyPairing(activity, AnShotCrypto.PairingConfig(rawFirst, pass, key, fbUrl, fbKey))
                onSaved()
                onFeedback("已保存配置并开始连接")
                dialog.dismiss()
            }
        )

        applySheetBottomInsets(root, activity, minBottomDp = 30)
        val scroll = ScrollView(activity).apply {
            isVerticalScrollBarEnabled = false
            addView(root)
        }
        dialog.setContentView(scroll)
        UiKit.styleBottomSheetWindow(dialog, activity)
        dialog.show()
    }

    /**
     * 移动端「配对二维码与多设备互联」底部抽屉：
     * - 展示当前同步房间高清二维码（点击支持全屏高亮放大）；
     * - 支持双通道自动切换「跨网自部署（无需 Mac）」与「完整双通道」；
     * - 支持一键开启本机局域网主机（免服务器）、复制网页引导链接、复制原生配对码、复制 iOS 快捷指令配置与更换口令。
     */
    fun showShareQRSheet(
        activity: AppCompatActivity,
        initialSnapshot: SyncBridgeClient.Snapshot,
        onRefreshSnapshot: () -> SyncBridgeClient.Snapshot,
        onToggleLocalHost: (Boolean) -> SyncBridgeClient.Snapshot,
        onRegeneratePassphrase: () -> SyncBridgeClient.Snapshot,
        onOpenManualConfig: () -> Unit,
        onCopyText: (String, String) -> Unit,
        onFeedback: (String) -> Unit
    ) {
        val dialog = BottomSheetDialog(activity)
        val root = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(UiKit.dp(activity, 18), UiKit.dp(activity, 10), UiKit.dp(activity, 18), UiKit.dp(activity, 32))
        }

        // 顶部拖拽指示条
        root.addView(View(activity).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(activity, 36), UiKit.dp(activity, 4)).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                bottomMargin = UiKit.dp(activity, 14)
            }
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.drag_handle), 2f)
        })

        val header = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
            setPadding(UiKit.dp(activity, 2), 0, 0, 0)
        }
        val titleCol = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        titleCol.addView(TextView(activity).apply {
            text = "配对二维码"
            textSize = 20f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_primary))
        })
        val headerSub = TextView(activity).apply {
            text = "其他手机、iPhone 或 Mac 扫码即可加入同一剪贴板"
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 2), 0, 0)
        }
        titleCol.addView(headerSub)
        header.addView(titleCol)
        header.addView(
            UiKit.makeCircleIconButton(
                activity,
                iconRes = R.drawable.ic_close,
                contentDesc = "关闭",
                sizeDp = 34,
                iconSizeDp = 16,
                fillColor = UiKit.color(activity, R.color.bg_surface_variant)
            ) { dialog.dismiss() }
        )
        root.addView(header)

        // 方案切换胶囊栏（仅在存在多个分享方案时可见）
        val switcherBar = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
            setPadding(UiKit.dp(activity, 4), UiKit.dp(activity, 4), UiKit.dp(activity, 4), UiKit.dp(activity, 4))
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.bg_surface_variant), 13f)
            visibility = View.GONE
        }
        root.addView(switcherBar)

        // 二维码主卡片
        val qrCard = UiKit.makeCard(activity, cornerDp = 20f, fillRes = R.color.bg_surface).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 18), UiKit.dp(activity, 16), UiKit.dp(activity, 16))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
        }
        val modeTitleView = TextView(activity).apply {
            textSize = 15f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_primary))
            gravity = Gravity.CENTER
        }
        val modeSubView = TextView(activity).apply {
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(activity, 6), UiKit.dp(activity, 4), UiKit.dp(activity, 6), UiKit.dp(activity, 14))
        }
        qrCard.addView(modeTitleView)
        qrCard.addView(modeSubView)

        // 纯白高对比静区承载盒（点击直接全屏高亮放大）
        val qrSizePx = UiKit.dp(activity, 212)
        val qrFrame = FrameLayout(activity).apply {
            layoutParams = LinearLayout.LayoutParams(qrSizePx, qrSizePx).apply {
                gravity = Gravity.CENTER_HORIZONTAL
            }
            background = UiKit.roundedBg(
                activity,
                Color.WHITE,
                16f,
                strokeWidthPx = maxOf(1, UiKit.dp(activity, 1)),
                strokeColor = Color.parseColor("#180F172A")
            )
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 10), UiKit.dp(activity, 10), UiKit.dp(activity, 10))
            isClickable = true
            isFocusable = true
        }
        val qrImageView = ImageView(activity).apply {
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            scaleType = ImageView.ScaleType.FIT_CENTER
        }
        val zoomBadge = FrameLayout(activity).apply {
            val s = UiKit.dp(activity, 28)
            layoutParams = FrameLayout.LayoutParams(s, s, Gravity.BOTTOM or Gravity.END).apply {
                marginEnd = UiKit.dp(activity, 2)
                bottomMargin = UiKit.dp(activity, 2)
            }
            background = UiKit.roundedBg(activity, Color.parseColor("#B80F172A"), 8f)
            addView(ImageView(activity).apply {
                val inner = UiKit.dp(activity, 15)
                layoutParams = FrameLayout.LayoutParams(inner, inner, Gravity.CENTER)
                setImageResource(R.drawable.ic_zoom_in)
                imageTintList = ColorStateList.valueOf(Color.WHITE)
            })
        }
        qrFrame.addView(qrImageView)
        qrFrame.addView(zoomBadge)
        qrCard.addView(qrFrame)

        val tapHintView = TextView(activity).apply {
            text = "轻点二维码可全屏放大"
            textSize = 12f
            setTextColor(UiKit.color(activity, R.color.brand_accent))
            gravity = Gravity.CENTER
            setPadding(0, UiKit.dp(activity, 10), 0, UiKit.dp(activity, 6))
        }
        qrCard.addView(tapHintView)

        val addrSummaryView = TextView(activity).apply {
            textSize = 12f
            typeface = Typeface.MONOSPACE
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(activity, 8), 0, UiKit.dp(activity, 8), UiKit.dp(activity, 14))
        }
        qrCard.addView(addrSummaryView)

        val emptyNoticeBox = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(UiKit.dp(activity, 12), UiKit.dp(activity, 12), UiKit.dp(activity, 12), UiKit.dp(activity, 12))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.status_warn_soft), 14f)
            visibility = View.GONE
        }
        val emptyNoticeText = TextView(activity).apply {
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.status_warn))
            gravity = Gravity.CENTER
        }
        emptyNoticeBox.addView(emptyNoticeText)
        qrCard.addView(emptyNoticeBox)

        val actionContainer = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        qrCard.addView(actionContainer)
        root.addView(qrCard)

        // 独立模式与口令管理卡片
        val metaCard = UiKit.makeCard(activity, cornerDp = 18f, fillRes = R.color.bg_surface).apply {
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 16), UiKit.dp(activity, 14))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        val passLabelRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 10)
            }
        }
        val passTitleCol = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        passTitleCol.addView(TextView(activity).apply {
            text = "端到端加密口令"
            textSize = 13.5f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_primary))
        })
        val passValueView = TextView(activity).apply {
            textSize = 12.5f
            typeface = Typeface.MONOSPACE
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 2), 0, 0)
        }
        passTitleCol.addView(passValueView)
        passLabelRow.addView(passTitleCol)
        metaCard.addView(passLabelRow)

        val metaBtnRow = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
        metaCard.addView(metaBtnRow)
        root.addView(metaCard)

        var currentSnap = initialSnapshot
        var selectedBundleIdx = 0
        var currentBitmap: Bitmap? = null

        fun recycleQrBitmap() {
            qrImageView.setImageDrawable(null)
            currentBitmap?.takeIf { !it.isRecycled }?.recycle()
            currentBitmap = null
        }

        fun render() {
            val bundles = AnShotCrypto.resolveSharePairingBundles(
                passphrase = currentSnap.passphrase,
                serverUrl = currentSnap.serverUrl,
                accessKey = currentSnap.accessKey,
                fallbackServerUrl = currentSnap.fallbackServerUrl,
                fallbackAccessKey = currentSnap.fallbackAccessKey,
                localHostEnabled = currentSnap.localHostEnabled,
                localHostLanUrl = currentSnap.localHostLanUrl
            )
            if (selectedBundleIdx >= bundles.size) selectedBundleIdx = 0
            val active = bundles.getOrNull(selectedBundleIdx)

            // 方案切换器
            switcherBar.removeAllViews()
            if (bundles.size > 1) {
                switcherBar.visibility = View.VISIBLE
                bundles.forEachIndexed { idx, b ->
                    val isSelected = idx == selectedBundleIdx
                    val tab = TextView(activity).apply {
                        text = b.title
                        textSize = 12.5f
                        maxLines = 1
                        ellipsize = TextUtils.TruncateAt.END
                        gravity = Gravity.CENTER
                        typeface = if (isSelected) Typeface.create("sans-serif-medium", Typeface.BOLD) else Typeface.DEFAULT
                        setTextColor(UiKit.color(activity, if (isSelected) R.color.text_primary else R.color.text_secondary))
                        setPadding(UiKit.dp(activity, 8), UiKit.dp(activity, 8), UiKit.dp(activity, 8), UiKit.dp(activity, 8))
                        background = if (isSelected) {
                            UiKit.roundedBg(activity, UiKit.color(activity, R.color.bg_surface), 10f)
                        } else {
                            null
                        }
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                        setOnClickListener {
                            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                            if (selectedBundleIdx != idx) {
                                selectedBundleIdx = idx
                                render()
                            }
                        }
                    }
                    switcherBar.addView(tab)
                }
            } else {
                switcherBar.visibility = View.GONE
            }

            recycleQrBitmap()
            actionContainer.removeAllViews()
            emptyNoticeBox.visibility = View.GONE

            if (active != null) {
                modeTitleView.text = active.title
                modeSubView.text = active.subtitle
                qrFrame.visibility = View.VISIBLE
                tapHintView.visibility = View.VISIBLE
                addrSummaryView.visibility = View.VISIBLE

                val bmp = QRCodeGenerator.generateBitmap(active.smartUrl, maxOf(520, qrSizePx * 2))
                currentBitmap = bmp
                qrImageView.setImageBitmap(bmp)

                addrSummaryView.text = if (active.fallbackUrl.isNotEmpty()) {
                    "主通道：${active.primaryUrl}\n兜底：${active.fallbackUrl}"
                } else {
                    active.primaryUrl
                }

                val openFullscreen = {
                    showFullscreenQRPreview(
                        activity = activity,
                        title = active.title,
                        subtitle = active.subtitle,
                        qrContent = active.smartUrl,
                        primaryUrl = active.primaryUrl,
                        fallbackUrl = active.fallbackUrl,
                        onCopySmartLink = { onCopyText(active.smartUrl, "已复制网页引导链接") },
                        onCopyAppCode = { onCopyText(active.appPairingUrl, "已复制配对码") }
                    )
                }
                qrFrame.setOnClickListener {
                    it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    openFullscreen()
                }
                tapHintView.setOnClickListener {
                    it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    openFullscreen()
                }

                if (active.requiresMacLan) {
                    emptyNoticeBox.visibility = View.VISIBLE
                    emptyNoticeText.text = "当前地址指向局域网 Mac；若不使用 Mac，可点下方开启「本机局域网主机（免服务器）」或配置自部署服务器。"
                }

                val row1 = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
                row1.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = "全屏放大",
                        primary = true,
                        iconRes = R.drawable.ic_zoom_in,
                        heightDp = 44,
                        cornerDp = 12f
                    ) { openFullscreen() }.apply {
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                    }
                )
                row1.addView(UiKit.spaceX(activity, 8))
                row1.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = "复制引导链接",
                        primary = false,
                        iconRes = R.drawable.ic_copy,
                        heightDp = 44,
                        cornerDp = 12f
                    ) { onCopyText(active.smartUrl, "已复制配对引导链接（Android/iPhone 通用）") }.apply {
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                    }
                )
                actionContainer.addView(row1)
                actionContainer.addView(UiKit.spaceY(activity, 8))

                val row2 = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
                row2.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = "复制配对码",
                        primary = false,
                        heightDp = 40,
                        cornerDp = 11f
                    ) { onCopyText(active.appPairingUrl, "已复制配对码（客户端/Mac 可直接导入）") }.apply {
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                    }
                )
                if (active.shortcutConfigJson.isNotEmpty()) {
                    row2.addView(UiKit.spaceX(activity, 8))
                    row2.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = "复制 iOS 配置",
                            primary = false,
                            heightDp = 40,
                            cornerDp = 11f
                        ) { onCopyText(active.shortcutConfigJson, "已复制 iOS 快捷指令配对配置") }.apply {
                            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                        }
                    )
                }
                actionContainer.addView(row2)
            } else {
                modeTitleView.text = if (currentSnap.localHostEnabled) "正在等待 Wi-Fi 或个人热点" else "尚未生成可用配对二维码"
                modeSubView.text = if (currentSnap.localHostEnabled) {
                    "连接同一 Wi-Fi 或打开手机个人热点后，点击下方刷新即可自动生成本机扫码二维码"
                } else {
                    "无需 Mac 也可开启本机局域网主机，或配置自部署服务器作为独立剪贴板同步工具"
                }
                qrFrame.visibility = View.GONE
                tapHintView.visibility = View.GONE
                addrSummaryView.visibility = View.GONE

                if (currentSnap.localHostEnabled) {
                    actionContainer.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = "刷新局域网地址",
                            primary = true,
                            iconRes = R.drawable.ic_refresh,
                            heightDp = 44,
                            cornerDp = 12f
                        ) {
                            currentSnap = onRefreshSnapshot()
                            render()
                            if (currentSnap.localHostLanUrl.isEmpty()) {
                                onFeedback("暂未检测到 Wi-Fi 或个人热点局域网 IP")
                            } else {
                                onFeedback("已刷新本机局域网地址")
                            }
                        }.apply {
                            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                        }
                    )
                } else {
                    actionContainer.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = "开启本机局域网主机（免服务器）",
                            primary = true,
                            iconRes = R.drawable.ic_wifi_host,
                            heightDp = 44,
                            cornerDp = 12f
                        ) {
                            currentSnap = onToggleLocalHost(true)
                            selectedBundleIdx = 0
                            render()
                        }.apply {
                            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                        }
                    )
                }
            }

            // 底部独立主机切换 & 口令工具
            passValueView.text = currentSnap.passphrase.ifEmpty { "开启主机或配置服务器后自动生成" }
            metaBtnRow.removeAllViews()
            if (currentSnap.localHostEnabled) {
                metaBtnRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = "刷新 IP",
                        primary = false,
                        iconRes = R.drawable.ic_refresh,
                        heightDp = 38,
                        cornerDp = 11f
                    ) {
                        currentSnap = onRefreshSnapshot()
                        render()
                        onFeedback(if (currentSnap.localHostLanUrl.isNotEmpty()) "已刷新本机地址" else "未检测到 Wi-Fi 或热点地址")
                    }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                )
            } else {
                metaBtnRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = "开启本机主机",
                        primary = false,
                        iconRes = R.drawable.ic_wifi_host,
                        heightDp = 38,
                        cornerDp = 11f
                    ) {
                        currentSnap = onToggleLocalHost(true)
                        selectedBundleIdx = 0
                        render()
                    }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.2f) }
                )
            }
            metaBtnRow.addView(UiKit.spaceX(activity, 8))
            if (currentSnap.passphrase.isNotEmpty()) {
                metaBtnRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = "更换口令",
                        primary = false,
                        heightDp = 38,
                        cornerDp = 11f
                    ) {
                        MaterialAlertDialogBuilder(activity)
                            .setTitle("更换加密口令？")
                            .setMessage("更换后将生成新的高强度加密口令，其他已配对设备需重新扫码加入。")
                            .setPositiveButton("更换") { _, _ ->
                                currentSnap = onRegeneratePassphrase()
                                render()
                                onFeedback("已生成新加密口令，二维码已刷新")
                            }
                            .setNegativeButton("取消", null)
                            .show()
                    }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                )
            } else {
                metaBtnRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = "配置服务器",
                        primary = false,
                        heightDp = 38,
                        cornerDp = 11f
                    ) {
                        dialog.dismiss()
                        onOpenManualConfig()
                    }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
                )
            }
        }

        dialog.setOnDismissListener { recycleQrBitmap() }
        render()

        applySheetBottomInsets(root, activity, minBottomDp = 32)
        val scroll = ScrollView(activity).apply {
            isVerticalScrollBarEnabled = false
            addView(root)
        }
        dialog.setContentView(scroll)
        UiKit.styleBottomSheetWindow(dialog, activity)
        dialog.show()
    }

    /**
     * 全屏沉浸式二维码高清放大查看器：
     * - 自动适度提亮当前窗口屏幕亮度（关闭即自动恢复），户外/暗光环境一秒对焦；
     * - 纯白大静区高清无锯齿位图，关闭弹窗立即回收 Bitmap 零内存残留。
     */
    fun showFullscreenQRPreview(
        activity: AppCompatActivity,
        title: String,
        subtitle: String,
        qrContent: String,
        primaryUrl: String,
        fallbackUrl: String = "",
        onCopySmartLink: () -> Unit,
        onCopyAppCode: () -> Unit
    ) {
        val dialog = Dialog(activity, android.R.style.Theme_Black_NoTitleBar_Fullscreen)
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)

        val container = FrameLayout(activity).apply {
            setBackgroundColor(Color.parseColor("#F0080C14"))
            setOnClickListener { dialog.dismiss() }
        }

        val dm = activity.resources.displayMetrics
        val shortSide = minOf(dm.widthPixels, dm.heightPixels)
        val cardSizePx = minOf((shortSide * 0.86f).toInt(), UiKit.dp(activity, 368))
        val qrBitmap = QRCodeGenerator.generateBitmap(qrContent, maxOf(760, cardSizePx))

        val centerCol = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER
            )
            setPadding(UiKit.dp(activity, 20), 0, UiKit.dp(activity, 20), 0)
            isClickable = true
        }

        val qrWhiteBox = FrameLayout(activity).apply {
            layoutParams = LinearLayout.LayoutParams(cardSizePx, cardSizePx)
            background = UiKit.roundedBg(activity, Color.WHITE, 24f)
            setPadding(UiKit.dp(activity, 18), UiKit.dp(activity, 18), UiKit.dp(activity, 18), UiKit.dp(activity, 18))
            elevation = UiKit.dpF(activity, 12f)
        }
        val qrView = ImageView(activity).apply {
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            scaleType = ImageView.ScaleType.FIT_CENTER
            setImageBitmap(qrBitmap)
        }
        qrWhiteBox.addView(qrView)
        centerCol.addView(qrWhiteBox)

        centerCol.addView(TextView(activity).apply {
            text = if (fallbackUrl.isNotEmpty()) "$primaryUrl\n兜底：$fallbackUrl" else primaryUrl
            textSize = 12.5f
            typeface = Typeface.MONOSPACE
            setTextColor(Color.parseColor("#D8FFFFFF"))
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 16), UiKit.dp(activity, 10), UiKit.dp(activity, 4))
        })
        centerCol.addView(TextView(activity).apply {
            text = subtitle
            textSize = 12.5f
            setTextColor(Color.parseColor("#99FFFFFF"))
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(activity, 14), 0, UiKit.dp(activity, 14), 0)
        })
        container.addView(centerCol)

        val topBar = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP)
        }
        topBar.addView(TextView(activity).apply {
            text = title
            textSize = 16f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(Color.WHITE)
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        topBar.addView(
            UiKit.makeCircleIconButton(
                activity,
                iconRes = R.drawable.ic_close,
                contentDesc = "关闭",
                sizeDp = 38,
                iconSizeDp = 18,
                fillColor = Color.parseColor("#2EFFFFFF"),
                tintColor = Color.WHITE
            ) { dialog.dismiss() }
        )
        container.addView(topBar)

        val bottomBar = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM)
        }
        bottomBar.addView(
            UiKit.makeActionButton(
                activity,
                label = "复制配对码",
                primary = true,
                iconRes = R.drawable.ic_copy,
                heightDp = 46,
                cornerDp = 23f
            ) {
                onCopyAppCode()
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
        )
        bottomBar.addView(UiKit.spaceX(activity, 12))
        bottomBar.addView(
            UiKit.makeActionButton(
                activity,
                label = "复制网页链接",
                primary = false,
                iconRes = R.drawable.ic_open_link,
                heightDp = 46,
                cornerDp = 23f
            ) {
                onCopySmartLink()
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
        )
        container.addView(bottomBar)

        ViewCompat.setOnApplyWindowInsetsListener(container) { _, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            topBar.setPadding(
                UiKit.dp(activity, 18) + sys.left,
                UiKit.dp(activity, 12) + sys.top,
                UiKit.dp(activity, 18) + sys.right,
                UiKit.dp(activity, 12)
            )
            bottomBar.setPadding(
                UiKit.dp(activity, 20) + sys.left,
                UiKit.dp(activity, 12),
                UiKit.dp(activity, 20) + sys.right,
                maxOf(sys.bottom + UiKit.dp(activity, 18), UiKit.dp(activity, 34))
            )
            insets
        }

        dialog.setOnDismissListener {
            qrView.setImageDrawable(null)
            qrBitmap?.takeIf { !it.isRecycled }?.recycle()
        }

        dialog.setContentView(container)
        dialog.window?.let { win ->
            WindowCompat.setDecorFitsSystemWindows(win, false)
            @Suppress("DEPRECATION")
            win.statusBarColor = Color.TRANSPARENT
            @Suppress("DEPRECATION")
            win.navigationBarColor = Color.TRANSPARENT
            // 仅在全屏亮码弹窗期间适度提亮屏幕，方便另一台手机极速扫码
            val lp = win.attributes
            lp.screenBrightness = 0.88f
            win.attributes = lp
            WindowInsetsControllerCompat(win, container).apply {
                isAppearanceLightStatusBars = false
                isAppearanceLightNavigationBars = false
            }
        }
        dialog.show()
    }

    fun showImagePreview(
        activity: AppCompatActivity,
        item: SyncedItem,
        onCopyImage: () -> Unit,
        onShareImage: () -> Unit
    ) {
        val path = item.localImagePath ?: return
        val file = File(path)
        if (!file.exists()) return

        val dialog = Dialog(activity, android.R.style.Theme_Black_NoTitleBar_Fullscreen)
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)
        val container = FrameLayout(activity).apply {
            setBackgroundColor(Color.parseColor("#05070B"))
            setOnClickListener { dialog.dismiss() }
        }

        val imageView = ImageView(activity).apply {
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            scaleType = ImageView.ScaleType.FIT_CENTER
        }
        var transientBitmap: android.graphics.Bitmap? = null
        val dm = activity.resources.displayMetrics
        ThumbnailLoader.loadTransient(path, imageView, dm.widthPixels, dm.heightPixels) { bmp ->
            transientBitmap = bmp
        }
        dialog.setOnDismissListener {
            imageView.tag = null
            imageView.setImageDrawable(null)
            transientBitmap?.takeIf { !it.isRecycled }?.recycle()
            transientBitmap = null
        }
        container.addView(imageView)

        val topBar = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP)
        }
        topBar.addView(TextView(activity).apply {
            text = item.sourceAppName.ifEmpty { "图片预览" }
            textSize = 15f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(Color.WHITE)
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        topBar.addView(
            UiKit.makeCircleIconButton(
                activity,
                iconRes = R.drawable.ic_close,
                contentDesc = "关闭",
                sizeDp = 38,
                iconSizeDp = 18,
                fillColor = Color.parseColor("#2EFFFFFF"),
                tintColor = Color.WHITE
            ) { dialog.dismiss() }
        )
        container.addView(topBar)

        val bottomBar = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM)
        }
        bottomBar.addView(
            UiKit.makeActionButton(
                activity,
                label = "复制图片",
                primary = true,
                iconRes = R.drawable.ic_copy,
                heightDp = 46,
                cornerDp = 23f
            ) {
                onCopyImage()
                dialog.dismiss()
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
        )
        bottomBar.addView(UiKit.spaceX(activity, 12))
        bottomBar.addView(
            UiKit.makeActionButton(
                activity,
                label = "保存 / 分享",
                primary = false,
                iconRes = R.drawable.ic_share,
                heightDp = 46,
                cornerDp = 23f
            ) {
                onShareImage()
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
        )
        container.addView(bottomBar)

        ViewCompat.setOnApplyWindowInsetsListener(container) { _, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            topBar.setPadding(
                UiKit.dp(activity, 18) + sys.left,
                UiKit.dp(activity, 12) + sys.top,
                UiKit.dp(activity, 18) + sys.right,
                UiKit.dp(activity, 12)
            )
            bottomBar.setPadding(
                UiKit.dp(activity, 20) + sys.left,
                UiKit.dp(activity, 12),
                UiKit.dp(activity, 20) + sys.right,
                maxOf(sys.bottom + UiKit.dp(activity, 18), UiKit.dp(activity, 34))
            )
            insets
        }

        dialog.setContentView(container)
        dialog.window?.let { win ->
            WindowCompat.setDecorFitsSystemWindows(win, false)
            @Suppress("DEPRECATION")
            win.statusBarColor = Color.TRANSPARENT
            @Suppress("DEPRECATION")
            win.navigationBarColor = Color.TRANSPARENT
            WindowInsetsControllerCompat(win, container).apply {
                isAppearanceLightStatusBars = false
                isAppearanceLightNavigationBars = false
            }
        }
        dialog.show()
    }

    fun showTextDetailSheet(
        activity: AppCompatActivity,
        item: SyncedItem,
        onCopyAll: () -> Unit,
        onShareText: () -> Unit
    ) {
        val fullText = item.textContent.ifEmpty { item.title }
        val dialog = BottomSheetDialog(activity)
        val root = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(UiKit.dp(activity, 18), UiKit.dp(activity, 10), UiKit.dp(activity, 18), UiKit.dp(activity, 30))
        }
        root.addView(View(activity).apply {
            layoutParams = LinearLayout.LayoutParams(UiKit.dp(activity, 36), UiKit.dp(activity, 4)).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                bottomMargin = UiKit.dp(activity, 14)
            }
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.drag_handle), 2f)
        })

        val header = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
        }
        header.addView(TextView(activity).apply {
            text = "${item.sourceAppName.ifEmpty { "已同步" }} · ${UiKit.formatRelativeTime(item.lastUsedAtMs.takeIf { it > 0 } ?: item.createdAtMs)}"
            textSize = 14f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        header.addView(
            UiKit.makeCircleIconButton(
                activity,
                R.drawable.ic_close,
                "关闭",
                sizeDp = 34,
                iconSizeDp = 16,
                fillColor = UiKit.color(activity, R.color.bg_surface_variant)
            ) { dialog.dismiss() }
        )
        root.addView(header)

        val bodyBox = ScrollView(activity).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 16)
            }
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.bg_surface), 16f, maxOf(1, UiKit.dp(activity, 1)), UiKit.color(activity, R.color.stroke_subtle))
            isVerticalScrollBarEnabled = true
        }
        bodyBox.addView(TextView(activity).apply {
            text = fullText
            textSize = 15f
            setLineSpacing(UiKit.dpF(activity, 4f), 1f)
            setTextColor(UiKit.color(activity, R.color.text_primary))
            setTextIsSelectable(true)
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 16), UiKit.dp(activity, 14))
        })
        root.addView(bodyBox)

        val btns = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
        btns.addView(
            UiKit.makeActionButton(activity, label = "复制全文", primary = true, iconRes = R.drawable.ic_copy, heightDp = 44, cornerDp = 13f) {
                onCopyAll()
                dialog.dismiss()
            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
        )
        btns.addView(UiKit.spaceX(activity, 10))
        btns.addView(
            UiKit.makeActionButton(activity, label = "分享", primary = false, iconRes = R.drawable.ic_share, heightDp = 44, cornerDp = 13f) {
                dialog.dismiss()
                onShareText()
            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
        )
        root.addView(btns)

        applySheetBottomInsets(root, activity, minBottomDp = 30)
        dialog.setContentView(root)
        UiKit.styleBottomSheetWindow(dialog, activity)
        dialog.show()
    }

    private fun makeSwitchRow(
        activity: AppCompatActivity,
        title: String,
        subtitle: String,
        checked: Boolean,
        onToggle: (Boolean) -> Unit
    ): LinearLayout {
        val row = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 16), UiKit.dp(activity, 14))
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
        val sw = AnShotSwitch(activity).apply {
            setChecked(checked, animated = false, notify = false)
            setOnCheckedChanged { isChecked -> onToggle(isChecked) }
        }
        row.addView(textCol)
        row.addView(sw)
        return row
    }

    private fun makeSimpleLinkRow(
        activity: AppCompatActivity,
        title: String,
        danger: Boolean,
        onClick: () -> Unit
    ): LinearLayout = LinearLayout(activity).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        isClickable = true
        isFocusable = true
        setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 15), UiKit.dp(activity, 14), UiKit.dp(activity, 15))
        background = UiKit.rippleRounded(activity, Color.TRANSPARENT, 18f)
        addView(TextView(activity).apply {
            text = title
            textSize = 15f
            setTextColor(UiKit.color(activity, if (danger) R.color.status_danger else R.color.text_primary))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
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

    private fun makeOutlinedField(
        activity: AppCompatActivity,
        hint: String,
        value: String,
        inputType: Int,
        passwordToggle: Boolean = false
    ): Pair<TextInputLayout, TextInputEditText> {
        val layout = TextInputLayout(
            activity,
            null,
            com.google.android.material.R.attr.textInputOutlinedStyle
        ).apply {
            boxBackgroundMode = TextInputLayout.BOX_BACKGROUND_OUTLINE
            val r = UiKit.dpF(activity, 14f)
            setBoxCornerRadii(r, r, r, r)
            this.hint = hint
            if (passwordToggle) {
                endIconMode = TextInputLayout.END_ICON_PASSWORD_TOGGLE
            }
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        val edit = TextInputEditText(layout.context).apply {
            setText(value)
            this.inputType = inputType
            setTextColor(UiKit.color(activity, R.color.text_primary))
            textSize = 15f
            maxLines = 2
        }
        layout.addView(edit)
        return layout to edit
    }
}
