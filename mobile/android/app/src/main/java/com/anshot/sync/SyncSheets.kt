package com.anshot.sync

import android.app.Dialog
import android.content.Intent
import android.content.res.ColorStateList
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
        onRescanQR: () -> Unit,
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
            text = if (snapshot.isConfigured) st.label else "尚未配对 Mac"
            textSize = 15f
            fontFeatureSettings = "tnum"
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_primary))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        connCard.addView(statusRow)
        if (snapshot.isConfigured) {
            val cleanHost = snapshot.serverUrl.removePrefix("https://").removePrefix("http://")
            val fallbackHost = snapshot.fallbackServerUrl.removePrefix("https://").removePrefix("http://")
            val summaryText = if (fallbackHost.isNotEmpty()) {
                "优先：$cleanHost\n兜底：$fallbackHost"
            } else {
                cleanHost
            }
            connCard.addView(TextView(activity).apply {
                text = summaryText
                textSize = 12.5f
                typeface = Typeface.MONOSPACE
                setTextColor(UiKit.color(activity, R.color.text_tertiary))
                maxLines = if (fallbackHost.isNotEmpty()) 2 else 1
                ellipsize = TextUtils.TruncateAt.MIDDLE
                setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 4), 0, UiKit.dp(activity, 14))
            })
        } else {
            connCard.addView(UiKit.spaceY(activity, 12))
        }

        val connBtns = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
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
        if (snapshot.isConfigured) {
            connBtns.addView(UiKit.spaceX(activity, 10))
            connBtns.addView(
                UiKit.makeActionButton(
                    activity,
                    label = "立即重连",
                    primary = false,
                    iconRes = R.drawable.ic_refresh,
                    heightDp = 42,
                    cornerDp = 12f
                ) {
                    SyncBridgeClient.syncNow(activity, restart = true)
                    onStateChanged()
                    onFeedback("正在同步并检测连接…")
                    dialog.dismiss()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                }
            )
        }
        connCard.addView(connBtns)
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
                subtitle = "与 Mac 保持低功耗实时连接",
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
        prefCard.addView(
            makeSwitchRow(
                activity,
                title = "自动写入手机剪贴板",
                subtitle = "Mac 复制或截图后，手机可直接粘贴",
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
                title = "通知栏保活",
                subtitle = "仅在系统频繁清理后台时按需开启",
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
            text = if (axOn) "其他应用点复制将自动同步到 Mac" else "开启无障碍，其他应用复制即自动同步"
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
                makeSimpleLinkRow(activity, "解除与 Mac 的配对", danger = true) {
                    MaterialAlertDialogBuilder(activity)
                        .setTitle("解除配对？")
                        .setMessage("解除后将停止同步并清空本机缓存记录，可随时重新扫码连接。")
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
            text = "手动连接"
            textSize = 20f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(UiKit.color(activity, R.color.text_primary))
            setPadding(0, 0, 0, UiKit.dp(activity, 4))
        })
        root.addView(TextView(activity).apply {
            text = "也可直接粘贴 Mac 设置页复制的配对码"
            textSize = 13f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, 0, 0, UiKit.dp(activity, 14))
        })

        val (urlLayout, urlEdit) = makeOutlinedField(
            activity,
            hint = "主同步地址（优先局域网）或配对码",
            value = snapshot.serverUrl,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        )
        val (passLayout, passEdit) = makeOutlinedField(
            activity,
            hint = "加密同步口令",
            value = snapshot.passphrase,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
            passwordToggle = true
        )
        val (keyLayout, keyEdit) = makeOutlinedField(
            activity,
            hint = "主地址访问密钥（可选，局域网留空）",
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

        root.addView(urlLayout)
        root.addView(UiKit.spaceY(activity, 10))
        root.addView(passLayout)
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
