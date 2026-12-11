package com.anshot.sync

import android.graphics.Bitmap
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/**
 * 轻量高清二维码位图生成器（复用项目已有 `com.google.zxing:core`，零新增依赖）：
 *
 * - 屏幕扫码无物理污损，统一采用 L 级纠错（与 macOS `CIQRCodeGenerator` 一致），模块更疏、对焦更快；
 * - 严格按整数倍像素放大绘制并保留充足纯白静区，彻底避免插值发虚；
 * - 内置 4 项轻量缓存与后台异步编码执行器（空闲 15s 自动回收线程），UI 主线程永不卡顿，并在内存紧张时清空缓存。
 */
internal object QRCodeGenerator {

    private const val MAX_CACHE_ENTRIES = 4
    private val cacheLock = Any()
    private val bitmapCache = object : LinkedHashMap<String, Bitmap>(MAX_CACHE_ENTRIES + 1, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Bitmap>?): Boolean =
            size > MAX_CACHE_ENTRIES
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val encodeExecutor = ThreadPoolExecutor(
        1,
        1,
        15L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue()
    ) { r ->
        Thread(r, "anshot-qr-encode").apply { isDaemon = true }
    }.apply { allowCoreThreadTimeOut(true) }

    fun clearCache() {
        synchronized(cacheLock) {
            bitmapCache.clear()
        }
    }

    fun generateBitmap(content: String, sizePx: Int): Bitmap? {
        val trimmed = content.trim()
        if (trimmed.isEmpty() || sizePx < 64) return null
        // 限制最大像素边长至 640px（配合最近邻缩放清晰无锯齿，规避高 DPI 屏幕分配 10MB+ 像素数组）
        val cappedSize = sizePx.coerceAtMost(640)
        val cacheKey = "$cappedSize|$trimmed"
        synchronized(cacheLock) {
            val cached = bitmapCache[cacheKey]
            if (cached != null && !cached.isRecycled) {
                return cached
            }
        }
        val created = runCatching {
            val hints = hashMapOf<EncodeHintType, Any>(
                EncodeHintType.CHARACTER_SET to "UTF-8",
                EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.L,
                EncodeHintType.MARGIN to 0
            )
            val matrix = QRCodeWriter().encode(trimmed, BarcodeFormat.QR_CODE, 0, 0, hints)
            val modW = matrix.width
            val modH = matrix.height
            if (modW <= 0 || modH <= 0) return@runCatching null

            // 预留至少 4 个模块或 6% 边长的纯白静区，确保深色模式下另一台手机极速对焦
            val minPad = maxOf(16, (cappedSize * 0.06f).toInt())
            val available = maxOf(modW, cappedSize - minPad * 2)
            val scale = maxOf(1, available / maxOf(modW, modH))
            val qrDrawW = modW * scale
            val qrDrawH = modH * scale
            val finalSize = maxOf(cappedSize, maxOf(qrDrawW, qrDrawH) + minPad * 2)
            val offsetX = (finalSize - qrDrawW) / 2
            val offsetY = (finalSize - qrDrawH) / 2

            val pixels = IntArray(finalSize * finalSize) { Color.WHITE }
            val black = Color.BLACK
            for (my in 0 until modH) {
                val baseY = offsetY + my * scale
                for (mx in 0 until modW) {
                    if (!matrix.get(mx, my)) continue
                    val baseX = offsetX + mx * scale
                    for (dy in 0 until scale) {
                        val rowOffset = (baseY + dy) * finalSize + baseX
                        for (dx in 0 until scale) {
                            pixels[rowOffset + dx] = black
                        }
                    }
                }
            }
            Bitmap.createBitmap(finalSize, finalSize, Bitmap.Config.RGB_565).apply {
                setPixels(pixels, 0, finalSize, 0, 0, finalSize, finalSize)
            }
        }.getOrNull()
        if (created != null) {
            synchronized(cacheLock) {
                bitmapCache[cacheKey] = created
            }
        }
        return created
    }

    /** 命中内存缓存时主线程零延迟直出；未命中时切后台线程异步生成并回调主线程，彻底消除弹窗打开卡顿。 */
    fun generateBitmapAsync(content: String, sizePx: Int, onResult: (Bitmap?) -> Unit) {
        val trimmed = content.trim()
        if (trimmed.isEmpty() || sizePx < 64) {
            onResult(null)
            return
        }
        val cappedSize = sizePx.coerceAtMost(640)
        val cacheKey = "$cappedSize|$trimmed"
        val hit = synchronized(cacheLock) {
            bitmapCache[cacheKey]?.takeIf { !it.isRecycled }
        }
        if (hit != null) {
            onResult(hit)
            return
        }
        encodeExecutor.execute {
            val bmp = generateBitmap(trimmed, cappedSize)
            mainHandler.post { onResult(bmp) }
        }
    }
}
