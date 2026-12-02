package com.anshot.sync

import android.animation.ValueAnimator
import android.app.ActivityManager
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
import android.util.LruCache
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.View
import android.view.ViewGroup
import android.view.animation.DecelerateInterpolator
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.annotation.ColorRes
import androidx.annotation.DrawableRes
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.google.android.material.bottomsheet.BottomSheetBehavior
import com.google.android.material.bottomsheet.BottomSheetDialog
import java.io.File
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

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
     * 彻底根治浅色模式下弹出底部抽屉导致状态栏时间/图标翻白“失明”的 P0 缺陷。
     */
    fun styleBottomSheetWindow(dialog: BottomSheetDialog, context: Context) {
        val dark = isDarkMode(context)
        dialog.behavior.apply {
            state = BottomSheetBehavior.STATE_EXPANDED
            skipCollapsed = true
        }
        dialog.window?.let { win ->
            WindowCompat.setDecorFitsSystemWindows(win, false)
            @Suppress("DEPRECATION")
            win.statusBarColor = Color.TRANSPARENT
            @Suppress("DEPRECATION")
            win.navigationBarColor = Color.TRANSPARENT
            win.setDimAmount(if (dark) 0.56f else 0.44f)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                win.isNavigationBarContrastEnforced = false
            }
            WindowInsetsControllerCompat(win, win.decorView).apply {
                isAppearanceLightStatusBars = !dark
                isAppearanceLightNavigationBars = !dark
            }
        }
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
                outlineAmbientShadowColor = Color.parseColor("#140F172A")
                outlineSpotShadowColor = Color.parseColor("#180F172A")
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
        onClick: (View) -> Unit
    ): LinearLayout = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER
        isClickable = true
        isFocusable = true
        minimumHeight = dp(context, heightDp)
        setPadding(dp(context, 18), dp(context, 11), dp(context, 18), dp(context, 11))

        val fill = color(context, if (primary) R.color.brand_accent else R.color.bg_surface_variant)
        val fg = color(context, if (primary) R.color.brand_on_accent else R.color.text_primary)
        background = rippleRounded(context, fill, cornerDp)

        if (iconRes != null) {
            addView(ImageView(context).apply {
                val iconPx = dp(context, 19)
                layoutParams = LinearLayout.LayoutParams(iconPx, iconPx).apply {
                    marginEnd = dp(context, 7)
                }
                setImageResource(iconRes)
                imageTintList = ColorStateList.valueOf(fg)
            })
        }
        addView(TextView(context).apply {
            text = label
            textSize = 15f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(fg)
        })
        setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            onClick(it)
        }
    }

    fun formatRelativeTime(timestampMs: Long): String {
        if (timestampMs <= 0L) return ""
        val now = System.currentTimeMillis()
        val diff = now - timestampMs
        if (diff < 60_000L) return "刚刚"
        if (diff < 3_600_000L) return "${diff / 60_000L} 分钟前"

        val calNow = Calendar.getInstance()
        val calTarget = Calendar.getInstance().apply { timeInMillis = timestampMs }
        val timeFmt = SimpleDateFormat("HH:mm", Locale.getDefault())
        if (calNow.get(Calendar.YEAR) == calTarget.get(Calendar.YEAR) &&
            calNow.get(Calendar.DAY_OF_YEAR) == calTarget.get(Calendar.DAY_OF_YEAR)
        ) {
            return timeFmt.format(Date(timestampMs))
        }
        calNow.add(Calendar.DAY_OF_YEAR, -1)
        if (calNow.get(Calendar.YEAR) == calTarget.get(Calendar.YEAR) &&
            calNow.get(Calendar.DAY_OF_YEAR) == calTarget.get(Calendar.DAY_OF_YEAR)
        ) {
            return "昨天 ${timeFmt.format(Date(timestampMs))}"
        }
        return SimpleDateFormat("MM-dd HH:mm", Locale.getDefault()).format(Date(timestampMs))
    }

    fun spaceX(context: Context, dpVal: Int): View =
        View(context).apply { layoutParams = LinearLayout.LayoutParams(dp(context, dpVal), 1) }

    fun spaceY(context: Context, dpVal: Int): View =
        View(context).apply { layoutParams = LinearLayout.LayoutParams(1, dp(context, dpVal)) }

    fun insetDivider(context: Context, horizontalInsetDp: Int = 16): View = View(context).apply {
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, maxOf(1, dp(context, 1))).apply {
            marginStart = dp(context, horizontalInsetDp)
            marginEnd = dp(context, horizontalInsetDp)
        }
        setBackgroundColor(color(context, R.color.stroke_subtle))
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
    private val thumbShadowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#24000000")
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

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        setMeasuredDimension(UiKit.dp(context, 48), UiKit.dp(context, 28))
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
        trackRect.set(0f, 0f, w, h)
        canvas.drawRoundRect(trackRect, r, r, trackPaint)

        val thumbRadius = (h - pad * 2f) * 0.5f
        val startCx = pad + thumbRadius
        val endCx = w - pad - thumbRadius
        val cx = startCx + (endCx - startCx) * progress
        canvas.drawCircle(cx, h * 0.5f + UiKit.dpF(context, 1f), thumbRadius + UiKit.dpF(context, 0.5f), thumbShadowPaint)
        canvas.drawCircle(cx, h * 0.5f, thumbRadius, thumbPaint)
    }
}

/**
 * 极低内存异步缩略图加载器：
 * - 单条按需创建、空闲 15 秒自动回收的工作线程（零常驻空闲线程栈）；
 * - 列表缩略图 LruCache 严格限制在 3 MB 以内，使用 RGB_565 减半显存，退后台一键全清；
 * - 全屏大图预览走 loadTransient 独立通道，不污染缩略图缓存并在关闭弹窗时立刻释放。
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
    private val maxKb = (Runtime.getRuntime().maxMemory() / 1024L / 32L).toInt().coerceIn(2048, 3072)
    private val cache = object : LruCache<String, Bitmap>(maxKb) {
        override fun sizeOf(key: String, value: Bitmap): Int = (value.allocationByteCount / 1024).coerceAtLeast(1)
    }

    fun clearMemory() {
        cache.evictAll()
    }

    fun load(path: String, target: ImageView, reqWidthPx: Int, reqHeightPx: Int) {
        target.tag = path
        val cached = cache.get(path)
        if (cached != null && !cached.isRecycled) {
            target.setImageBitmap(cached)
            return
        }
        target.setImageDrawable(null)
        executor.execute {
            val bmp = decodeSampled(path, reqWidthPx, reqHeightPx) ?: return@execute
            cache.put(path, bmp)
            mainHandler.post {
                if (target.tag == path) {
                    target.setImageBitmap(bmp)
                }
            }
        }
    }

    /**
     * 瞬时大图预览加载：不写入 LruCache，避免单张全屏大图挤爆缓存并长期滞留内存。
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
        val clampedW = reqWidthPx.coerceAtMost(1440)
        val clampedH = reqHeightPx.coerceAtMost(1920)
        executor.execute {
            val bmp = decodeSampled(path, clampedW, clampedH) ?: return@execute
            mainHandler.post {
                if (target.tag == path) {
                    target.setImageBitmap(bmp)
                    onLoaded(bmp)
                } else {
                    bmp.recycle()
                }
            }
        }
    }

    fun decodeSampled(path: String, reqW: Int, reqH: Int): Bitmap? {
        val file = File(path)
        if (!file.exists()) return null
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

        var sample = 1
        while (bounds.outWidth / sample > reqW * 2 || bounds.outHeight / sample > reqH * 2) {
            sample *= 2
        }
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.RGB_565
        }
        return runCatching { BitmapFactory.decodeFile(path, opts) }.getOrNull()
    }
}
