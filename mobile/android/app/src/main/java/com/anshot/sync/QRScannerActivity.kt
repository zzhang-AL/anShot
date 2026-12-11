package com.anshot.sync

import android.Manifest
import android.animation.ValueAnimator
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ComposeShader
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PorterDuff
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.provider.Settings
import android.text.Editable
import android.text.TextUtils
import android.text.TextWatcher
import android.util.Size
import android.view.GestureDetector
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.View
import android.view.ViewGroup
import android.view.animation.AccelerateDecelerateInterpolator
import android.view.animation.DecelerateInterpolator
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import android.widget.EditText
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.util.EnumMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * 现代 CameraX（Camera2 HAL3）全屏沉浸式极速扫码页（运行于独立 :scanner 进程，扫完即彻底释放相机内存）：
 *
 * - 原生 Camera2 硬件连续相位对焦（AF_MODE_CONTINUOUS_PICTURE）+ 自动中心重对焦兜底 + 轻点屏幕任意位置精准对焦测光 + 双指捏合平滑变焦，
 *   彻底根治老旧 Camera1 zxing-android-embedded 在旗舰多摄手机上一直失焦扫不上的问题；
 * - 1280×720+ 高清 YUV_420_888 零拷贝亮度平面解码，结合中央取景裁剪 + 全帧交替 + Hybrid/GlobalHistogram 双二值化 + 反色与 TRY_HARDER，
 *   专克电脑屏幕高密度二维码反光、摩尔纹与暗黑模式；
 * - 完整横竖屏自适应与 Edge-to-Edge 安全区避让，保留手电筒、相册选图与手动输入切换。
 */
class QRScannerActivity : AppCompatActivity() {

    companion object {
        const val EXTRA_QR_RESULT = "qr_result"
        const val EXTRA_OPEN_MANUAL = "open_manual"
        private const val STATE_MANUAL_VISIBLE = "manual_visible"
        private const val STATE_MANUAL_DRAFT = "manual_draft"
        private val activeActivityCount = AtomicInteger(0)
        private const val ANALYZE_MIN_INTERVAL_MS = 140L
    }

    private lateinit var rootFrame: FrameLayout
    private lateinit var previewView: PreviewView
    private lateinit var overlayView: ScannerOverlayView
    private lateinit var topBar: LinearLayout
    private lateinit var bottomBar: LinearLayout
    private lateinit var hintLabel: TextView
    private lateinit var torchButton: ImageButton
    private lateinit var permissionBox: ScrollView
    private lateinit var permissionContent: LinearLayout
    private lateinit var errorBox: LinearLayout
    private lateinit var errorLabel: TextView
    private lateinit var errorActionBtn: LinearLayout
    private var errorActionLabel: TextView? = null
    private var errorAction: (() -> Unit)? = null
    private lateinit var manualBox: ScrollView
    private lateinit var manualContent: LinearLayout
    private lateinit var manualInput: EditText
    private lateinit var manualErrorLabel: TextView

    private val mainHandler = Handler(Looper.getMainLooper())
    private val decodeExecutor = Executors.newSingleThreadExecutor()
    private val qrReader = QRCodeReader()
    private val qrHintsFast = EnumMap<DecodeHintType, Any>(DecodeHintType::class.java).apply {
        put(DecodeHintType.TRY_HARDER, true)
        put(DecodeHintType.CHARACTER_SET, "UTF-8")
    }
    private val qrHints = EnumMap<DecodeHintType, Any>(DecodeHintType::class.java).apply {
        put(DecodeHintType.TRY_HARDER, true)
        put(DecodeHintType.ALSO_INVERTED, true)
        put(DecodeHintType.CHARACTER_SET, "UTF-8")
    }

    private var cameraProvider: ProcessCameraProvider? = null
    private var boundCamera: Camera? = null
    private var torchEnabled = false
    private val handledResult = AtomicBoolean(false)
    private var cameraPermissionGranted = false
    private var cameraBound = false
    private var frameCounter = 0
    private var lastAnalyzeAtMs = 0L
    private var reusableYBuffer = ByteArray(0)
    private var lastManualFocusAtMs = 0L
    @Volatile
    private var manualPanelVisible = false
    private lateinit var manualBackCallback: OnBackPressedCallback
    private var lastInvalidQrText = ""
    private var lastInvalidQrAtMs = 0L

    private val periodicFocusRunnable = object : Runnable {
        override fun run() {
            if (isFinishing || isDestroyed || handledResult.get()) return
            // 若用户近 3.5 秒未手动点对焦，温和触发一次取景框中心重对焦，避免对着高亮电脑屏幕对焦犹豫
            if (System.currentTimeMillis() - lastManualFocusAtMs > 3500L) {
                triggerCenterAutoFocus(showIndicator = false)
            }
            mainHandler.postDelayed(this, 3200L)
        }
    }

    private val cameraPermLauncher = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        cameraPermissionGranted = granted
        updatePermissionState()
        if (granted) {
            startCameraIfNeeded()
        }
    }

    private val pickQrImageLauncher = registerForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
        if (uri != null) decodeQrFromGalleryUri(uri)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        activeActivityCount.incrementAndGet()
        configureImmersiveWindow()
        buildScannerUI()

        manualBackCallback = object : OnBackPressedCallback(false) {
            override fun handleOnBackPressed() {
                hideManualPanel()
            }
        }
        onBackPressedDispatcher.addCallback(this, manualBackCallback)

        cameraPermissionGranted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.CAMERA
        ) == PackageManager.PERMISSION_GRANTED
        updatePermissionState()
        val savedDraft = savedInstanceState?.getString(STATE_MANUAL_DRAFT).orEmpty()
        if (savedDraft.isNotEmpty()) {
            manualInput.setText(savedDraft)
            manualInput.setSelection(savedDraft.length)
        }
        val shouldOpenManual = savedInstanceState?.getBoolean(STATE_MANUAL_VISIBLE, false)
            ?: intent?.getBooleanExtra(EXTRA_OPEN_MANUAL, false)
            ?: false
        if (shouldOpenManual) {
            showManualPanel()
        }
        if (!cameraPermissionGranted) {
            if (!shouldOpenManual) {
                cameraPermLauncher.launch(Manifest.permission.CAMERA)
            }
        } else {
            startCameraIfNeeded()
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean(STATE_MANUAL_VISIBLE, manualPanelVisible)
        if (::manualInput.isInitialized) {
            outState.putString(STATE_MANUAL_DRAFT, manualInput.text?.toString().orEmpty())
        }
    }

    override fun onResume() {
        super.onResume()
        cameraPermissionGranted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.CAMERA
        ) == PackageManager.PERMISSION_GRANTED
        updatePermissionState()
        if (cameraPermissionGranted && !handledResult.get()) {
            startCameraIfNeeded()
            overlayView.startScanAnimation()
            mainHandler.removeCallbacks(periodicFocusRunnable)
            mainHandler.postDelayed(periodicFocusRunnable, 1200L)
        }
    }

    override fun onPause() {
        mainHandler.removeCallbacks(periodicFocusRunnable)
        overlayView.stopScanAnimation()
        if (torchEnabled) {
            torchEnabled = false
            runCatching { boundCamera?.cameraControl?.enableTorch(false) }
            updateTorchButtonAppearance()
        }
        super.onPause()
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(periodicFocusRunnable)
        overlayView.stopScanAnimation()
        overlayView.onFrameChanged = null
        runCatching { cameraProvider?.unbindAll() }
        boundCamera = null
        cameraProvider = null
        cameraBound = false
        decodeExecutor.shutdownNow()
        rootFrame.removeAllViews()
        val shouldExitProcess = !isChangingConfigurations
        activeActivityCount.decrementAndGet()
        super.onDestroy()
        // 独立 :scanner 进程在扫码结果回传主进程后迅速退出，立即归还全部相机 HAL / GL 显存（守卫快关快开新实例）
        if (shouldExitProcess) {
            Handler(Looper.getMainLooper()).postDelayed({
                if (activeActivityCount.get() == 0) {
                    Process.killProcess(Process.myPid())
                }
            }, 350L)
        }
    }

    private fun configureImmersiveWindow() {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        @Suppress("DEPRECATION")
        window.statusBarColor = Color.TRANSPARENT
        @Suppress("DEPRECATION")
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
            @Suppress("DEPRECATION")
            window.isStatusBarContrastEnforced = false
        }
        WindowInsetsControllerCompat(window, window.decorView).apply {
            isAppearanceLightStatusBars = false
            isAppearanceLightNavigationBars = false
        }
    }

    private fun buildScannerUI() {
        val widthDp = WindowLayout.widthDp(this)
        val heightDp = WindowLayout.heightDp(this)
        // 仅在矮横屏（手机横屏）切右侧竖排操作列；平板横屏纵向充裕，保留底部居中操作栏
        val useSideBar = WindowLayout.useScannerSideBar(widthDp, heightDp)
        val isWideScreen = widthDp >= 600
        val panelMaxWidthPx = if (isWideScreen) WindowLayout.resolvedPxOrMatch(this, 520) else ViewGroup.LayoutParams.MATCH_PARENT

        rootFrame = FrameLayout(this).apply {
            setBackgroundColor(Color.parseColor("#05080F"))
        }

        // 1) 底层全屏 CameraX PreviewView（Camera2 HAL3 硬件加速直出 + 点击对焦 + 双指缩放）
        previewView = PreviewView(this).apply {
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            implementationMode = PreviewView.ImplementationMode.PERFORMANCE
            scaleType = PreviewView.ScaleType.FILL_CENTER
        }
        installCameraGestures(previewView)
        rootFrame.addView(previewView)

        // 2) 同源品牌取景框遮罩与呼吸流光扫描线（含点击对焦圈动效）
        overlayView = ScannerOverlayView(this).apply {
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        }
        rootFrame.addView(overlayView)

        // 3) 顶部半透明渐变保护与导航控制（返回 + 标题 + 手电筒）
        topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP)
            background = android.graphics.drawable.GradientDrawable(
                android.graphics.drawable.GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(Color.parseColor("#9905080F"), Color.TRANSPARENT)
            )
        }

        val backBtn = makeGlassCircleButton(R.drawable.ic_back, getString(R.string.common_back)) { finish() }

        val titleView = TextView(this).apply {
            text = getString(R.string.scanner_title)
            textSize = 17f
            typeface = Typography.mediumBold
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }

        val hasFlash = packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_FLASH)
        torchButton = makeGlassCircleButton(R.drawable.ic_flash_off, getString(R.string.torch)) { toggleTorch() }.apply {
            visibility = if (hasFlash) View.VISIBLE else View.INVISIBLE
        }

        topBar.addView(backBtn)
        topBar.addView(titleView)
        topBar.addView(torchButton)
        rootFrame.addView(topBar)

        // 3.5) 引导提示语：动态锚定在取景框正下方，横屏与竖屏均按取景框实际可用安全区居中不越界
        var latestSafeLeft = 0
        var latestSafeRight = 0
        var latestSafeBottom = 0
        hintLabel = TextView(this).apply {
            text = getString(R.string.scanner_hint)
            textSize = if (useSideBar) 13f else 13.5f
            setTextColor(Color.parseColor("#E0FFFFFF"))
            gravity = Gravity.CENTER
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.START)
        }
        overlayView.onFrameChanged = { rect ->
            val lp = hintLabel.layoutParams as FrameLayout.LayoutParams
            val rightLimit = if (useSideBar) {
                rootFrame.width - maxOf(latestSafeLeft, latestSafeRight) - UiKit.dp(this, 108)
            } else {
                rootFrame.width - latestSafeRight - UiKit.dp(this, 16)
            }
            val leftLimit = if (useSideBar) {
                maxOf(latestSafeLeft, latestSafeRight) + UiKit.dp(this, 16)
            } else {
                latestSafeLeft + UiKit.dp(this, 16)
            }
            val availW = (rightLimit - leftLimit).coerceAtLeast(UiKit.dp(this, 120))
            val targetW = minOf(availW, maxOf(rect.width().toInt() + UiKit.dp(this, 48), UiKit.dp(this, 240)))
            val targetLeft = (rect.centerX() - targetW * 0.5f)
                .toInt()
                .coerceIn(leftLimit, maxOf(leftLimit, rightLimit - targetW))
            val bottomCeiling = if (!useSideBar && bottomBar.top > 0) {
                bottomBar.top - UiKit.dp(this, 36)
            } else {
                rootFrame.height - latestSafeBottom - UiKit.dp(this, 28)
            }
            val rawTop = (rect.bottom + UiKit.dp(this, if (useSideBar) 10 else 20)).toInt()
            val targetTop = if (bottomCeiling > rect.top.toInt()) minOf(rawTop, bottomCeiling) else rawTop
            if (lp.width != targetW || lp.leftMargin != targetLeft || lp.topMargin != targetTop) {
                lp.width = targetW
                lp.leftMargin = targetLeft
                lp.topMargin = targetTop
                hintLabel.layoutParams = lp
            }
        }
        rootFrame.addView(hintLabel)

        // 4) 磨砂双圆操作区：竖屏与平板大屏居中排布于底部，手机矮横屏自动切换为右侧限宽 84dp 垂直操作列
        bottomBar = LinearLayout(this).apply {
            if (useSideBar) {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER
                layoutParams = FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    Gravity.END or Gravity.CENTER_VERTICAL
                )
                background = android.graphics.drawable.GradientDrawable(
                    android.graphics.drawable.GradientDrawable.Orientation.RIGHT_LEFT,
                    intArrayOf(Color.parseColor("#A805080F"), Color.TRANSPARENT)
                )
            } else {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER
                layoutParams = FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    Gravity.BOTTOM
                )
                background = android.graphics.drawable.GradientDrawable(
                    android.graphics.drawable.GradientDrawable.Orientation.BOTTOM_TOP,
                    intArrayOf(Color.parseColor("#B005080F"), Color.TRANSPARENT)
                )
            }
        }
        val actionCircleDp = if (useSideBar) 48 else 52
        val actionSlotWidthDp = if (useSideBar) 80 else if (widthDp < 380) 118 else 132
        val galleryBtn = makeFrostedCircleAction(getString(R.string.pick_from_gallery), R.drawable.ic_image_add, actionCircleDp, actionSlotWidthDp) {
            pickQrImageLauncher.launch("image/*")
        }
        val manualBtn = makeFrostedCircleAction(getString(R.string.manual_input), R.drawable.ic_keyboard, actionCircleDp, actionSlotWidthDp) {
            showManualPanel()
        }
        bottomBar.addView(galleryBtn)
        bottomBar.addView(
            if (useSideBar) UiKit.spaceY(this, 20)
            else UiKit.spaceX(this, if (widthDp < 380) 20 else 40)
        )
        bottomBar.addView(manualBtn)
        rootFrame.addView(bottomBar)

        // 4.5) 独立错误/提示条：圆角浮条 + 关闭钮，与 hintLabel 解耦，大屏限宽居中、横屏避开右侧栏
        errorLabel = TextView(this).apply {
            textSize = 13.5f
            setTextColor(Color.WHITE)
            gravity = Gravity.START
            setLineSpacing(UiKit.dpF(this@QRScannerActivity, 3f), 1f)
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = UiKit.dp(this@QRScannerActivity, 8)
            }
        }
        val errorCloseBtn = UiKit.makeCircleIconButton(
            this,
            iconRes = R.drawable.ic_close,
            contentDesc = getString(R.string.common_close),
            sizeDp = 28,
            iconSizeDp = 14,
            fillColor = Color.parseColor("#24FFFFFF"),
            tintColor = Color.WHITE
        ) { clearError() }
        val errorTopRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
            addView(errorLabel)
            addView(errorCloseBtn)
        }
        errorActionBtn = UiKit.makeActionButton(
            this,
            label = getString(R.string.retry),
            primary = true,
            heightDp = 40,
            cornerDp = 12f
        ) { errorAction?.invoke() }.apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = UiKit.dp(this@QRScannerActivity, 10)
                gravity = Gravity.CENTER_HORIZONTAL
            }
        }
        errorActionLabel = (0 until errorActionBtn.childCount)
            .map { errorActionBtn.getChildAt(it) }
            .firstOrNull { it is TextView } as? TextView
        errorBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = UiKit.roundedBg(
                this@QRScannerActivity,
                UiKit.color(this@QRScannerActivity, R.color.scrim_notice),
                16f,
                strokeWidthPx = maxOf(1, UiKit.dp(this@QRScannerActivity, 1)),
                strokeColor = Color.parseColor("#28FFFFFF")
            )
            setPadding(
                UiKit.dp(this@QRScannerActivity, 16),
                UiKit.dp(this@QRScannerActivity, 12),
                UiKit.dp(this@QRScannerActivity, 12),
                UiKit.dp(this@QRScannerActivity, 12)
            )
            layoutParams = FrameLayout.LayoutParams(
                if (isWideScreen && !useSideBar) panelMaxWidthPx else ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.TOP or Gravity.CENTER_HORIZONTAL
            ).apply {
                topMargin = UiKit.dp(this@QRScannerActivity, 64)
                marginStart = UiKit.dp(this@QRScannerActivity, 16)
                marginEnd = UiKit.dp(this@QRScannerActivity, 16)
            }
            addView(errorTopRow)
            addView(errorActionBtn)
            visibility = View.GONE
        }
        rootFrame.addView(errorBox)

        // 5) 未授予相机权限时的优雅占位面板（支持滚动与大屏限宽居中）
        permissionContent = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(
                panelMaxWidthPx,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER
            )
        }
        permissionContent.addView(TextView(this).apply {
            text = getString(R.string.cam_perm_title)
            textSize = 17f
            typeface = Typography.mediumBold
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
        })
        permissionContent.addView(TextView(this).apply {
            text = getString(R.string.cam_perm_desc)
            textSize = 13.5f
            setTextColor(Color.parseColor("#94A3B8"))
            gravity = Gravity.CENTER
            setPadding(0, UiKit.dp(this@QRScannerActivity, 8), 0, UiKit.dp(this@QRScannerActivity, 20))
        })
        permissionContent.addView(
            UiKit.makeActionButton(this, label = getString(R.string.cam_perm_go), primary = true, heightDp = 46, cornerDp = 14f) {
                val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null))
                runCatching { startActivity(intent) }
            }.apply {
                layoutParams = LinearLayout.LayoutParams(
                    minOf(
                        UiKit.dp(this@QRScannerActivity, 260),
                        maxOf(UiKit.dp(this@QRScannerActivity, 180), resources.displayMetrics.widthPixels - UiKit.dp(this@QRScannerActivity, 64))
                    ),
                    ViewGroup.LayoutParams.WRAP_CONTENT
                )
            }
        )
        permissionBox = ScrollView(this).apply {
            isFillViewport = true
            isVerticalScrollBarEnabled = false
            setBackgroundColor(UiKit.color(this@QRScannerActivity, R.color.scrim_heavy))
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            addView(permissionContent)
            visibility = View.GONE
        }
        rootFrame.addView(permissionBox)
        // 确保顶部控制栏位于底/侧栏之上，防止横屏右侧渐变层覆盖手电筒点击区域
        bottomBar.bringToFront()
        topBar.bringToFront()
        errorBox.bringToFront()

        // 5.5) 页内手动输入面板：不再 setResult + finish 中转，失败时原地给出原因
        manualErrorLabel = TextView(this).apply {
            textSize = 12.5f
            setTextColor(Color.parseColor("#FCA5A5"))
            setPadding(0, UiKit.dp(this@QRScannerActivity, 8), 0, 0)
            visibility = View.GONE
        }
        fun manualInputBg(focused: Boolean) = UiKit.roundedBg(
            this@QRScannerActivity,
            Color.parseColor("#1FFFFFFF"),
            14f,
            strokeWidthPx = maxOf(1, UiKit.dp(this@QRScannerActivity, if (focused) 2 else 1)),
            strokeColor = if (focused) UiKit.color(this@QRScannerActivity, R.color.brand_accent) else Color.parseColor("#33FFFFFF")
        )
        manualInput = object : androidx.appcompat.widget.AppCompatEditText(this) {
            override fun onTouchEvent(event: MotionEvent): Boolean {
                if (canScrollVertically(-1) || canScrollVertically(1)) {
                    parent?.requestDisallowInterceptTouchEvent(true)
                    if (event.actionMasked == MotionEvent.ACTION_UP || event.actionMasked == MotionEvent.ACTION_CANCEL) {
                        parent?.requestDisallowInterceptTouchEvent(false)
                    }
                }
                return super.onTouchEvent(event)
            }
        }.apply {
            hint = getString(R.string.manual_paste_hint)
            setHintTextColor(Color.parseColor("#94A3B8"))
            setTextColor(Color.WHITE)
            textSize = 14.5f
            maxLines = 4
            minLines = 3
            gravity = Gravity.TOP or Gravity.START
            setPadding(
                UiKit.dp(this@QRScannerActivity, 14),
                UiKit.dp(this@QRScannerActivity, 12),
                UiKit.dp(this@QRScannerActivity, 14),
                UiKit.dp(this@QRScannerActivity, 12)
            )
            background = manualInputBg(focused = false)
            setOnFocusChangeListener { _, hasFocus ->
                background = manualInputBg(focused = hasFocus)
            }
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
                override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
                override fun afterTextChanged(s: Editable?) {
                    if (manualErrorLabel.visibility == View.VISIBLE) {
                        manualErrorLabel.visibility = View.GONE
                    }
                }
            })
        }
        val manualBtnRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, UiKit.dp(this@QRScannerActivity, 16), 0, 0)
        }
        manualBtnRow.addView(
            UiKit.makeActionButton(
                this,
                label = getString(R.string.common_cancel),
                primary = false,
                heightDp = 44,
                cornerDp = 13f,
                onScrim = true
            ) {
                hideManualPanel()
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f).apply {
                    marginEnd = UiKit.dp(this@QRScannerActivity, 10)
                }
            }
        )
        manualBtnRow.addView(
            UiKit.makeActionButton(this, label = getString(R.string.connect), primary = true, heightDp = 44, cornerDp = 13f) {
                submitManualInput()
            }.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1.3f) }
        )
        val manualHeaderRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(TextView(this@QRScannerActivity).apply {
                text = getString(R.string.manual_panel_title)
                textSize = 18f
                typeface = Typography.mediumBold
                setTextColor(Color.WHITE)
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                    marginEnd = UiKit.dp(this@QRScannerActivity, 10)
                }
            })
            addView(
                UiKit.makeCircleIconButton(
                    this@QRScannerActivity,
                    iconRes = R.drawable.ic_close,
                    contentDesc = getString(R.string.common_close),
                    sizeDp = 36,
                    iconSizeDp = 17,
                    fillColor = UiKit.color(this@QRScannerActivity, R.color.on_scrim_fill),
                    tintColor = Color.WHITE
                ) { hideManualPanel() }
            )
        }
        manualContent = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(
                UiKit.dp(this@QRScannerActivity, 22),
                UiKit.dp(this@QRScannerActivity, 28),
                UiKit.dp(this@QRScannerActivity, 22),
                UiKit.dp(this@QRScannerActivity, 28)
            )
            layoutParams = FrameLayout.LayoutParams(
                panelMaxWidthPx,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                if (isWideScreen && !useSideBar) Gravity.CENTER else Gravity.CENTER_HORIZONTAL
            )
            addView(manualHeaderRow)
            addView(TextView(this@QRScannerActivity).apply {
                text = getString(R.string.manual_panel_desc)
                textSize = 13f
                setLineSpacing(UiKit.dpF(this@QRScannerActivity, 3f), 1f)
                setTextColor(Color.parseColor("#94A3B8"))
                setPadding(0, UiKit.dp(this@QRScannerActivity, 6), 0, UiKit.dp(this@QRScannerActivity, 16))
            })
            addView(manualInput)
            addView(manualErrorLabel)
            addView(manualBtnRow)
        }
        manualBox = ScrollView(this).apply {
            isClickable = true
            isFocusable = true
            isFillViewport = true
            isVerticalScrollBarEnabled = false
            setBackgroundColor(UiKit.color(this@QRScannerActivity, R.color.scrim_heavy))
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
            addView(manualContent)
            visibility = View.GONE
        }
        rootFrame.addView(manualBox)
        manualBox.bringToFront()

        // 6) Edge-to-Edge 安全区精准分发
        var latestSysTop = 0
        fun syncErrorBoxTopMargin() {
            val errLp = errorBox.layoutParams as FrameLayout.LayoutParams
            val fallbackTop = latestSysTop + UiKit.dp(this, if (useSideBar) 60 else 68)
            val targetErrTop = maxOf(topBar.bottom, fallbackTop)
            if (errLp.topMargin != targetErrTop) {
                errLp.topMargin = targetErrTop
                errorBox.layoutParams = errLp
            }
        }
        topBar.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> syncErrorBoxTopMargin() }

        ViewCompat.setOnApplyWindowInsetsListener(rootFrame) { _, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            val ime = insets.getInsets(WindowInsetsCompat.Type.ime())
            latestSysTop = sys.top
            latestSafeLeft = sys.left
            latestSafeRight = sys.right
            latestSafeBottom = sys.bottom
            val symmetricSide = if (useSideBar) maxOf(sys.left, sys.right) else 0
            topBar.setPadding(
                UiKit.dp(this, 16) + if (useSideBar) symmetricSide else sys.left,
                UiKit.dp(this, if (useSideBar) 10 else 12) + sys.top,
                UiKit.dp(this, 16) + if (useSideBar) symmetricSide else sys.right,
                UiKit.dp(this, if (useSideBar) 10 else 16)
            )
            syncErrorBoxTopMargin()
            val landscapeRightReserve = if (useSideBar) symmetricSide + UiKit.dp(this, 108) else sys.right
            val errLp = errorBox.layoutParams as FrameLayout.LayoutParams
            val targetStartMargin = if (useSideBar) symmetricSide + UiKit.dp(this, 16) else sys.left + UiKit.dp(this, 16)
            val targetEndMargin = if (useSideBar) landscapeRightReserve + UiKit.dp(this, 10) else sys.right + UiKit.dp(this, 16)
            if (errLp.marginStart != targetStartMargin || errLp.marginEnd != targetEndMargin) {
                errLp.marginStart = targetStartMargin
                errLp.marginEnd = targetEndMargin
                errorBox.layoutParams = errLp
            }
            permissionContent.setPadding(
                UiKit.dp(this, 32) + if (useSideBar) symmetricSide else sys.left,
                UiKit.dp(this, 68) + sys.top,
                UiKit.dp(this, 32) + landscapeRightReserve,
                UiKit.dp(this, if (useSideBar) 24 else 112) + sys.bottom
            )
            manualContent.setPadding(
                UiKit.dp(this, 22) + sys.left,
                UiKit.dp(this, 24) + sys.top,
                UiKit.dp(this, 22) + sys.right,
                maxOf(sys.bottom, ime.bottom) + UiKit.dp(this, 28)
            )
            if (useSideBar) {
                bottomBar.setPadding(
                    UiKit.dp(this, 14),
                    sys.top + UiKit.dp(this, 62),
                    symmetricSide + UiKit.dp(this, 10),
                    maxOf(sys.bottom, UiKit.dp(this, 12)) + UiKit.dp(this, 12)
                )
            } else {
                bottomBar.setPadding(
                    UiKit.dp(this, 16) + sys.left,
                    UiKit.dp(this, 16),
                    UiKit.dp(this, 16) + sys.right,
                    maxOf(sys.bottom + UiKit.dp(this, 22), UiKit.dp(this, 38))
                )
            }
            overlayView.updateSafeInsets(sys.top, sys.bottom, sys.left, sys.right)
            insets
        }

        setContentView(rootFrame)
    }

    @android.annotation.SuppressLint("ClickableViewAccessibility")
    private fun installCameraGestures(targetView: PreviewView) {
        val scaleDetector = ScaleGestureDetector(
            this,
            object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
                override fun onScale(detector: ScaleGestureDetector): Boolean {
                    val cam = boundCamera ?: return false
                    val zoomState = cam.cameraInfo.zoomState.value ?: return false
                    val nextZoom = (zoomState.zoomRatio * detector.scaleFactor)
                        .coerceIn(zoomState.minZoomRatio, zoomState.maxZoomRatio.coerceAtMost(5f))
                    cam.cameraControl.setZoomRatio(nextZoom)
                    return true
                }
            }
        )
        val tapDetector = GestureDetector(
            this,
            object : GestureDetector.SimpleOnGestureListener() {
                override fun onSingleTapUp(e: MotionEvent): Boolean {
                    triggerTapFocus(e.x, e.y)
                    return true
                }
            }
        )
        targetView.setOnTouchListener { _, event ->
            scaleDetector.onTouchEvent(event)
            if (!scaleDetector.isInProgress) {
                tapDetector.onTouchEvent(event)
            }
            true
        }
    }

    private fun startCameraIfNeeded() {
        if (cameraBound || !cameraPermissionGranted || isFinishing || isDestroyed) return
        val providerFuture = ProcessCameraProvider.getInstance(this)
        providerFuture.addListener({
            if (isFinishing || isDestroyed || handledResult.get()) return@addListener
            runCatching {
                val provider = providerFuture.get()
                cameraProvider = provider
                bindCameraUseCases(provider)
                clearError()
            }.onFailure {
                showError(
                    message = getString(R.string.camera_failed),
                    actionLabel = getString(R.string.retry),
                    action = { startCameraIfNeeded() }
                )
            }
        }, ContextCompat.getMainExecutor(this))
    }

    /** 独立错误/提示条：常驻可见并给出下一步动作，不再借用 hintLabel（无相机权限时会被隐藏）。 */
    private fun showError(message: String, actionLabel: String? = null, action: (() -> Unit)? = null) {
        errorLabel.text = message
        errorAction = action
        val hasAction = actionLabel != null && action != null
        errorActionBtn.visibility = if (hasAction) View.VISIBLE else View.GONE
        if (actionLabel != null) errorActionLabel?.text = actionLabel
        errorBox.visibility = View.VISIBLE
    }

    private fun clearError() {
        errorBox.visibility = View.GONE
        errorAction = null
    }

    private fun showManualPanel() {
        manualPanelVisible = true
        if (::manualBackCallback.isInitialized) manualBackCallback.isEnabled = true
        clearError()
        manualErrorLabel.visibility = View.GONE
        manualBox.visibility = View.VISIBLE
        manualBox.bringToFront()
        manualInput.requestFocus()
        manualInput.post {
            val imm = getSystemService(INPUT_METHOD_SERVICE) as? InputMethodManager
            imm?.showSoftInput(manualInput, InputMethodManager.SHOW_IMPLICIT)
        }
    }

    private fun hideManualPanel() {
        manualPanelVisible = false
        if (::manualBackCallback.isInitialized) manualBackCallback.isEnabled = false
        manualBox.visibility = View.GONE
        manualErrorLabel.visibility = View.GONE
        manualInput.clearFocus()
        val imm = getSystemService(INPUT_METHOD_SERVICE) as? InputMethodManager
        imm?.hideSoftInputFromWindow(manualInput.windowToken, 0)
    }

    private fun handleDecodedQr(rawText: String, fromGallery: Boolean) {
        if (isFinishing || isDestroyed || handledResult.get()) return
        if (AnShotCrypto.parsePairingString(rawText) != null) {
            clearError()
            deliverQrResult(rawText)
            return
        }
        val now = SystemClock.elapsedRealtime()
        if (!fromGallery && rawText == lastInvalidQrText && now - lastInvalidQrAtMs < 2000L) {
            return
        }
        lastInvalidQrText = rawText
        lastInvalidQrAtMs = now
        rootFrame.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
        showError(
            message = getString(R.string.scanner_not_pairing_code),
            actionLabel = getString(R.string.manual_input),
            action = { showManualPanel() }
        )
    }

    private fun submitManualInput() {
        val raw = manualInput.text?.toString()?.trim().orEmpty()
        if (raw.isEmpty()) {
            manualErrorLabel.text = getString(R.string.manual_empty)
            manualErrorLabel.visibility = View.VISIBLE
            return
        }
        if (AnShotCrypto.parsePairingString(raw) == null) {
            manualErrorLabel.text = getString(R.string.manual_invalid)
            manualErrorLabel.visibility = View.VISIBLE
            return
        }
        hideManualPanel()
        deliverQrResult(raw)
    }

    private fun bindCameraUseCases(provider: ProcessCameraProvider) {
        val preview = Preview.Builder().build().also {
            it.surfaceProvider = previewView.surfaceProvider
        }

        // 高清 1280×720+ 分析帧：既确保 Mac 高密度二维码像素锐利，又保持毫秒级帧率
        val resSelector = ResolutionSelector.Builder()
            .setResolutionStrategy(
                ResolutionStrategy(
                    Size(1280, 720),
                    ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER
                )
            )
            .build()

        val analysis = ImageAnalysis.Builder()
            .setResolutionSelector(resSelector)
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_YUV_420_888)
            .build()
        analysis.setAnalyzer(decodeExecutor) { imageProxy ->
            analyzeCameraFrame(imageProxy)
        }

        val selector = if (provider.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) {
            CameraSelector.DEFAULT_BACK_CAMERA
        } else {
            CameraSelector.DEFAULT_FRONT_CAMERA
        }

        provider.unbindAll()
        val camera = provider.bindToLifecycle(this, selector, preview, analysis)
        boundCamera = camera
        cameraBound = true

        torchButton.visibility = if (camera.cameraInfo.hasFlashUnit()) View.VISIBLE else View.INVISIBLE

        // 首帧就绪后立即轻触中心对焦，并由 Camera2 AF_MODE_CONTINUOUS_PICTURE 持续追踪焦点
        previewView.postDelayed({
            triggerCenterAutoFocus(showIndicator = false)
        }, 350L)
    }

    private fun triggerTapFocus(x: Float, y: Float) {
        val cam = boundCamera ?: return
        if (previewView.width <= 0 || previewView.height <= 0) return
        lastManualFocusAtMs = System.currentTimeMillis()
        overlayView.showFocusIndicator(x, y)
        previewView.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
        val point = previewView.meteringPointFactory.createPoint(x, y, 0.16f)
        val action = FocusMeteringAction.Builder(point, FocusMeteringAction.FLAG_AF or FocusMeteringAction.FLAG_AE)
            .setAutoCancelDuration(4, TimeUnit.SECONDS)
            .build()
        runCatching { cam.cameraControl.startFocusAndMetering(action) }
    }

    private fun triggerCenterAutoFocus(showIndicator: Boolean) {
        val cam = boundCamera ?: return
        if (previewView.width <= 0 || previewView.height <= 0) return
        val rect = overlayView.currentFrameRect()
        val cx = if (rect.width() > 0f) rect.centerX() else previewView.width * 0.5f
        val cy = if (rect.height() > 0f) rect.centerY() else previewView.height * 0.5f
        if (showIndicator) overlayView.showFocusIndicator(cx, cy)
        val point = previewView.meteringPointFactory.createPoint(cx, cy, 0.22f)
        val action = FocusMeteringAction.Builder(point, FocusMeteringAction.FLAG_AF or FocusMeteringAction.FLAG_AE)
            .setAutoCancelDuration(3, TimeUnit.SECONDS)
            .build()
        runCatching { cam.cameraControl.startFocusAndMetering(action) }
    }

    private fun analyzeCameraFrame(imageProxy: ImageProxy) {
        try {
            if (handledResult.get() || manualPanelVisible) return
            val nowMs = SystemClock.elapsedRealtime()
            if (nowMs - lastAnalyzeAtMs < ANALYZE_MIN_INTERVAL_MS) return
            lastAnalyzeAtMs = nowMs
            val w = imageProxy.width
            val h = imageProxy.height
            if (w <= 0 || h <= 0) return

            val yBytes = extractTightYPlane(imageProxy, w, h) ?: return
            val count = frameCounter++

            // 偶数帧优先裁取中央 80% 方形区域，奇数帧扫全画面；单帧按轮次交替 Binarizer 与反色，降低 ~65% CPU 与 GC
            val decoded = if (count % 2 == 0) {
                val side = (minOf(w, h) * 0.80f).toInt().coerceAtLeast(160).coerceAtMost(minOf(w, h))
                val left = (w - side) / 2
                val top = (h - side) / 2
                decodeFromLuminance(PlanarYUVLuminanceSource(yBytes, w, h, left, top, side, side, false), count)
            } else {
                decodeFromLuminance(PlanarYUVLuminanceSource(yBytes, w, h, 0, 0, w, h, false), count)
            }

            if (!decoded.isNullOrBlank()) {
                val clean = decoded.trim()
                runOnUiThread { handleDecodedQr(clean, fromGallery = false) }
            }
        } catch (_: Throwable) {
            // 单帧异常忽略，继续下一帧解码
        } finally {
            imageProxy.close()
        }
    }

    private fun extractTightYPlane(imageProxy: ImageProxy, w: Int, h: Int): ByteArray? {
        val plane = imageProxy.planes.firstOrNull() ?: return null
        val buffer = plane.buffer
        val rowStride = plane.rowStride
        val pixelStride = plane.pixelStride
        val needed = w * h
        if (reusableYBuffer.size < needed) {
            reusableYBuffer = ByteArray(needed)
        }
        val out = reusableYBuffer
        buffer.rewind()

        if (pixelStride == 1 && rowStride == w) {
            val remaining = buffer.remaining()
            if (remaining < needed) return null
            buffer.get(out, 0, needed)
            return out
        }

        val bufLen = buffer.remaining()
        if (pixelStride == 1) {
            for (row in 0 until h) {
                val srcPos = row * rowStride
                if (srcPos + w > bufLen) break
                buffer.position(srcPos)
                buffer.get(out, row * w, w)
            }
        } else {
            for (row in 0 until h) {
                val rowStart = row * rowStride
                val dstStart = row * w
                for (col in 0 until w) {
                    val idx = rowStart + col * pixelStride
                    if (idx < bufLen) {
                        out[dstStart + col] = buffer.get(idx)
                    }
                }
            }
        }
        return out
    }

    private fun decodeFromLuminance(source: PlanarYUVLuminanceSource, frameIdx: Int): String? {
        val hints = if (frameIdx % 3 == 2) qrHints else qrHintsFast
        val binarizer = if ((frameIdx / 2) % 2 == 0) {
            // HybridBinarizer（局部自适应阈值，适合一般光线与阴影）
            HybridBinarizer(source)
        } else {
            // GlobalHistogramBinarizer（全局直方图，专克高亮电脑屏幕反光与网格摩尔纹）
            GlobalHistogramBinarizer(source)
        }
        return runCatching {
            qrReader.reset()
            qrReader.decode(BinaryBitmap(binarizer), hints).text
        }.getOrNull()
    }

    private fun makeGlassCircleButton(iconRes: Int, contentDesc: String, onClick: () -> Unit): ImageButton =
        ImageButton(this).apply {
            val px = UiKit.dp(this@QRScannerActivity, 40)
            val pad = UiKit.dp(this@QRScannerActivity, 10)
            layoutParams = LinearLayout.LayoutParams(px, px)
            setPadding(pad, pad, pad, pad)
            scaleType = android.widget.ImageView.ScaleType.FIT_CENTER
            setImageResource(iconRes)
            imageTintList = ColorStateList.valueOf(Color.WHITE)
            contentDescription = contentDesc
            background = UiKit.rippleRounded(
                this@QRScannerActivity,
                Color.parseColor("#24FFFFFF"),
                20f,
                strokeWidthPx = maxOf(1, UiKit.dp(this@QRScannerActivity, 1)),
                strokeColor = Color.parseColor("#22FFFFFF"),
                rippleColor = Color.parseColor("#44FFFFFF")
            )
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                onClick()
            }
        }

    private fun makeFrostedCircleAction(
        label: String,
        iconRes: Int,
        circleDp: Int = 52,
        slotWidthDp: Int = 104,
        onClick: () -> Unit
    ): LinearLayout =
        LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                UiKit.dp(this@QRScannerActivity, slotWidthDp),
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
            isClickable = true
            isFocusable = true
            val iconCircle = android.widget.ImageView(this@QRScannerActivity).apply {
                val px = UiKit.dp(this@QRScannerActivity, circleDp)
                val pad = UiKit.dp(this@QRScannerActivity, if (circleDp <= 48) 13 else 15)
                layoutParams = LinearLayout.LayoutParams(px, px).apply {
                    bottomMargin = UiKit.dp(this@QRScannerActivity, 7)
                }
                setPadding(pad, pad, pad, pad)
                setImageResource(iconRes)
                imageTintList = ColorStateList.valueOf(Color.WHITE)
                background = UiKit.rippleRounded(
                    this@QRScannerActivity,
                    Color.parseColor("#26FFFFFF"),
                    circleDp / 2f,
                    strokeWidthPx = maxOf(1, UiKit.dp(this@QRScannerActivity, 1)),
                    strokeColor = Color.parseColor("#24FFFFFF"),
                    rippleColor = Color.parseColor("#44FFFFFF")
                )
            }
            val textView = TextView(this@QRScannerActivity).apply {
                text = label
                textSize = 12f
                typeface = Typography.medium
                setTextColor(Color.parseColor("#E2E8F0"))
                gravity = Gravity.CENTER
                maxLines = 2
                ellipsize = TextUtils.TruncateAt.END
            }
            addView(iconCircle)
            addView(textView)
            setOnClickListener {
                it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                onClick()
            }
        }

    private fun updatePermissionState() {
        permissionBox.visibility = if (cameraPermissionGranted) View.GONE else View.VISIBLE
        overlayView.visibility = if (cameraPermissionGranted) View.VISIBLE else View.INVISIBLE
        hintLabel.visibility = if (cameraPermissionGranted) View.VISIBLE else View.GONE
        if (cameraPermissionGranted && errorBox.visibility == View.VISIBLE && errorAction == null) {
            // 权限刚恢复时清掉「需要相机权限」类提示，避免残留
            clearError()
        }
    }

    private fun toggleTorch() {
        if (!cameraPermissionGranted) return
        val cam = boundCamera ?: return
        torchEnabled = !torchEnabled
        runCatching { cam.cameraControl.enableTorch(torchEnabled) }
        updateTorchButtonAppearance()
    }

    private fun updateTorchButtonAppearance() {
        torchButton.setImageResource(if (torchEnabled) R.drawable.ic_flash_on else R.drawable.ic_flash_off)
        torchButton.background = UiKit.rippleRounded(
            this,
            if (torchEnabled) Color.parseColor("#F0FFFFFF") else Color.parseColor("#24FFFFFF"),
            20f,
            strokeWidthPx = maxOf(1, UiKit.dp(this, 1)),
            strokeColor = if (torchEnabled) Color.TRANSPARENT else Color.parseColor("#22FFFFFF"),
            rippleColor = Color.parseColor("#44FFFFFF")
        )
        torchButton.imageTintList = ColorStateList.valueOf(
            if (torchEnabled) Color.parseColor("#0F172A") else Color.WHITE
        )
    }

    private fun deliverQrResult(rawText: String) {
        if (!handledResult.compareAndSet(false, true)) return
        rootFrame.performHapticFeedback(
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) HapticFeedbackConstants.CONFIRM
            else HapticFeedbackConstants.LONG_PRESS
        )
        setResult(RESULT_OK, Intent().putExtra(EXTRA_QR_RESULT, rawText))
        finish()
    }

    private fun buildGalleryLuminanceSource(uri: Uri): RGBLuminanceSource? {
        val bmp = decodeBitmapForQr(uri) ?: return null
        val w = bmp.width
        val h = bmp.height
        val pixels = IntArray(w * h)
        try {
            bmp.getPixels(pixels, 0, w, 0, 0, w, h)
        } finally {
            // 取完像素后立刻释放 Bitmap，避免解码期间 Bitmap + IntArray + LuminanceSource 三份缓冲同时驻留
            bmp.recycle()
        }
        return RGBLuminanceSource(w, h, pixels)
    }

    private fun decodeQrFromGalleryUri(uri: Uri) {
        showError(getString(R.string.gallery_decoding))
        decodeExecutor.execute {
            val decoded = runCatching {
                val source = buildGalleryLuminanceSource(uri) ?: return@runCatching null
                val reader = QRCodeReader()
                runCatching {
                    reader.decode(BinaryBitmap(HybridBinarizer(source)), qrHints).text
                }.getOrNull() ?: runCatching {
                    reader.reset()
                    reader.decode(BinaryBitmap(GlobalHistogramBinarizer(source)), qrHints).text
                }.getOrNull()
            }.getOrNull()

            runOnUiThread {
                if (isFinishing || isDestroyed) return@runOnUiThread
                if (!decoded.isNullOrBlank()) {
                    handleDecodedQr(decoded.trim(), fromGallery = true)
                } else {
                    showError(
                        message = getString(R.string.gallery_not_found),
                        actionLabel = getString(R.string.gallery_pick_another),
                        action = { pickQrImageLauncher.launch("image/*") }
                    )
                }
            }
        }
    }

    private fun decodeBitmapForQr(uri: Uri): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        while (maxOf(bounds.outWidth / sample, bounds.outHeight / sample) > 1600) {
            sample *= 2
        }
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        return contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, opts) }
    }

    /**
     * 同源品牌光学取景框遮罩视图（纯硬件加速 EVEN_ODD 镂空，零离屏位图）：
     * - 柔和半透明暗幕 + 中央圆角透窗；
     * - 四枚与 anShot 品牌图标同源的圆润天青取景角标；
     * - 柔和极光渐变扫描光带 + 轻点对焦反馈圆环动效。
     */
    private class ScannerOverlayView(context: Context) : View(context) {

        private companion object {
            const val COLOR_TRAIL_CYAN = 0x3E38BDF8
            const val COLOR_LINE_CYAN = 0xCC38BDF8.toInt()
        }

        var onFrameChanged: ((RectF) -> Unit)? = null

        private val scrimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#8C060A12")
            style = Paint.Style.FILL
        }
        private val bracketPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#F5FFFFFF")
            style = Paint.Style.STROKE
            strokeWidth = UiKit.dpF(context, 3.4f)
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
            setShadowLayer(UiKit.dpF(context, 6f), 0f, 0f, Color.parseColor("#5538BDF8"))
        }
        private val focusRingPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#E638BDF8")
            style = Paint.Style.STROKE
            strokeWidth = UiKit.dpF(context, 2f)
        }
        private val scanLinePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
        }
        private val scanTrailPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
        }

        private val padYPx = UiKit.dpF(context, 14f)
        private val insetXPx = UiKit.dpF(context, 10f)
        private val trailHPx = UiKit.dpF(context, 42f)
        private val lineHPx = UiKit.dpF(context, 2.2f)
        private val focusBaseRadiusPx = UiKit.dpF(context, 26f)
        private var cachedTrailDownShader: Shader? = null
        private var cachedTrailUpShader: Shader? = null
        private var cachedScanLineShader: Shader? = null

        private val frameRect = RectF()
        private val scrimPath = Path().apply { fillType = Path.FillType.EVEN_ODD }
        private val clipPath = Path()
        private val bracketPath = Path()
        private var safeTop = 0
        private var safeBottom = 0
        private var safeLeft = 0
        private var safeRight = 0
        private var scanProgress = 0f
        private var movingDown = true
        private var prevProgress = 0f
        private var animator: ValueAnimator? = null

        // 点击对焦视觉波纹状态
        private var focusX = -1f
        private var focusY = -1f
        private var focusAnimProgress = 1f
        private var focusAnimator: ValueAnimator? = null

        fun currentFrameRect(): RectF = RectF(frameRect)

        fun showFocusIndicator(x: Float, y: Float) {
            focusX = x
            focusY = y
            focusAnimator?.cancel()
            focusAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = 680L
                interpolator = DecelerateInterpolator()
                addUpdateListener {
                    focusAnimProgress = it.animatedValue as Float
                    invalidate()
                }
                start()
            }
        }

        fun updateSafeInsets(top: Int, bottom: Int, left: Int, right: Int) {
            if (safeTop == top && safeBottom == bottom && safeLeft == left && safeRight == right) return
            safeTop = top
            safeBottom = bottom
            safeLeft = left
            safeRight = right
            recomputeFrameRect()
            invalidate()
        }

        fun startScanAnimation() {
            if (animator?.isRunning == true) return
            animator = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = 2200L
                repeatMode = ValueAnimator.REVERSE
                repeatCount = ValueAnimator.INFINITE
                interpolator = AccelerateDecelerateInterpolator()
                addUpdateListener {
                    val v = it.animatedValue as Float
                    movingDown = v >= prevProgress
                    prevProgress = v
                    scanProgress = v
                    invalidate()
                }
                start()
            }
        }

        fun stopScanAnimation() {
            animator?.cancel()
            animator = null
            focusAnimator?.cancel()
            focusAnimator = null
        }

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            recomputeFrameRect()
        }

        private fun recomputeFrameRect() {
            if (width <= 0 || height <= 0) return
            val density = resources.displayMetrics.density.coerceAtLeast(1f)
            val widthDp = (width / density).toInt()
            val heightDp = (height / density).toInt()
            val useSideBar = WindowLayout.useScannerSideBar(widthDp, heightDp)
            val isLargeViewport = minOf(widthDp, heightDp) >= 600
            if (useSideBar) {
                val symSide = maxOf(safeLeft, safeRight)
                val leftReserve = symSide + UiKit.dp(context, 48)
                val rightReserve = symSide + UiKit.dp(context, 108)
                val usableW = (width - leftReserve - rightReserve).coerceAtLeast(1)
                val topReserve = safeTop + UiKit.dp(context, 54)
                val bottomReserve = maxOf(safeBottom, UiKit.dp(context, 10)) + UiKit.dp(context, 42)
                val usableH = (height - topReserve - bottomReserve).coerceAtLeast(1)

                val maxSide = UiKit.dpF(context, 240f)
                val minSide = minOf(UiKit.dpF(context, 148f), usableW * 0.72f, usableH * 0.80f)
                    .coerceAtLeast(UiKit.dpF(context, 96f))
                val side = minOf(usableW * 0.56f, usableH * 0.82f, maxSide).coerceAtLeast(minSide)
                val idealCx = width * 0.5f
                val maxSafeCx = width - rightReserve - side * 0.5f - UiKit.dpF(context, 14f)
                val minSafeCx = leftReserve + side * 0.5f
                val cx = idealCx.coerceIn(minOf(minSafeCx, maxSafeCx), maxOf(minSafeCx, maxSafeCx))
                val cy = topReserve + usableH * 0.48f
                frameRect.set(cx - side * 0.5f, cy - side * 0.5f, cx + side * 0.5f, cy + side * 0.5f)
            } else {
                val usableW = (width - safeLeft - safeRight).coerceAtLeast(1)
                val topReserve = safeTop + UiKit.dp(context, 88)
                val bottomReserve = safeBottom + UiKit.dp(context, 188)
                val usableH = (height - topReserve - bottomReserve).coerceAtLeast(1)

                val maxSide = UiKit.dpF(context, if (isLargeViewport) 304f else 264f)
                val minSide = minOf(UiKit.dpF(context, 140f), usableW * 0.68f, usableH * 0.78f)
                    .coerceAtLeast(UiKit.dpF(context, 96f))
                val side = minOf(usableW * 0.68f, usableH * 0.78f, maxSide).coerceAtLeast(minSide)
                val cx = safeLeft + usableW * 0.5f
                val cy = topReserve + usableH * 0.44f
                frameRect.set(cx - side * 0.5f, cy - side * 0.5f, cx + side * 0.5f, cy + side * 0.5f)
            }
            rebuildBracketPath()
            onFrameChanged?.invoke(RectF(frameRect))
        }

        private fun rebuildBracketPath() {
            bracketPath.reset()
            clipPath.reset()
            scrimPath.reset()
            val side = frameRect.width()
            if (side <= 0f) return
            val cr = UiKit.dpF(context, 22f).coerceAtMost(side * 0.22f)
            clipPath.addRoundRect(frameRect, cr, cr, Path.Direction.CW)
            scrimPath.addRect(0f, 0f, width.toFloat(), height.toFloat(), Path.Direction.CW)
            scrimPath.addRoundRect(frameRect, cr, cr, Path.Direction.CW)
            val arm = side * 0.14f

            bracketPath.moveTo(frameRect.left, frameRect.top + cr + arm)
            bracketPath.lineTo(frameRect.left, frameRect.top + cr)
            bracketPath.arcTo(RectF(frameRect.left, frameRect.top, frameRect.left + cr * 2, frameRect.top + cr * 2), 180f, 90f, false)
            bracketPath.lineTo(frameRect.left + cr + arm, frameRect.top)

            bracketPath.moveTo(frameRect.right - cr - arm, frameRect.top)
            bracketPath.lineTo(frameRect.right - cr, frameRect.top)
            bracketPath.arcTo(RectF(frameRect.right - cr * 2, frameRect.top, frameRect.right, frameRect.top + cr * 2), 270f, 90f, false)
            bracketPath.lineTo(frameRect.right, frameRect.top + cr + arm)

            bracketPath.moveTo(frameRect.right, frameRect.bottom - cr - arm)
            bracketPath.lineTo(frameRect.right, frameRect.bottom - cr)
            bracketPath.arcTo(RectF(frameRect.right - cr * 2, frameRect.bottom - cr * 2, frameRect.right, frameRect.bottom), 0f, 90f, false)
            bracketPath.lineTo(frameRect.right - cr - arm, frameRect.bottom)

            bracketPath.moveTo(frameRect.left + cr + arm, frameRect.bottom)
            bracketPath.lineTo(frameRect.left + cr, frameRect.bottom)
            bracketPath.arcTo(RectF(frameRect.left, frameRect.bottom - cr * 2, frameRect.left + cr * 2, frameRect.bottom), 90f, 90f, false)
            bracketPath.lineTo(frameRect.left, frameRect.bottom - cr - arm)

            // 预创建基准坐标 y=0 的原生 Shader，onDraw 仅通过 canvas.translate 平移绘制（60/120fps 零 Native Shader 分配）
            val leftX = frameRect.left + insetXPx
            val rightX = frameRect.right - insetXPx
            val hFadeShader = LinearGradient(
                leftX, 0f, rightX, 0f,
                intArrayOf(Color.TRANSPARENT, Color.WHITE, Color.WHITE, Color.TRANSPARENT),
                floatArrayOf(0f, 0.16f, 0.84f, 1f),
                Shader.TileMode.CLAMP
            )
            cachedTrailDownShader = ComposeShader(
                LinearGradient(0f, -trailHPx, 0f, 0f, intArrayOf(Color.TRANSPARENT, COLOR_TRAIL_CYAN), null, Shader.TileMode.CLAMP),
                hFadeShader,
                PorterDuff.Mode.DST_IN
            )
            cachedTrailUpShader = ComposeShader(
                LinearGradient(0f, 0f, 0f, trailHPx, intArrayOf(COLOR_TRAIL_CYAN, Color.TRANSPARENT), null, Shader.TileMode.CLAMP),
                hFadeShader,
                PorterDuff.Mode.DST_IN
            )
            cachedScanLineShader = LinearGradient(
                leftX, 0f, rightX, 0f,
                intArrayOf(Color.TRANSPARENT, COLOR_LINE_CYAN, Color.WHITE, COLOR_LINE_CYAN, Color.TRANSPARENT),
                floatArrayOf(0f, 0.22f, 0.5f, 0.78f, 1f),
                Shader.TileMode.CLAMP
            )
            scanLinePaint.shader = cachedScanLineShader
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            if (frameRect.width() <= 0f) return

            // 1) 纯硬件加速 EVEN_ODD 镂空深幕遮罩 + 同心圆角透明取景窗
            canvas.drawPath(scrimPath, scrimPaint)

            // 2) 裁剪在取景窗内的极光柔和扫描幕帘 + 流光主线（预建 Shader + canvas.translate 零帧分配）
            val y = frameRect.top + padYPx + (frameRect.height() - padYPx * 2f) * scanProgress
            val leftX = frameRect.left + insetXPx
            val rightX = frameRect.right - insetXPx
            canvas.save()
            canvas.clipPath(clipPath)
            canvas.translate(0f, y)
            if (movingDown) {
                scanTrailPaint.shader = cachedTrailDownShader
                canvas.drawRect(leftX, -trailHPx, rightX, 0f, scanTrailPaint)
            } else {
                scanTrailPaint.shader = cachedTrailUpShader
                canvas.drawRect(leftX, 0f, rightX, trailHPx, scanTrailPaint)
            }
            val halfLine = lineHPx * 0.5f
            canvas.drawRoundRect(leftX, -halfLine, rightX, halfLine, lineHPx, lineHPx, scanLinePaint)
            canvas.restore()

            // 3) 四枚同源圆润取景角标
            canvas.drawPath(bracketPath, bracketPaint)

            // 4) 点击对焦天青指示圈（收缩定焦 + 渐隐）
            if (focusX >= 0f && focusY >= 0f && focusAnimProgress < 1f) {
                val scale = if (focusAnimProgress < 0.35f) {
                    1.38f - (focusAnimProgress / 0.35f) * 0.38f
                } else {
                    1f
                }
                val alpha = if (focusAnimProgress > 0.65f) {
                    ((1f - focusAnimProgress) / 0.35f * 230f).toInt().coerceIn(0, 230)
                } else {
                    230
                }
                focusRingPaint.alpha = alpha
                val radius = focusBaseRadiusPx * scale
                canvas.drawCircle(focusX, focusY, radius, focusRingPaint)
            }
        }
    }
}
