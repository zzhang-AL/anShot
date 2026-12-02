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
import android.provider.Settings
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
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.TextView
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
    }

    private lateinit var rootFrame: FrameLayout
    private lateinit var previewView: PreviewView
    private lateinit var overlayView: ScannerOverlayView
    private lateinit var topBar: LinearLayout
    private lateinit var bottomBar: LinearLayout
    private lateinit var hintLabel: TextView
    private lateinit var torchButton: ImageButton
    private lateinit var permissionBox: LinearLayout

    private val mainHandler = Handler(Looper.getMainLooper())
    private val decodeExecutor = Executors.newSingleThreadExecutor()
    private val qrReader = QRCodeReader()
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
    private var reusableYBuffer = ByteArray(0)
    private var lastManualFocusAtMs = 0L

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
        configureImmersiveWindow()
        buildScannerUI()

        cameraPermissionGranted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.CAMERA
        ) == PackageManager.PERMISSION_GRANTED
        updatePermissionState()
        if (!cameraPermissionGranted) {
            cameraPermLauncher.launch(Manifest.permission.CAMERA)
        } else {
            startCameraIfNeeded()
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
        super.onDestroy()
        // 独立 :scanner 进程在扫码结果回传主进程后迅速退出，立即归还全部相机 HAL / GL 显存
        if (shouldExitProcess) {
            Handler(Looper.getMainLooper()).postDelayed({
                Process.killProcess(Process.myPid())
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
        val isLandscape = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE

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

        val backBtn = makeGlassCircleButton(R.drawable.ic_back, "返回") { finish() }

        val titleView = TextView(this).apply {
            text = "扫一扫配对"
            textSize = 17f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }

        val hasFlash = packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_FLASH)
        torchButton = makeGlassCircleButton(R.drawable.ic_flash_off, "手电筒") { toggleTorch() }.apply {
            visibility = if (hasFlash) View.VISIBLE else View.INVISIBLE
        }

        topBar.addView(backBtn)
        topBar.addView(titleView)
        topBar.addView(torchButton)
        rootFrame.addView(topBar)

        // 3.5) 引导提示语：动态锚定在取景框正下方，横屏与竖屏均严格随取景框中心对齐
        hintLabel = TextView(this).apply {
            text = "对准 Mac 二维码 · 轻点对焦，双指可缩放"
            textSize = if (isLandscape) 13f else 13.5f
            setTextColor(Color.parseColor("#E0FFFFFF"))
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP)
            setPadding(UiKit.dp(this@QRScannerActivity, 24), 0, UiKit.dp(this@QRScannerActivity, 24), 0)
        }
        overlayView.onFrameChanged = { rect ->
            val lp = hintLabel.layoutParams as FrameLayout.LayoutParams
            val targetTop = (rect.bottom + UiKit.dp(this, if (isLandscape) 10 else 22)).toInt()
            if (lp.topMargin != targetTop) {
                lp.topMargin = targetTop
                hintLabel.layoutParams = lp
            }
            val rootCenter = rootFrame.width * 0.5f
            hintLabel.translationX = if (rootFrame.width > 0) rect.centerX() - rootCenter else 0f
        }
        rootFrame.addView(hintLabel)

        // 4) 磨砂双圆操作区：竖屏居中排布于底部，横屏自动切换为右侧垂直专业相机操作列
        bottomBar = LinearLayout(this).apply {
            if (isLandscape) {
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
        val actionCircleDp = if (isLandscape) 48 else 52
        val galleryBtn = makeFrostedCircleAction("相册选图", R.drawable.ic_image_add, actionCircleDp) {
            pickQrImageLauncher.launch("image/*")
        }
        val manualBtn = makeFrostedCircleAction("手动输入", R.drawable.ic_keyboard, actionCircleDp) {
            setResult(RESULT_OK, Intent().putExtra(EXTRA_OPEN_MANUAL, true))
            finish()
        }
        bottomBar.addView(galleryBtn)
        bottomBar.addView(if (isLandscape) UiKit.spaceY(this, 24) else UiKit.spaceX(this, 52))
        bottomBar.addView(manualBtn)
        rootFrame.addView(bottomBar)

        // 5) 未授予相机权限时的优雅占位面板
        permissionBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.parseColor("#EB080C14"))
            setPadding(UiKit.dp(this@QRScannerActivity, 32), UiKit.dp(this@QRScannerActivity, 32), UiKit.dp(this@QRScannerActivity, 32), UiKit.dp(this@QRScannerActivity, 32))
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            visibility = View.GONE
        }
        permissionBox.addView(TextView(this).apply {
            text = "需要相机权限以扫描二维码"
            textSize = 17f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
        })
        permissionBox.addView(TextView(this).apply {
            text = "仅用于扫描配对二维码，你也可以直接从相册选择二维码截图或手动输入连接信息。"
            textSize = 13.5f
            setTextColor(Color.parseColor("#94A3B8"))
            gravity = Gravity.CENTER
            setPadding(0, UiKit.dp(this@QRScannerActivity, 8), 0, UiKit.dp(this@QRScannerActivity, 20))
        })
        permissionBox.addView(
            UiKit.makeActionButton(this, label = "前往开启相机权限", primary = true, heightDp = 46, cornerDp = 14f) {
                val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null))
                runCatching { startActivity(intent) }
            }
        )
        rootFrame.addView(permissionBox)
        topBar.bringToFront()
        bottomBar.bringToFront()

        // 6) Edge-to-Edge 安全区精准分发
        ViewCompat.setOnApplyWindowInsetsListener(rootFrame) { _, insets ->
            val sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            val symmetricSide = if (isLandscape) maxOf(sys.left, sys.right) else 0
            topBar.setPadding(
                UiKit.dp(this, 16) + if (isLandscape) symmetricSide else sys.left,
                UiKit.dp(this, if (isLandscape) 10 else 12) + sys.top,
                UiKit.dp(this, 16) + if (isLandscape) symmetricSide else sys.right,
                UiKit.dp(this, if (isLandscape) 10 else 16)
            )
            if (isLandscape) {
                bottomBar.setPadding(
                    UiKit.dp(this, 22),
                    sys.top + UiKit.dp(this, 56),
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
            }.onFailure {
                hintLabel.text = "相机初始化失败，请点击下方「相册选图」或「手动输入」"
            }
        }, ContextCompat.getMainExecutor(this))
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
            if (handledResult.get()) return
            val w = imageProxy.width
            val h = imageProxy.height
            if (w <= 0 || h <= 0) return

            val yBytes = extractTightYPlane(imageProxy, w, h) ?: return
            val count = frameCounter++

            // 偶数帧优先裁取中央 78% 方形区域（排除电脑屏幕周边无关文字干扰），奇数帧扫全画面（斜角/偏心也能秒扫）
            val decoded = if (count % 2 == 0) {
                val side = (minOf(w, h) * 0.80f).toInt().coerceAtLeast(160).coerceAtMost(minOf(w, h))
                val left = (w - side) / 2
                val top = (h - side) / 2
                decodeFromLuminance(PlanarYUVLuminanceSource(yBytes, w, h, left, top, side, side, false))
            } else {
                decodeFromLuminance(PlanarYUVLuminanceSource(yBytes, w, h, 0, 0, w, h, false))
            }

            if (!decoded.isNullOrBlank()) {
                val clean = decoded.trim()
                runOnUiThread { deliverQrResult(clean) }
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

    private fun decodeFromLuminance(source: PlanarYUVLuminanceSource): String? {
        // 1) HybridBinarizer（局部自适应阈值，适合一般光线与阴影）
        runCatching {
            qrReader.reset()
            return qrReader.decode(BinaryBitmap(HybridBinarizer(source)), qrHints).text
        }
        // 2) GlobalHistogramBinarizer（全局直方图，专克高亮电脑屏幕反光与网格摩尔纹）
        runCatching {
            qrReader.reset()
            return qrReader.decode(BinaryBitmap(GlobalHistogramBinarizer(source)), qrHints).text
        }
        return null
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

    private fun makeFrostedCircleAction(label: String, iconRes: Int, circleDp: Int = 52, onClick: () -> Unit): LinearLayout =
        LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
            minimumWidth = UiKit.dp(this@QRScannerActivity, 52)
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
                textSize = 12.5f
                typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
                setTextColor(Color.parseColor("#E2E8F0"))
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

    private fun decodeQrFromGalleryUri(uri: Uri) {
        hintLabel.text = "正在识别相册图片中的二维码…"
        decodeExecutor.execute {
            val decoded = runCatching {
                val bmp = decodeBitmapForQr(uri) ?: return@runCatching null
                try {
                    val w = bmp.width
                    val h = bmp.height
                    val pixels = IntArray(w * h)
                    bmp.getPixels(pixels, 0, w, 0, 0, w, h)
                    val source = RGBLuminanceSource(w, h, pixels)
                    val reader = QRCodeReader()
                    runCatching {
                        reader.decode(BinaryBitmap(HybridBinarizer(source)), qrHints).text
                    }.getOrNull() ?: runCatching {
                        reader.reset()
                        reader.decode(BinaryBitmap(GlobalHistogramBinarizer(source)), qrHints).text
                    }.getOrNull()
                } finally {
                    bmp.recycle()
                }
            }.getOrNull()

            runOnUiThread {
                if (!decoded.isNullOrBlank()) {
                    deliverQrResult(decoded.trim())
                } else {
                    hintLabel.text = "未在所选图片中识别到二维码，请换一张重试"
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
            val isLandscape = width > height
            if (isLandscape) {
                val symSide = maxOf(safeLeft, safeRight)
                val leftReserve = symSide + UiKit.dp(context, 48)
                val rightReserve = symSide + UiKit.dp(context, 92)
                val usableW = (width - leftReserve - rightReserve).coerceAtLeast(1)
                val topReserve = safeTop + UiKit.dp(context, 54)
                val bottomReserve = maxOf(safeBottom, UiKit.dp(context, 10)) + UiKit.dp(context, 42)
                val usableH = (height - topReserve - bottomReserve).coerceAtLeast(1)

                val maxSide = UiKit.dpF(context, 240f)
                val side = minOf(usableW * 0.56f, usableH * 0.84f, maxSide).coerceAtLeast(UiKit.dpF(context, 160f))
                val idealCx = width * 0.5f
                val maxSafeCx = width - rightReserve - side * 0.5f - UiKit.dpF(context, 16f)
                val minSafeCx = leftReserve + side * 0.5f
                val cx = idealCx.coerceIn(minOf(minSafeCx, maxSafeCx), maxOf(minSafeCx, maxSafeCx))
                val cy = topReserve + usableH * 0.48f
                frameRect.set(cx - side * 0.5f, cy - side * 0.5f, cx + side * 0.5f, cy + side * 0.5f)
            } else {
                val usableW = (width - safeLeft - safeRight).coerceAtLeast(1)
                val topReserve = safeTop + UiKit.dp(context, 88)
                val bottomReserve = safeBottom + UiKit.dp(context, 188)
                val usableH = (height - topReserve - bottomReserve).coerceAtLeast(1)

                val maxSide = UiKit.dpF(context, 264f)
                val side = minOf(usableW * 0.68f, usableH * 0.78f, maxSide).coerceAtLeast(UiKit.dpF(context, 148f))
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
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            if (frameRect.width() <= 0f) return

            // 1) 纯硬件加速 EVEN_ODD 镂空深幕遮罩 + 同心圆角透明取景窗
            canvas.drawPath(scrimPath, scrimPaint)

            // 2) 裁剪在取景窗内的极光柔和扫描幕帘 + 流光主线
            val padY = UiKit.dpF(context, 14f)
            val insetX = UiKit.dpF(context, 10f)
            val y = frameRect.top + padY + (frameRect.height() - padY * 2f) * scanProgress
            val trailH = UiKit.dpF(context, 42f)
            val hFadeShader = LinearGradient(
                frameRect.left + insetX, 0f, frameRect.right - insetX, 0f,
                intArrayOf(Color.TRANSPARENT, Color.WHITE, Color.WHITE, Color.TRANSPARENT),
                floatArrayOf(0f, 0.16f, 0.84f, 1f),
                Shader.TileMode.CLAMP
            )
            canvas.save()
            canvas.clipPath(clipPath)
            if (movingDown) {
                val vGrad = LinearGradient(
                    0f, y - trailH, 0f, y,
                    intArrayOf(Color.TRANSPARENT, Color.parseColor("#3E38BDF8")),
                    null, Shader.TileMode.CLAMP
                )
                scanTrailPaint.shader = ComposeShader(vGrad, hFadeShader, PorterDuff.Mode.DST_IN)
                canvas.drawRect(frameRect.left + insetX, y - trailH, frameRect.right - insetX, y, scanTrailPaint)
            } else {
                val vGrad = LinearGradient(
                    0f, y, 0f, y + trailH,
                    intArrayOf(Color.parseColor("#3E38BDF8"), Color.TRANSPARENT),
                    null, Shader.TileMode.CLAMP
                )
                scanTrailPaint.shader = ComposeShader(vGrad, hFadeShader, PorterDuff.Mode.DST_IN)
                canvas.drawRect(frameRect.left + insetX, y, frameRect.right - insetX, y + trailH, scanTrailPaint)
            }
            val lineH = UiKit.dpF(context, 2.2f)
            scanLinePaint.shader = LinearGradient(
                frameRect.left + insetX, y, frameRect.right - insetX, y,
                intArrayOf(Color.TRANSPARENT, Color.parseColor("#CC38BDF8"), Color.WHITE, Color.parseColor("#CC38BDF8"), Color.TRANSPARENT),
                floatArrayOf(0f, 0.22f, 0.5f, 0.78f, 1f),
                Shader.TileMode.CLAMP
            )
            canvas.drawRoundRect(
                frameRect.left + insetX, y - lineH * 0.5f,
                frameRect.right - insetX, y + lineH * 0.5f,
                lineH, lineH, scanLinePaint
            )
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
                val radius = UiKit.dpF(context, 26f) * scale
                canvas.drawCircle(focusX, focusY, radius, focusRingPaint)
            }
        }
    }
}
