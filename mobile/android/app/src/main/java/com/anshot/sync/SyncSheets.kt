package com.anshot.sync

import android.app.Dialog
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.GradientDrawable
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.text.TextUtils
import android.transition.TransitionManager
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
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
import androidx.core.widget.NestedScrollView
import com.google.android.material.bottomsheet.BottomSheetDialog
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import com.google.android.material.textfield.TextInputEditText
import com.google.android.material.textfield.TextInputLayout
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 圆角底部抽屉（手动连接、配对二维码、全文详情）与全屏大图/二维码查看器。
 *
 * 同步设置抽屉已独立到 `SettingsSheet.kt`。
 *
 * 严格遵循 Edge-to-Edge 状态栏外观统一（浅色模式下不翻白失明）与大 R 角全面屏底部安全兜底间距。
 */
internal object SyncSheets {

    private fun localizedBundleTitle(activity: AppCompatActivity, bundle: AnShotCrypto.SharePairingBundle): String =
        when (bundle.kind) {
            AnShotCrypto.ShareBundleKind.SERVER_CENTRIC_WITH_LAN -> activity.getString(R.string.qr_bundle_server_with_lan_title)
            AnShotCrypto.ShareBundleKind.SERVER_CENTRIC -> activity.getString(R.string.qr_bundle_server_title)
            AnShotCrypto.ShareBundleKind.LAN_ONLY_UNDER_SERVER -> activity.getString(R.string.qr_bundle_lan_under_server_title)
            AnShotCrypto.ShareBundleKind.TAILSCALE -> activity.getString(R.string.qr_bundle_tailscale_title)
            AnShotCrypto.ShareBundleKind.LAN_DECENTRALIZED_WITH_TAILSCALE -> activity.getString(R.string.qr_bundle_lan_mesh_ts_title)
            AnShotCrypto.ShareBundleKind.LAN_DECENTRALIZED -> activity.getString(R.string.qr_bundle_lan_mesh_title)
            AnShotCrypto.ShareBundleKind.CONNECTED_PEER_WITH_FALLBACK -> activity.getString(R.string.qr_bundle_peer_fallback_title)
            AnShotCrypto.ShareBundleKind.CONNECTED_PEER_LAN -> activity.getString(R.string.qr_bundle_peer_lan_title)
            AnShotCrypto.ShareBundleKind.GENERIC_CHANNEL -> activity.getString(R.string.qr_bundle_generic_title)
        }

    private fun localizedBundleSubtitle(activity: AppCompatActivity, bundle: AnShotCrypto.SharePairingBundle): String =
        when (bundle.kind) {
            AnShotCrypto.ShareBundleKind.SERVER_CENTRIC_WITH_LAN,
            AnShotCrypto.ShareBundleKind.SERVER_CENTRIC -> activity.getString(R.string.qr_bundle_server_sub)
            AnShotCrypto.ShareBundleKind.LAN_ONLY_UNDER_SERVER -> activity.getString(R.string.qr_bundle_lan_under_server_sub)
            AnShotCrypto.ShareBundleKind.TAILSCALE -> activity.getString(R.string.qr_bundle_tailscale_sub)
            AnShotCrypto.ShareBundleKind.LAN_DECENTRALIZED_WITH_TAILSCALE,
            AnShotCrypto.ShareBundleKind.LAN_DECENTRALIZED -> activity.getString(R.string.qr_bundle_lan_mesh_sub)
            AnShotCrypto.ShareBundleKind.CONNECTED_PEER_WITH_FALLBACK -> activity.getString(R.string.qr_bundle_peer_fallback_sub)
            AnShotCrypto.ShareBundleKind.CONNECTED_PEER_LAN -> activity.getString(R.string.qr_bundle_peer_lan_sub)
            AnShotCrypto.ShareBundleKind.GENERIC_CHANNEL -> activity.getString(R.string.qr_bundle_generic_sub)
        }

    private fun applySheetBottomInsets(contentView: View, activity: AppCompatActivity, minBottomDp: Int = 30) {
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

    fun showManualConfigSheet(
        activity: AppCompatActivity,
        snapshot: SyncController.Snapshot,
        focusAccessKey: Boolean = false,
        onSaved: () -> Unit,
        onCopyText: (String, String) -> Unit,
        onFeedback: (String) -> Unit
    ) {
        val dialog = BottomSheetDialog(activity)
        val sheetFeedback: (String) -> Unit = { msg ->
            if (!UiKit.showDialogFeedback(dialog, activity, msg)) onFeedback(msg)
        }
        val sheetCopyText: (String, String) -> Unit = { text, msg ->
            onCopyText(text, msg)
            UiKit.showDialogFeedback(dialog, activity, msg)
        }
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
            text = activity.getString(R.string.manual_title)
            textSize = 20f
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(activity, R.color.text_primary))
            setPadding(0, 0, 0, UiKit.dp(activity, 4))
        })
        root.addView(TextView(activity).apply {
            text = activity.getString(R.string.manual_desc)
            textSize = 13f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, 0, 0, UiKit.dp(activity, 14))
        })

        val (urlLayout, urlEdit) = makeOutlinedField(
            activity,
            hint = activity.getString(R.string.manual_url_hint),
            value = snapshot.serverUrl,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        )
        val (passLayout, passEdit) = makeOutlinedField(
            activity,
            hint = activity.getString(R.string.manual_pass_hint),
            value = snapshot.passphrase,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
            passwordToggle = true
        )
        val (keyLayout, keyEdit) = makeOutlinedField(
            activity,
            hint = activity.getString(R.string.manual_key_hint),
            value = snapshot.accessKey,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
            passwordToggle = true
        )
        val (fallbackUrlLayout, fallbackUrlEdit) = makeOutlinedField(
            activity,
            hint = activity.getString(R.string.manual_fallback_url_hint),
            value = snapshot.fallbackServerUrl,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        )
        val (fallbackKeyLayout, fallbackKeyEdit) = makeOutlinedField(
            activity,
            hint = activity.getString(R.string.manual_fallback_key_hint),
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
                label = activity.getString(R.string.manual_gen_pass),
                primary = false,
                iconRes = R.drawable.ic_refresh,
                heightDp = 38,
                cornerDp = 11f
            ) {
                val generated = AnShotCrypto.generateStrongPassphrase()
                passEdit.setText(generated)
                sheetFeedback(activity.getString(R.string.manual_gen_pass_done))
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1.3f).apply {
                    marginEnd = UiKit.dp(activity, 8)
                }
            }
        )
        passHelperRow.addView(
            UiKit.makeActionButton(
                activity,
                label = activity.getString(R.string.manual_copy_pass),
                primary = false,
                iconRes = R.drawable.ic_copy,
                heightDp = 38,
                cornerDp = 11f
            ) {
                val p = passEdit.text?.toString()?.trim().orEmpty()
                if (p.isEmpty()) {
                    sheetFeedback(activity.getString(R.string.manual_pass_empty))
                } else {
                    sheetCopyText(p, activity.getString(R.string.manual_pass_copied))
                }
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
            }
        )

        // 首屏聚焦「服务器地址或配对码」，其余 4 项收进可展开区；编辑已有配置或从 403「修改密钥」进入时默认展开
        var fieldsExpanded = focusAccessKey || snapshot.serverUrl.isNotBlank() || snapshot.passphrase.isNotBlank()
        val moreChevron = ImageView(activity).apply {
            val s = UiKit.dp(activity, 16)
            layoutParams = LinearLayout.LayoutParams(s, s)
            setImageResource(R.drawable.ic_chevron_right)
            imageTintList = ColorStateList.valueOf(UiKit.color(activity, R.color.text_tertiary))
            rotation = if (fieldsExpanded) 90f else 0f
        }
        val extraFieldsContainer = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            visibility = if (fieldsExpanded) View.VISIBLE else View.GONE
            addView(UiKit.spaceY(activity, 10))
            addView(passLayout)
            addView(UiKit.spaceY(activity, 8))
            addView(passHelperRow)
            addView(UiKit.spaceY(activity, 10))
            addView(keyLayout)
            addView(UiKit.spaceY(activity, 10))
            addView(fallbackUrlLayout)
            addView(UiKit.spaceY(activity, 10))
            addView(fallbackKeyLayout)
        }
        val moreToggleRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            isClickable = true
            isFocusable = true
            setPadding(UiKit.dp(activity, 4), UiKit.dp(activity, 10), UiKit.dp(activity, 4), UiKit.dp(activity, 6))
            background = UiKit.rippleRounded(activity, Color.TRANSPARENT, 12f)
            addView(LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                addView(TextView(activity).apply {
                    text = activity.getString(R.string.manual_more_options)
                    textSize = 13.5f
                    typeface = Typography.mediumBold
                    setTextColor(UiKit.color(activity, R.color.brand_accent))
                })
                addView(TextView(activity).apply {
                    text = activity.getString(R.string.manual_more_sub)
                    textSize = 12f
                    setTextColor(UiKit.color(activity, R.color.text_tertiary))
                    setPadding(0, UiKit.dp(activity, 2), 0, 0)
                })
            })
            addView(moreChevron)
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                fieldsExpanded = !fieldsExpanded
                TransitionManager.beginDelayedTransition(root)
                extraFieldsContainer.visibility = if (fieldsExpanded) View.VISIBLE else View.GONE
                moreChevron.animate().rotation(if (fieldsExpanded) 90f else 0f).setDuration(160L).start()
            }
        }

        fun commitManualConfig(cfg: AnShotCrypto.PairingConfig, fromPairingCode: Boolean) {
            val sameRoom = snapshot.isConfigured &&
                !snapshot.localHostEnabled &&
                AnShotCrypto.normalizeServerUrl(snapshot.serverUrl) == AnShotCrypto.normalizeServerUrl(cfg.serverUrl) &&
                snapshot.passphrase == cfg.passphrase.trim()
            val willClearHistory = snapshot.isConfigured && !sameRoom

            fun applyNow() {
                SyncController.applyPairing(activity, cfg)
                onSaved()
                val msg = when {
                    sameRoom -> activity.getString(R.string.manual_updated_keep_history)
                    fromPairingCode -> activity.getString(R.string.manual_paired)
                    else -> activity.getString(R.string.manual_saved)
                }
                onFeedback(msg)
                dialog.dismiss()
            }

            if (willClearHistory) {
                val hostLabel = cfg.serverUrl.removePrefix("https://").removePrefix("http://").ifEmpty { cfg.serverUrl }
                MaterialAlertDialogBuilder(activity)
                    .setTitle(R.string.dialog_repair_title)
                    .setMessage(activity.getString(R.string.dialog_repair_body, hostLabel))
                    .setPositiveButton(R.string.dialog_repair_ok) { _, _ -> applyNow() }
                    .setNegativeButton(R.string.common_cancel, null)
                    .show()
            } else {
                applyNow()
            }
        }

        root.addView(urlLayout)
        root.addView(UiKit.spaceY(activity, 6))
        root.addView(moreToggleRow)
        root.addView(extraFieldsContainer)
        root.addView(UiKit.spaceY(activity, 18))

        root.addView(
            UiKit.makeActionButton(activity, label = activity.getString(R.string.manual_save), primary = true) {
                val rawFirst = urlEdit.text?.toString()?.trim().orEmpty()
                val parsed = AnShotCrypto.parsePairingString(rawFirst)
                if (parsed != null) {
                    commitManualConfig(parsed, fromPairingCode = true)
                    return@makeActionButton
                }
                val pass = passEdit.text?.toString()?.trim().orEmpty()
                if (rawFirst.isEmpty() || pass.isEmpty()) {
                    if (!fieldsExpanded && rawFirst.isNotEmpty()) {
                        fieldsExpanded = true
                        extraFieldsContainer.visibility = View.VISIBLE
                        moreChevron.rotation = 90f
                    }
                    sheetFeedback(activity.getString(R.string.manual_need_fields))
                    return@makeActionButton
                }
                val key = keyEdit.text?.toString()?.trim().orEmpty()
                val fbUrl = fallbackUrlEdit.text?.toString()?.trim().orEmpty()
                val fbKey = fallbackKeyEdit.text?.toString()?.trim().orEmpty()
                commitManualConfig(AnShotCrypto.PairingConfig(rawFirst, pass, key, fbUrl, fbKey), fromPairingCode = false)
            }
        )

        applySheetBottomInsets(root, activity, minBottomDp = 30)
        val scroll = NestedScrollView(activity).apply {
            isVerticalScrollBarEnabled = false
            isFillViewport = true
            addView(root)
        }
        dialog.setContentView(scroll)
        UiKit.styleBottomSheetWindow(dialog, activity)
        UiKit.bindDialogToLifecycle(dialog, activity)
        dialog.show()
        if (focusAccessKey) {
            keyEdit.post {
                keyEdit.requestFocus()
                keyEdit.setSelection(keyEdit.text?.length ?: 0)
            }
        }
    }

    /**
     * 移动端「配对二维码与多设备互联」底部抽屉：
     * - 服务器为中心时首屏直接出示全网通用公网二维码（5G/Wi-Fi 均可扫码打开）；
     * - 纯局域网时以去中心化对等节点直接出示本机局域网二维码；
     * - 线路切换与核心按钮（复制链接、复制配对码、全屏亮码）直达首屏，低频选项收进可平滑滚动展开的「更多选项」；
     * - 监听跨进程状态变化自动刷新地址，安全缓存与延迟回收二维码位图并适度提亮屏幕便于对焦。
     */
    fun showShareQRSheet(
        activity: AppCompatActivity,
        initialSnapshot: SyncController.Snapshot,
        onRefreshSnapshot: (forceRefreshIp: Boolean) -> SyncController.Snapshot,
        onToggleLocalHost: (Boolean) -> SyncController.Snapshot,
        onRegeneratePassphrase: () -> SyncController.Snapshot,
        onOpenManualConfig: () -> Unit,
        onCopyText: (String, String) -> Unit,
        onFeedback: (String) -> Unit
    ) {
        val dialog = BottomSheetDialog(activity)
        val qrSheetFeedback: (String) -> Unit = { msg ->
            if (!UiKit.showDialogFeedback(dialog, activity, msg)) onFeedback(msg)
        }
        val qrSheetCopyText: (String, String) -> Unit = { text, msg ->
            onCopyText(text, msg)
            qrSheetFeedback(msg)
        }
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
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 8)
            }
        }
        titleCol.addView(TextView(activity).apply {
            text = activity.getString(R.string.qr_title)
            textSize = 20f
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(activity, R.color.text_primary))
        })
        val headerSub = TextView(activity).apply {
            text = activity.getString(R.string.qr_sub)
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 2), 0, 0)
        }
        titleCol.addView(headerSub)
        header.addView(titleCol)

        var currentSnap = initialSnapshot
        var selectedBundleIdx = 0
        var passphraseVisible = false
        var currentBitmap: Bitmap? = null
        var renderedQrContent = ""
        var renderHolder: () -> Unit = {}

        val headerRefreshBtn = UiKit.makeCircleIconButton(
            activity,
            iconRes = R.drawable.ic_refresh,
            contentDesc = activity.getString(R.string.refresh_lan),
            sizeDp = 38,
            iconSizeDp = 18,
            fillColor = UiKit.color(activity, R.color.bg_surface_variant)
        ) {
            currentSnap = onRefreshSnapshot(true)
            renderHolder()
            val isDecentralizedLan = currentSnap.decentralizedLanMode || currentSnap.localHostEnabled
            val hasUsableAddr = if (isDecentralizedLan) {
                currentSnap.localHostLanUrl.isNotEmpty()
            } else {
                currentSnap.localHostLanUrl.isNotEmpty() || currentSnap.serverUrl.isNotEmpty()
            }
            qrSheetFeedback(
                if (hasUsableAddr) {
                    activity.getString(R.string.addr_refreshed)
                } else {
                    activity.getString(R.string.addr_missing)
                }
            )
        }.apply {
            (layoutParams as LinearLayout.LayoutParams).marginEnd = UiKit.dp(activity, 8)
        }
        header.addView(headerRefreshBtn)
        header.addView(
            UiKit.makeCircleIconButton(
                activity,
                iconRes = R.drawable.ic_close,
                contentDesc = activity.getString(R.string.common_close),
                sizeDp = 38,
                iconSizeDp = 17,
                fillColor = UiKit.color(activity, R.color.bg_surface_variant)
            ) { dialog.dismiss() }
        )
        root.addView(header)

        // 方案切换胶囊栏：直接位于二维码主卡片上方（多线路时一触即切，不再深藏于折叠区）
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
                bottomMargin = UiKit.dp(activity, 10)
            }
        }
        val modeBadgeView = TextView(activity).apply {
            textSize = 11.5f
            typeface = Typography.mediumBold
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 4), UiKit.dp(activity, 10), UiKit.dp(activity, 4))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 8)
            }
            visibility = View.GONE
        }
        val modeTitleView = TextView(activity).apply {
            textSize = 15.5f
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(activity, R.color.text_primary))
            gravity = Gravity.CENTER
        }
        val modeSubView = TextView(activity).apply {
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(activity, 6), UiKit.dp(activity, 4), UiKit.dp(activity, 6), UiKit.dp(activity, 14))
        }
        qrCard.addView(modeBadgeView)
        qrCard.addView(modeTitleView)
        qrCard.addView(modeSubView)

        // 纯白高对比静区承载盒（点击直接全屏高亮放大）
        val qrSizePx = UiKit.dp(activity, if (WindowLayout.widthDp(activity) >= 600) 256 else 224)
        val qrFrame = FrameLayout(activity).apply {
            layoutParams = LinearLayout.LayoutParams(qrSizePx, qrSizePx).apply {
                gravity = Gravity.CENTER_HORIZONTAL
            }
            background = UiKit.roundedBg(
                activity,
                Color.WHITE,
                16f,
                strokeWidthPx = maxOf(1, UiKit.dp(activity, 1)),
                strokeColor = UiKit.color(activity, R.color.stroke_subtle)
            )
            setPadding(UiKit.dp(activity, 12), UiKit.dp(activity, 12), UiKit.dp(activity, 12), UiKit.dp(activity, 12))
            isClickable = true
            isFocusable = true
            contentDescription = activity.getString(R.string.qr_tap_hint)
        }
        val qrImageView = ImageView(activity).apply {
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            scaleType = ImageView.ScaleType.FIT_CENTER
        }
        qrFrame.addView(qrImageView)
        qrCard.addView(qrFrame)

        val tapHintView = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            isClickable = true
            isFocusable = true
            setPadding(UiKit.dp(activity, 12), UiKit.dp(activity, 10), UiKit.dp(activity, 12), UiKit.dp(activity, 8))
            background = UiKit.rippleRounded(activity, Color.TRANSPARENT, 10f)
            addView(ImageView(activity).apply {
                val s = UiKit.dp(activity, 14)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(activity, 5) }
                setImageResource(R.drawable.ic_zoom_in)
                imageTintList = ColorStateList.valueOf(UiKit.color(activity, R.color.brand_accent))
            })
            addView(TextView(activity).apply {
                text = activity.getString(R.string.qr_tap_hint)
                textSize = 12.5f
                typeface = Typography.medium
                setTextColor(UiKit.color(activity, R.color.brand_accent))
                gravity = Gravity.CENTER
            })
        }
        qrCard.addView(tapHintView)

        val addrSummaryView = TextView(activity).apply {
            textSize = 12f
            typeface = Typography.mono
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 6), UiKit.dp(activity, 10), UiKit.dp(activity, 6))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 14)
            }
            background = UiKit.roundedBg(activity, UiKit.color(activity, R.color.bg_surface_variant), 10f)
        }
        qrCard.addView(addrSummaryView)

        val emptyNoticeBox = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(UiKit.dp(activity, 12), UiKit.dp(activity, 10), UiKit.dp(activity, 12), UiKit.dp(activity, 10))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
            background = UiKit.roundedBg(activity, UiKit.statusWarnSoft(activity), 12f)
            visibility = View.GONE
        }
        val emptyNoticeText = TextView(activity).apply {
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.status_warn))
            gravity = Gravity.CENTER
        }
        emptyNoticeBox.addView(emptyNoticeText)
        qrCard.addView(emptyNoticeBox)

        // 主卡片底部核心操作区（首屏直接可见，绝不藏进折叠区）
        val actionContainer = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        qrCard.addView(actionContainer)
        root.addView(qrCard)

        // 「更多选项」折叠区：仅放低频辅助项（iOS 配置、房间口令、刷新或修改服务器）
        val moreChevron = ImageView(activity).apply {
            val s = UiKit.dp(activity, 16)
            layoutParams = LinearLayout.LayoutParams(s, s)
            setImageResource(R.drawable.ic_chevron_right)
            imageTintList = ColorStateList.valueOf(UiKit.color(activity, R.color.text_tertiary))
        }
        val moreToggleRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            isClickable = true
            isFocusable = true
            setPadding(UiKit.dp(activity, 14), UiKit.dp(activity, 12), UiKit.dp(activity, 14), UiKit.dp(activity, 12))
            background = UiKit.rippleRounded(activity, Color.TRANSPARENT, 14f)
            addView(LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                addView(TextView(activity).apply {
                    text = activity.getString(R.string.common_more_options)
                    textSize = 14f
                    typeface = Typography.mediumBold
                    setTextColor(UiKit.color(activity, R.color.text_primary))
                })
                addView(TextView(activity).apply {
                    text = activity.getString(R.string.qr_more_sub)
                    textSize = 12f
                    setTextColor(UiKit.color(activity, R.color.text_tertiary))
                    setPadding(0, UiKit.dp(activity, 2), 0, 0)
                })
            })
            addView(moreChevron)
        }
        val extraActionContainer = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = UiKit.dp(activity, 10) }
        }
        val moreSection = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            addView(extraActionContainer)
            visibility = View.GONE
        }

        // 口令与连接管理卡片（口令默认脱敏展示，支持显示/隐藏与一键复制）
        val metaCard = UiKit.makeCard(activity, cornerDp = 18f, fillRes = R.color.bg_surface).apply {
            setPadding(UiKit.dp(activity, 16), UiKit.dp(activity, 14), UiKit.dp(activity, 16), UiKit.dp(activity, 14))
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        val passLabelRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = UiKit.dp(activity, 12)
            }
        }
        val passTitleCol = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 8)
            }
        }
        passTitleCol.addView(TextView(activity).apply {
            text = activity.getString(R.string.room_passphrase)
            textSize = 13.5f
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(activity, R.color.text_primary))
        })
        val passValueView = TextView(activity).apply {
            textSize = 12.5f
            typeface = Typography.mono
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            setPadding(0, UiKit.dp(activity, 2), 0, 0)
        }
        passTitleCol.addView(passValueView)
        passLabelRow.addView(passTitleCol)

        val passToggleBtn = TextView(activity).apply {
            textSize = 12.5f
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(activity, R.color.brand_accent))
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 6), UiKit.dp(activity, 10), UiKit.dp(activity, 6))
            background = UiKit.rippleRounded(activity, UiKit.brandAccentSoft(activity), 9f)
            isClickable = true
            isFocusable = true
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = UiKit.dp(activity, 6)
            }
        }
        val passCopyBtn = UiKit.makeCircleIconButton(
            activity,
            iconRes = R.drawable.ic_copy,
            contentDesc = activity.getString(R.string.manual_copy_pass),
            sizeDp = 32,
            iconSizeDp = 15,
            fillColor = UiKit.color(activity, R.color.bg_surface_variant)
        ) {
            val p = currentSnap.passphrase.trim()
            if (p.isNotEmpty()) {
                qrSheetCopyText(p, activity.getString(R.string.manual_pass_copied))
            }
        }
        passLabelRow.addView(passToggleBtn)
        passLabelRow.addView(passCopyBtn)
        metaCard.addView(passLabelRow)

        val metaBtnRow = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
        metaCard.addView(metaBtnRow)
        moreSection.addView(metaCard)

        root.addView(moreToggleRow)
        root.addView(moreSection)

        applySheetBottomInsets(root, activity, minBottomDp = 32)
        val scroll = NestedScrollView(activity).apply {
            isVerticalScrollBarEnabled = false
            isFillViewport = true
            addView(root)
        }

        var moreExpanded = false
        moreToggleRow.setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            moreExpanded = !moreExpanded
            moreSection.visibility = if (moreExpanded) View.VISIBLE else View.GONE
            moreChevron.animate().rotation(if (moreExpanded) 90f else 0f).setDuration(160L).start()
            if (moreExpanded) {
                scroll.post { scroll.smoothScrollTo(0, moreToggleRow.top) }
            }
        }

        fun updatePassphraseDisplay() {
            val rawPass = currentSnap.passphrase.trim()
            if (rawPass.isEmpty()) {
                passValueView.text = activity.getString(R.string.passphrase_auto)
                passToggleBtn.visibility = View.GONE
                passCopyBtn.visibility = View.GONE
            } else {
                passValueView.text = if (passphraseVisible) {
                    rawPass
                } else {
                    "••••-••••-••••"
                }
                passToggleBtn.visibility = View.VISIBLE
                passCopyBtn.visibility = View.VISIBLE
                passToggleBtn.text = activity.getString(
                    if (passphraseVisible) R.string.qr_hide_passphrase else R.string.qr_show_passphrase
                )
            }
        }
        passToggleBtn.setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            passphraseVisible = !passphraseVisible
            updatePassphraseDisplay()
        }

        val sheetClosed = AtomicBoolean(false)
        var qrRenderGeneration = 0

        fun releaseQrBitmapImmediately() {
            qrRenderGeneration += 1
            // 仅解绑 Drawable 与引用，交由 GC/NativeAllocationRegistry 回收，避免弹窗退场动画期间 RenderThread 绘制已 recycle 位图崩溃
            qrImageView.setImageDrawable(null)
            currentBitmap = null
            renderedQrContent = ""
        }

        fun swapQrBitmapSafely(content: String) {
            if (content == renderedQrContent && currentBitmap != null && !currentBitmap!!.isRecycled) {
                return
            }
            val gen = ++qrRenderGeneration
            val targetPx = minOf(600, maxOf(420, qrSizePx))
            QRCodeGenerator.generateBitmapAsync(content, targetPx) { bmp ->
                if (sheetClosed.get() || gen != qrRenderGeneration || activity.isFinishing || activity.isDestroyed) {
                    return@generateBitmapAsync
                }
                currentBitmap = bmp
                renderedQrContent = if (bmp != null) content else ""
                qrImageView.setImageDrawable(
                    bmp?.let { BitmapDrawable(activity.resources, it).apply { isFilterBitmap = false } }
                )
            }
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
            val isServerCentric = !currentSnap.localHostEnabled &&
                (AnShotCrypto.isPublicInternetUrl(currentSnap.serverUrl) || AnShotCrypto.isPublicInternetUrl(currentSnap.fallbackServerUrl))
            val isDecentralizedLan = currentSnap.decentralizedLanMode || currentSnap.localHostEnabled
            headerRefreshBtn.visibility = if (isDecentralizedLan || active == null) View.VISIBLE else View.GONE

            // 方案切换器（直接展示在卡片上方）
            switcherBar.removeAllViews()
            if (bundles.size > 1) {
                switcherBar.visibility = View.VISIBLE
                bundles.forEachIndexed { idx, b ->
                    val isSelected = idx == selectedBundleIdx
                    val tab = TextView(activity).apply {
                        text = localizedBundleTitle(activity, b)
                        textSize = 12.5f
                        maxLines = 1
                        ellipsize = TextUtils.TruncateAt.END
                        gravity = Gravity.CENTER
                        typeface = if (isSelected) Typography.mediumBold else Typeface.DEFAULT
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

            actionContainer.removeAllViews()
            extraActionContainer.removeAllViews()
            emptyNoticeBox.visibility = View.GONE

            if (active != null) {
                val primaryIsPublic = AnShotCrypto.isPublicInternetUrl(active.primaryUrl)
                val primaryIsTs = AnShotCrypto.isTailscaleUrl(active.primaryUrl)
                modeBadgeView.visibility = View.VISIBLE
                when {
                    primaryIsPublic -> {
                        modeBadgeView.text = activity.getString(R.string.qr_badge_server_center)
                        modeBadgeView.setTextColor(UiKit.color(activity, R.color.brand_accent))
                        modeBadgeView.background = UiKit.roundedBg(activity, UiKit.brandAccentSoft(activity), 99f)
                    }
                    primaryIsTs -> {
                        modeBadgeView.text = activity.getString(R.string.qr_badge_tailscale)
                        modeBadgeView.setTextColor(UiKit.color(activity, R.color.status_info))
                        modeBadgeView.background = UiKit.roundedBg(activity, UiKit.statusInfoSoft(activity), 99f)
                    }
                    else -> {
                        modeBadgeView.text = activity.getString(R.string.qr_badge_lan_mesh)
                        modeBadgeView.setTextColor(UiKit.color(activity, R.color.status_online))
                        modeBadgeView.background = UiKit.roundedBg(activity, UiKit.statusOnlineSoft(activity), 99f)
                    }
                }
                val activeTitle = localizedBundleTitle(activity, active)
                val activeSubtitle = localizedBundleSubtitle(activity, active)
                modeTitleView.text = activeTitle
                modeSubView.text = activeSubtitle
                qrFrame.visibility = View.VISIBLE
                tapHintView.visibility = View.VISIBLE
                addrSummaryView.visibility = View.VISIBLE

                swapQrBitmapSafely(active.smartUrl)

                addrSummaryView.text = if (active.fallbackUrl.isNotEmpty()) {
                    activity.getString(R.string.qr_addr_both, active.primaryUrl, active.fallbackUrl)
                } else {
                    active.primaryUrl
                }

                val openFullscreen = {
                    showFullscreenQRPreview(
                        activity = activity,
                        title = activeTitle,
                        subtitle = activeSubtitle,
                        qrContent = active.smartUrl,
                        primaryUrl = active.primaryUrl,
                        fallbackUrl = active.fallbackUrl,
                        onCopySmartLink = { onCopyText(active.smartUrl, activity.getString(R.string.copy_web_link_done)) },
                        onCopyAppCode = { onCopyText(active.appPairingUrl, activity.getString(R.string.copy_pairing_code_done_short)) },
                        smartLinkDoneText = activity.getString(R.string.copy_web_link_done),
                        appCodeDoneText = activity.getString(R.string.copy_pairing_code_done_short)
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
                    emptyNoticeText.text = activity.getString(R.string.qr_requires_mac)
                }

                // 主卡片核心双按钮：复制引导链接（全端扫码直开） + 复制配对码（App/Mac 直贴），全部使用 marginEnd 杜绝 1px 塌陷
                val primaryRow = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
                primaryRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.qr_copy_link_short),
                        primary = true,
                        iconRes = R.drawable.ic_open_link,
                        heightDp = 44,
                        cornerDp = 12f
                    ) { qrSheetCopyText(active.smartUrl, activity.getString(R.string.copy_guide_link_done)) }.apply {
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f).apply {
                            marginEnd = UiKit.dp(activity, 8)
                        }
                    }
                )
                primaryRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.copy_pairing_code),
                        primary = false,
                        iconRes = R.drawable.ic_copy,
                        heightDp = 44,
                        cornerDp = 12f
                    ) { qrSheetCopyText(active.appPairingUrl, activity.getString(R.string.copy_pairing_code_done)) }.apply {
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
                    }
                )
                actionContainer.addView(primaryRow)

                // 折叠区仅放低频项：复制 iOS 快捷指令配置
                if (active.shortcutConfigJson.isNotEmpty()) {
                    extraActionContainer.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.copy_ios_config),
                            primary = false,
                            iconRes = R.drawable.ic_copy,
                            heightDp = 42,
                            cornerDp = 12f
                        ) { qrSheetCopyText(active.shortcutConfigJson, activity.getString(R.string.copy_ios_config_done)) }.apply {
                            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                        }
                    )
                }
            } else {
                releaseQrBitmapImmediately()
                modeBadgeView.visibility = View.GONE
                modeTitleView.text = if (isDecentralizedLan) activity.getString(R.string.qr_wait_wifi) else activity.getString(R.string.qr_not_ready)
                modeSubView.text = if (isDecentralizedLan) {
                    activity.getString(R.string.qr_wait_wifi_desc)
                } else {
                    activity.getString(R.string.qr_not_ready_desc)
                }
                qrFrame.visibility = View.GONE
                tapHintView.visibility = View.GONE
                addrSummaryView.visibility = View.GONE

                if (isDecentralizedLan) {
                    actionContainer.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.refresh_lan),
                            primary = true,
                            iconRes = R.drawable.ic_refresh,
                            heightDp = 44,
                            cornerDp = 12f
                        ) {
                            currentSnap = onRefreshSnapshot(true)
                            render()
                            if (currentSnap.localHostLanUrl.isEmpty()) {
                                qrSheetFeedback(activity.getString(R.string.lan_ip_missing))
                            } else {
                                qrSheetFeedback(activity.getString(R.string.lan_refreshed))
                            }
                        }.apply {
                            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                        }
                    )
                } else {
                    actionContainer.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.enable_local_host),
                            primary = true,
                            iconRes = R.drawable.ic_wifi_host,
                            heightDp = 44,
                            cornerDp = 12f
                        ) {
                            currentSnap = onToggleLocalHost(true)
                            selectedBundleIdx = 0
                            render()
                        }.apply {
                            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                                bottomMargin = UiKit.dp(activity, 8)
                            }
                        }
                    )
                    actionContainer.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.config_server),
                            primary = false,
                            iconRes = R.drawable.ic_keyboard,
                            heightDp = 42,
                            cornerDp = 12f
                        ) {
                            dialog.dismiss()
                            onOpenManualConfig()
                        }.apply {
                            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                        }
                    )
                }
            }

            updatePassphraseDisplay()

            metaBtnRow.removeAllViews()
            when {
                isServerCentric -> {
                    metaBtnRow.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.config_server),
                            primary = false,
                            iconRes = R.drawable.ic_keyboard,
                            heightDp = 40,
                            cornerDp = 11f
                        ) {
                            dialog.dismiss()
                            onOpenManualConfig()
                        }.apply {
                            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f).apply {
                                marginEnd = UiKit.dp(activity, 8)
                            }
                        }
                    )
                }
                isDecentralizedLan -> {
                    metaBtnRow.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.refresh_ip),
                            primary = false,
                            iconRes = R.drawable.ic_refresh,
                            heightDp = 40,
                            cornerDp = 11f
                        ) {
                            currentSnap = onRefreshSnapshot(true)
                            render()
                            qrSheetFeedback(if (currentSnap.localHostLanUrl.isNotEmpty()) activity.getString(R.string.addr_refreshed) else activity.getString(R.string.addr_missing))
                        }.apply {
                            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f).apply {
                                marginEnd = UiKit.dp(activity, 8)
                            }
                        }
                    )
                }
                else -> {
                    metaBtnRow.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.enable_host_short),
                            primary = false,
                            iconRes = R.drawable.ic_wifi_host,
                            heightDp = 40,
                            cornerDp = 11f
                        ) {
                            currentSnap = onToggleLocalHost(true)
                            selectedBundleIdx = 0
                            render()
                        }.apply {
                            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1.15f).apply {
                                marginEnd = UiKit.dp(activity, 8)
                            }
                        }
                    )
                }
            }
            if (currentSnap.passphrase.isNotEmpty()) {
                metaBtnRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.change_passphrase),
                        primary = false,
                        heightDp = 40,
                        cornerDp = 11f
                    ) {
                        MaterialAlertDialogBuilder(activity)
                            .setTitle(activity.getString(R.string.dialog_change_pass_title))
                            .setMessage(activity.getString(R.string.dialog_change_pass_body))
                            .setPositiveButton(activity.getString(R.string.dialog_change_pass_ok)) { _, _ ->
                                currentSnap = onRegeneratePassphrase()
                                render()
                                qrSheetFeedback(activity.getString(R.string.settings_pass_changed))
                            }
                            .setNegativeButton(activity.getString(R.string.common_cancel), null)
                            .show()
                    }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f) }
                )
            } else {
                metaBtnRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.config_server),
                        primary = false,
                        heightDp = 40,
                        cornerDp = 11f
                    ) {
                        dialog.dismiss()
                        onOpenManualConfig()
                    }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f) }
                )
            }
        }
        renderHolder = ::render

        // 实时监听同步状态/IP 变化：单进程内存态直接通知（零跨进程 Binder IPC，且每 25s 心跳不强刷网卡枚举）
        val mainHandler = Handler(Looper.getMainLooper())
        val liveRefreshExecutor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "anshot-qr-live-refresh").apply { isDaemon = true }
        }
        var pendingLiveRefresh: Runnable? = null
        val stateListener: () -> Unit = {
            mainHandler.post {
                if (sheetClosed.get()) return@post
                pendingLiveRefresh?.let { mainHandler.removeCallbacks(it) }
                val task = Runnable {
                    if (sheetClosed.get() || !dialog.isShowing || activity.isFinishing || activity.isDestroyed) return@Runnable
                    runCatching {
                        liveRefreshExecutor.execute {
                            if (sheetClosed.get()) return@execute
                            val fresh = runCatching {
                                SyncController.fetchSnapshot(activity, forceRefreshIp = false)
                            }.getOrNull() ?: return@execute
                            mainHandler.post {
                                if (sheetClosed.get() || !dialog.isShowing || activity.isFinishing || activity.isDestroyed) return@post
                                val qrFieldsChanged = fresh.serverUrl != currentSnap.serverUrl ||
                                    fresh.accessKey != currentSnap.accessKey ||
                                    fresh.fallbackServerUrl != currentSnap.fallbackServerUrl ||
                                    fresh.fallbackAccessKey != currentSnap.fallbackAccessKey ||
                                    fresh.localHostLanUrl != currentSnap.localHostLanUrl ||
                                    fresh.localHostEnabled != currentSnap.localHostEnabled ||
                                    fresh.decentralizedLanMode != currentSnap.decentralizedLanMode ||
                                    fresh.passphrase != currentSnap.passphrase
                                currentSnap = fresh
                                if (qrFieldsChanged) {
                                    render()
                                }
                            }
                        }
                    }
                }
                pendingLiveRefresh = task
                mainHandler.postDelayed(task, 250L)
            }
        }
        SyncController.addStateListener(stateListener)

        UiKit.bindDialogToLifecycle(dialog, activity) {
            sheetClosed.set(true)
            pendingLiveRefresh?.let { mainHandler.removeCallbacks(it) }
            pendingLiveRefresh = null
            SyncController.removeStateListener(stateListener)
            runCatching { liveRefreshExecutor.shutdownNow() }
            releaseQrBitmapImmediately()
        }
        render()

        dialog.setContentView(scroll)
        UiKit.styleBottomSheetWindow(dialog, activity)
        dialog.window?.let { win ->
            val lp = win.attributes
            lp.screenBrightness = 0.82f
            win.attributes = lp
        }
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
        onCopyAppCode: () -> Unit,
        smartLinkDoneText: String = activity.getString(R.string.copy_web_link_done),
        appCodeDoneText: String = activity.getString(R.string.copy_pairing_code_done_short)
    ) {
        val dialog = Dialog(activity, android.R.style.Theme_Black_NoTitleBar_Fullscreen)
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)

        val container = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(UiKit.color(activity, R.color.scrim_heavy))
        }

        val dm = activity.resources.displayMetrics
        val shortSide = minOf(dm.widthPixels, dm.heightPixels)
        // 兼容手机横屏与平板横屏：结构化上中下三段，中间支持滚动，彻底避免二维码撞上标题栏或底栏
        val cardSizePx = minOf(
            (dm.heightPixels * 0.48f).toInt(),
            (shortSide * 0.78f).toInt(),
            UiKit.dp(activity, 368)
        ).coerceAtLeast(UiKit.dp(activity, 156))
        val qrTargetSizePx = minOf(640, maxOf(480, cardSizePx))
        val previewClosed = AtomicBoolean(false)

        val isWide = WindowLayout.widthDp(activity) >= 600
        val topBarWidth = if (isWide) WindowLayout.resolvedPxOrMatch(activity, 760) else ViewGroup.LayoutParams.MATCH_PARENT
        val topBarHost = FrameLayout(activity).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        val topBar = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = FrameLayout.LayoutParams(topBarWidth, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL)
        }
        topBar.addView(TextView(activity).apply {
            text = title
            textSize = 16f
            typeface = Typography.mediumBold
            setTextColor(Color.WHITE)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 10)
            }
        })
        topBar.addView(
            UiKit.makeCircleIconButton(
                activity,
                iconRes = R.drawable.ic_close,
                contentDesc = activity.getString(R.string.common_close),
                sizeDp = 38,
                iconSizeDp = 18,
                fillColor = UiKit.color(activity, R.color.on_scrim_fill),
                tintColor = Color.WHITE
            ) { dialog.dismiss() }
        )
        topBarHost.addView(topBar)
        container.addView(topBarHost)

        val centerCol = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER
            )
            setPadding(UiKit.dp(activity, 20), UiKit.dp(activity, 8), UiKit.dp(activity, 20), UiKit.dp(activity, 8))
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
        }
        QRCodeGenerator.generateBitmapAsync(qrContent, qrTargetSizePx) { bmp ->
            if (previewClosed.get() || activity.isFinishing || activity.isDestroyed) return@generateBitmapAsync
            qrView.setImageDrawable(
                bmp?.let { BitmapDrawable(activity.resources, it).apply { isFilterBitmap = false } }
            )
        }
        qrWhiteBox.addView(qrView)
        centerCol.addView(qrWhiteBox)

        centerCol.addView(TextView(activity).apply {
            text = if (fallbackUrl.isNotEmpty()) activity.getString(R.string.fullscreen_addr_both, primaryUrl, fallbackUrl) else primaryUrl
            textSize = 12.5f
            typeface = Typography.mono
            setTextColor(UiKit.color(activity, R.color.on_scrim))
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 14), UiKit.dp(activity, 10), UiKit.dp(activity, 4))
        })
        centerCol.addView(TextView(activity).apply {
            text = subtitle
            textSize = 12.5f
            setTextColor(UiKit.color(activity, R.color.on_scrim_secondary))
            gravity = Gravity.CENTER
            setPadding(UiKit.dp(activity, 14), 0, UiKit.dp(activity, 14), 0)
        })
        val centerBackdrop = FrameLayout(activity).apply {
            setOnClickListener { dialog.dismiss() }
            addView(centerCol)
        }
        val centerScroll = ScrollView(activity).apply {
            isFillViewport = true
            isVerticalScrollBarEnabled = false
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
            addView(centerBackdrop)
        }
        container.addView(centerScroll)

        val bottomBarWidth = if (isWide) WindowLayout.resolvedPxOrMatch(activity, 480) else ViewGroup.LayoutParams.MATCH_PARENT
        val bottomBarHost = FrameLayout(activity).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        val bottomBar = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(bottomBarWidth, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL)
        }
        bottomBar.addView(
            UiKit.makeActionButton(
                activity,
                label = activity.getString(R.string.copy_pairing_code),
                primary = true,
                iconRes = R.drawable.ic_copy,
                heightDp = 46,
                cornerDp = 23f
            ) {
                onCopyAppCode()
                UiKit.showDialogFeedback(dialog, activity, appCodeDoneText)
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f).apply {
                    marginEnd = UiKit.dp(activity, 12)
                }
            }
        )
        bottomBar.addView(
            UiKit.makeActionButton(
                activity,
                label = activity.getString(R.string.copy_web_link),
                primary = false,
                iconRes = R.drawable.ic_open_link,
                heightDp = 46,
                cornerDp = 23f,
                onScrim = true
            ) {
                onCopySmartLink()
                UiKit.showDialogFeedback(dialog, activity, smartLinkDoneText)
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
            }
        )
        bottomBarHost.addView(bottomBar)
        container.addView(bottomBarHost)

        ViewCompat.setOnApplyWindowInsetsListener(container) { _, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            topBarHost.setPadding(
                UiKit.dp(activity, 18) + sys.left,
                UiKit.dp(activity, 12) + sys.top,
                UiKit.dp(activity, 18) + sys.right,
                UiKit.dp(activity, 8)
            )
            centerBackdrop.setPadding(sys.left, 0, sys.right, 0)
            bottomBarHost.setPadding(
                UiKit.dp(activity, 20) + sys.left,
                UiKit.dp(activity, 10),
                UiKit.dp(activity, 20) + sys.right,
                maxOf(sys.bottom + UiKit.dp(activity, 18), UiKit.dp(activity, 34))
            )
            insets
        }

        UiKit.bindDialogToLifecycle(dialog, activity) {
            previewClosed.set(true)
            qrView.setImageDrawable(null)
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
            setBackgroundColor(UiKit.color(activity, R.color.scrim_heavy))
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
        UiKit.bindDialogToLifecycle(dialog, activity) {
            imageView.tag = null
            imageView.setImageDrawable(null)
            transientBitmap?.takeIf { !it.isRecycled }?.recycle()
            transientBitmap = null
        }
        container.addView(imageView)

        val isWide = WindowLayout.widthDp(activity) >= 600
        val imgTopBarWidth = if (isWide) WindowLayout.resolvedPxOrMatch(activity, 760) else ViewGroup.LayoutParams.MATCH_PARENT
        // 全宽上下渐变保护幕：避免纯白底文档截图上白色标题与关闭钮失去对比度
        val topScrimHost = FrameLayout(activity).apply {
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP)
            background = GradientDrawable(
                GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(Color.parseColor("#CC05080F"), Color.TRANSPARENT)
            )
        }
        val topBar = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = FrameLayout.LayoutParams(imgTopBarWidth, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL)
        }
        topBar.addView(TextView(activity).apply {
            text = item.sourceAppName.ifEmpty { activity.getString(R.string.image_preview_title) }
            textSize = 15f
            typeface = Typography.mediumBold
            setTextColor(Color.WHITE)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 10)
            }
        })
        topBar.addView(
            UiKit.makeCircleIconButton(
                activity,
                iconRes = R.drawable.ic_close,
                contentDesc = activity.getString(R.string.common_close),
                sizeDp = 38,
                iconSizeDp = 18,
                fillColor = UiKit.color(activity, R.color.on_scrim_fill),
                tintColor = Color.WHITE
            ) { dialog.dismiss() }
        )
        topScrimHost.addView(topBar)
        container.addView(topScrimHost)

        val imgBottomBarWidth = if (isWide) WindowLayout.resolvedPxOrMatch(activity, 480) else ViewGroup.LayoutParams.MATCH_PARENT
        val bottomScrimHost = FrameLayout(activity).apply {
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM)
            background = GradientDrawable(
                GradientDrawable.Orientation.BOTTOM_TOP,
                intArrayOf(Color.parseColor("#CC05080F"), Color.TRANSPARENT)
            )
        }
        val bottomBar = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(imgBottomBarWidth, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL)
        }
        bottomBar.addView(
            UiKit.makeActionButton(
                activity,
                label = activity.getString(R.string.copy_image),
                primary = true,
                iconRes = R.drawable.ic_copy,
                heightDp = 46,
                cornerDp = 23f
            ) {
                onCopyImage()
                dialog.dismiss()
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f).apply {
                    marginEnd = UiKit.dp(activity, 12)
                }
            }
        )
        bottomBar.addView(
            UiKit.makeActionButton(
                activity,
                label = activity.getString(R.string.save_share),
                primary = false,
                iconRes = R.drawable.ic_share,
                heightDp = 46,
                cornerDp = 23f,
                onScrim = true
            ) {
                onShareImage()
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
            }
        )
        bottomScrimHost.addView(bottomBar)
        container.addView(bottomScrimHost)

        ViewCompat.setOnApplyWindowInsetsListener(container) { _, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            topScrimHost.setPadding(
                UiKit.dp(activity, 18) + sys.left,
                UiKit.dp(activity, 12) + sys.top,
                UiKit.dp(activity, 18) + sys.right,
                UiKit.dp(activity, 18)
            )
            bottomScrimHost.setPadding(
                UiKit.dp(activity, 20) + sys.left,
                UiKit.dp(activity, 18),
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
            text = activity.getString(
                R.string.text_detail_header,
                item.sourceAppName.ifEmpty { activity.getString(R.string.text_detail_unknown_source) },
                UiKit.formatRelativeTime(activity, item.lastUsedAtMs.takeIf { it > 0 } ?: item.createdAtMs)
            )
            textSize = 14f
            typeface = Typography.mediumBold
            setTextColor(UiKit.color(activity, R.color.text_secondary))
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(activity, 8)
            }
        })
        header.addView(
            UiKit.makeCircleIconButton(
                activity,
                R.drawable.ic_close,
                activity.getString(R.string.common_close),
                sizeDp = 38,
                iconSizeDp = 17,
                fillColor = UiKit.color(activity, R.color.bg_surface_variant)
            ) { dialog.dismiss() }
        )
        root.addView(header)

        val maxBodyHeightPx = maxOf(
            UiKit.dp(activity, 200),
            (activity.resources.displayMetrics.heightPixels * 0.52f).toInt()
        )
        val bodyBox = object : ScrollView(activity) {
            private var downY = 0f

            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                val capped = View.MeasureSpec.makeMeasureSpec(maxBodyHeightPx, View.MeasureSpec.AT_MOST)
                super.onMeasure(widthMeasureSpec, capped)
            }

            override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
                when (ev.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        downY = ev.y
                        if (canScrollVertically(-1) || canScrollVertically(1)) {
                            parent?.requestDisallowInterceptTouchEvent(true)
                        }
                    }
                    MotionEvent.ACTION_MOVE -> {
                        val dy = ev.y - downY
                        // 已滚动到最顶且用户继续下拉时，放行给 BottomSheet 手势关闭
                        val allowSheetDrag = dy > 0f && !canScrollVertically(-1)
                        parent?.requestDisallowInterceptTouchEvent(!allowSheetDrag)
                    }
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                        parent?.requestDisallowInterceptTouchEvent(false)
                    }
                }
                return super.onInterceptTouchEvent(ev)
            }
        }.apply {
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
            UiKit.makeActionButton(activity, label = activity.getString(R.string.copy_full_text), primary = true, iconRes = R.drawable.ic_copy, heightDp = 44, cornerDp = 13f) {
                onCopyAll()
                dialog.dismiss()
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f).apply {
                    marginEnd = UiKit.dp(activity, 10)
                }
            }
        )
        btns.addView(
            UiKit.makeActionButton(activity, label = activity.getString(R.string.share), primary = false, iconRes = R.drawable.ic_share, heightDp = 44, cornerDp = 13f) {
                dialog.dismiss()
                onShareText()
            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f) }
        )
        root.addView(btns)

        applySheetBottomInsets(root, activity, minBottomDp = 30)
        dialog.setContentView(root)
        UiKit.styleBottomSheetWindow(dialog, activity, maxWidthDp = 620)
        UiKit.bindDialogToLifecycle(dialog, activity)
        dialog.show()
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
