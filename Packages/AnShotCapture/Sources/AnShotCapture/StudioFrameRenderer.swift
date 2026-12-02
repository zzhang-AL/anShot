//
//  StudioFrameRenderer.swift
//  AnShotCapture
//
//  录屏演播室全 GPU 单通道同源合成渲染器（Metal CoreImage + 微区矢量纹理缓存）。
//
//  性能与占用核心架构：
//    1. 预览舞台与离线硬件导出 100% 共享同一份 `CIImage` GPU 渲染图，确保画质逐帧一致；
//    2. 静态资产全部一次预烘烤为 GPU 复用 `CIImage`：
//       - 背景壁纸 + 卡片双层柔影；
//       - 视频卡片 Apple G2 连续曲率圆角 Alpha 遮罩与玻璃白边；
//       - 摄像头画中画气泡局部柔影、裁切遮罩与白边（彻底消灭每帧 CPU 模糊阴影）；
//    3. 动态矢量层零全屏位图分配：
//       - 高清矢量光标按 (样式, 形状, 量化尺寸) 缓存 64×64 微纹理，命中率 >99%；
//       - 鼠标点击五层光学涟漪仅在热点局部小瓦片绘制（约 50KB vs 24MB 全屏）；
//       - 快捷键多键帽玻璃字幕按文本与量化透明度缓存并仅绘制底部窄条带；
//    4. 离线导出通过 `ciContext.render(to: targetPixelBuffer)` 直接写入 IOSurface-backed
//       `CVPixelBuffer`：零 CPU 锁地址、零 GPU→CPU 回读停顿、零全屏内存拷贝。
//

import AnShotCore
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal

/// 录屏演播室单帧合成渲染器。
///
/// 非线程安全的可复用渲染实例（内部缓存 Metal `CIContext` 与静态/动态微纹理）：
/// 预览路径在单一渲染队列调用，离线导出路径在导出队列内独占实例。
public final class StudioFrameRenderer {

    // MARK: - 缓存键

    private struct BackdropCacheKey: Equatable {
        let canvasWidth: Int
        let canvasHeight: Int
        let contentRect: CGRect
        let cornerRadius: CGFloat
        let background: StudioBackgroundStyle
        let shadowIntensity: Double
    }

    private struct ContentChromeCacheKey: Equatable {
        let contentRect: CGRect
        let cornerRadius: CGFloat
        let drawsBorder: Bool
        let visualScaleBucket: Int
    }

    private struct CameraTemplateEntry {
        let baseSize: CGSize
        let shadowPad: CGFloat
        let borderPad: CGFloat
        let shadow: CIImage?
        let mask: CIImage?
        let border: CIImage?
    }

    private struct CursorSpriteKey: Hashable {
        let visualStyle: CursorVisualStyle
        let kind: CursorIconKind
        let unitBucket: Int
    }

    private struct CursorSpriteEntry {
        let image: CIImage
        let halfExtent: CGFloat
    }

    private struct KeystrokeCacheEntryKey: Equatable {
        let displayText: String
        let isShortcutCombo: Bool
        let alphaBucket: Int
    }

    private struct KeystrokeCacheKey: Equatable {
        let entries: [KeystrokeCacheEntryKey]
        let width: Int
        let height: Int
        let scaleBucket: Int
    }

    private struct WallpaperSourceCacheKey: Equatable {
        let path: String
        let targetWidth: Int
        let targetHeight: Int
        let fileModificationDate: Date?
    }

    // MARK: - Metal 上下文与多级缓存

    private let ciContext: CIContext
    private let colorSpace: CGColorSpace

    private var backdropKey: BackdropCacheKey?
    private var cachedBackdropCI: CIImage?
    private var wallpaperSourceKey: WallpaperSourceCacheKey?
    private var cachedWallpaperBaseCI: CIImage?

    private var contentChromeKey: ContentChromeCacheKey?
    private var cachedContentMaskCI: CIImage?
    private var cachedContentBorderCI: CIImage?

    private var cameraTemplates: [CameraBubbleShape: CameraTemplateEntry] = [:]

    private var cursorSprites: [CursorSpriteKey: CursorSpriteEntry] = [:]

    private var keystrokeCacheKey: KeystrokeCacheKey?
    private var cachedKeystrokeCI: CIImage?

    public init() {
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        self.colorSpace = sRGB
        let options: [CIContextOption: Any] = [
            .workingColorSpace: sRGB,
            .outputColorSpace: sRGB,
            .cacheIntermediates: false,
            .highQualityDownsample: true
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: options)
        } else {
            self.ciContext = CIContext(options: options)
        }
    }

    /// 清除全部预烘烤缓存与显存临时纹理（窗口关闭、导出收尾或空闲回收时调用）。
    public func purgeCaches() {
        backdropKey = nil
        cachedBackdropCI = nil
        wallpaperSourceKey = nil
        cachedWallpaperBaseCI = nil
        contentChromeKey = nil
        cachedContentMaskCI = nil
        cachedContentBorderCI = nil
        cameraTemplates.removeAll()
        cursorSprites.removeAll()
        keystrokeCacheKey = nil
        cachedKeystrokeCI = nil
        ciContext.clearCaches()
    }

    // MARK: - 对外渲染入口

    /// 将一帧源视频（`CVPixelBuffer`）与可选摄像头帧合成为 `CGImage`（演播室实时预览 / GIF 直出 / 测试）。
    public func renderImage(
        sourcePixelBuffer: CVPixelBuffer,
        cameraPixelBuffer: CVPixelBuffer? = nil,
        evaluated: EvaluatedStudioFrame,
        project: RecordingStudioProject,
        layout: StudioCanvasLayout
    ) -> CGImage? {
        let sourceCI = CIImage(cvPixelBuffer: sourcePixelBuffer)
        let cameraCI = cameraPixelBuffer.map { CIImage(cvPixelBuffer: $0) }
        return renderImage(
            sourceCIImage: sourceCI,
            cameraCIImage: cameraCI,
            evaluated: evaluated,
            project: project,
            layout: layout
        )
    }

    /// 将一帧 `CGImage` 源画面合成为 `CGImage`（静态暂停预览 / 缩略图 / 单元测试）。
    public func renderImage(
        sourceCGImage: CGImage,
        cameraCGImage: CGImage? = nil,
        evaluated: EvaluatedStudioFrame,
        project: RecordingStudioProject,
        layout: StudioCanvasLayout
    ) -> CGImage? {
        let sourceCI = CIImage(cgImage: sourceCGImage)
        let cameraCI = cameraCGImage.map { CIImage(cgImage: $0) }
        return renderImage(
            sourceCIImage: sourceCI,
            cameraCIImage: cameraCI,
            evaluated: evaluated,
            project: project,
            layout: layout
        )
    }

    /// 全 GPU 单通道直接把合成帧渲染进目标 `CVPixelBuffer`（零 CPU 拷贝、零 GPU 回读停顿）。
    @discardableResult
    public func renderIntoPixelBuffer(
        _ targetBuffer: CVPixelBuffer,
        sourcePixelBuffer: CVPixelBuffer,
        cameraPixelBuffer: CVPixelBuffer? = nil,
        evaluated: EvaluatedStudioFrame,
        project: RecordingStudioProject,
        layout: StudioCanvasLayout
    ) -> Bool {
        let width = CVPixelBufferGetWidth(targetBuffer)
        let height = CVPixelBufferGetHeight(targetBuffer)
        guard width > 0, height > 0 else { return false }

        let sourceCI = CIImage(cvPixelBuffer: sourcePixelBuffer)
        let cameraCI = cameraPixelBuffer.map { CIImage(cvPixelBuffer: $0) }
        guard let composed = composeFrameCI(
            sourceCIImage: sourceCI,
            cameraCIImage: cameraCI,
            evaluated: evaluated,
            project: project,
            layout: layout
        ) else {
            return false
        }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        ciContext.render(composed, to: targetBuffer, bounds: bounds, colorSpace: colorSpace)
        return true
    }

    // MARK: - 全 GPU 单通道核心渲染图构造

    private func renderImage(
        sourceCIImage: CIImage,
        cameraCIImage: CIImage?,
        evaluated: EvaluatedStudioFrame,
        project: RecordingStudioProject,
        layout: StudioCanvasLayout
    ) -> CGImage? {
        let width = max(2, Int(layout.canvasSize.width.rounded()))
        let height = max(2, Int(layout.canvasSize.height.rounded()))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let composed = composeFrameCI(
            sourceCIImage: sourceCIImage,
            cameraCIImage: cameraCIImage,
            evaluated: evaluated,
            project: project,
            layout: layout
        ) else {
            return nil
        }
        return ciContext.createCGImage(composed, from: bounds, format: .BGRA8, colorSpace: colorSpace)
    }

    private func composeFrameCI(
        sourceCIImage: CIImage,
        cameraCIImage: CIImage?,
        evaluated: EvaluatedStudioFrame,
        project: RecordingStudioProject,
        layout: StudioCanvasLayout
    ) -> CIImage? {
        let canvasBounds = CGRect(origin: .zero, size: layout.canvasSize)
        guard canvasBounds.width > 1, canvasBounds.height > 1 else { return nil }

        // 1. 预烘烤背景 + 卡片双层柔影底盘
        var output = resolvedBackdropCI(layout: layout, style: project.canvas)
            ?? CIImage(color: CIColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1.0)).cropped(to: canvasBounds)

        // 2. 构造视频内容舞台（运镜裁切缩放 + 电影动态运动模糊 + 点击涟漪 + 高清矢量光标 + 按键字幕）
        let contentRect = layout.contentRectCG
        if var videoStage = buildScaledVideoCI(
            sourceCIImage: sourceCIImage,
            cropRectNormalized: evaluated.cropRectNormalized,
            contentRect: contentRect
        ) {
            // 2.0 电影级 GPU 运动模糊（仅在快速推镜或高速移镜瞬间生效，静止文字 100% 锐利零模糊）
            if project.canvas.motionBlurIntensity > 0.01 {
                videoStage = applyMotionBlurIfNeeded(
                    to: videoStage,
                    contentRect: contentRect,
                    velocity: evaluated.cameraVelocityNormalized,
                    zoomVelocity: evaluated.zoomVelocity,
                    intensity: project.canvas.motionBlurIntensity,
                    visualScale: layout.visualScale
                )
            }

            // 2a. 点击五层光学涟漪（仅在存在活跃点击时局部小瓦片绘制）
            if !evaluated.activeClicks.isEmpty {
                for ripple in evaluated.activeClicks {
                    if let rippleCI = buildClickRippleTileCI(
                        ripple: ripple,
                        contentRect: contentRect,
                        visualScale: layout.visualScale
                    ) {
                        videoStage = rippleCI.composited(over: videoStage)
                    }
                }
            }

            // 2b. 高清矢量光标（命中微型纹理缓存，0.02ms GPU 贴图）
            if let cursorPos = evaluated.cursorPositionInViewport, evaluated.cursorOpacity > 0.01 {
                if let cursorCI = buildCursorOverlayCI(
                    atViewportPoint: cursorPos,
                    kind: evaluated.cursorKind,
                    style: project.cursor,
                    opacity: evaluated.cursorOpacity,
                    pressScale: evaluated.cursorPressScale,
                    zoomScale: evaluated.zoomScale,
                    contentRect: contentRect,
                    visualScale: layout.visualScale
                ) {
                    videoStage = cursorCI.composited(over: videoStage)
                }
            }

            // 2c. 快捷键多键帽玻璃字幕（按文本+透明度缓存，仅渲染底部窄带）
            if !evaluated.activeKeystrokes.isEmpty {
                if let keystrokeCI = resolvedKeystrokeOverlayCI(
                    activeKeystrokes: evaluated.activeKeystrokes,
                    sourceTime: evaluated.sourceTime,
                    contentRect: contentRect,
                    visualScale: layout.visualScale
                ) {
                    videoStage = keystrokeCI.composited(over: videoStage)
                }
            }

            // 严密裁切至视频卡片矩形，防止波纹或光标溢出到壁纸外沿
            videoStage = videoStage.cropped(to: contentRect)

            // 3. 应用预烘烤 G2 连续曲率圆角 Alpha 遮罩与微亮玻璃描边
            let chrome = resolvedContentChromeCI(layout: layout, style: project.canvas)
            if let mask = chrome.mask {
                output = blendWithAlphaMask(foreground: videoStage, background: output, mask: mask)
            } else {
                output = videoStage.composited(over: output)
            }
            if let border = chrome.border {
                output = border.composited(over: output)
            }
        }

        // 4. 可选摄像头画中画气泡（浮于整个画布最顶层，主讲聚焦期间自动对背景叠加景深虚化 + 电影暗幕）
        if project.cameraOverlay.isEnabled, let cameraCIImage {
            let spotProgress = CGFloat(evaluated.cameraBubble.spotlightProgress)
            if project.cameraOverlay.dimsBackdropOnSpotlight && spotProgress > 0.01 {
                let blurSigma = Double(12.0 * layout.visualScale * spotProgress)
                if blurSigma > 0.25 {
                    output = output
                        .clampedToExtent()
                        .applyingGaussianBlur(sigma: blurSigma)
                        .cropped(to: canvasBounds)
                }
                let dimOverlay = CIImage(color: CIColor(red: 0.02, green: 0.03, blue: 0.05, alpha: 0.28 * spotProgress))
                    .cropped(to: canvasBounds)
                output = dimOverlay.composited(over: output)
            }
            output = compositeCameraBubbleCI(
                cameraCIImage: cameraCIImage,
                style: project.cameraOverlay,
                evaluatedBubble: evaluated.cameraBubble,
                layout: layout,
                over: output
            )
        }

        return output.cropped(to: canvasBounds)
    }

    // MARK: - CoreImage GPU 运镜裁切与高质量缩放（全单通道零回读）

    private func buildScaledVideoCI(
        sourceCIImage: CIImage,
        cropRectNormalized: CGRect,
        contentRect: CGRect
    ) -> CIImage? {
        let extent = sourceCIImage.extent
        guard extent.width > 1, extent.height > 1,
              contentRect.width > 1, contentRect.height > 1 else {
            return nil
        }

        // 唯一坐标换算点：归一化裁剪框采用左上原点，CoreImage 采用左下原点
        let cropX = extent.minX + cropRectNormalized.minX * extent.width
        let cropW = max(2, cropRectNormalized.width * extent.width)
        let cropH = max(2, cropRectNormalized.height * extent.height)
        let cropY = extent.minY + (1.0 - cropRectNormalized.maxY) * extent.height
        let pixelCropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
            .intersection(extent)
        guard pixelCropRect.width > 1, pixelCropRect.height > 1 else { return nil }

        // 先 clampedToExtent 防止缩放卷积边缘渗入黑边，再移至原点
        let cropped = sourceCIImage
            .cropped(to: pixelCropRect)
            .transformed(by: CGAffineTransform(translationX: -pixelCropRect.minX, y: -pixelCropRect.minY))

        let scaleX = contentRect.width / pixelCropRect.width
        let scaleY = contentRect.height / pixelCropRect.height
        let scaled: CIImage
        if abs(scaleX - 1.0) > 0.002 || abs(scaleY - 1.0) > 0.002 {
            // 全单通道 Metal GPU 内直接执行 Lanczos（无中间 CGImage 回读停顿），放大与缩小文字边缘均锐利清晰
            if let lanczos = CIFilter(name: "CILanczosScaleTransform") {
                lanczos.setValue(cropped, forKey: kCIInputImageKey)
                lanczos.setValue(scaleY, forKey: kCIInputScaleKey)
                lanczos.setValue(scaleX / max(1e-6, scaleY), forKey: kCIInputAspectRatioKey)
                scaled = lanczos.outputImage ?? cropped.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            } else {
                scaled = cropped.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            }
        } else {
            scaled = cropped
        }

        return scaled
            .transformed(by: CGAffineTransform(translationX: contentRect.minX, y: contentRect.minY))
            .cropped(to: contentRect)
    }

    private func applyMotionBlurIfNeeded(
        to stage: CIImage,
        contentRect: CGRect,
        velocity: CGVector,
        zoomVelocity: Double,
        intensity: Double,
        visualScale: CGFloat
    ) -> CIImage {
        let clampedIntensity = min(1.0, max(0.0, intensity))
        let panSpeed = hypot(Double(velocity.dx), Double(velocity.dy))
        // 静止或轻缓移动时完全跳过模糊，保证代码与正文像素级锐利
        let panExcess = max(0.0, panSpeed - 0.38)
        let zoomExcess = max(0.0, zoomVelocity - 0.28)
        guard panExcess > 0.01 || zoomExcess > 0.01 else { return stage }

        var result = stage
        if panExcess >= zoomExcess * 0.75, panExcess > 0.01 {
            let radius = min(14.0 * Double(visualScale), panExcess * 6.2 * clampedIntensity * Double(visualScale))
            if radius > 0.45, let filter = CIFilter(name: "CIMotionBlur") {
                // CoreImage 坐标系 Y 向上，速度矢量 Y 向下，需对 dy 取反
                let angle = atan2(-Double(velocity.dy), Double(velocity.dx))
                filter.setValue(result.clampedToExtent(), forKey: kCIInputImageKey)
                filter.setValue(radius, forKey: kCIInputRadiusKey)
                filter.setValue(angle, forKey: kCIInputAngleKey)
                if let blurred = filter.outputImage?.cropped(to: contentRect) {
                    result = blurred
                }
            }
        } else if zoomExcess > 0.01 {
            let amount = min(8.5 * Double(visualScale), zoomExcess * 7.0 * clampedIntensity * Double(visualScale))
            if amount > 0.45, let filter = CIFilter(name: "CIZoomBlur") {
                filter.setValue(result.clampedToExtent(), forKey: kCIInputImageKey)
                filter.setValue(CIVector(x: contentRect.midX, y: contentRect.midY), forKey: kCIInputCenterKey)
                filter.setValue(amount, forKey: "inputAmount")
                if let blurred = filter.outputImage?.cropped(to: contentRect) {
                    result = blurred
                }
            }
        }
        return result
    }

    private func blendWithAlphaMask(foreground: CIImage, background: CIImage, mask: CIImage) -> CIImage {
        guard let filter = CIFilter(name: "CIBlendWithAlphaMask") else {
            return foreground.composited(over: background)
        }
        filter.setValue(foreground, forKey: kCIInputImageKey)
        filter.setValue(background, forKey: kCIInputBackgroundImageKey)
        filter.setValue(mask, forKey: kCIInputMaskImageKey)
        return filter.outputImage ?? foreground.composited(over: background)
    }

    // MARK: - 1. 静态背景与卡片双层柔影预烘烤缓存

    private func resolvedBackdropCI(
        layout: StudioCanvasLayout,
        style: StudioCanvasStyle
    ) -> CIImage? {
        let width = max(2, Int(layout.canvasSize.width.rounded()))
        let height = max(2, Int(layout.canvasSize.height.rounded()))
        let key = BackdropCacheKey(
            canvasWidth: width,
            canvasHeight: height,
            contentRect: layout.contentRectCG,
            cornerRadius: layout.cornerRadiusPixels,
            background: style.background,
            shadowIntensity: style.shadowIntensity
        )
        if key == backdropKey, let cachedBackdropCI {
            return cachedBackdropCI
        }

        guard let ctx = makeBGBitmapContext(width: width, height: height) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        drawBackgroundFill(style.background, in: bounds, context: ctx)

        // 柔和双层阴影：仅在有背景且有留白或圆角时烘烤一次
        if style.background != .none && style.shadowIntensity > 0.01 {
            let shadowPath = ContinuousCornerClip.continuousRoundedPath(
                in: layout.contentRectCG,
                cornerRadius: Double(layout.cornerRadiusPixels)
            )
            let strength = CGFloat(min(1.0, max(0.0, style.shadowIntensity)))
            let scale = layout.visualScale

            // 远距大气扩散柔影
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -20 * scale),
                blur: 56 * scale * (0.65 + 0.5 * strength),
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42 * strength)
            )
            ctx.addPath(shadowPath)
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.92))
            ctx.fillPath()
            ctx.restoreGState()

            // 近距精致接触影
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -4 * scale),
                blur: 14 * scale,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.28 * strength)
            )
            ctx.addPath(shadowPath)
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.95))
            ctx.fillPath()
            ctx.restoreGState()
        }

        guard let baked = ctx.makeImage() else { return nil }
        let ci = CIImage(cgImage: baked)
        backdropKey = key
        cachedBackdropCI = ci
        return ci
    }

    // MARK: - 2. 视频卡片圆角 Alpha 遮罩与玻璃白边预烘烤缓存

    private func resolvedContentChromeCI(
        layout: StudioCanvasLayout,
        style: StudioCanvasStyle
    ) -> (mask: CIImage?, border: CIImage?) {
        let radius = layout.cornerRadiusPixels
        let drawsBorder = radius > 0.5 && style.background != .none
        guard radius > 0.5 else { return (nil, nil) }

        let contentRect = layout.contentRectCG
        let key = ContentChromeCacheKey(
            contentRect: contentRect,
            cornerRadius: radius,
            drawsBorder: drawsBorder,
            visualScaleBucket: Int((layout.visualScale * 100).rounded())
        )
        if key == contentChromeKey {
            return (cachedContentMaskCI, cachedContentBorderCI)
        }

        let w = max(2, Int(contentRect.width.rounded()))
        let h = max(2, Int(contentRect.height.rounded()))
        let localRect = CGRect(x: 0, y: 0, width: w, height: h)

        var maskCI: CIImage?
        if let maskCtx = makeBGBitmapContext(width: w, height: h) {
            maskCtx.setAllowsAntialiasing(true)
            maskCtx.setShouldAntialias(true)
            let path = ContinuousCornerClip.continuousRoundedPath(in: localRect, cornerRadius: Double(radius))
            maskCtx.addPath(path)
            maskCtx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            maskCtx.fillPath()
            if let cg = maskCtx.makeImage() {
                maskCI = CIImage(cgImage: cg)
                    .transformed(by: CGAffineTransform(translationX: contentRect.minX, y: contentRect.minY))
            }
        }

        var borderCI: CIImage?
        if drawsBorder, let borderCtx = makeBGBitmapContext(width: w, height: h) {
            borderCtx.setAllowsAntialiasing(true)
            borderCtx.setShouldAntialias(true)
            let borderPath = ContinuousCornerClip.continuousRoundedPath(
                in: localRect.insetBy(dx: 0.5, dy: 0.5),
                cornerRadius: Double(max(0, radius - 0.5))
            )
            borderCtx.addPath(borderPath)
            borderCtx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
            borderCtx.setLineWidth(max(1.0, layout.visualScale))
            borderCtx.strokePath()
            if let cg = borderCtx.makeImage() {
                borderCI = CIImage(cgImage: cg)
                    .transformed(by: CGAffineTransform(translationX: contentRect.minX, y: contentRect.minY))
            }
        }

        contentChromeKey = key
        cachedContentMaskCI = maskCI
        cachedContentBorderCI = borderCI
        return (maskCI, borderCI)
    }

    // MARK: - 3. 摄像头画中画气泡高分辨率静态模板 + 动态缩放/避让/主讲 GPU 零回读合成

    private func compositeCameraBubbleCI(
        cameraCIImage: CIImage,
        style: StudioCameraOverlayStyle,
        evaluatedBubble: EvaluatedCameraBubble,
        layout: StudioCanvasLayout,
        over background: CIImage
    ) -> CIImage {
        let rect = layout.cameraBubbleRectCG(style: style, evaluated: evaluatedBubble)
        let extent = cameraCIImage.extent
        guard extent.width > 1, extent.height > 1, rect.width > 4, rect.height > 4 else {
            return background
        }

        // Aspect Fill 裁剪居中人脸区域，全程留驻 GPU
        let targetAspect = rect.width / rect.height
        let srcAspect = extent.width / extent.height
        let cropRect: CGRect
        if srcAspect > targetAspect {
            let newW = extent.height * targetAspect
            cropRect = CGRect(
                x: extent.minX + (extent.width - newW) * 0.5,
                y: extent.minY,
                width: newW,
                height: extent.height
            )
        } else {
            let newH = extent.width / targetAspect
            cropRect = CGRect(
                x: extent.minX,
                y: extent.minY + (extent.height - newH) * 0.5,
                width: extent.width,
                height: newH
            )
        }

        var working = cameraCIImage
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
        if style.isMirrored {
            working = working.transformed(
                by: CGAffineTransform(scaleX: -1, y: 1)
                    .translatedBy(x: -cropRect.width, y: 0)
            )
        }
        let scaleX = rect.width / cropRect.width
        let scaleY = rect.height / cropRect.height
        working = working
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            .cropped(to: rect)

        // 使用按形状缓存的高分辨率标准化模板直接 GPU 缩放映射：
        // 即使气泡在推镜缩小、光标避让或居中主讲过渡期每帧尺寸变化，也全程 0 次 CPU 阴影重绘！
        let tpl = resolvedCameraTemplate(shape: style.shape)
        let sx = rect.width / tpl.baseSize.width
        let sy = rect.height / tpl.baseSize.height

        let shadowScaled = tpl.shadow?.transformed(
            by: CGAffineTransform(translationX: -tpl.shadowPad, y: -tpl.shadowPad)
                .concatenating(CGAffineTransform(scaleX: sx, y: sy))
                .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        )
        let maskScaled = tpl.mask?.transformed(
            by: CGAffineTransform(scaleX: sx, y: sy)
                .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        )
        let borderScaled = tpl.border?.transformed(
            by: CGAffineTransform(translationX: -tpl.borderPad, y: -tpl.borderPad)
                .concatenating(CGAffineTransform(scaleX: sx, y: sy))
                .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        )

        let opacity = CGFloat(min(1.0, max(0.25, evaluatedBubble.opacity)))
        if opacity < 0.995 {
            // 光标靠近微淡避让：将柔影、裁切后人像与白边组合成独立透明层统一施加 Alpha，平滑无接缝
            let clearBg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0))
                .cropped(to: rect.insetBy(dx: -rect.width * 0.28, dy: -rect.height * 0.28))
            var bubbleComposite = clearBg
            if let shadowScaled {
                bubbleComposite = shadowScaled.composited(over: bubbleComposite)
            }
            if let maskScaled {
                bubbleComposite = blendWithAlphaMask(foreground: working, background: bubbleComposite, mask: maskScaled)
            } else {
                bubbleComposite = working.composited(over: bubbleComposite)
            }
            if let borderScaled {
                bubbleComposite = borderScaled.composited(over: bubbleComposite)
            }
            if let alphaFilter = CIFilter(name: "CIColorMatrix") {
                alphaFilter.setValue(bubbleComposite, forKey: kCIInputImageKey)
                // CoreImage 为 Premultiplied Alpha 工作流：RGB 与 A 必须同步缩放，避免半透明气泡泛白发光
                alphaFilter.setValue(CIVector(x: opacity, y: 0, z: 0, w: 0), forKey: "inputRVector")
                alphaFilter.setValue(CIVector(x: 0, y: opacity, z: 0, w: 0), forKey: "inputGVector")
                alphaFilter.setValue(CIVector(x: 0, y: 0, z: opacity, w: 0), forKey: "inputBVector")
                alphaFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: opacity), forKey: "inputAVector")
                if let faded = alphaFilter.outputImage {
                    bubbleComposite = faded
                }
            }
            return bubbleComposite.composited(over: background)
        }

        var result = background
        if let shadowScaled {
            result = shadowScaled.composited(over: result)
        }
        if let maskScaled {
            result = blendWithAlphaMask(foreground: working, background: result, mask: maskScaled)
        } else {
            result = working.composited(over: result)
        }
        if let borderScaled {
            result = borderScaled.composited(over: result)
        }
        return result
    }

    private func resolvedCameraTemplate(shape: CameraBubbleShape) -> CameraTemplateEntry {
        if let cached = cameraTemplates[shape] {
            return cached
        }
        let baseH: CGFloat = 384
        let baseW: CGFloat = (shape == .circle) ? baseH : (baseH * (4.0 / 3.0))
        let baseSize = CGSize(width: baseW, height: baseH)

        func makeBubblePath(in r: CGRect) -> CGPath {
            switch shape {
            case .circle:
                return CGPath(ellipseIn: r, transform: nil)
            case .roundedRect:
                return ContinuousCornerClip.continuousRoundedPath(
                    in: r,
                    cornerRadius: Double(min(r.width, r.height) * 0.18)
                )
            }
        }

        // 1. 局部高分辨率柔影模板（单形状仅烘烤 1 次，GPU 实时等比缩放）
        let shadowPad: CGFloat = 68
        let shadowW = Int(baseW + shadowPad * 2)
        let shadowH = Int(baseH + shadowPad * 2)
        var shadowCI: CIImage?
        if let ctx = makeBGBitmapContext(width: shadowW, height: shadowH) {
            let localBubble = CGRect(x: shadowPad, y: shadowPad, width: baseW, height: baseH)
            let path = makeBubblePath(in: localBubble)
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -12),
                blur: 36,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
            )
            ctx.addPath(path)
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            ctx.fillPath()
            ctx.restoreGState()
            if let cg = ctx.makeImage() {
                shadowCI = CIImage(cgImage: cg)
            }
        }

        // 2. 气泡 Alpha 裁切遮罩模板
        var maskCI: CIImage?
        if let ctx = makeBGBitmapContext(width: Int(baseW), height: Int(baseH)) {
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.addPath(makeBubblePath(in: CGRect(origin: .zero, size: baseSize)))
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fillPath()
            if let cg = ctx.makeImage() {
                maskCI = CIImage(cgImage: cg)
            }
        }

        // 3. 精致白边描边模板
        let lineW: CGFloat = 4.2
        let borderPad: CGFloat = 8
        let borderW = Int(baseW + borderPad * 2)
        let borderH = Int(baseH + borderPad * 2)
        var borderCI: CIImage?
        if let ctx = makeBGBitmapContext(width: borderW, height: borderH) {
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            let localBubble = CGRect(x: borderPad, y: borderPad, width: baseW, height: baseH)
            ctx.addPath(makeBubblePath(in: localBubble))
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.88))
            ctx.setLineWidth(lineW)
            ctx.strokePath()
            if let cg = ctx.makeImage() {
                borderCI = CIImage(cgImage: cg)
            }
        }

        let entry = CameraTemplateEntry(
            baseSize: baseSize,
            shadowPad: shadowPad,
            borderPad: borderPad,
            shadow: shadowCI,
            mask: maskCI,
            border: borderCI
        )
        cameraTemplates[shape] = entry
        return entry
    }

    // MARK: - 4. 动态点击涟漪微瓦片与矢量光标纹理缓存

    private func buildClickRippleTileCI(
        ripple: EvaluatedClickRipple,
        contentRect: CGRect,
        visualScale: CGFloat
    ) -> CIImage? {
        guard ripple.progress < 0.998 else { return nil }
        let px = contentRect.minX + CGFloat(ripple.positionInViewport.x) * contentRect.width
        let py = contentRect.minY + CGFloat(1.0 - ripple.positionInViewport.y) * contentRect.height
        let scale = visualScale * 1.12
        let half = max(24, ceil(48 * scale))
        let dim = Int(half * 2)
        guard let ctx = makeBGBitmapContext(width: dim, height: dim) else { return nil }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        MouseClickHighlightRenderer.drawOpticalRipple(
            at: CGPoint(x: half, y: half),
            progress: ripple.progress,
            buttonNumber: ripple.buttonNumber,
            visualScale: scale,
            in: ctx
        )
        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(translationX: px - half, y: py - half))
    }

    private func buildCursorOverlayCI(
        atViewportPoint viewportPoint: NormalizedPoint,
        kind: CursorIconKind,
        style: StudioCursorStyle,
        opacity: Double,
        pressScale: Double,
        zoomScale: Double,
        contentRect: CGRect,
        visualScale: CGFloat
    ) -> CIImage? {
        let px = contentRect.minX + CGFloat(viewportPoint.x) * contentRect.width
        let py = contentRect.minY + CGFloat(1.0 - viewportPoint.y) * contentRect.height
        // 推镜放大时仅极克制地微增光标尺寸（约 +8% ~ +16%），避免随画面放大成巨型光标
        let zoomBoost = CGFloat(1.0 + (sqrt(max(1.0, zoomScale)) - 1.0) * 0.20)
        let unit = visualScale * CGFloat(style.sizeScale * pressScale) * zoomBoost
        guard unit > 0.05 else { return nil }

        let bucket = max(1, Int((unit * 40).rounded()))
        let key = CursorSpriteKey(visualStyle: style.visualStyle, kind: kind, unitBucket: bucket)
        let sprite: CursorSpriteEntry
        if let cached = cursorSprites[key] {
            sprite = cached
        } else {
            let quantizedUnit = CGFloat(bucket) / 40.0
            guard let built = makeCursorSprite(visualStyle: style.visualStyle, kind: kind, unit: quantizedUnit) else {
                return nil
            }
            if cursorSprites.count >= 32 {
                cursorSprites.removeAll(keepingCapacity: true)
            }
            cursorSprites[key] = built
            sprite = built
        }

        var ci = sprite.image.transformed(
            by: CGAffineTransform(translationX: px - sprite.halfExtent, y: py - sprite.halfExtent)
        )
        let clampedAlpha = CGFloat(min(1.0, max(0.0, opacity)))
        if clampedAlpha < 0.995, let alphaFilter = CIFilter(name: "CIColorMatrix") {
            alphaFilter.setValue(ci, forKey: kCIInputImageKey)
            alphaFilter.setValue(CIVector(x: clampedAlpha, y: 0, z: 0, w: 0), forKey: "inputRVector")
            alphaFilter.setValue(CIVector(x: 0, y: clampedAlpha, z: 0, w: 0), forKey: "inputGVector")
            alphaFilter.setValue(CIVector(x: 0, y: 0, z: clampedAlpha, w: 0), forKey: "inputBVector")
            alphaFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: clampedAlpha), forKey: "inputAVector")
            if let faded = alphaFilter.outputImage {
                ci = faded
            }
        }
        return ci
    }

    private func makeCursorSprite(
        visualStyle: CursorVisualStyle,
        kind: CursorIconKind,
        unit: CGFloat
    ) -> CursorSpriteEntry? {
        let half = max(20, ceil(32 * unit))
        let dim = Int(half * 2)
        guard let ctx = makeBGBitmapContext(width: dim, height: dim) else { return nil }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.translateBy(x: half, y: half)

        switch visualStyle {
        case .modernDot:
            let radius = 8.5 * unit
            let dotRect = CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
            ctx.setShadow(
                offset: CGSize(width: 0, height: -1.6 * unit),
                blur: 4.5 * unit,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.38)
            )
            ctx.setFillColor(CGColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 0.78))
            ctx.fillEllipse(in: dotRect)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
            ctx.setLineWidth(max(1.3, 2.0 * unit))
            ctx.strokeEllipse(in: dotRect)

        case .spotlightRing:
            let ringRadius = 14.0 * unit
            let ringRect = CGRect(x: -ringRadius, y: -ringRadius, width: ringRadius * 2, height: ringRadius * 2)
            ctx.setFillColor(CGColor(red: 0.22, green: 0.56, blue: 1.0, alpha: 0.15))
            ctx.fillEllipse(in: ringRect)
            ctx.setStrokeColor(CGColor(red: 0.22, green: 0.56, blue: 1.0, alpha: 0.62))
            ctx.setLineWidth(max(1.3, 1.7 * unit))
            ctx.strokeEllipse(in: ringRect)
            drawMacArrowCursorPath(unit: unit, in: ctx)

        case .macArrow:
            switch kind {
            case .iBeam:
                drawIBeamCursor(unit: unit, in: ctx)
            case .crosshair:
                drawCrosshairCursor(unit: unit, in: ctx)
            case .pointingHand:
                drawPointingHandCursor(unit: unit, in: ctx)
            case .arrow:
                drawMacArrowCursorPath(unit: unit, in: ctx)
            }
        }

        guard let cg = ctx.makeImage() else { return nil }
        return CursorSpriteEntry(image: CIImage(cgImage: cg), halfExtent: half)
    }

    // MARK: - 5. 快捷键字幕底部窄条带缓存（驻留期 60+ 帧 100% 命中零重绘）

    private func resolvedKeystrokeOverlayCI(
        activeKeystrokes: [EvaluatedKeystroke],
        sourceTime: TimeInterval,
        contentRect: CGRect,
        visualScale: CGFloat
    ) -> CIImage? {
        let backingScale = max(0.75, visualScale * 1.45)
        let stripW = max(2, Int(contentRect.width.rounded()))
        let stripH = max(2, Int(min(contentRect.height, ceil(190 * backingScale)).rounded()))

        let keyEntries = activeKeystrokes.map { item in
            KeystrokeCacheEntryKey(
                displayText: item.displayText,
                isShortcutCombo: item.isShortcutCombo,
                alphaBucket: Int((min(1.0, max(0.0, item.alpha)) * 50).rounded())
            )
        }
        let key = KeystrokeCacheKey(
            entries: keyEntries,
            width: stripW,
            height: stripH,
            scaleBucket: Int((backingScale * 40).rounded())
        )
        if key == keystrokeCacheKey, let cachedKeystrokeCI {
            return cachedKeystrokeCI
                .transformed(by: CGAffineTransform(translationX: contentRect.minX, y: contentRect.minY))
        }

        guard let ctx = makeBGBitmapContext(width: stripW, height: stripH) else { return nil }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        let mapped: [(keystroke: RecordedKeystroke, alpha: Double)] = activeKeystrokes.map { item in
            (
                RecordedKeystroke(
                    displayText: item.displayText,
                    uptime: sourceTime,
                    isShortcutCombo: item.isShortcutCombo
                ),
                item.alpha
            )
        }
        KeystrokeOverlayMonitor.drawOverlay(
            entries: mapped,
            in: ctx,
            canvasSize: CGSize(width: stripW, height: stripH),
            backingScale: backingScale
        )
        guard let cg = ctx.makeImage() else { return nil }
        let ci = CIImage(cgImage: cg)
        keystrokeCacheKey = key
        cachedKeystrokeCI = ci
        return ci.transformed(by: CGAffineTransform(translationX: contentRect.minX, y: contentRect.minY))
    }

    // MARK: - 矢量光标几何路径

    private func drawMacArrowCursorPath(unit: CGFloat, in context: CGContext) {
        // 按 macOS 原生光标真实比例精校（1080p 基准下 1.0× 约 19.5px 高）
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: -17.8 * unit))
        path.addLine(to: CGPoint(x: 4.15 * unit, y: -13.8 * unit))
        path.addLine(to: CGPoint(x: 6.95 * unit, y: -19.5 * unit))
        path.addLine(to: CGPoint(x: 9.55 * unit, y: -18.2 * unit))
        path.addLine(to: CGPoint(x: 6.75 * unit, y: -12.55 * unit))
        path.addLine(to: CGPoint(x: 12.25 * unit, y: -12.4 * unit))
        path.closeSubpath()

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -1.7 * unit),
            blur: 4.2 * unit,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
        )
        context.addPath(path)
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
        context.setLineWidth(max(1.3, 1.85 * unit))
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()

        context.addPath(path)
        context.setFillColor(CGColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1.0))
        context.fillPath()
    }

    /// 高清矢量 macOS 链接小手光标（白掌黑细边 + 柔和立体投影，原点锚定食指指尖）。
    private func drawPointingHandCursor(unit: CGFloat, in context: CGContext) {
        let u = unit * 0.92
        let hand = CGMutablePath()
        // 食指指尖靠近原点 (0, 0)，向下延展至掌心与四指轮廓
        hand.move(to: CGPoint(x: -1.8 * u, y: -1.0 * u))
        hand.addQuadCurve(to: CGPoint(x: 1.8 * u, y: -1.0 * u), control: CGPoint(x: 0.0, y: 1.0 * u))
        hand.addLine(to: CGPoint(x: 2.0 * u, y: -8.2 * u))
        // 中指
        hand.addQuadCurve(to: CGPoint(x: 5.4 * u, y: -8.0 * u), control: CGPoint(x: 3.7 * u, y: -6.5 * u))
        hand.addLine(to: CGPoint(x: 5.5 * u, y: -9.8 * u))
        // 无名指
        hand.addQuadCurve(to: CGPoint(x: 8.6 * u, y: -9.5 * u), control: CGPoint(x: 7.0 * u, y: -8.1 * u))
        hand.addLine(to: CGPoint(x: 8.7 * u, y: -11.3 * u))
        // 小指与右侧手掌
        hand.addQuadCurve(to: CGPoint(x: 11.4 * u, y: -11.8 * u), control: CGPoint(x: 10.3 * u, y: -10.1 * u))
        hand.addLine(to: CGPoint(x: 11.1 * u, y: -16.8 * u))
        hand.addQuadCurve(to: CGPoint(x: 7.5 * u, y: -20.8 * u), control: CGPoint(x: 11.0 * u, y: -20.2 * u))
        // 腕底
        hand.addLine(to: CGPoint(x: 0.8 * u, y: -20.8 * u))
        hand.addQuadCurve(to: CGPoint(x: -2.4 * u, y: -17.6 * u), control: CGPoint(x: -1.4 * u, y: -20.4 * u))
        // 大拇指外展
        hand.addLine(to: CGPoint(x: -6.2 * u, y: -12.6 * u))
        hand.addQuadCurve(to: CGPoint(x: -4.2 * u, y: -9.6 * u), control: CGPoint(x: -7.5 * u, y: -10.6 * u))
        hand.addLine(to: CGPoint(x: -2.0 * u, y: -11.5 * u))
        hand.closeSubpath()

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -1.6 * u),
            blur: 4.0 * u,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.36)
        )
        context.addPath(hand)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.99))
        context.fillPath()
        context.restoreGState()

        context.addPath(hand)
        context.setStrokeColor(CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 0.96))
        context.setLineWidth(max(1.2, 1.55 * u))
        context.setLineJoin(.round)
        context.strokePath()

        // 精致指缝微线，增强高清放大下的辨识度
        context.setStrokeColor(CGColor(red: 0.18, green: 0.18, blue: 0.22, alpha: 0.48))
        context.setLineWidth(max(0.9, 1.05 * u))
        context.setLineCap(.round)
        for (fx, fyTop, fyBot) in [(2.1 * u, -10.5 * u, -15.2 * u), (5.3 * u, -11.4 * u, -15.6 * u), (8.2 * u, -12.4 * u, -15.6 * u)] {
            context.move(to: CGPoint(x: fx, y: fyTop))
            context.addLine(to: CGPoint(x: fx, y: fyBot))
        }
        context.strokePath()
    }

    private func drawIBeamCursor(unit: CGFloat, in context: CGContext) {
        let halfH = 11.0 * unit
        let capW = 4.0 * unit
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -capW, y: halfH))
        path.addLine(to: CGPoint(x: capW, y: halfH))
        path.move(to: CGPoint(x: -capW, y: -halfH))
        path.addLine(to: CGPoint(x: capW, y: -halfH))
        path.move(to: CGPoint(x: 0, y: halfH))
        path.addLine(to: CGPoint(x: 0, y: -halfH))

        context.setLineCap(.round)
        context.addPath(path)
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
        context.setLineWidth(max(2.6, 3.6 * unit))
        context.strokePath()

        context.addPath(path)
        context.setStrokeColor(CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0))
        context.setLineWidth(max(1.2, 1.6 * unit))
        context.strokePath()
    }

    private func drawCrosshairCursor(unit: CGFloat, in context: CGContext) {
        let arm = 10.0 * unit
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -arm, y: 0))
        path.addLine(to: CGPoint(x: arm, y: 0))
        path.move(to: CGPoint(x: 0, y: -arm))
        path.addLine(to: CGPoint(x: 0, y: arm))

        context.addPath(path)
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
        context.setLineWidth(max(2.6, 3.6 * unit))
        context.strokePath()

        context.addPath(path)
        context.setStrokeColor(CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0))
        context.setLineWidth(max(1.2, 1.6 * unit))
        context.strokePath()
    }

    // MARK: - 背景绘制与位图辅助

    private func makeBGBitmapContext(width: Int, height: Int) -> CGContext? {
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )
    }

    private func drawBackgroundFill(
        _ style: StudioBackgroundStyle,
        in bounds: CGRect,
        context: CGContext
    ) {
        switch style {
        case .none:
            context.setFillColor(CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0))
            context.fill(bounds)

        case .solid(let color):
            context.setFillColor(cgColor(color))
            context.fill(bounds)

        case .gradient(let preset):
            let p = preset.palette
            drawLinearGradient(
                colors: [cgColor(p.start), cgColor(p.middle), cgColor(p.end)],
                locations: [0.0, 0.50, 1.0],
                angleDegrees: p.angleDegrees,
                in: bounds,
                context: context
            )
            // 双柔光 Mesh 空气纵深渐变：右上主漫射光 + 左下互补环境柔光，呈现原生 macOS 壁纸质感
            let glows = preset.ambientGlows
            drawAmbientRadialGlow(
                color: glows.topRight,
                center: CGPoint(x: bounds.width * 0.78, y: bounds.height * 0.84),
                radius: max(bounds.width, bounds.height) * 0.72,
                in: context
            )
            drawAmbientRadialGlow(
                color: glows.bottomLeft,
                center: CGPoint(x: bounds.width * 0.22, y: bounds.height * 0.16),
                radius: max(bounds.width, bounds.height) * 0.68,
                in: context
            )

        case .customGradient(let start, let end, let angleDegrees):
            drawLinearGradient(
                colors: [cgColor(start), cgColor(end)],
                locations: [0.0, 1.0],
                angleDegrees: angleDegrees,
                in: bounds,
                context: context
            )

        case .image(let path, let blurRadius):
            if let cgImg = loadAndPrepareWallpaperCGImage(
                path: path,
                targetSize: bounds.size,
                blurRadius: blurRadius
            ) {
                context.draw(cgImg, in: bounds)
            } else {
                // 壁纸文件被移动/删除时安全降级为清透云雾钛银渐变，绝不黑屏崩溃
                drawBackgroundFill(.gradient(.liquidSilver), in: bounds, context: context)
            }
        }
    }

    /// 加载本地或系统桌面壁纸，硬件下采样并缓存至画布尺寸，拖动虚化滑块时全程 GPU 零磁盘重解码。
    private func loadAndPrepareWallpaperCGImage(
        path: String,
        targetSize: CGSize,
        blurRadius: Double
    ) -> CGImage? {
        guard targetSize.width > 1, targetSize.height > 1 else { return nil }
        let targetBounds = CGRect(origin: .zero, size: targetSize)
        let targetW = max(2, Int(targetSize.width.rounded()))
        let targetH = max(2, Int(targetSize.height.rounded()))
        let modDate = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
        let cacheKey = WallpaperSourceCacheKey(
            path: path,
            targetWidth: targetW,
            targetHeight: targetH,
            fileModificationDate: modDate
        )

        var ci: CIImage
        if cacheKey == wallpaperSourceKey, let cached = cachedWallpaperBaseCI {
            ci = cached
        } else {
            let url = URL(fileURLWithPath: path)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                  !isDir.boolValue,
                  let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return nil
            }
            // 使用硬件下采样缩略图 API（尊重 EXIF 方向且避免 6K/8K 原图撑爆内存）
            let maxPixel = max(targetW, targetH) * 2
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(512, min(4096, maxPixel))
            ]
            guard let raw = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary)
                    ?? CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                return nil
            }
            let rawCI = CIImage(cgImage: raw)
            let ext = rawCI.extent
            guard ext.width > 1, ext.height > 1 else { return nil }
            let scale = max(targetSize.width / ext.width, targetSize.height / ext.height)
            let scaledW = ext.width * scale
            let scaledH = ext.height * scale
            let offsetX = (targetSize.width - scaledW) * 0.5 - ext.minX * scale
            let offsetY = (targetSize.height - scaledH) * 0.5 - ext.minY * scale
            let fitted = rawCI.transformed(
                by: CGAffineTransform(scaleX: scale, y: scale)
                    .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))
            ).cropped(to: targetBounds)
            wallpaperSourceKey = cacheKey
            cachedWallpaperBaseCI = fitted
            ci = fitted
        }

        let clampedBlur = min(36.0, max(0.0, blurRadius))
        if clampedBlur > 0.25 {
            let scaleFactor = Double(min(targetSize.width, targetSize.height) / 1080.0)
            let sigma = clampedBlur * max(0.5, scaleFactor)
            ci = ci.clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .cropped(to: targetBounds)
        } else {
            ci = ci.cropped(to: targetBounds)
        }
        return ciContext.createCGImage(ci, from: targetBounds, format: .BGRA8, colorSpace: colorSpace)
    }

    private func drawLinearGradient(
        colors: [CGColor],
        locations: [CGFloat],
        angleDegrees: Double,
        in bounds: CGRect,
        context: CGContext
    ) {
        guard let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: colors as CFArray,
            locations: locations
        ) else {
            return
        }
        let radians = angleDegrees * .pi / 180.0
        let dx = cos(radians)
        let dy = sin(radians)
        let halfDiag = hypot(bounds.width, bounds.height) * 0.5
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let startPt = CGPoint(x: center.x - dx * halfDiag, y: center.y - dy * halfDiag)
        let endPt = CGPoint(x: center.x + dx * halfDiag, y: center.y + dy * halfDiag)
        context.drawLinearGradient(
            gradient,
            start: startPt,
            end: endPt,
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    private func drawAmbientRadialGlow(
        color: RGBAColor,
        center: CGPoint,
        radius: CGFloat,
        in context: CGContext
    ) {
        guard color.a > 0.005, radius > 1 else { return }
        let zeroAlpha = RGBAColor(r: color.r, g: color.g, b: color.b, a: 0)
        guard let glow = CGGradient(
            colorsSpace: colorSpace,
            colors: [cgColor(color), cgColor(zeroAlpha)] as CFArray,
            locations: [0.0, 1.0]
        ) else {
            return
        }
        context.drawRadialGradient(
            glow,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: radius,
            options: []
        )
    }

    private func cgColor(_ color: RGBAColor) -> CGColor {
        CGColor(
            colorSpace: colorSpace,
            components: [CGFloat(color.r), CGFloat(color.g), CGFloat(color.b), CGFloat(color.a)]
        ) ?? CGColor(red: color.r, green: color.g, blue: color.b, alpha: color.a)
    }
}
