package com.anshot.sync

import android.animation.ValueAnimator
import android.app.ActivityManager
import android.app.Dialog
import android.content.Context
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.util.LruCache
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowManager
import android.view.accessibility.AccessibilityNodeInfo
import android.view.animation.DecelerateInterpolator
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.annotation.ColorRes
import androidx.annotation.DimenRes
import androidx.annotation.DrawableRes
import androidx.core.content.ContextCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.google.android.material.bottomsheet.BottomSheetBehavior
import com.google.android.material.bottomsheet.BottomSheetDialog
import java.io.File
import java.lang.ref.WeakReference
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import androidx.appcompat.app.AppCompatActivity
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner

/**
 * anShot Android 端统一设计系统与旗舰控件工具集。
 */
internal object UiKit {

    fun isDarkMode(context: Context): Boolean {
        val mask = context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK
        return mask == Configuration.UI_MODE_NIGHT_YES
    }

    fun color(context: Context, @ColorRes resId: Int): Int =
        ContextCompat.getColor(context, resId)

    fun dp(context: Context, value: Int): Int =
        (value * context.resources.displayMetrics.density).toInt()

    fun dpF(context: Context, value: Float): Float =
        value * context.resources.displayMetrics.density

    /** 圆角令牌（`dimens.xml` 的 5 档），返回 px。 */
    fun radius(context: Context, @DimenRes resId: Int): Float =
        context.resources.getDimension(resId)

    /**
     * 由主色派生「柔和底色」：语义色的 `_soft` 不再手写 ARGB 十六进制，
     * 统一走这里，避免改主色时漏改配套透明色。
     */
    fun soft(color: Int, alpha: Float): Int = Color.argb(
        (alpha * 255f).toInt().coerceIn(0, 255),
        Color.red(color),
        Color.green(color),
        Color.blue(color)
    )

    // 各语义色的浅/深色透明度（与历史 XML 值逐像素一致：浅 #14/#18/#1A/#1C，深 #26/#22/#24）
    private fun softAlpha(context: Context, light255: Int, dark255: Int): Float =
        (if (isDarkMode(context)) dark255 else light255) / 255f

    fun brandAccentSoft(context: Context): Int =
        soft(color(context, R.color.brand_accent), softAlpha(context, 20, 38))

    fun starActiveSoft(context: Context): Int =
        soft(color(context, R.color.star_active), softAlpha(context, 28, 38))

    fun statusOnlineSoft(context: Context): Int =
        soft(color(context, R.color.status_online), softAlpha(context, 24, 34))

    fun statusWarnSoft(context: Context): Int =
        soft(color(context, R.color.status_warn), softAlpha(context, 26, 34))

    fun statusOfflineSoft(context: Context): Int =
        soft(color(context, R.color.status_offline), softAlpha(context, 26, 36))

    fun statusDangerSoft(context: Context): Int =
        soft(color(context, R.color.status_danger), softAlpha(context, 24, 34))

    fun statusSuccessSoft(context: Context): Int =
        soft(color(context, R.color.status_success), softAlpha(context, 24, 34))

    fun statusInfoSoft(context: Context): Int =
        soft(color(context, R.color.status_info), softAlpha(context, 24, 34))

    /** 连接状态语气色（主色 / 柔和底色），UI 层不再直接引用 `status_*` 资源。 */
    fun toneColor(context: Context, tone: StatusPresenter.Tone): Int = color(
        context,
        when (tone) {
            StatusPresenter.Tone.ONLINE -> R.color.status_online
            StatusPresenter.Tone.WARN -> R.color.status_warn
            StatusPresenter.Tone.OFFLINE -> R.color.status_offline
            StatusPresenter.Tone.DANGER -> R.color.status_danger
        }
    )

    fun toneSoftColor(context: Context, tone: StatusPresenter.Tone): Int = when (tone) {
        StatusPresenter.Tone.ONLINE -> statusOnlineSoft(context)
        StatusPresenter.Tone.WARN -> statusWarnSoft(context)
        StatusPresenter.Tone.OFFLINE -> statusOfflineSoft(context)
        StatusPresenter.Tone.DANGER -> statusDangerSoft(context)
    }

    /**
     * 动态控制系统多任务（最近任务列表）中是否隐藏本应用卡片。
     * 开启后应用退到后台即从多任务列表中隐藏，避免被误划清理或占用视觉空间，随时可从桌面图标重新打开。
     */
    fun applyExcludeFromRecents(context: Context, excluded: Boolean) {
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return
        runCatching {
            am.appTasks.forEach { task ->
                task.setExcludeFromRecents(excluded)
            }
        }
    }

    /**
     * 统一配置所有 BottomSheetDialog 的窗口状态栏/导航栏明暗外观、遮罩浓度与一步完整展开，
     * 同时对平板/大屏自动居中限宽，并对顶部与横屏两侧应用 statusBars + displayCutout 安全区。
     */
    fun styleBottomSheetWindow(
        dialog: BottomSheetDialog,
        context: Context,
        maxWidthDp: Int = 560
    ) {
        val dark = isDarkMode(context)
        val clampedMaxDp = WindowLayout.sheetMaxWidthDp(WindowLayout.widthDp(context), maxWidthDp)
        dialog.behavior.apply {
            state = BottomSheetBehavior.STATE_EXPANDED
            skipCollapsed = true
            if (clampedMaxDp != null) {
                maxWidth = dp(context, clampedMaxDp)
            }
        }
        dialog.window?.let { win ->
            WindowCompat.setDecorFitsSystemWindows(win, false)
            @Suppress("DEPRECATION")
            win.statusBarColor = Color.TRANSPARENT
            @Suppress("DEPRECATION")
            win.navigationBarColor = Color.TRANSPARENT
            // 浅色模式适度降遮罩浓度避免顶部状态栏文字发灰，深色模式保留清晰层次
            win.setDimAmount(if (dark) 0.56f else 0.36f)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                win.isNavigationBarContrastEnforced = false
            }
            WindowInsetsControllerCompat(win, win.decorView).apply {
                isAppearanceLightStatusBars = !dark
                isAppearanceLightNavigationBars = !dark
            }
            if (dark) {
                val sheetView = dialog.findViewById<View>(com.google.android.material.R.id.design_bottom_sheet)
                if (sheetView != null) {
                    val r = dpF(context, 26f)
                    sheetView.background = GradientDrawable().apply {
                        shape = GradientDrawable.RECTANGLE
                        setColor(color(context, R.color.bg_sheet))
                        cornerRadii = floatArrayOf(r, r, r, r, 0f, 0f, 0f, 0f)
                        setStroke(maxOf(1, dp(context, 1)), color(context, R.color.stroke_subtle))
                    }
                }
            }
            val coordinator = dialog.findViewById<View>(com.google.android.material.R.id.coordinator)
            if (coordinator != null) {
                ViewCompat.setOnApplyWindowInsetsListener(coordinator) { v, insets ->
                    val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
                    val ime = insets.getInsets(WindowInsetsCompat.Type.ime())
                    // 软键盘抬起施加在 coordinator 外层而非 ScrollView 内底边距，避免抽屉尾部被拉出巨幅空白
                    v.setPadding(sys.left, sys.top, sys.right, ime.bottom)
                    insets
                }
            }
        }
    }

    /**
     * 解析当前窗口的顶部与左右安全区（状态栏 + 摄像头挖孔）：
     * - 优先取 View 已派发的 RootWindowInsets；
     * - 冷启动首帧尚未派发时，API 30+ 直接从 WindowManager.currentWindowMetrics 读取真实的 statusBars + displayCutout，
     *   API 26–29 回落 28dp 兜底，确保任何时机弹出的顶部提示都绝不撞进挖孔摄像头或状态栏。
     */
    fun resolveSafeTopLeftRight(view: View, context: Context): Triple<Int, Int, Int> {
        val rootInsets = ViewCompat.getRootWindowInsets(view)
        if (rootInsets != null) {
            val sys = rootInsets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            return Triple(sys.top, sys.left, sys.right)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val wm = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            val metricInsets = wm?.currentWindowMetrics?.windowInsets
            if (metricInsets != null) {
                val sys = metricInsets.getInsetsIgnoringVisibility(
                    WindowInsets.Type.statusBars() or WindowInsets.Type.displayCutout()
                )
                return Triple(sys.top, sys.left, sys.right)
            }
        }
        return Triple(dp(context, 28), 0, 0)
    }

    private const val TAG_DIALOG_TOAST = "anshot_dialog_floating_toast"

    /**
     * 将弹窗绑定到宿主 Activity 生命周期：无论正常关闭还是屏幕旋转/配置变更导致宿主销毁，
     * 均保证自动 dismiss 避免 WindowLeaked，且幂等执行一次清理回调（反注册观察者与回收大 Bitmap）。
     */
    fun bindDialogToLifecycle(
        dialog: Dialog,
        activity: AppCompatActivity,
        onCleanup: () -> Unit = {}
    ) {
        val cleaned = AtomicBoolean(false)
        lateinit var observer: DefaultLifecycleObserver
        fun runCleanupOnce() {
            if (!cleaned.compareAndSet(false, true)) return
            runCatching { activity.lifecycle.removeObserver(observer) }
            runCatching { onCleanup() }
        }
        observer = object : DefaultLifecycleObserver {
            override fun onDestroy(owner: LifecycleOwner) {
                if (dialog.isShowing) {
                    runCatching { dialog.dismiss() }
                }
                runCleanupOnce()
            }
        }
        activity.lifecycle.addObserver(observer)
        dialog.setOnDismissListener { runCleanupOnce() }
    }

    /** 弹窗内悬浮提示专用容器：自持延迟隐藏任务并在 detach 时自动取消动画与回调，彻底杜绝全局 WeakHashMap 自引用泄漏。 */
    private class DialogToastView(context: Context) : LinearLayout(context) {
        var hideTask: Runnable? = null

        fun cancelHideTask() {
            hideTask?.let { removeCallbacks(it) }
            hideTask = null
        }

        override fun onDetachedFromWindow() {
            cancelHideTask()
            animate().cancel()
            super.onDetachedFromWindow()
        }
    }

    /**
     * 在当前可见的 Dialog / BottomSheetDialog 窗口顶层显示避让状态栏与摄像头的悬浮胶囊提示，
     * 避免弹窗打开期间底层的 MainActivity 提示被抽屉或全屏黑幕挡住。
     */
    fun showDialogFeedback(dialog: Dialog, context: Context, message: String): Boolean {
        if (!dialog.isShowing) return false
        val decor = dialog.window?.decorView as? FrameLayout ?: return false
        var toast = decor.findViewWithTag<DialogToastView>(TAG_DIALOG_TOAST)
        val textView: TextView
        if (toast == null) {
            textView = TextView(context).apply {
                textSize = 13.5f
                typeface = Typography.medium
                setTextColor(color(context, R.color.text_toast))
                maxLines = 2
                ellipsize = TextUtils.TruncateAt.END
            }
            val checkDot = FrameLayout(context).apply {
                val s = dp(context, 18)
                layoutParams = LinearLayout.LayoutParams(s, s).apply { marginEnd = dp(context, 8) }
                background = roundedBg(context, color(context, R.color.toast_check), 9f)
                addView(ImageView(context).apply {
                    val inner = dp(context, 11)
                    layoutParams = FrameLayout.LayoutParams(inner, inner, Gravity.CENTER)
                    setImageResource(R.drawable.ic_check)
                    imageTintList = ColorStateList.valueOf(Color.WHITE)
                })
            }
            toast = DialogToastView(context).apply {
                tag = TAG_DIALOG_TOAST
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(dp(context, 12), dp(context, 8), dp(context, 16), dp(context, 8))
                background = roundedBg(context, color(context, R.color.bg_toast), 99f)
                elevation = dpF(context, 12f)
                layoutParams = FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    Gravity.TOP or Gravity.CENTER_HORIZONTAL
                )
                addView(checkDot)
                addView(textView)
                visibility = View.GONE
            }
            toast.setOnClickListener { v ->
                (v as? DialogToastView)?.cancelHideTask()
                v.animate().alpha(0f).setDuration(140L).withEndAction { v.visibility = View.GONE }.start()
            }
            decor.addView(toast)
        } else {
            textView = toast.getChildAt(1) as TextView
        }

        val (safeTop, safeLeft, safeRight) = resolveSafeTopLeftRight(decor, context)
        val isCompactH = WindowLayout.isCompactHeight(context)
        val lp = toast.layoutParams as FrameLayout.LayoutParams
        lp.topMargin = safeTop + dp(context, if (isCompactH) 8 else 12)
        lp.marginStart = safeLeft + dp(context, 20)
        lp.marginEnd = safeRight + dp(context, 20)
        toast.layoutParams = lp
        toast.bringToFront()
        textView.text = message

        toast.cancelHideTask()
        toast.animate().cancel()
        if (toast.visibility != View.VISIBLE) {
            toast.alpha = 0f
            toast.translationY = -dpF(context, 8f)
            toast.visibility = View.VISIBLE
        }
        toast.animate().alpha(1f).translationY(0f).setDuration(180L).start()

        val targetToast = toast
        val hideOffsetPx = dpF(context, 6f)
        val hideTask = Runnable {
            targetToast.hideTask = null
            targetToast.animate()
                .alpha(0f)
                .translationY(-hideOffsetPx)
                .setDuration(200L)
                .withEndAction { targetToast.visibility = View.GONE }
                .start()
        }
        toast.hideTask = hideTask
        val durationMs = (1800L + 60L * message.length).coerceAtMost(6000L)
        toast.postDelayed(hideTask, durationMs)
        return true
    }

    fun rippleRounded(
        context: Context,
        fillColor: Int,
        cornerDp: Float,
        strokeWidthPx: Int = 0,
        strokeColor: Int = Color.TRANSPARENT,
        rippleColor: Int = color(context, R.color.ripple_color)
    ): Drawable {
        val radius = dpF(context, cornerDp)
        val content = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(fillColor)
            cornerRadius = radius
            if (strokeWidthPx > 0) setStroke(strokeWidthPx, strokeColor)
        }
        val mask = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(Color.WHITE)
            cornerRadius = radius
        }
        return RippleDrawable(ColorStateList.valueOf(rippleColor), content, mask)
    }

    fun roundedBg(
        context: Context,
        fillColor: Int,
        cornerDp: Float,
        strokeWidthPx: Int = 0,
        strokeColor: Int = Color.TRANSPARENT
    ): GradientDrawable = GradientDrawable().apply {
        shape = GradientDrawable.RECTANGLE
        setColor(fillColor)
        cornerRadius = dpF(context, cornerDp)
        if (strokeWidthPx > 0) setStroke(strokeWidthPx, strokeColor)
    }

    fun makeCard(
        context: Context,
        cornerDp: Float = 18f,
        clickable: Boolean = false,
        fillRes: Int = R.color.bg_surface,
        elevated: Boolean = false
    ): LinearLayout = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        val fill = color(context, fillRes)
        val stroke = color(context, R.color.stroke_subtle)
        val strokePx = maxOf(1, dp(context, 1))
        background = if (clickable) {
            rippleRounded(context, fill, cornerDp, strokePx, stroke)
        } else {
            roundedBg(context, fill, cornerDp, strokePx, stroke)
        }
        clipToOutline = true
        if (elevated && !isDarkMode(context)) {
            elevation = dpF(context, 1.5f)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                outlineAmbientShadowColor = color(context, R.color.shadow_ambient)
                outlineSpotShadowColor = color(context, R.color.shadow_spot)
            }
        }
    }

    fun makeCircleIconButton(
        context: Context,
        @DrawableRes iconRes: Int,
        contentDesc: String,
        sizeDp: Int = 40,
        iconSizeDp: Int = 19,
        fillColor: Int = color(context, R.color.bg_surface),
        tintColor: Int = color(context, R.color.text_primary),
        bordered: Boolean = false,
        onClick: (View) -> Unit
    ): ImageButton = ImageButton(context).apply {
        val px = dp(context, sizeDp)
        val pad = dp(context, (sizeDp - iconSizeDp) / 2)
        layoutParams = LinearLayout.LayoutParams(px, px)
        setPadding(pad, pad, pad, pad)
        scaleType = ImageView.ScaleType.FIT_CENTER
        setImageResource(iconRes)
        imageTintList = ColorStateList.valueOf(tintColor)
        contentDescription = contentDesc
        val strokePx = if (bordered) maxOf(1, dp(context, 1)) else 0
        val strokeCol = if (bordered) color(context, R.color.stroke_subtle) else Color.TRANSPARENT
        background = rippleRounded(context, fillColor, sizeDp / 2f, strokePx, strokeCol)
        setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            onClick(it)
        }
    }

    fun makeActionButton(
        context: Context,
        label: String,
        primary: Boolean,
        @DrawableRes iconRes: Int? = null,
        heightDp: Int = 50,
        cornerDp: Float = 15f,
        onScrim: Boolean = false,
        onClick: (View) -> Unit
    ): LinearLayout = object : LinearLayout(context) {
        override fun onInitializeAccessibilityNodeInfo(info: AccessibilityNodeInfo) {
            super.onInitializeAccessibilityNodeInfo(info)
            info.className = android.widget.Button::class.java.name
        }
    }.apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER
        isClickable = true
        isFocusable = true
        minimumHeight = dp(context, heightDp)
        val compact = heightDp <= 42
        val padH = dp(context, if (compact) 11 else 16)
        val padV = dp(context, if (compact) 7 else 10)
        setPadding(padH, padV, padH, padV)

        val fill: Int
        val fg: Int
        val strokePx: Int
        val strokeColor: Int
        val rippleColor: Int
        when {
            primary -> {
                fill = color(context, R.color.brand_accent)
                fg = color(context, R.color.brand_on_accent)
                strokePx = 0
                strokeColor = Color.TRANSPARENT
                rippleColor = Color.parseColor("#33FFFFFF")
            }
            onScrim -> {
                fill = color(context, R.color.on_scrim_fill)
                fg = Color.WHITE
                strokePx = maxOf(1, dp(context, 1))
                strokeColor = Color.parseColor("#28FFFFFF")
                rippleColor = Color.parseColor("#44FFFFFF")
            }
            else -> {
                fill = color(context, R.color.bg_surface_variant)
                fg = color(context, R.color.text_primary)
                strokePx = 0
                strokeColor = Color.TRANSPARENT
                rippleColor = color(context, R.color.ripple_color)
            }
        }
        background = rippleRounded(context, fill, cornerDp, strokePx, strokeColor, rippleColor)

        if (iconRes != null) {
            addView(ImageView(context).apply {
                val iconPx = dp(context, if (compact) 16 else 19)
                layoutParams = LinearLayout.LayoutParams(iconPx, iconPx).apply {
                    marginEnd = dp(context, if (compact) 5 else 7)
                }
                setImageResource(iconRes)
                imageTintList = ColorStateList.valueOf(fg)
            })
        }
        addView(TextView(context).apply {
            text = label
            textSize = if (compact) 13.5f else 15f
            typeface = Typography.mediumBold
            setTextColor(fg)
            gravity = Gravity.CENTER
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
        })
        setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            onClick(it)
        }
    }

    private class TimeFormatCache(
        val locale: Locale,
        val calNow: Calendar,
        val calTarget: Calendar,
        val dateBuf: Date,
        val timeFmt: SimpleDateFormat,
        val dateTimeFmt: SimpleDateFormat
    )

    private val timeFormatLocal = ThreadLocal<TimeFormatCache>()

    private fun obtainTimeFormatCache(): TimeFormatCache {
        val loc = Locale.getDefault()
        val existing = timeFormatLocal.get()
        if (existing != null && existing.locale == loc) return existing
        return TimeFormatCache(
            locale = loc,
            calNow = Calendar.getInstance(),
            calTarget = Calendar.getInstance(),
            dateBuf = Date(),
            timeFmt = SimpleDateFormat("HH:mm", loc),
            dateTimeFmt = SimpleDateFormat("MM-dd HH:mm", loc)
        ).also { timeFormatLocal.set(it) }
    }

    fun formatRelativeTime(context: Context, timestampMs: Long): String {
        if (timestampMs <= 0L) return ""
        val now = System.currentTimeMillis()
        val diff = now - timestampMs
        if (diff < 60_000L) return context.getString(R.string.time_just_now)
        if (diff < 3_600_000L) return context.getString(R.string.time_minutes_ago, diff / 60_000L)

        val fmt = obtainTimeFormatCache()
        fmt.calNow.timeInMillis = now
        fmt.calTarget.timeInMillis = timestampMs
        fmt.dateBuf.time = timestampMs
        if (fmt.calNow.get(Calendar.YEAR) == fmt.calTarget.get(Calendar.YEAR) &&
            fmt.calNow.get(Calendar.DAY_OF_YEAR) == fmt.calTarget.get(Calendar.DAY_OF_YEAR)
        ) {
            return fmt.timeFmt.format(fmt.dateBuf)
        }
        fmt.calNow.add(Calendar.DAY_OF_YEAR, -1)
        if (fmt.calNow.get(Calendar.YEAR) == fmt.calTarget.get(Calendar.YEAR) &&
            fmt.calNow.get(Calendar.DAY_OF_YEAR) == fmt.calTarget.get(Calendar.DAY_OF_YEAR)
        ) {
            return context.getString(R.string.time_yesterday, fmt.timeFmt.format(fmt.dateBuf))
        }
        return fmt.dateTimeFmt.format(fmt.dateBuf)
    }

    fun spaceX(context: Context, dpVal: Int): View =
        View(context).apply {
            layoutParams = LinearLayout.LayoutParams(dp(context, dpVal), ViewGroup.LayoutParams.MATCH_PARENT)
        }

    fun spaceY(context: Context, dpVal: Int): View =
        View(context).apply { layoutParams = LinearLayout.LayoutParams(1, dp(context, dpVal)) }

    fun insetDivider(context: Context, horizontalInsetDp: Int = 16): View = View(context).apply {
        val hairline = maxOf(1, (0.5f * context.resources.displayMetrics.density).toInt())
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, hairline).apply {
            marginStart = dp(context, horizontalInsetDp)
            marginEnd = dp(context, horizontalInsetDp)
        }
        setBackgroundColor(color(context, R.color.divider))
    }

    fun blendColors(from: Int, to: Int, ratio: Float): Int {
        val t = ratio.coerceIn(0f, 1f)
        val a = (Color.alpha(from) + (Color.alpha(to) - Color.alpha(from)) * t).toInt()
        val r = (Color.red(from) + (Color.red(to) - Color.red(from)) * t).toInt()
        val g = (Color.green(from) + (Color.green(to) - Color.green(from)) * t).toInt()
        val b = (Color.blue(from) + (Color.blue(to) - Color.blue(from)) * t).toInt()
        return Color.argb(a, r, g, b)
    }
}

/**
 * 统一风格平滑开关（48×28dp，开/关态等大纯白圆球 + 柔影，保持跨版本一致视觉反馈）。
 */
internal class AnShotSwitch(context: Context) : View(context) {

    var isChecked: Boolean = false
        private set

    private var progress: Float = 0f
    private var animator: ValueAnimator? = null
    private var onChange: ((Boolean) -> Unit)? = null

    private val trackRect = RectF()
    private val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val focusRingPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = UiKit.dpF(context, 1.5f)
        color = UiKit.color(context, R.color.brand_accent)
    }
    private val thumbShadowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.argb(26, 0, 0, 0)
    }
    private val thumbStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = UiKit.dpF(context, 0.5f)
        color = Color.argb(22, 0, 0, 0)
    }
    private val thumbPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = UiKit.color(context, R.color.switch_thumb)
    }

    init {
        // 纯硬件加速绘制柔影，不开启 LAYER_TYPE_SOFTWARE 离屏位图，减少每枚开关的常驻内存
        isClickable = true
        isFocusable = true
        setOnClickListener {
            performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            setChecked(!isChecked, animated = true, notify = true)
        }
    }

    fun setOnCheckedChanged(listener: (Boolean) -> Unit) {
        onChange = listener
    }

    fun setChecked(checked: Boolean, animated: Boolean = false, notify: Boolean = false) {
        if (isChecked == checked && !notify) {
            progress = if (checked) 1f else 0f
            invalidate()
            return
        }
        isChecked = checked
        val target = if (checked) 1f else 0f
        animator?.cancel()
        if (animated) {
            animator = ValueAnimator.ofFloat(progress, target).apply {
                duration = 190L
                interpolator = DecelerateInterpolator(1.6f)
                addUpdateListener {
                    progress = it.animatedValue as Float
                    invalidate()
                }
                start()
            }
        } else {
            progress = target
            invalidate()
        }
        if (notify) {
            onChange?.invoke(checked)
        }
    }

    override fun onInitializeAccessibilityNodeInfo(info: AccessibilityNodeInfo) {
        super.onInitializeAccessibilityNodeInfo(info)
        info.className = android.widget.Switch::class.java.name
        info.isCheckable = true
        @Suppress("DEPRECATION")
        info.isChecked = isChecked
    }

    override fun onDetachedFromWindow() {
        animator?.cancel()
        animator = null
        super.onDetachedFromWindow()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        setMeasuredDimension(UiKit.dp(context, 48), UiKit.dp(context, 28))
    }

    override fun onFocusChanged(gainFocus: Boolean, direction: Int, previouslyFocusedRect: android.graphics.Rect?) {
        super.onFocusChanged(gainFocus, direction, previouslyFocusedRect)
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        val pad = UiKit.dpF(context, 2.5f)
        val r = h * 0.5f

        val offColor = UiKit.color(context, R.color.switch_track_off)
        val onColor = UiKit.color(context, R.color.brand_accent)
        trackPaint.color = UiKit.blendColors(offColor, onColor, progress)
        trackPaint.alpha = if (isEnabled) 255 else 110
        trackRect.set(0f, 0f, w, h)
        canvas.drawRoundRect(trackRect, r, r, trackPaint)
        if (isFocused) {
            val inset = focusRingPaint.strokeWidth * 0.5f
            trackRect.set(inset, inset, w - inset, h - inset)
            canvas.drawRoundRect(trackRect, r, r, focusRingPaint)
        }

        val thumbRadius = (h - pad * 2f) * 0.5f
        val startCx = pad + thumbRadius
        val endCx = w - pad - thumbRadius
        val cx = startCx + (endCx - startCx) * progress
        val cy = h * 0.5f
        canvas.drawCircle(cx, cy + UiKit.dpF(context, 0.8f), thumbRadius + UiKit.dpF(context, 0.4f), thumbShadowPaint)
        thumbPaint.alpha = if (isEnabled) 255 else 210
        canvas.drawCircle(cx, cy, thumbRadius, thumbPaint)
        canvas.drawCircle(cx, cy, thumbRadius, thumbStrokePaint)
    }
}

/**
 * 极轻自绘圆角线性进度条（零 LayoutParams 分配、零 requestLayout、全进度保持完美圆弧，
 * 支持未知总大小时的流畅往返 indeterminate 动画）。
 */
internal class RoundedProgressBar(context: Context) : View(context) {
    private val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = UiKit.color(context, R.color.bg_surface_variant)
    }
    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = UiKit.color(context, R.color.brand_accent)
    }
    private val rect = RectF()
    private var progressRatio: Float = 0f
    private var indeterminate: Boolean = false
    private var indeterminatePhase: Float = 0f
    private var indeterminateAnimator: ValueAnimator? = null

    fun setPercent(pct: Int) {
        if (pct < 0) {
            if (!indeterminate) {
                indeterminate = true
                startIndeterminateAnimation()
            }
        } else {
            if (indeterminate) {
                indeterminate = false
                stopIndeterminateAnimation()
            }
            val next = (pct / 100f).coerceIn(0f, 1f)
            if (next != progressRatio) {
                progressRatio = next
                invalidate()
            }
        }
    }

    private fun startIndeterminateAnimation() {
        if (indeterminateAnimator?.isRunning == true) return
        indeterminateAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 1100L
            repeatCount = ValueAnimator.INFINITE
            repeatMode = ValueAnimator.REVERSE
            interpolator = DecelerateInterpolator(1.2f)
            addUpdateListener {
                indeterminatePhase = it.animatedValue as Float
                invalidate()
            }
            start()
        }
    }

    fun stopIndeterminateAnimation() {
        indeterminateAnimator?.cancel()
        indeterminateAnimator = null
    }

    override fun onDetachedFromWindow() {
        stopIndeterminateAnimation()
        super.onDetachedFromWindow()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f) return
        val r = h * 0.5f
        rect.set(0f, 0f, w, h)
        canvas.drawRoundRect(rect, r, r, trackPaint)
        if (indeterminate) {
            val segW = (w * 0.34f).coerceAtLeast(h * 2f)
            val left = (w - segW) * indeterminatePhase
            rect.set(left, 0f, left + segW, h)
            canvas.drawRoundRect(rect, r, r, fillPaint)
        } else if (progressRatio > 0f) {
            val fillW = (w * progressRatio).coerceAtLeast(h)
            rect.set(0f, 0f, fillW.coerceAtMost(w), h)
            canvas.drawRoundRect(rect, r, r, fillPaint)
        }
    }
}

/**
 * 极低内存异步缩略图加载器：
 * - 单条按需创建、空闲 15 秒自动回收的工作线程（零常驻空闲线程栈）；
 * - 列表缩略图严格采样并采用 WeakReference + 同路径 in-flight 去重，退后台一键全清；
 * - 全屏大图预览走 loadTransient 独立通道（严控最大像素面积），不污染缩略图缓存并在关闭弹窗时立刻释放。
 */
internal object ThumbnailLoader {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = ThreadPoolExecutor(
        0,
        1,
        15L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ).apply {
        allowCoreThreadTimeOut(true)
    }
    private val maxKb = (Runtime.getRuntime().maxMemory() / 1024L / 16L).toInt().coerceIn(4096, 12288)
    private val cache = object : LruCache<String, Bitmap>(maxKb) {
        override fun sizeOf(key: String, value: Bitmap): Int = (value.allocationByteCount / 1024).coerceAtLeast(1)
    }
    // 合并同一路径的并发缩略图加载请求，避免快速滚动/重绑重复读盘解码
    private val inFlightTargets = ConcurrentHashMap<String, MutableList<Pair<WeakReference<ImageView>, (() -> Unit)?>>>()

    fun clearMemory() {
        cache.evictAll()
    }

    fun load(
        path: String,
        target: ImageView,
        reqWidthPx: Int,
        reqHeightPx: Int,
        onMissing: (() -> Unit)? = null
    ) {
        target.tag = path
        val cached = cache.get(path)
        if (cached != null && !cached.isRecycled) {
            target.setImageBitmap(cached)
            return
        }
        target.setImageDrawable(null)
        val clampedW = reqWidthPx.coerceIn(120, 840)
        val clampedH = reqHeightPx.coerceIn(120, 840)
        val targetRef = WeakReference(target)

        val waiters = inFlightTargets.computeIfAbsent(path) { mutableListOf() }
        val shouldSchedule: Boolean
        synchronized(waiters) {
            shouldSchedule = waiters.isEmpty()
            waiters.add(targetRef to onMissing)
        }
        if (!shouldSchedule) return

        executor.execute {
            val activeWaiters = synchronized(waiters) {
                waiters.any { (ref, _) -> ref.get()?.tag == path }
            }
            if (!activeWaiters) {
                inFlightTargets.remove(path)
                return@execute
            }
            val bmp = decodeSampled(path, clampedW, clampedH, maxPixels = 720_000)
            if (bmp != null) {
                val kb = (bmp.allocationByteCount / 1024).coerceAtLeast(1)
                if (kb <= maxKb / 2) {
                    cache.put(path, bmp)
                }
            }
            val finishedWaiters = inFlightTargets.remove(path) ?: return@execute
            val snapshot = synchronized(finishedWaiters) { finishedWaiters.toList() }
            mainHandler.post {
                for ((ref, missingCb) in snapshot) {
                    val iv = ref.get() ?: continue
                    if (iv.tag != path) continue
                    if (bmp != null && !bmp.isRecycled) {
                        iv.setImageBitmap(bmp)
                    } else {
                        missingCb?.invoke()
                    }
                }
            }
        }
    }

    /**
     * 瞬时大图预览加载：不写入 LruCache，严控单边 <= 1920px 且总像素 <= 3.6MP，
     * 避免 4K PNG 截图产生 33~48MB 显存峰值，关闭弹窗即刻释放。
     */
    fun loadTransient(
        path: String,
        target: ImageView,
        reqWidthPx: Int,
        reqHeightPx: Int,
        onLoaded: (Bitmap) -> Unit = {}
    ) {
        target.tag = path
        target.setImageDrawable(null)
        val clampedW = reqWidthPx.coerceIn(320, 1920)
        val clampedH = reqHeightPx.coerceIn(320, 1920)
        val targetRef = WeakReference(target)
        executor.execute {
            if (targetRef.get()?.tag != path) return@execute
            val bmp = decodeSampled(path, clampedW, clampedH, maxPixels = 3_600_000) ?: return@execute
            mainHandler.post {
                val iv = targetRef.get()
                if (iv != null && iv.tag == path) {
                    iv.setImageBitmap(bmp)
                    onLoaded(bmp)
                } else {
                    bmp.recycle()
                }
            }
        }
    }

    fun decodeSampled(path: String, reqW: Int, reqH: Int, maxPixels: Int = Int.MAX_VALUE): Bitmap? {
        val file = File(path)
        if (!file.exists()) return null
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

        val safeReqW = reqW.coerceAtLeast(1)
        val safeReqH = reqH.coerceAtLeast(1)
        var sample = 1
        while (bounds.outWidth / sample > safeReqW || bounds.outHeight / sample > safeReqH) {
            sample *= 2
        }
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.RGB_565
        }
        val decoded = runCatching { BitmapFactory.decodeFile(path, opts) }.getOrNull() ?: return null
        val curPixels = decoded.width.toLong() * decoded.height.toLong()
        if (curPixels <= maxPixels.toLong()) return decoded
        val scale = kotlin.math.sqrt(maxPixels.toDouble() / curPixels.toDouble())
        val dstW = (decoded.width * scale).toInt().coerceAtLeast(1)
        val dstH = (decoded.height * scale).toInt().coerceAtLeast(1)
        val scaled = runCatching { Bitmap.createScaledBitmap(decoded, dstW, dstH, true) }.getOrNull()
        if (scaled != null && scaled !== decoded) {
            decoded.recycle()
            return scaled
        }
        return decoded
    }
}
