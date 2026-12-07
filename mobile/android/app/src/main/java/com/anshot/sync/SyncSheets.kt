package com.anshot.sync

import android.app.Dialog
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.GradientDrawable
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
import com.google.android.material.bottomsheet.BottomSheetDialog
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import com.google.android.material.textfield.TextInputEditText
import com.google.android.material.textfield.TextInputLayout
import java.io.File

/**
 * 圆角底部抽屉（手动连接、配对二维码、全文详情）与全屏大图/二维码查看器。
 *
 * 同步设置抽屉已独立到 `SettingsSheet.kt`。
 *
 * 严格遵循 Edge-to-Edge 状态栏外观统一（浅色模式下不翻白失明）与大 R 角全面屏底部安全兜底间距。
 */
internal object SyncSheets {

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
        snapshot: SyncBridgeClient.Snapshot,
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
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1.3f)
            }
        )
        passHelperRow.addView(UiKit.spaceX(activity, 8))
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
                SyncBridgeClient.applyPairing(activity, cfg)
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
        val scroll = ScrollView(activity).apply {
            isVerticalScrollBarEnabled = false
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
        val qrSheetFeedback: (String) -> Unit = { msg ->
            if (!UiKit.showDialogFeedback(dialog, activity, msg)) onFeedback(msg)
        }
        val qrSheetCopyText: (String, String) -> Unit = { text, msg ->
            onCopyText(text, msg)
            UiKit.showDialogFeedback(dialog, activity, msg)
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
        qrCard.addView(modeTitleView)
        qrCard.addView(modeSubView)

        // 纯白高对比静区承载盒（点击直接全屏高亮放大；绝不在二维码上方叠加角标避免遮挡右下角模块）
        val qrSizePx = UiKit.dp(activity, if (WindowLayout.widthDp(activity) >= 600) 244 else 212)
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
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 10), UiKit.dp(activity, 10), UiKit.dp(activity, 10))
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
            setPadding(UiKit.dp(activity, 10), UiKit.dp(activity, 10), UiKit.dp(activity, 10), UiKit.dp(activity, 6))
            background = UiKit.rippleRounded(activity, Color.TRANSPARENT, 10f)
            addView(ImageView(activity).apply {
                val s = UiKit.dp(activity, 14)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = UiKit.dp(activity, 5) }
                setImageResource(R.drawable.ic_zoom_in)
                imageTintList = ColorStateList.valueOf(UiKit.color(activity, R.color.brand_accent))
            })
            addView(TextView(activity).apply {
                text = activity.getString(R.string.qr_tap_hint)
                textSize = 12f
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
            background = UiKit.roundedBg(activity, UiKit.statusWarnSoft(activity), 14f)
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

        // 「更多选项」折叠区：方案切换、复制配对码/iOS 配置、更换口令等低频操作全部收进这里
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
            ).apply { bottomMargin = UiKit.dp(activity, 12) }
        }
        val moreSection = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            addView(switcherBar)
            addView(extraActionContainer)
            visibility = View.GONE
        }
        var moreExpanded = false
        moreToggleRow.setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            moreExpanded = !moreExpanded
            TransitionManager.beginDelayedTransition(root)
            moreSection.visibility = if (moreExpanded) View.VISIBLE else View.GONE
            moreChevron.animate().rotation(if (moreExpanded) 90f else 0f).setDuration(160L).start()
        }
        root.addView(moreToggleRow)
        root.addView(moreSection)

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
        metaCard.addView(passLabelRow)

        val metaBtnRow = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
        metaCard.addView(metaBtnRow)
        moreSection.addView(metaCard)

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

            recycleQrBitmap()
            actionContainer.removeAllViews()
            extraActionContainer.removeAllViews()
            emptyNoticeBox.visibility = View.GONE

            if (active != null) {
                modeTitleView.text = active.title
                modeSubView.text = active.subtitle
                qrFrame.visibility = View.VISIBLE
                tapHintView.visibility = View.VISIBLE
                addrSummaryView.visibility = View.VISIBLE

                val bmp = QRCodeGenerator.generateBitmap(active.smartUrl, minOf(560, maxOf(400, qrSizePx)))
                currentBitmap = bmp
                qrImageView.setImageDrawable(
                    bmp?.let { BitmapDrawable(activity.resources, it).apply { isFilterBitmap = false } }
                )

                addrSummaryView.text = if (active.fallbackUrl.isNotEmpty()) {
                    activity.getString(R.string.qr_addr_both, active.primaryUrl, active.fallbackUrl)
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

                val row1 = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
                row1.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.qr_fullscreen),
                        primary = true,
                        iconRes = R.drawable.ic_zoom_in,
                        heightDp = 44,
                        cornerDp = 12f
                    ) { openFullscreen() }.apply {
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
                    }
                )
                row1.addView(UiKit.spaceX(activity, 8))
                row1.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.copy_guide_link),
                        primary = false,
                        iconRes = R.drawable.ic_copy,
                        heightDp = 44,
                        cornerDp = 12f
                    ) { qrSheetCopyText(active.smartUrl, activity.getString(R.string.copy_guide_link_done)) }.apply {
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
                    }
                )
                extraActionContainer.addView(row1)
                extraActionContainer.addView(UiKit.spaceY(activity, 8))

                val row2 = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
                row2.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.copy_pairing_code),
                        primary = false,
                        heightDp = 40,
                        cornerDp = 11f
                    ) { qrSheetCopyText(active.appPairingUrl, activity.getString(R.string.copy_pairing_code_done)) }.apply {
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
                    }
                )
                if (active.shortcutConfigJson.isNotEmpty()) {
                    row2.addView(UiKit.spaceX(activity, 8))
                    row2.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.copy_ios_config),
                            primary = false,
                            heightDp = 40,
                            cornerDp = 11f
                        ) { qrSheetCopyText(active.shortcutConfigJson, activity.getString(R.string.copy_ios_config_done)) }.apply {
                            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
                        }
                    )
                }
                extraActionContainer.addView(row2)
            } else {
                modeTitleView.text = if (currentSnap.localHostEnabled) activity.getString(R.string.qr_wait_wifi) else activity.getString(R.string.qr_not_ready)
                modeSubView.text = if (currentSnap.localHostEnabled) {
                    activity.getString(R.string.qr_wait_wifi_desc)
                } else {
                    activity.getString(R.string.qr_not_ready_desc)
                }
                qrFrame.visibility = View.GONE
                tapHintView.visibility = View.GONE
                addrSummaryView.visibility = View.GONE

                if (currentSnap.localHostEnabled) {
                    actionContainer.addView(
                        UiKit.makeActionButton(
                            activity,
                            label = activity.getString(R.string.refresh_lan),
                            primary = true,
                            iconRes = R.drawable.ic_refresh,
                            heightDp = 44,
                            cornerDp = 12f
                        ) {
                            currentSnap = onRefreshSnapshot()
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
                            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                        }
                    )
                }
            }

            // 底部独立主机切换 & 口令工具
            passValueView.text = currentSnap.passphrase.ifEmpty { activity.getString(R.string.passphrase_auto) }
            metaBtnRow.removeAllViews()
            if (currentSnap.localHostEnabled) {
                metaBtnRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.refresh_ip),
                        primary = false,
                        iconRes = R.drawable.ic_refresh,
                        heightDp = 38,
                        cornerDp = 11f
                    ) {
                        currentSnap = onRefreshSnapshot()
                        render()
                        qrSheetFeedback(if (currentSnap.localHostLanUrl.isNotEmpty()) activity.getString(R.string.addr_refreshed) else activity.getString(R.string.addr_missing))
                    }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f) }
                )
            } else {
                metaBtnRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.enable_host_short),
                        primary = false,
                        iconRes = R.drawable.ic_wifi_host,
                        heightDp = 38,
                        cornerDp = 11f
                    ) {
                        currentSnap = onToggleLocalHost(true)
                        selectedBundleIdx = 0
                        render()
                    }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1.2f) }
                )
            }
            metaBtnRow.addView(UiKit.spaceX(activity, 8))
            if (currentSnap.passphrase.isNotEmpty()) {
                metaBtnRow.addView(
                    UiKit.makeActionButton(
                        activity,
                        label = activity.getString(R.string.change_passphrase),
                        primary = false,
                        heightDp = 38,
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
                        heightDp = 38,
                        cornerDp = 11f
                    ) {
                        dialog.dismiss()
                        onOpenManualConfig()
                    }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f) }
                )
            }
        }

        UiKit.bindDialogToLifecycle(dialog, activity) { recycleQrBitmap() }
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
        val qrBitmap = QRCodeGenerator.generateBitmap(qrContent, minOf(640, maxOf(480, cardSizePx)))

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
            setImageDrawable(
                qrBitmap?.let { BitmapDrawable(activity.resources, it).apply { isFilterBitmap = false } }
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
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
            }
        )
        bottomBar.addView(UiKit.spaceX(activity, 12))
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
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
            }
        )
        bottomBar.addView(UiKit.spaceX(activity, 12))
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
            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f) }
        )
        btns.addView(UiKit.spaceX(activity, 10))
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
