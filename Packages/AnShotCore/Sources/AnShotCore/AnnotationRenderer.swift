//
//  AnnotationRenderer.swift
//  AnShotCore
//
//  合成渲染管线。
//
//  契约见 docs/m1-capture/model.md §7：
//  1. 按 selection 裁剪 backdrop → canvas；
//  2. 依 annotations 数组顺序逐个应用（数组索引即 z 序）；
//  3. 马赛克读取 **canvas 的当前像素** 而非原始 backdrop，
//     因此先画的箭头会被后加的马赛克真实覆盖；
//  4. 输出 CGImage，尺寸等于 selection.size。
//
//  覆盖层上的显示渲染与导出时的合成渲染必须调用本文件中的同一实现，
//  差异仅在于目标 CGContext，否则必然出现「屏幕上与导出图不一致」的缺陷。
//

import Accelerate
import CoreGraphics
import CoreText
import Foundation

/// 标注合成渲染器。
public enum AnnotationRenderer {
    /// 渲染管线回退色彩空间（sRGB）。
    private static let fallbackColorSpace = ImageColorSpace.sRGB

    // MARK: - 对外接口

    /// 按选区裁剪底图，并按顺序应用标注，返回合成结果。
    ///
    /// - Parameters:
    ///   - backdrop: 原始底图（冻结帧），坐标为像素。
    ///   - selection: 选区（底图像素坐标，原点左上），会被取整到整数像素。
    ///   - annotations: 标注序列，数组索引即 z 序（索引小者在底层）。
    /// - Returns: 尺寸等于选区像素尺寸的图像；参数非法时返回 `nil`。
    public static func render(
        backdrop: CGImage,
        selection: PixelRect,
        annotations: [Annotation],
        preservesAlpha: Bool = true
    ) -> CGImage? {
        guard let canvas = makeCanvas(backdrop: backdrop, selection: selection) else {
            return nil
        }

        drawBackdrop(backdrop, in: canvas.context, canvas: canvas, preservesAlpha: preservesAlpha)
        applyAnnotations(
            annotations,
            in: canvas.context,
            canvasOrigin: canvas.origin,
            canvasWidth: canvas.width,
            canvasHeight: canvas.height
        )

        return canvas.context.makeImage()
    }

    /// 判断一条标注是否支持在屏幕上下文中直接矢量绘制（不依赖位图 `context.data` 像素读取或全局遮罩协调）。
    ///
    /// 覆盖层实时拖拽新建草稿时，纯矢量标注直接叠加在已缓存的静态底图上，
    /// 彻底避免每帧重新分配并拷贝整张选区原生分辨率位图（全屏 Retina 下每帧可省 20MB+ 内存带宽）。
    public static func supportsDirectVectorOverlay(_ annotation: Annotation) -> Bool {
        switch annotation.kind {
        case .mosaic, .mosaicStroke, .spotlight, .magnifier, .highlight:
            return false
        case .rectangle, .ellipse, .line, .arrow, .text, .numbering, .measure, .freehand, .curvedArrow:
            return true
        }
    }

    /// 在已处于**左上原点底图像素坐标系**的上下文中，直接绘制单条纯矢量标注。
    ///
    /// 与 `render` 内部走同一套 `apply` 实现，确保实时拖拽预览与最终导出像素级一致。
    public static func drawDirectVectorAnnotation(
        _ annotation: Annotation,
        in context: CGContext,
        canvasOrigin: PixelPoint,
        canvasWidth: Int,
        canvasHeight: Int
    ) {
        guard supportsDirectVectorOverlay(annotation), canvasWidth > 0, canvasHeight > 0 else {
            return
        }
        context.saveGState()
        defer { context.restoreGState() }
        apply(
            annotation,
            in: context,
            canvasOrigin: canvasOrigin,
            canvasWidth: canvasWidth,
            canvasHeight: canvasHeight
        )
    }

    /// 在已建立画布坐标系的上下文中，按顺序应用全部标注。
    ///
    /// **仅供 `render` 内部使用，不得对外暴露。**
    ///
    /// 标注应用必须发生在**位图上下文**上：马赛克要直接读写 `context.data`
    /// 来取得已知的 BGRA 存储，而 AppKit 的屏幕上下文不提供这个前提。
    /// 显示侧因此改为调用 `render` 取回一幅原位图、再绘制到视图上
    /// （见 `model.md` §7.2），而不是在自己的上下文里直接画标注。
    ///
    /// - Parameters:
    ///   - annotations: 标注序列，数组索引即 z 序（索引小者在底层）
    ///   - context: 位图上下文，应处于 CoreGraphics 默认状态（原点左下、无变换）
    ///   - canvasOrigin: 画布左上角在底图坐标系中的位置（马赛克寻址需要）
    ///   - canvasWidth: 画布像素宽
    ///   - canvasHeight: 画布像素高（同时决定 y 翻转量）
    private static func applyAnnotations(
        _ annotations: [Annotation],
        in context: CGContext,
        canvasOrigin: PixelPoint,
        canvasWidth: Int,
        canvasHeight: Int
    ) {
        guard !annotations.isEmpty, canvasWidth > 0, canvasHeight > 0 else {
            return
        }

        context.saveGState()
        defer { context.restoreGState() }

        applyCanvasCoordinateSystem(
            to: context,
            canvasOrigin: canvasOrigin,
            canvasHeight: canvasHeight
        )

        // 预先聚合全部聚光灯焦点：在首条聚光灯所处 z-order 统一绘制一次景深柔焦与 evenOdd 压暗遮罩，
        // 确保同时存在多个聚光灯时各焦点区域彼此保持 100% 原亮度而不相互压黑。
        let spotlights: [SpotlightRenderItem] = annotations.compactMap {
            guard case let .spotlight(rect, cornerRadius, dimOpacity, shape, blurBackground) = $0.kind else {
                return nil
            }
            return SpotlightRenderItem(
                rect: rect,
                cornerRadius: cornerRadius,
                dimOpacity: dimOpacity,
                shape: shape,
                blurBackground: blurBackground
            )
        }
        var didDrawSpotlights = false

        for annotation in annotations {
            if case .spotlight = annotation.kind {
                if !didDrawSpotlights {
                    drawSpotlights(
                        spotlights,
                        canvasOrigin: canvasOrigin,
                        canvasWidth: canvasWidth,
                        canvasHeight: canvasHeight,
                        in: context
                    )
                    didDrawSpotlights = true
                }
                continue
            }

            apply(
                annotation,
                in: context,
                canvasOrigin: canvasOrigin,
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight
            )
        }
    }

    /// 独立窗体柔和投影外扩边距（像素单位）。
    public struct WindowDropShadowInsets: Equatable, Sendable {
        public let left: Int
        public let right: Int
        public let top: Int
        public let bottom: Int

        public init(left: Int, right: Int, top: Int, bottom: Int) {
            self.left = left
            self.right = right
            self.top = top
            self.bottom = bottom
        }
    }

    /// 计算给定缩放因子下独立窗体投影所需的透明外扩像素边距。
    public static func windowDropShadowInsets(backingScale: CGFloat) -> WindowDropShadowInsets {
        let scale = max(1.0, backingScale)
        let horizontal = Int((30.0 * scale).rounded())
        let top = Int((22.0 * scale).rounded())
        let bottom = Int((42.0 * scale).rounded())
        return WindowDropShadowInsets(left: horizontal, right: horizontal, top: top, bottom: bottom)
    }

    /// 为独立捕获的透明圆角窗体合成 macOS 风格柔和外投影。
    ///
    /// 采用单次 `setShadow` + `draw` 沿原图 Alpha 轮廓投射软影，避免二次叠绘导致半透明毛玻璃窗体失真。
    public static func applyWindowDropShadow(
        _ image: CGImage,
        backingScale: CGFloat = 1.0
    ) -> CGImage? {
        guard image.width > 0, image.height > 0 else {
            return nil
        }

        let scale = max(1.0, backingScale)
        let insets = windowDropShadowInsets(backingScale: scale)
        let outWidth = image.width + insets.left + insets.right
        let outHeight = image.height + insets.top + insets.bottom

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        let preferredSpace = ImageColorSpace.canvasColorSpace(for: image)
        let context = CGContext(
            data: nil,
            width: outWidth,
            height: outHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredSpace,
            bitmapInfo: bitmapInfo
        ) ?? (preferredSpace !== fallbackColorSpace ? CGContext(
            data: nil,
            width: outWidth,
            height: outHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackColorSpace,
            bitmapInfo: bitmapInfo
        ) : nil)

        guard let context else {
            return nil
        }

        context.clear(CGRect(x: 0, y: 0, width: outWidth, height: outHeight))
        context.interpolationQuality = .none
        context.setAllowsAntialiasing(true)

        let drawRect = CGRect(
            x: CGFloat(insets.left),
            y: CGFloat(insets.bottom),
            width: CGFloat(image.width),
            height: CGFloat(image.height)
        )

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -8.0 * scale),
            blur: 20.0 * scale,
            color: CGColor(gray: 0, alpha: 0.34)
        )
        context.draw(image, in: drawRect)
        context.restoreGState()

        return context.makeImage()
    }

    /// 只裁剪、不应用标注。
    ///
    /// 供需要「原始选区图像」的场景使用（例如 P4 的坐标校验诊断）；
    /// 与 `render(_:_:[])` 的差别仅在于省去一次上下文翻转。
    ///
    /// - Parameter cornerRadius: 可选的 Apple G2 连续曲率圆角半径（像素）。
    ///   默认 `0` 表示完全保留既有行为；大于 `0` 时在画布上先建立超椭圆裁切区，
    ///   再绘制底图，四角因此带透明 alpha，可直接导出 PNG/WebP。
    ///   该参数带默认值，所有既有调用方无需改动。
    public static func crop(
        backdrop: CGImage,
        selection: PixelRect,
        preservesAlpha: Bool = true,
        cornerRadius: Double = 0
    ) -> CGImage? {
        guard let canvas = makeCanvas(backdrop: backdrop, selection: selection) else {
            return nil
        }

        if cornerRadius.isFinite, cornerRadius > 0 {
            let bounds = CGRect(
                x: 0,
                y: 0,
                width: canvas.width,
                height: canvas.height
            )
            canvas.context.addPath(
                ContinuousCornerClip.continuousRoundedPath(
                    in: bounds,
                    cornerRadius: cornerRadius
                )
            )
            canvas.context.clip()
        }

        drawBackdrop(backdrop, in: canvas.context, canvas: canvas, preservesAlpha: preservesAlpha)
        return canvas.context.makeImage()
    }

    // MARK: - 画布准备

    /// 建立目标位图上下文。
    ///
    /// 采用 BGRA（little-endian 下的 premultipliedFirst），
    /// 这是 macOS 的原生布局，能避免一次通道重排。
    /// 已经对齐到整数像素、并夹进底图范围的画布。
    private struct Canvas {
        let context: CGContext
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        /// 画布左上角在底图坐标系中的位置（马赛克寻址需要）。
        var origin: PixelPoint {
            PixelPoint(x: Double(x), y: Double(y))
        }
    }

    /// 把 `Double` 选区对齐到整数像素，并夹到底图范围内。
    ///
    /// 规则来自 `model.md` §8：`x0 = floor(origin.x)`、`y0 = floor(origin.y)`、
    /// `x1 = ceil(origin.x + width)`、`y1 = ceil(origin.y + height)`。
    ///
    /// **必须向外取整**，两个理由：
    /// 1. 保证结果**完整覆盖**用户选中的区域，不会少带一行/一列像素；
    /// 2. 对齐之后底图是整数像素搬运——若保留小数偏移，
    ///    `CGContext.draw` 会对整幅图做重采样，把截图糊掉。
    ///    此前画布尺寸用 `rounded()`、绘制却按原始小数 `origin` 平移，
    ///    正是这个缺陷。
    private static func alignedRect(
        _ selection: PixelRect,
        backdropWidth: Int,
        backdropHeight: Int
    ) -> (x: Int, y: Int, width: Int, height: Int)? {
        guard backdropWidth > 0, backdropHeight > 0, selection.isNonEmpty else {
            return nil
        }

        // 选区越界属于不变量违规（调用方应先 validate）；这里夹住而不是崩。
        // 引入 1e-6 浮点容差，避免逻辑点乘以缩放系数后的 IEEE 754 尾数毛刺多吃进 1px 桌面杂边。
        let epsilon = 1e-6
        let x0 = min(max(0, Int((selection.origin.x + epsilon).rounded(.down))), backdropWidth)
        let y0 = min(max(0, Int((selection.origin.y + epsilon).rounded(.down))), backdropHeight)
        let x1 = min(max(0, Int((selection.origin.x + selection.size.width - epsilon).rounded(.up))), backdropWidth)
        let y1 = min(max(0, Int((selection.origin.y + selection.size.height - epsilon).rounded(.up))), backdropHeight)

        let width = x1 - x0
        let height = y1 - y0
        guard width > 0, height > 0 else {
            return nil
        }

        return (x0, y0, width, height)
    }

    private static func makeCanvas(
        backdrop: CGImage,
        selection: PixelRect
    ) -> Canvas? {
        guard let rect = alignedRect(
            selection,
            backdropWidth: backdrop.width,
            backdropHeight: backdrop.height
        ) else {
            return nil
        }

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue

        // 优先保留输入底图原生 RGB 输出广色域（如 Display P3 / sRGB）；
        // 若底图色域不支持 8-bit 预乘位图创建，再安全回退至 sRGB。
        let preferredSpace = ImageColorSpace.canvasColorSpace(for: backdrop)
        let context = CGContext(
            data: nil,
            width: rect.width,
            height: rect.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredSpace,
            bitmapInfo: bitmapInfo
        ) ?? (preferredSpace !== fallbackColorSpace ? CGContext(
            data: nil,
            width: rect.width,
            height: rect.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackColorSpace,
            bitmapInfo: bitmapInfo
        ) : nil)

        guard let context else {
            return nil
        }

        // 不插值：截图内容按 1:1 像素搬运，任何重采样都会引入模糊。
        context.interpolationQuality = .none
        context.setAllowsAntialiasing(true)

        return Canvas(
            context: context,
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height
        )
    }

    /// 把底图画进上下文。
    ///
    /// 上下文此时仍是默认的左下原点坐标系，因此需要把「画布左上原点」
    /// 换算成左下原点下的绘制矩形。偏移量取**对齐后的整数** origin，
    /// 这样底图是整数像素落位、不触发重采样。
    private static func drawBackdrop(
        _ backdrop: CGImage,
        in context: CGContext,
        canvas: Canvas,
        preservesAlpha: Bool
    ) {
        let drawRect = CGRect(
            x: -Double(canvas.x),
            y: Double(canvas.height) - Double(backdrop.height) + Double(canvas.y),
            width: Double(backdrop.width),
            height: Double(backdrop.height)
        )

        let canvasRect = CGRect(x: 0, y: 0, width: context.width, height: context.height)
        if preservesAlpha {
            // 保留底图原始透明通道（例如独立窗口圆角阴影或透明 PNG），避免透明角落被涂黑。
            context.clear(canvasRect)
        } else {
            // 显式要求不透明底色时先清黑底，避免选区越界残留未初始化像素。
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(canvasRect)
        }
        context.draw(backdrop, in: drawRect)
    }

    /// 把上下文切到「画布坐标」：原点为画布左上角、y 轴向下。
    ///
    /// 需要两步变换：
    /// 1. 翻转 y 轴，使原点从画布左下角移到左上角；
    /// 2. 平移 `-selection.origin`，把**底图坐标**换算成画布坐标。
    ///
    /// 第 2 步不可省：契约规定标注几何一律是底图像素坐标（model.md §8 不变量 2），
    /// 而渲染的初始画布是裁剪后的子图，两者相差一个 `selection.origin`。
    /// 漏掉它会让标注整体偏移到画布之外（被裁剪掉的区域）。
    /// 把上下文变换到「画布坐标 = 底图坐标 − canvasOrigin」的左上原点坐标系。
    private static func applyCanvasCoordinateSystem(
        to context: CGContext,
        canvasOrigin: PixelPoint,
        canvasHeight: Int
    ) {
        context.translateBy(x: 0, y: CGFloat(canvasHeight))
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: -canvasOrigin.x, y: -canvasOrigin.y)
    }

    // MARK: - 标注分派

    private static func apply(
        _ annotation: Annotation,
        in context: CGContext,
        canvasOrigin: PixelPoint,
        canvasWidth: Int,
        canvasHeight: Int
    ) {
        switch annotation.kind {
        case let .rectangle(rect, stroke, fill, cornerRadius):
            drawRectangle(
                rect,
                stroke: stroke,
                fill: fill,
                cornerRadius: cornerRadius,
                id: annotation.id,
                in: context
            )

        case let .ellipse(rect, stroke, fill):
            drawEllipse(
                rect,
                stroke: stroke,
                fill: fill,
                id: annotation.id,
                in: context
            )

        case let .line(start, end, stroke):
            drawLine(start, end, stroke: stroke, id: annotation.id, in: context)

        case let .arrow(start, end, stroke, headLength, headWidth):
            drawArrow(
                start: start,
                end: end,
                stroke: stroke,
                headLength: headLength,
                headWidth: headWidth,
                id: annotation.id,
                in: context
            )

        case let .text(origin, text, font, color, background, maxWidth):
            drawText(
                origin: origin,
                text: text,
                font: font,
                color: color,
                background: background,
                maxWidth: maxWidth,
                in: context
            )

        case let .mosaic(rect, mode, intensity, cornerRadius):
            applyMosaic(
                coverage: .rect(rect, cornerRadius: cornerRadius),
                mode: mode,
                intensity: intensity,
                in: context,
                canvasOrigin: canvasOrigin,
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight
            )

        case .spotlight:
            // 聚光灯已在 `applyAnnotations` 中按多焦点协调方式统一绘制。
            break

        case let .numbering(center, radius, index, stroke, fill, textColor):
            drawNumbering(
                center: center,
                radius: radius,
                index: index,
                stroke: stroke,
                fill: fill,
                textColor: textColor,
                in: context
            )

        case let .highlight(rect, color):
            drawHighlight(
                rect,
                color: color,
                canvasOrigin: canvasOrigin,
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight,
                in: context
            )

        case let .measure(start, end, stroke):
            drawMeasure(
                start: start,
                end: end,
                stroke: stroke,
                id: annotation.id,
                canvasOrigin: canvasOrigin,
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight,
                in: context
            )

        case let .magnifier(center, radius, zoom, border):
            drawMagnifier(
                center: center,
                radius: radius,
                zoom: zoom,
                border: border,
                canvasOrigin: canvasOrigin,
                in: context
            )

        case let .freehand(points, stroke):
            drawFreehand(points, stroke: stroke, id: annotation.id, in: context)

        case let .curvedArrow(start, control, end, stroke, headLength, headWidth):
            drawCurvedArrow(
                start: start,
                control: control,
                end: end,
                stroke: stroke,
                headLength: headLength,
                headWidth: headWidth,
                id: annotation.id,
                in: context
            )

        case let .mosaicStroke(points, radius, mode, intensity):
            applyMosaic(
                coverage: .stroke(points: points, radius: radius),
                mode: mode,
                intensity: intensity,
                in: context,
                canvasOrigin: canvasOrigin,
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight
            )
        }
    }

    // MARK: - 矢量标注

    /// 绘制椭圆标注辅助方法（预留供集成阶段接入 `Kind.ellipse` 复用）。
    ///
    /// - Parameters:
    ///   - rect: 椭圆外接矩形（底图像素坐标）
    ///   - stroke: 描边样式，支持 `isSketchy` 手绘双描边
    ///   - fill: 可选填充颜色
    ///   - id: 用于手绘微扰的确定性种子；缺省时采用固定常量种子
    ///   - context: 目标渲染上下文
    public static func drawEllipse(
        _ rect: PixelRect,
        stroke: StrokeStyle,
        fill: RGBAColor?,
        id: UUID? = nil,
        in context: CGContext
    ) {
        let cgRect = rect.cgRect
        guard cgRect.width > 0, cgRect.height > 0 else {
            return
        }

        let path = CGPath(ellipseIn: cgRect, transform: nil)
        context.saveGState()
        defer { context.restoreGState() }

        if stroke.isSketchy {
            var rng = SketchyRandom(seedID: id)
            if let fill {
                fillSketchyHachure(
                    in: cgRect,
                    clipPath: path,
                    fillColor: fill,
                    strokeWidth: stroke.width,
                    rng: &rng,
                    in: context
                )
            }
            let cx = Double(cgRect.midX)
            let cy = Double(cgRect.midY)
            let rx = Double(cgRect.width / 2)
            let ry = Double(cgRect.height / 2)
            let wobble = inkyWobbleAmplitude(for: stroke, span: min(rx, ry) * 2)
            // 单笔有机手绘椭圆：一笔一气呵成 1.06 圈，压感韵律流畅、无多余细须。
            let centerline = sampleInkyEllipse(cx: cx, cy: cy, rx: rx, ry: ry, wobble: wobble, rng: &rng)
            fillInkyStroke(
                centerline: centerline,
                stroke: stroke,
                startTaper: 0.54,
                endTaper: 0.44,
                rng: &rng,
                in: context
            )
            return
        }

        if let fill {
            context.addPath(path)
            context.setFillColor(fill.cgColor)
            context.fillPath()
        }

        context.addPath(path)
        configureStroke(stroke, in: context)
        context.strokePath()
    }

    private static func drawRectangle(
        _ rect: PixelRect,
        stroke: StrokeStyle,
        fill: RGBAColor?,
        cornerRadius: Double,
        id: UUID,
        in context: CGContext
    ) {
        let cgRect = rect.cgRect
        guard cgRect.width > 0, cgRect.height > 0 else {
            return
        }

        let radius = min(max(0, cornerRadius), min(cgRect.width, cgRect.height) / 2)
        let path = radius > 0
            ? continuousRoundedRectPath(cgRect, radius: CGFloat(radius))
            : CGPath(rect: cgRect, transform: nil)

        context.saveGState()
        defer { context.restoreGState() }

        if stroke.isSketchy {
            var rng = SketchyRandom(seedID: id)
            if let fill {
                fillSketchyHachure(
                    in: cgRect,
                    clipPath: path,
                    fillColor: fill,
                    strokeWidth: stroke.width,
                    rng: &rng,
                    in: context
                )
            }
            let span = min(Double(cgRect.width), Double(cgRect.height))
            let wobble = inkyWobbleAmplitude(for: stroke, span: span)

            if radius > 0 {
                // 圆角矩形：一笔连贯手绘一圈并在起笔处克制轻搭收笔（无细毛丝分叉）。
                let centerline = sampleInkyRoundedRect(in: cgRect, radius: radius, wobble: wobble, strokeWidth: stroke.width, rng: &rng)
                fillInkyStroke(
                    centerline: centerline,
                    stroke: stroke,
                    startTaper: 0.62,
                    endTaper: 0.48,
                    rng: &rng,
                    in: context
                )
            } else {
                // 直角矩形：先生成 4 个共享微扰角点，四条边严密交汇不脱节，配极克制建筑微搭角。
                let rawCorners = [
                    CGPoint(x: cgRect.minX, y: cgRect.minY),
                    CGPoint(x: cgRect.maxX, y: cgRect.minY),
                    CGPoint(x: cgRect.maxX, y: cgRect.maxY),
                    CGPoint(x: cgRect.minX, y: cgRect.maxY),
                ]
                let cornerJitter = min(wobble * 0.45, min(4.2, span * 0.032))
                let corners = rawCorners.map { pt in
                    CGPoint(
                        x: Double(pt.x) + rng.nextUnit() * cornerJitter,
                        y: Double(pt.y) + rng.nextUnit() * cornerJitter
                    )
                }
                let cornerTick = min(3.2, max(1.0, stroke.width * 0.28))
                for edge in 0 ..< 4 {
                    let centerline = sampleInkyLine(
                        from: corners[edge],
                        to: corners[(edge + 1) % 4],
                        wobble: wobble,
                        overshoot: cornerTick,
                        jitterEndpoints: false,
                        rng: &rng
                    )
                    fillInkyStroke(
                        centerline: centerline,
                        stroke: stroke,
                        startTaper: 0.76,
                        endTaper: 0.66,
                        rng: &rng,
                        in: context
                    )
                }
            }
            return
        }

        if let fill {
            context.addPath(path)
            context.setFillColor(fill.cgColor)
            context.fillPath()
        }

        // 描边居中于路径：与 CoreGraphics 默认语义一致，不额外内缩。
        context.addPath(path)
        configureStroke(stroke, in: context)
        context.strokePath()
    }

    private static func drawLine(
        _ start: PixelPoint,
        _ end: PixelPoint,
        stroke: StrokeStyle,
        id: UUID,
        in context: CGContext
    ) {
        context.saveGState()
        defer { context.restoreGState() }

        if stroke.isSketchy {
            var rng = SketchyRandom(seedID: id)
            let span = hypot(end.x - start.x, end.y - start.y)
            let wobble = inkyWobbleAmplitude(for: stroke, span: span)
            let centerline = sampleInkyLine(
                from: start.cgPoint,
                to: end.cgPoint,
                wobble: wobble,
                overshoot: 0,
                jitterEndpoints: true,
                rng: &rng
            )
            fillInkyStroke(
                centerline: centerline,
                stroke: stroke,
                startTaper: 0.56,
                endTaper: 0.36,
                rng: &rng,
                in: context
            )
            return
        }

        context.beginPath()
        context.move(to: start.cgPoint)
        context.addLine(to: end.cgPoint)
        configureStroke(stroke, in: context)
        context.strokePath()
    }

    private static func drawArrow(
        start: PixelPoint,
        end: PixelPoint,
        stroke: StrokeStyle,
        headLength: Double,
        headWidth: Double,
        id: UUID,
        in context: CGContext
    ) {
        let from = start.cgPoint
        let to = end.cgPoint
        let dx = to.x - from.x
        let dy = to.y - from.y
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 0 else {
            return
        }

        // 单位方向向量与其法向量。
        let ux = dx / length
        let uy = dy / length
        let nx = -uy
        let ny = ux

        let head = max(0, headLength)
        let halfWidth = max(0, headWidth) / 2

        let headBase = CGPoint(x: to.x - ux * head, y: to.y - uy * head)
        let left = CGPoint(x: headBase.x + nx * halfWidth, y: headBase.y + ny * halfWidth)
        let right = CGPoint(x: headBase.x - nx * halfWidth, y: headBase.y - ny * halfWidth)

        context.saveGState()
        defer { context.restoreGState() }

        if stroke.isSketchy {
            var rng = SketchyRandom(seedID: id)
            let shaftWobble = inkyWobbleAmplitude(for: stroke, span: Double(length))
            let effectiveHead = max(head, stroke.width * 2.6)
            // 箭杆末端充分回退至箭尖内槽，避免粗线顶穿箭尖与两翼粘连。
            let retreat = min(Double(length) * 0.35, max(stroke.width * 0.62, effectiveHead * 0.20))
            let shaftTip = CGPoint(x: to.x - ux * retreat, y: to.y - uy * retreat)

            let shaftPoints = sampleInkyLine(
                from: from,
                to: shaftTip,
                wobble: shaftWobble,
                overshoot: 0,
                jitterEndpoints: false,
                rng: &rng
            )
            fillInkyStroke(
                centerline: shaftPoints,
                stroke: stroke,
                startTaper: 0.54,
                endTaper: 0.72,
                rng: &rng,
                in: context
            )

            drawInkyArrowWings(
                tip: to,
                ux: ux,
                uy: uy,
                nx: nx,
                ny: ny,
                halfWidth: halfWidth,
                headLength: head,
                stroke: stroke,
                rng: &rng,
                in: context
            )
            return
        }

        // 规整模式：现代微内凹燕尾羽翼箭头（底边沿轴向内凹 20%），杆身顺接至凹心不外露尖角。
        let notch = CGPoint(x: to.x - ux * (head * 0.80), y: to.y - uy * (head * 0.80))
        context.beginPath()
        context.move(to: from)
        context.addLine(to: notch)
        configureStroke(stroke, in: context)
        context.strokePath()

        context.beginPath()
        context.move(to: to)
        context.addLine(to: left)
        context.addLine(to: notch)
        context.addLine(to: right)
        context.closePath()
        context.setFillColor(stroke.color.cgColor)
        context.fillPath()
        context.beginPath()
        context.move(to: to)
        context.addLine(to: left)
        context.addLine(to: notch)
        context.addLine(to: right)
        context.closePath()
        context.setStrokeColor(stroke.color.cgColor)
        context.setLineWidth(max(1.0, min(stroke.width * 0.45, 2.5)))
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.strokePath()
    }

    // MARK: - M3 新增标注

    /// 编号标记：实心/描边圆形徽章 + 质感光泽 + 高对比度粗体居中序号。
    private static func drawNumbering(
        center: PixelPoint,
        radius: Double,
        index: Int,
        stroke: StrokeStyle,
        fill: RGBAColor?,
        textColor: RGBAColor,
        in context: CGContext
    ) {
        guard radius > 0 else {
            return
        }
        let rect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )
        let path = CGPath(ellipseIn: rect, transform: nil)

        context.saveGState()
        defer { context.restoreGState() }

        if let fill {
            context.addPath(path)
            context.setFillColor(fill.cgColor)
            context.fillPath()

            // 对非纯白实心彩色徽章叠加极轻柔顶部玻璃高光渐变，增强立体质感且不改变纯白填充像素。
            let fillLuma = 0.2126 * fill.r + 0.7152 * fill.g + 0.0722 * fill.b
            if fillLuma < 0.92 && fill.a > 0.5 {
                context.saveGState()
                context.addPath(path)
                context.clip()
                let colors = [
                    CGColor(colorSpace: fallbackColorSpace, components: [1, 1, 1, 0.22])!,
                    CGColor(colorSpace: fallbackColorSpace, components: [1, 1, 1, 0.0])!,
                ] as CFArray
                if let gradient = CGGradient(colorsSpace: fallbackColorSpace, colors: colors, locations: [0, 0.58]) {
                    context.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: rect.midX, y: rect.minY),
                        end: CGPoint(x: rect.midX, y: rect.maxY),
                        options: []
                    )
                }
                context.restoreGState()
            }
        }
        if stroke.width > 0 {
            context.addPath(path)
            configureStroke(stroke, in: context)
            context.strokePath()
        }

        // 字号随半径走并采用 Bold 字重增强辨识度；对多位数按实际排版宽度自适应缩放，防止序号穿出圆框。
        let label = "\(index)"
        var fontSize = max(9, radius * 1.08)
        let weight = 700
        if index >= 100 || label.count >= 3 {
            let probeFont = TextMetrics.font(for: .system(size: fontSize, weight: weight))
            let probeLine = CTLineCreateWithAttributedString(
                NSAttributedString(
                    string: label,
                    attributes: [kCTFontAttributeName as NSAttributedString.Key: probeFont]
                )
            )
            let measuredWidth = Double(CTLineGetTypographicBounds(probeLine, nil, nil, nil))
            let safeChordWidth = max(6.0, radius * 1.48)
            if measuredWidth > safeChordWidth {
                fontSize = max(6.0, fontSize * (safeChordWidth / measuredWidth))
            }
        }
        let font = FontDescriptor.system(size: fontSize, weight: weight)
        drawCenteredText(label, center: center.cgPoint, font: font, color: textColor, in: context)
    }

    /// 高亮：圆角马克笔端头 + 浅/深界面自适应荧光显色。
    ///
    /// - 浅色底与纯黑文字像素：保持 `.multiply` 正片叠底，荧光鲜亮且黑字 100% 锐黑不泛灰；
    /// - 真实暗色模式窗口背景（平均亮度 `0.03 ..< 0.36`）：自动切为柔和透亮叠加，避免荧光笔在深色终端/IDE 上隐身。
    private static func drawHighlight(
        _ rect: PixelRect,
        color: RGBAColor,
        canvasOrigin: PixelPoint,
        canvasWidth: Int,
        canvasHeight: Int,
        in context: CGContext
    ) {
        let cgRect = rect.cgRect
        guard cgRect.width > 0, cgRect.height > 0 else {
            return
        }
        let cornerRadius = min(6.0, min(cgRect.width, cgRect.height) * 0.24)
        let path = cornerRadius > 0.5
            ? CGPath(roundedRect: cgRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            : CGPath(rect: cgRect, transform: nil)

        let avgLuma = sampleRegionAverageLuminance(
            rect: rect,
            canvasOrigin: canvasOrigin,
            canvasWidth: canvasWidth,
            canvasHeight: canvasHeight,
            in: context
        )

        context.saveGState()
        defer { context.restoreGState() }
        if let avgLuma, avgLuma >= 0.03 && avgLuma < 0.36 {
            // 暗色界面背景：柔和透亮叠加，既清晰高亮又不遮糊浅色代码文字。
            let darkModeColor = RGBAColor(
                r: color.r,
                g: color.g,
                b: color.b,
                a: min(max(color.a * 0.45, 0.28), 0.42)
            )
            context.setBlendMode(.normal)
            context.setFillColor(darkModeColor.cgColor)
        } else {
            context.setBlendMode(.multiply)
            context.setFillColor(color.cgColor)
        }
        context.addPath(path)
        context.fillPath()
    }

    /// 聚光灯渲染单元数据。
    private struct SpotlightRenderItem {
        let rect: PixelRect
        let cornerRadius: Double
        let dimOpacity: Double
        let shape: SpotlightShape
        let blurBackground: Bool
    }

    /// 聚光灯：舞台级光学渐弱聚焦效果（1/4 降采样单通道高斯羽化遮罩 + 清晰光界 LUT 曲线 + 降采样景深柔焦）。
    ///
    /// 聚光灯：舞台级双遮罩光学渐弱聚焦（零内蚀清晰光界 + 外向平滑余光渐弱 + 多核直接像素高速合成）。
    ///
    /// - 景深柔焦遮罩紧贴焦点边界外侧（`t > 0.50` 才起坡），焦点内部 100% 直达边界像素锐利无雾；
    /// - 暗幕光晕遮罩在焦点边界处快速确立清晰光圈界限，向外沿物理余光曲线柔和融入暗幕（彻底消灭乳白发光雾圈）；
    /// - 绕过 CoreGraphics CPU Lanczos 慢速上采样，改用降采样 `Planar8` 卷积 + Apple Silicon 多核定点直合，4K 提速 5–10×。
    private static func drawSpotlights(
        _ spotlights: [SpotlightRenderItem],
        canvasOrigin: PixelPoint,
        canvasWidth: Int,
        canvasHeight: Int,
        in context: CGContext
    ) {
        let validSpotlights = spotlights.filter { $0.rect.size.width > 0 && $0.rect.size.height > 0 }
        guard !validSpotlights.isEmpty, canvasWidth > 0, canvasHeight > 0 else {
            return
        }

        // 采用最顶层（最后一条）聚光灯的压暗强度，确保用户调整最新聚光灯压暗度时立即直观生效。
        let dimOpacity = min(max(validSpotlights.last?.dimOpacity ?? 0.55, 0.1), 0.85)
        let shouldBlurBackground = validSpotlights.contains { $0.blurBackground }
        let canvasRect = CGRect(
            x: canvasOrigin.x,
            y: canvasOrigin.y,
            width: Double(canvasWidth),
            height: Double(canvasHeight)
        )

        let focusPaths: [CGPath] = validSpotlights.map { item in
            spotlightFocusPath(for: item.rect.cgRect, cornerRadius: item.cornerRadius, shape: item.shape)
        }

        // 收紧自适应羽化带宽：小聚焦框紧凑清晰，中大图向外呈现 14~26px 沉稳余光渐弱带。
        let minFocusSpan = validSpotlights.map { min($0.rect.size.width, $0.rect.size.height) }.min() ?? 80
        let featherPx = min(40.0, max(12.0, minFocusSpan * 0.16))

        guard let rawMask = makeSpotlightRawFeatherBuffer(
            focusPaths: focusPaths,
            canvasOrigin: canvasOrigin,
            canvasWidth: canvasWidth,
            canvasHeight: canvasHeight,
            featherPx: featherPx
        ) else {
            // 极端内存不足兜底：回退为硬边 evenOdd 压暗。
            let fallbackMask = CGMutablePath()
            fallbackMask.addRect(canvasRect)
            for focusPath in focusPaths {
                fallbackMask.addPath(focusPath)
            }
            context.saveGState()
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: CGFloat(dimOpacity)))
            context.addPath(fallbackMask)
            context.fillPath(using: .evenOdd)
            context.restoreGState()
            return
        }

        // 快路径：位图上下文拥有 BGRA `context.data`，直接通过多核定点双线性合成，彻底避开 CPU Lanczos 瓶颈！
        if context.data != nil {
            let blurredBuffer = shouldBlurBackground
                ? makeSpotlightBlurredBuffer(canvasWidth: canvasWidth, canvasHeight: canvasHeight, in: context)
                : nil
            compositeSpotlightDirectly(
                rawMask: rawMask,
                blurredBackground: blurredBuffer,
                dimOpacity: dimOpacity,
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight,
                in: context
            )
            return
        }

        // 非位图上下文回退：使用双线性 `.low` 插值（低频遮罩无视觉损失，远快于 `.high` Lanczos）。
        if let dimMaskImage = makeSpotlightMaskCGImage(from: rawMask, lut: spotlightDimFalloffLUT) {
            let localRect = CGRect(origin: .zero, size: canvasRect.size)
            context.saveGState()
            context.translateBy(x: canvasRect.minX, y: canvasRect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .low
            context.clip(to: localRect, mask: dimMaskImage)
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: CGFloat(dimOpacity)))
            context.fill(localRect)
            context.restoreGState()
        }
    }

    /// 测量：工程标尺（主连线 + 两端垂直 T 形端线 + 精致 `NNN px` 读数胶囊）。
    private static func drawMeasure(
        start: PixelPoint,
        end: PixelPoint,
        stroke: StrokeStyle,
        id: UUID,
        canvasOrigin: PixelPoint,
        canvasWidth: Int,
        canvasHeight: Int,
        in context: CGContext
    ) {
        drawLine(start, end, stroke: stroke, id: id, in: context)

        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = (dx * dx + dy * dy).squareRoot()
        guard length >= 1 else {
            return
        }

        // 单位方向与规范化法向量（水平/斜线优先向画布上方偏移，纯竖线优先向右侧偏移）。
        let ux = dx / length
        let uy = dy / length
        var nx = -uy
        var ny = ux
        if ny > 0.001 || (abs(ny) <= 0.001 && nx < 0) {
            nx = -nx
            ny = -ny
        }

        // 两端垂直 T 形标尺端线，让起止测距锚点清晰精确。
        let tickHalf = max(5.0, min(11.0, stroke.width * 2.8))
        context.saveGState()
        let tickStyle = StrokeStyle(
            color: stroke.color,
            width: max(2.0, stroke.width * 0.9),
            dash: nil,
            isSketchy: false
        )
        configureStroke(tickStyle, in: context)
        context.beginPath()
        context.move(to: CGPoint(x: start.x - nx * tickHalf, y: start.y - ny * tickHalf))
        context.addLine(to: CGPoint(x: start.x + nx * tickHalf, y: start.y + ny * tickHalf))
        context.move(to: CGPoint(x: end.x - nx * tickHalf, y: end.y - ny * tickHalf))
        context.addLine(to: CGPoint(x: end.x + nx * tickHalf, y: end.y + ny * tickHalf))
        context.strokePath()
        context.restoreGState()

        let label = "\(Int(length.rounded())) px"
        let fontSize = max(10, stroke.width * 5.5)
        let font = FontDescriptor.system(size: fontSize, weight: 600)
        let ctFont = TextMetrics.font(for: font)
        let probeLine = CTLineCreateWithAttributedString(
            NSAttributedString(
                string: label,
                attributes: [kCTFontAttributeName as NSAttributedString.Key: ctFont]
            )
        )
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = Double(CTLineGetTypographicBounds(probeLine, &ascent, &descent, &leading))
        let textHeight = Double(ascent + descent + leading)

        let padX = max(6.0, fontSize * 0.42)
        let padY = max(3.0, fontSize * 0.22)
        let pillWidth = textWidth + padX * 2
        let pillHeight = textHeight + padY * 2

        let gap = max(5.0, stroke.width / 2 + 5.0)
        let normalOffset = gap + (abs(nx) * pillWidth + abs(ny) * pillHeight) / 2
        let midX = (start.x + end.x) / 2
        let midY = (start.y + end.y) / 2

        let preferredCenter = CGPoint(x: midX + nx * normalOffset, y: midY + ny * normalOffset)
        let flippedCenter = CGPoint(x: midX - nx * normalOffset, y: midY - ny * normalOffset)

        let margin = 2.0
        let minX = canvasOrigin.x + margin + pillWidth / 2
        let maxX = canvasOrigin.x + Double(canvasWidth) - margin - pillWidth / 2
        let minY = canvasOrigin.y + margin + pillHeight / 2
        let maxY = canvasOrigin.y + Double(canvasHeight) - margin - pillHeight / 2

        func fitsInCanvas(_ center: CGPoint) -> Bool {
            (minX > maxX || (center.x >= minX && center.x <= maxX))
                && (minY > maxY || (center.y >= minY && center.y <= maxY))
        }

        var labelCenter = preferredCenter
        if !fitsInCanvas(preferredCenter) && fitsInCanvas(flippedCenter) {
            labelCenter = flippedCenter
        }

        // 将读数底板中心钳制到画布可见边界内，彻底避免顶边或侧边裁切。
        if minX <= maxX {
            labelCenter.x = min(max(labelCenter.x, minX), maxX)
        } else {
            labelCenter.x = canvasOrigin.x + Double(canvasWidth) / 2
        }
        if minY <= maxY {
            labelCenter.y = min(max(labelCenter.y, minY), maxY)
        } else {
            labelCenter.y = canvasOrigin.y + Double(canvasHeight) / 2
        }

        let pillRect = CGRect(
            x: labelCenter.x - pillWidth / 2,
            y: labelCenter.y - pillHeight / 2,
            width: pillWidth,
            height: pillHeight
        )
        let cornerRadius = min(pillWidth, pillHeight) / 2
        let pillPath = CGPath(
            roundedRect: pillRect,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )

        // 根据文字感知亮度自适应高对比度半透明底板与精致描边，确保浅色/深色标注读数均清晰可读。
        let luminance = 0.2126 * stroke.color.r + 0.7152 * stroke.color.g + 0.0722 * stroke.color.b
        let isDarkInk = luminance < 0.45
        let backdropColor = isDarkInk
            ? RGBAColor(r: 0.97, g: 0.97, b: 0.99, a: 0.92)
            : RGBAColor(r: 0.08, g: 0.09, b: 0.12, a: 0.86)
        let borderColor = isDarkInk
            ? RGBAColor(r: 0.0, g: 0.0, b: 0.0, a: 0.16)
            : RGBAColor(r: 1.0, g: 1.0, b: 1.0, a: 0.22)

        context.saveGState()
        context.addPath(pillPath)
        context.setFillColor(backdropColor.cgColor)
        context.fillPath()
        context.addPath(pillPath)
        context.setStrokeColor(borderColor.cgColor)
        context.setLineWidth(1.0)
        context.strokePath()
        context.restoreGState()

        drawCenteredText(label, center: labelCenter, font: font, color: stroke.color, in: context)
    }

    /// 从位图上下文中仅拷贝放大镜采样半径内的局部像素 ROI，将 5K 画布内存开销从 ~59 MB 降至数十 KB。
    private static func makeMagnifierROIImage(
        in context: CGContext,
        center: PixelPoint,
        radius: Double,
        zoom: Double,
        canvasOrigin: PixelPoint
    ) -> (image: CGImage, drawRect: CGRect)? {
        guard let rawData = context.data,
              context.bitsPerComponent == 8,
              context.bitsPerPixel == 32,
              let colorSpace = context.colorSpace
        else { return nil }
        let ctxW = context.width
        let ctxH = context.height
        let srcBytesPerRow = context.bytesPerRow
        guard ctxW > 0, ctxH > 0, srcBytesPerRow >= ctxW * 4 else { return nil }

        let cx = center.x - canvasOrigin.x
        let cy = center.y - canvasOrigin.y
        let halfSpan = (radius / zoom) + 4.0
        let x0 = max(0, Int(floor(cx - halfSpan)))
        let y0 = max(0, Int(floor(cy - halfSpan)))
        let x1 = min(ctxW, Int(ceil(cx + halfSpan)))
        let y1 = min(ctxH, Int(ceil(cy + halfSpan)))
        let roiW = x1 - x0
        let roiH = y1 - y0
        guard roiW > 0, roiH > 0 else { return nil }

        let dstBytesPerRow = roiW * 4
        var roiData = Data(count: dstBytesPerRow * roiH)
        let srcBase = rawData.assumingMemoryBound(to: UInt8.self)
        roiData.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let xByteOffset = x0 * 4
            for row in 0..<roiH {
                let srcRow = srcBase.advanced(by: (y0 + row) * srcBytesPerRow + xByteOffset)
                let dstRow = dstBase.advanced(by: row * dstBytesPerRow)
                memcpy(dstRow, srcRow, dstBytesPerRow)
            }
        }
        guard let provider = CGDataProvider(data: roiData as CFData),
              let roiImage = CGImage(
                  width: roiW,
                  height: roiH,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: dstBytesPerRow,
                  space: colorSpace,
                  bitmapInfo: context.bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else { return nil }

        let drawRect = CGRect(
            x: (canvasOrigin.x + Double(x0) - center.x) * zoom,
            y: (center.y - (canvasOrigin.y + Double(y0) + Double(roiH))) * zoom,
            width: Double(roiW) * zoom,
            height: Double(roiH) * zoom
        )
        return (roiImage, drawRect)
    }

    /// 放大镜：把圆心处底图高精度放大后画回圆形镜片，并配光学玻璃双环与顶部镀膜反光弧。
    private static func drawMagnifier(
        center: PixelPoint,
        radius: Double,
        zoom: Double,
        border: StrokeStyle,
        canvasOrigin: PixelPoint,
        in context: CGContext
    ) {
        guard radius > 0, zoom > 1 else {
            return
        }
        let destRect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )
        let path = CGPath(ellipseIn: destRect, transform: nil)

        // 1. 镜片外侧柔和立体落影（限制在圆外侧，不污染镜片内光学采样）。
        let shadowBounds = destRect.insetBy(dx: -20, dy: -20)
        let outsideClip = CGMutablePath()
        outsideClip.addRect(shadowBounds)
        outsideClip.addPath(path)

        context.saveGState()
        context.addPath(outsideClip)
        context.clip(using: .evenOdd)
        let outerHaloOffset = CGPath(
            ellipseIn: destRect.offsetBy(dx: 0, dy: 2.0),
            transform: nil
        )
        context.addPath(outerHaloOffset)
        context.setStrokeColor(CGColor(colorSpace: fallbackColorSpace, components: [0, 0, 0, 0.14])!)
        context.setLineWidth(border.width + 8.0)
        context.strokePath()
        context.addPath(outerHaloOffset)
        context.setStrokeColor(CGColor(colorSpace: fallbackColorSpace, components: [0, 0, 0, 0.24])!)
        context.setLineWidth(border.width + 3.5)
        context.strokePath()
        context.restoreGState()

        // 2. 光学高精度放大底图采样（优先仅裁取镜片覆盖的局部 ROI 像素，避免 5K 画布每次 `makeImage()` 全量拷贝 59 MB）。
        context.saveGState()
        if let roi = makeMagnifierROIImage(
            in: context,
            center: center,
            radius: radius,
            zoom: zoom,
            canvasOrigin: canvasOrigin
        ) {
            context.addPath(path)
            context.clip()
            context.translateBy(x: center.x, y: center.y)
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .high
            context.draw(roi.image, in: roi.drawRect)
        } else if let snapshot = context.makeImage() {
            context.addPath(path)
            context.clip()

            // 画布 CTM 已翻转 Y 轴（向下），在圆心处再次局部翻转使图像正立，
            // 同时以 `center - canvasOrigin` 为放大锚点等比绘制快照。
            context.translateBy(x: center.x, y: center.y)
            context.scaleBy(x: 1, y: -1)
            let drawRect = CGRect(
                x: (canvasOrigin.x - center.x) * zoom,
                y: (center.y - canvasOrigin.y - Double(snapshot.height)) * zoom,
                width: Double(snapshot.width) * zoom,
                height: Double(snapshot.height) * zoom
            )
            context.interpolationQuality = .high
            context.draw(snapshot, in: drawRect)
        }
        context.restoreGState()

        // 3. 镜片顶部边缘极克制月牙镀膜反光弧（紧贴顶部 18% 内缘，完全避开中心区域与水平中线）。
        let innerRadius = radius - max(1.0, border.width * 0.5) - 2.5
        if radius >= 18 && innerRadius > 8 {
            context.saveGState()
            context.addPath(path)
            context.clip()
            let glossArc = CGMutablePath()
            glossArc.addArc(
                center: center.cgPoint,
                radius: CGFloat(innerRadius),
                startAngle: -.pi * 0.72,
                endAngle: -.pi * 0.28,
                clockwise: false
            )
            context.addPath(glossArc)
            context.setStrokeColor(CGColor(colorSpace: fallbackColorSpace, components: [1, 1, 1, 0.30])!)
            context.setLineWidth(CGFloat(max(1.5, min(3.0, radius * 0.055))))
            context.setLineCap(.round)
            context.strokePath()
            context.restoreGState()
        }

        // 4. 双层光学镜框：外侧微暗边界 + 主彩色边框 + 内侧纯白折射细环。
        context.saveGState()
        defer { context.restoreGState() }

        let outerRimRadius = radius + border.width * 0.5
        let outerRimPath = CGPath(
            ellipseIn: CGRect(
                x: center.x - outerRimRadius,
                y: center.y - outerRimRadius,
                width: outerRimRadius * 2,
                height: outerRimRadius * 2
            ),
            transform: nil
        )
        context.addPath(outerRimPath)
        context.setStrokeColor(CGColor(colorSpace: fallbackColorSpace, components: [0, 0, 0, 0.24])!)
        context.setLineWidth(1.0)
        context.strokePath()

        context.addPath(path)
        configureStroke(border, in: context)
        context.strokePath()

        let innerRimRadius = radius - border.width * 0.5 - 0.6
        if innerRimRadius > 3 {
            let innerRimPath = CGPath(
                ellipseIn: CGRect(
                    x: center.x - innerRimRadius,
                    y: center.y - innerRimRadius,
                    width: innerRimRadius * 2,
                    height: innerRimRadius * 2
                ),
                transform: nil
            )
            context.addPath(innerRimPath)
            context.setStrokeColor(CGColor(colorSpace: fallbackColorSpace, components: [1, 1, 1, 0.62])!)
            context.setLineWidth(1.2)
            context.strokePath()
        }
    }

    /// 自由绘制：已简化的点序列，渲染时过中点做二次贝塞尔平滑。
    ///
    /// 平滑**不改变存储的点序列**（契约 §2.3）：模型里始终是简化后的折线点，
    /// 曲线只在这一步生成，因此「模型 → 成图」仍是确定性的。
    private static func drawFreehand(
        _ points: [PixelPoint],
        stroke: StrokeStyle,
        id: UUID,
        in context: CGContext
    ) {
        guard points.count >= 2 else {
            return
        }

        func buildSmoothPath(from source: [PixelPoint]) -> CGMutablePath {
            let path = CGMutablePath()
            path.move(to: source[0].cgPoint)
            if source.count == 2 {
                path.addLine(to: source[1].cgPoint)
            } else {
                // 以每个采样点为控制点、相邻两点的中点为端点：
                // 曲线恰好穿过中点，不会像直接连折线那样出现尖角。
                for index in 1 ..< (source.count - 1) {
                    let current = source[index].cgPoint
                    let next = source[index + 1].cgPoint
                    let mid = CGPoint(x: (current.x + next.x) / 2, y: (current.y + next.y) / 2)
                    path.addQuadCurve(to: mid, control: current)
                }
                path.addLine(to: source[source.count - 1].cgPoint)
            }
            return path
        }

        context.saveGState()
        defer { context.restoreGState() }

        if stroke.isSketchy {
            var rng = SketchyRandom(seedID: id)
            let sampled = resampleSmoothPolyline(points.map(\.cgPoint), maxPoints: 96)
            fillInkyStroke(
                centerline: sampled,
                stroke: stroke,
                startTaper: 0.42,
                endTaper: 0.22,
                rng: &rng,
                in: context
            )
            return
        }

        context.addPath(buildSmoothPath(from: points))
        configureStroke(stroke, in: context)
        context.strokePath()
    }

    /// 弯曲箭头：二次贝塞尔杆 + 沿终点切线的箭头头部。
    private static func drawCurvedArrow(
        start: PixelPoint,
        control: PixelPoint,
        end: PixelPoint,
        stroke: StrokeStyle,
        headLength: Double,
        headWidth: Double,
        id: UUID,
        in context: CGContext
    ) {
        // 头部方向取**终点切线**（end − control），不是 start→end 的弦方向：
        // 曲线末端可能与弦差很多，用弦会让箭头头部歪出曲线。
        let tangentX = end.x - control.x
        let tangentY = end.y - control.y
        let tangentLength = (tangentX * tangentX + tangentY * tangentY).squareRoot()
        guard tangentLength > 0 else {
            drawLine(start, end, stroke: stroke, id: id, in: context)
            return
        }
        let ux = tangentX / tangentLength
        let uy = tangentY / tangentLength
        let nx = -uy
        let ny = ux

        let head = max(0, headLength)
        let halfWidth = max(0, headWidth) / 2
        let tip = end.cgPoint
        let headBase = CGPoint(x: tip.x - ux * head, y: tip.y - uy * head)
        let left = CGPoint(x: headBase.x + nx * halfWidth, y: headBase.y + ny * halfWidth)
        let right = CGPoint(x: headBase.x - nx * halfWidth, y: headBase.y - ny * halfWidth)

        context.saveGState()
        defer { context.restoreGState() }

        if stroke.isSketchy {
            var rng = SketchyRandom(seedID: id)
            let span = hypot(end.x - start.x, end.y - start.y)
            let shaftWobble = inkyWobbleAmplitude(for: stroke, span: span)
            let effectiveHead = max(head, stroke.width * 2.6)
            let retreat = min(span * 0.35, max(stroke.width * 0.62, effectiveHead * 0.20))
            let shaftTip = CGPoint(x: tip.x - ux * retreat, y: tip.y - uy * retreat)

            let shaftPoints = sampleInkyQuadCurve(
                start: start.cgPoint,
                control: control.cgPoint,
                end: shaftTip,
                wobble: shaftWobble,
                rng: &rng
            )
            fillInkyStroke(
                centerline: shaftPoints,
                stroke: stroke,
                startTaper: 0.54,
                endTaper: 0.72,
                rng: &rng,
                in: context
            )

            drawInkyArrowWings(
                tip: tip,
                ux: ux,
                uy: uy,
                nx: nx,
                ny: ny,
                halfWidth: halfWidth,
                headLength: head,
                stroke: stroke,
                rng: &rng,
                in: context
            )
            return
        }

        // 规整模式：现代微内凹燕尾羽翼曲线箭头，杆身顺接至凹心。
        let notch = CGPoint(x: tip.x - ux * (head * 0.80), y: tip.y - uy * (head * 0.80))
        context.beginPath()
        context.move(to: start.cgPoint)
        context.addQuadCurve(to: notch, control: control.cgPoint)
        configureStroke(stroke, in: context)
        context.strokePath()

        context.beginPath()
        context.move(to: tip)
        context.addLine(to: left)
        context.addLine(to: notch)
        context.addLine(to: right)
        context.closePath()
        context.setFillColor(stroke.color.cgColor)
        context.fillPath()
        context.beginPath()
        context.move(to: tip)
        context.addLine(to: left)
        context.addLine(to: notch)
        context.addLine(to: right)
        context.closePath()
        context.setStrokeColor(stroke.color.cgColor)
        context.setLineWidth(max(1.0, min(stroke.width * 0.45, 2.5)))
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.strokePath()
    }

    /// 以给定中心居中绘制一行文字。
    ///
    /// 编号与测量读数都要求文字随标记居中，而居中必须知道**排版宽度**：
    /// 用字号乘系数估算，在两位数与全角字符上会明显偏。
    private static func drawCenteredText(
        _ text: String,
        center: CGPoint,
        font: FontDescriptor,
        color: RGBAColor,
        in context: CGContext
    ) {
        guard !text.isEmpty else {
            return
        }
        let ctFont = TextMetrics.font(for: font)
        let attributes: [NSAttributedString.Key: Any] = [
            kCTFontAttributeName as NSAttributedString.Key: ctFont,
            kCTForegroundColorAttributeName as NSAttributedString.Key: color.cgColor,
        ]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: attributes)
        )

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        context.saveGState()
        defer { context.restoreGState() }
        // 与 `drawText` 同理：CTM 已翻转为左上原点，文字排版需要 y 轴向上。
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(
            x: center.x - width / 2,
            y: center.y + (ascent - descent) / 2
        )
        CTLineDraw(line, context)
    }

    // MARK: - 文字

    private static func drawText(
        origin: PixelPoint,
        text: String,
        font: FontDescriptor,
        color: RGBAColor,
        background: RGBAColor?,
        maxWidth: Double?,
        in context: CGContext
    ) {
        guard !text.isEmpty else {
            return
        }

        // 上下文已被翻转为左上原点，而文字排版需要 y 轴向上，
        // 因此把 textMatrix 的 y 取反来抵消 CTM 的翻转。
        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)

        // 与 `AnnotationHitTest.measuredTextRect` 共用 `TextMetrics.layoutLines`，
        // 确保断行宽度、行高及末尾换行空行推进完全一致。
        let layout = TextMetrics.layoutLines(
            text: text,
            font: font,
            maxWidth: maxWidth,
            foregroundColor: color.cgColor
        )

        var baselineY = origin.y
        for item in layout.lines {
            guard let line = item.line else {
                baselineY += item.height
                continue
            }
            if let background {
                // 底色紧贴该行的排版盒：上边为基线减去 ascent。
                let box = CGRect(
                    x: origin.x,
                    y: baselineY - item.ascent,
                    width: item.width,
                    height: item.height
                )
                context.setFillColor(background.cgColor)
                context.fill(box)
            }
            context.textPosition = CGPoint(x: origin.x, y: baselineY)
            CTLineDraw(line, context)
            baselineY += item.height
        }
    }

    // MARK: - 马赛克

    /// 马赛克的覆盖区域。
    ///
    /// 框选是矩形；涂抹是带半径的路径。两者共用同一套像素化实现，
    /// 差别只在「这个像素是否被覆盖」的判定上。
    private enum MosaicCoverage {
        case rect(PixelRect, cornerRadius: Double)
        case stroke(points: [PixelPoint], radius: Double)

        /// 覆盖区域在**底图坐标**里的包围盒。
        var backdropBounds: PixelRect {
            switch self {
            case let .rect(rect, _):
                return rect

            case let .stroke(points, radius):
                guard let first = points.first else {
                    return PixelRect(origin: .zero, size: PixelSize(width: 0, height: 0))
                }
                var minX = first.x, maxX = first.x
                var minY = first.y, maxY = first.y
                for point in points.dropFirst() {
                    minX = min(minX, point.x)
                    maxX = max(maxX, point.x)
                    minY = min(minY, point.y)
                    maxY = max(maxY, point.y)
                }
                // 笔刷有半径，包围盒必须外扩，否则笔画边缘会被裁掉。
                return PixelRect(
                    origin: PixelPoint(x: minX - radius, y: minY - radius),
                    size: PixelSize(
                        width: (maxX - minX) + radius * 2,
                        height: (maxY - minY) + radius * 2
                    )
                )
            }
        }

        /// 某个底图像素是否落在覆盖区内。
        func covers(backdropX x: Double, backdropY y: Double) -> Bool {
            switch self {
            case let .rect(rect, _):
                return x >= rect.origin.x && x < rect.origin.x + rect.size.width
                    && y >= rect.origin.y && y < rect.origin.y + rect.size.height

            case let .stroke(points, radius):
                guard let first = points.first else { return false }
                if points.count == 1 {
                    return Self.distance(x, y, first.x, first.y) <= radius
                }
                for index in 1 ..< points.count {
                    let a = points[index - 1]
                    let b = points[index]
                    if Self.distanceToSegment(x, y, a, b) <= radius {
                        return true
                    }
                }
                return false
            }
        }

        /// 到覆盖区最近边的距离（仅涂抹用于块级预筛，不要求精确）。
        func distanceToPath(x: Double, y: Double) -> Double {
            switch self {
            case .rect:
                // 矩形直接用包围盒判定，调用方不会走这条路。
                return 0

            case let .stroke(points, _):
                guard let first = points.first else { return .infinity }
                if points.count == 1 {
                    return Self.distance(x, y, first.x, first.y)
                }
                var best = Double.infinity
                for index in 1 ..< points.count {
                    best = min(
                        best,
                        Self.distanceToSegment(x, y, points[index - 1], points[index])
                    )
                }
                return best
            }
        }

        private static func distance(
            _ px: Double, _ py: Double,
            _ ax: Double, _ ay: Double
        ) -> Double {
            let dx = px - ax
            let dy = py - ay
            return (dx * dx + dy * dy).squareRoot()
        }

        private static func distanceToSegment(
            _ px: Double, _ py: Double,
            _ a: PixelPoint, _ b: PixelPoint
        ) -> Double {
            let dx = b.x - a.x
            let dy = b.y - a.y
            let lengthSquared = dx * dx + dy * dy
            guard lengthSquared > 0 else {
                return distance(px, py, a.x, a.y)
            }
            // 投影到线段上并夹到端点，得到真正的线段距离。
            var t = ((px - a.x) * dx + (py - a.y) * dy) / lengthSquared
            t = min(max(t, 0), 1)
            return distance(px, py, a.x + t * dx, a.y + t * dy)
        }
    }

    /// 统一打码入口：支持像素化（`pixelate`）、高斯模糊（`blur`）与纯色遮盖（`solid`）。
    ///
    /// 直接读写位图数据而不经过 CoreGraphics 绘制：
    /// 这是唯一需要「读回像素」的标注，走绘制路径无法实现。
    ///
    /// 正因为它是直接寻址位图，调用者必须提供 `canvasOrigin`：
    /// CGContext 的变换只影响矢量绘制，**不会**改变 `context.data` 的索引基准。
    ///
    /// 对于像素化模式，块网格**锚定在底图原点**，确保同一区域多次涂抹拼缝处不出现半块错位。
    private static func applyMosaic(
        coverage: MosaicCoverage,
        mode: MosaicMode,
        intensity: Double,
        in context: CGContext,
        canvasOrigin: PixelPoint,
        canvasWidth: Int,
        canvasHeight: Int
    ) {
        guard let data = context.data else {
            return
        }

        let bytesPerRow = context.bytesPerRow
        let buffer = data.assumingMemoryBound(to: UInt8.self)

        // 底图坐标 ↔ 画布坐标：canvasX = backdropX - originX。
        // 直接访问 context.data 时坐标是底图坐标，必须显式折算，
        // 否则非零 selection.origin 下马赛克会整体偏移。
        let originX = Int(canvasOrigin.x.rounded())
        let originY = Int(canvasOrigin.y.rounded())

        let bounds = coverage.backdropBounds
        let canvasX0 = max(0, Int(bounds.origin.x.rounded(.down)) - originX)
        let canvasY0 = max(0, Int(bounds.origin.y.rounded(.down)) - originY)
        let canvasX1 = min(
            canvasWidth,
            Int((bounds.origin.x + bounds.size.width).rounded(.up)) - originX
        )
        let canvasY1 = min(
            canvasHeight,
            Int((bounds.origin.y + bounds.size.height).rounded(.up)) - originY
        )
        guard canvasX0 < canvasX1, canvasY0 < canvasY1 else {
            return
        }

        // 涂抹模式与圆角矩形打码统一构建「局部包围盒尺寸」的 8-bit 灰度掩码，
        // 相比分配整幅画布可将大图涂抹内存降低百倍，同时让圆角边缘获得平滑抗锯齿。
        var maskContext: CGContext?
        var maskBuffer: UnsafeMutablePointer<UInt8>?
        let maskWidth = canvasX1 - canvasX0
        let maskHeight = canvasY1 - canvasY0
        switch coverage {
        case let .stroke(points, radius):
            maskContext = makeStrokeMask(
                points: points,
                radius: radius,
                originX: originX,
                originY: originY,
                maskOriginX: canvasX0,
                maskOriginY: canvasY0,
                maskWidth: maskWidth,
                maskHeight: maskHeight
            )
            maskBuffer = maskContext?.data?.assumingMemoryBound(to: UInt8.self)
        case let .rect(rect, cornerRadius) where cornerRadius > 0:
            maskContext = makeRoundedRectMask(
                rect: rect,
                cornerRadius: cornerRadius,
                originX: originX,
                originY: originY,
                maskOriginX: canvasX0,
                maskOriginY: canvasY0,
                maskWidth: maskWidth,
                maskHeight: maskHeight
            )
            maskBuffer = maskContext?.data?.assumingMemoryBound(to: UInt8.self)
        default:
            break
        }
        let maskBytesPerRow = maskContext?.bytesPerRow ?? 0

        switch mode {
        case .pixelate:
            let blockSize = max(2, Int(intensity.rounded()))
            let firstBlockX = Int(floor(Double(canvasX0 + originX) / Double(blockSize)))
            let lastBlockX = Int(floor(Double(canvasX1 - 1 + originX) / Double(blockSize)))
            let firstBlockY = Int(floor(Double(canvasY0 + originY) / Double(blockSize)))
            let lastBlockY = Int(floor(Double(canvasY1 - 1 + originY) / Double(blockSize)))
            let halfDiagonal = Double(blockSize) * 0.7072

            var digestContext: CGContext?
            var digestBuffer: UnsafeMutablePointer<UInt8>?
            if case let .stroke(points, radius) = coverage {
                digestContext = makeStrokeBlockDigest(
                    points: points,
                    radius: radius,
                    blockSize: blockSize,
                    firstBlockX: firstBlockX,
                    firstBlockY: firstBlockY,
                    lastBlockX: lastBlockX,
                    lastBlockY: lastBlockY
                )
                digestBuffer = digestContext?.data?.assumingMemoryBound(to: UInt8.self)
            }

            for blockY in firstBlockY ... lastBlockY {
                let blockY0 = max(canvasY0, blockY * blockSize - originY)
                let blockY1 = min(canvasY1, blockY * blockSize - originY + blockSize)
                guard blockY0 < blockY1 else { continue }

                for blockX in firstBlockX ... lastBlockX {
                    let blockX0 = max(canvasX0, blockX * blockSize - originX)
                    let blockX1 = min(canvasX1, blockX * blockSize - originX + blockSize)
                    guard blockX0 < blockX1 else { continue }

                    if let digestBuffer, let digestContext {
                        let dx = blockX - firstBlockX
                        let dy = blockY - firstBlockY
                        if digestBuffer[dy * digestContext.bytesPerRow + dx] == 0 {
                            continue
                        }
                    }

                    if maskBuffer == nil, digestBuffer == nil, case let .stroke(_, radius) = coverage {
                        let centerX = Double((blockX0 + blockX1) / 2 + originX)
                        let centerY = Double((blockY0 + blockY1) / 2 + originY)
                        if coverage.distanceToPath(x: centerX, y: centerY) - halfDiagonal > radius {
                            continue
                        }
                    }

                    pixelateBlock(
                        x0: blockX0,
                        x1: blockX1,
                        y0: blockY0,
                        y1: blockY1,
                        coverage: coverage,
                        mask: maskBuffer,
                        maskOriginX: canvasX0,
                        maskOriginY: canvasY0,
                        maskBytesPerRow: maskBytesPerRow,
                        originX: originX,
                        originY: originY,
                        buffer: buffer,
                        bytesPerRow: bytesPerRow
                    )
                }
            }

        case .blur:
            applyBlur(
                x0: canvasX0,
                x1: canvasX1,
                y0: canvasY0,
                y1: canvasY1,
                intensity: intensity,
                coverage: coverage,
                mask: maskBuffer,
                maskBytesPerRow: maskBytesPerRow,
                originX: originX,
                originY: originY,
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight,
                buffer: buffer,
                bytesPerRow: bytesPerRow
            )

        case .solid:
            applySolid(
                x0: canvasX0,
                x1: canvasX1,
                y0: canvasY0,
                y1: canvasY1,
                coverage: coverage,
                mask: maskBuffer,
                maskBytesPerRow: maskBytesPerRow,
                originX: originX,
                originY: originY,
                buffer: buffer,
                bytesPerRow: bytesPerRow
            )
        }
    }

    /// 使用 Accelerate 3-Pass 均匀盒滤波（精确收敛至标准高斯分布，搭配 `kvImageEdgeExtend`）
    /// 实现局部高斯模糊打码。
    ///
    /// - Note: 相比单次 Tent + Box（等效 σ 仅约 0.46 × intensity），连续 3 次同半径 `vImageBoxConvolve`
    ///   的等效高斯标准差为 σ = √(r(r + 1)) ≈ r + 0.5，旁瓣振铃极低、字形笔画彻底混融，
    ///   且借助滑动和算法复杂度与半径无关（O(W × H)）。
    private static func applyBlur(
        x0: Int,
        x1: Int,
        y0: Int,
        y1: Int,
        intensity: Double,
        coverage: MosaicCoverage,
        mask: UnsafeMutablePointer<UInt8>?,
        maskBytesPerRow: Int,
        originX: Int,
        originY: Int,
        canvasWidth: Int,
        canvasHeight: Int,
        buffer: UnsafeMutablePointer<UInt8>,
        bytesPerRow: Int
    ) {
        // 下限 14px 保证即便传入旧版较小 intensity，最低等级也拥有 σ ≥ 14.5px 的有效高斯扩散，
        // 避免最低档在常规界面字体上出现肉眼仍能辨认轮廓的欠模糊现象。
        let boxRadius = max(14, min(Int((intensity * 1.05).rounded()), 120))
        let kernelSize = UInt32(boxRadius * 2 + 1)

        // 3 次卷积主能量跨度约为 2 * boxRadius；向四周借取真实画布像素以防局部裁剪接缝，
        // 遇画布真边界则交由 `kvImageEdgeExtend` 延伸像素，消除边缘黑晕。
        let sampleMargin = min(boxRadius * 2, 160)
        let srcX0 = max(0, x0 - sampleMargin)
        let srcY0 = max(0, y0 - sampleMargin)
        let srcX1 = min(canvasWidth, x1 + sampleMargin)
        let srcY1 = min(canvasHeight, y1 + sampleMargin)
        let srcWidth = srcX1 - srcX0
        let srcHeight = srcY1 - srcY0
        guard srcWidth > 0, srcHeight > 0 else {
            return
        }

        let srcRowBytes = srcWidth * 4
        var pingBytes = [UInt8](repeating: 0, count: srcRowBytes * srcHeight)
        var pongBytes = [UInt8](repeating: 0, count: srcRowBytes * srcHeight)

        pingBytes.withUnsafeMutableBytes { rawPing in
            guard let dstPtr = rawPing.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for row in 0 ..< srcHeight {
                let srcRowPtr = buffer + (srcY0 + row) * bytesPerRow + srcX0 * 4
                let localPtr = dstPtr + row * srcRowBytes
                memcpy(localPtr, srcRowPtr, srcRowBytes)
            }
        }

        let blurError: vImage_Error = pingBytes.withUnsafeMutableBytes { rawPing in
            pongBytes.withUnsafeMutableBytes { rawPong in
                var pingBuf = vImage_Buffer(
                    data: rawPing.baseAddress,
                    height: vImagePixelCount(srcHeight),
                    width: vImagePixelCount(srcWidth),
                    rowBytes: srcRowBytes
                )
                var pongBuf = vImage_Buffer(
                    data: rawPong.baseAddress,
                    height: vImagePixelCount(srcHeight),
                    width: vImagePixelCount(srcWidth),
                    rowBytes: srcRowBytes
                )

                let tempSize = vImageBoxConvolve_ARGB8888(
                    &pingBuf,
                    &pongBuf,
                    nil,
                    0,
                    0,
                    kernelSize,
                    kernelSize,
                    nil,
                    vImage_Flags(kvImageEdgeExtend | kvImageGetTempBufferSize)
                )
                guard tempSize >= 0 else { return tempSize }

                var tempBuffer = [UInt8](repeating: 0, count: max(1, tempSize))
                return tempBuffer.withUnsafeMutableBytes { rawTemp in
                    let tempPtr = tempSize > 0 ? rawTemp.baseAddress : nil
                    let flags = vImage_Flags(kvImageEdgeExtend)

                    // 3-Pass Ping-Pong：ping -> pong -> ping -> pong，最终结果稳定落在 pongBytes。
                    let e1 = vImageBoxConvolve_ARGB8888(
                        &pingBuf, &pongBuf, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags
                    )
                    guard e1 == kvImageNoError else { return e1 }

                    let e2 = vImageBoxConvolve_ARGB8888(
                        &pongBuf, &pingBuf, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags
                    )
                    guard e2 == kvImageNoError else { return e2 }

                    return vImageBoxConvolve_ARGB8888(
                        &pingBuf, &pongBuf, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags
                    )
                }
            }
        }
        guard blurError == kvImageNoError else {
            return
        }

        // 将卷积结果按掩码写回主画布：矩形走覆盖判定，涂抹按局部灰度掩码平滑混合。
        for y in y0 ..< y1 {
            let localY = y - srcY0
            let maskRowOffset = (y - y0) * maskBytesPerRow
            for x in x0 ..< x1 {
                let dstOffset = y * bytesPerRow + x * 4
                let blurredOffset = localY * srcRowBytes + (x - srcX0) * 4

                if let mask {
                    let alpha = Int(mask[maskRowOffset + (x - x0)])
                    if alpha == 0 {
                        continue
                    }
                    if alpha == 255 {
                        buffer[dstOffset] = pongBytes[blurredOffset]
                        buffer[dstOffset + 1] = pongBytes[blurredOffset + 1]
                        buffer[dstOffset + 2] = pongBytes[blurredOffset + 2]
                        buffer[dstOffset + 3] = pongBytes[blurredOffset + 3]
                    } else {
                        let inv = 255 - alpha
                        buffer[dstOffset] = UInt8((Int(pongBytes[blurredOffset]) * alpha + Int(buffer[dstOffset]) * inv + 127) / 255)
                        buffer[dstOffset + 1] = UInt8((Int(pongBytes[blurredOffset + 1]) * alpha + Int(buffer[dstOffset + 1]) * inv + 127) / 255)
                        buffer[dstOffset + 2] = UInt8((Int(pongBytes[blurredOffset + 2]) * alpha + Int(buffer[dstOffset + 2]) * inv + 127) / 255)
                        buffer[dstOffset + 3] = UInt8((Int(pongBytes[blurredOffset + 3]) * alpha + Int(buffer[dstOffset + 3]) * inv + 127) / 255)
                    }
                } else if coverage.covers(backdropX: Double(x + originX), backdropY: Double(y + originY)) {
                    buffer[dstOffset] = pongBytes[blurredOffset]
                    buffer[dstOffset + 1] = pongBytes[blurredOffset + 1]
                    buffer[dstOffset + 2] = pongBytes[blurredOffset + 2]
                    buffer[dstOffset + 3] = pongBytes[blurredOffset + 3]
                }
            }
        }
    }

    /// 纯色遮盖打码：按覆盖区域与涂抹掩码填充不透明纯黑遮盖（BGRA = `0, 0, 0, 255`）。
    private static func applySolid(
        x0: Int,
        x1: Int,
        y0: Int,
        y1: Int,
        coverage: MosaicCoverage,
        mask: UnsafeMutablePointer<UInt8>?,
        maskBytesPerRow: Int,
        originX: Int,
        originY: Int,
        buffer: UnsafeMutablePointer<UInt8>,
        bytesPerRow: Int
    ) {
        for y in y0 ..< y1 {
            let maskRowOffset = (y - y0) * maskBytesPerRow
            for x in x0 ..< x1 {
                let offset = y * bytesPerRow + x * 4
                if let mask {
                    let alpha = Int(mask[maskRowOffset + (x - x0)])
                    if alpha == 0 {
                        continue
                    }
                    if alpha == 255 {
                        buffer[offset] = 0
                        buffer[offset + 1] = 0
                        buffer[offset + 2] = 0
                        buffer[offset + 3] = 255
                    } else {
                        let inv = 255 - alpha
                        buffer[offset] = UInt8((Int(buffer[offset]) * inv + 127) / 255)
                        buffer[offset + 1] = UInt8((Int(buffer[offset + 1]) * inv + 127) / 255)
                        buffer[offset + 2] = UInt8((Int(buffer[offset + 2]) * inv + 127) / 255)
                        buffer[offset + 3] = UInt8((255 * alpha + Int(buffer[offset + 3]) * inv + 127) / 255)
                    }
                } else if coverage.covers(backdropX: Double(x + originX), backdropY: Double(y + originY)) {
                    buffer[offset] = 0
                    buffer[offset + 1] = 0
                    buffer[offset + 2] = 0
                    buffer[offset + 3] = 255
                }
            }
        }
    }

    /// 笔迹的**块摘要**：一个像素代表一个马赛克块是否被笔迹经过。
    ///
    /// 为什么需要它：`applyMosaic` 按包围盒遍历块，而包围盒对
    /// 「手抖、来回涂」的笔迹会迅速膨胀——实测一条弯曲笔迹的包围盒覆盖
    /// 11385 块，实际只经过约 500 块，多算的二十倍全花在空块上
    ///（每块还要两遍扫像素）。摘要把范围降回实际经过的块，
    /// 而它本身只有几万个像素，描线成本可以忽略。
    ///
    /// 线宽按块折算并**外扩一个块**：降采样可能让很细的笔迹在块网格上消失，
    /// 外扩是「宁可多算」的保守方向——多算只是慢一点，
    /// 漏算会让马赛克出现缺口。
    private static func makeStrokeBlockDigest(
        points: [PixelPoint],
        radius: Double,
        blockSize: Int,
        firstBlockX: Int,
        firstBlockY: Int,
        lastBlockX: Int,
        lastBlockY: Int
    ) -> CGContext? {
        guard let first = points.first, blockSize > 0 else { return nil }
        let gridWidth = lastBlockX - firstBlockX + 1
        let gridHeight = lastBlockY - firstBlockY + 1
        guard gridWidth > 0, gridHeight > 0 else { return nil }
        guard let digest = CGContext(
            data: nil,
            width: gridWidth,
            height: gridHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        digest.setFillColor(gray: 0, alpha: 1)
        digest.fill(CGRect(x: 0, y: 0, width: gridWidth, height: gridHeight))
        digest.setStrokeColor(gray: 1, alpha: 1)
        digest.setLineWidth(max(1, CGFloat(radius) * 2 / CGFloat(blockSize) + 2))
        digest.setLineCap(.round)
        digest.setLineJoin(.round)

        // Y 轴翻转，与掩码同理：块号向下增长，而 CGContext 位图原点在左下。
        digest.translateBy(x: 0, y: CGFloat(gridHeight))
        digest.scaleBy(x: 1, y: -1)

        func digestPoint(_ point: PixelPoint) -> CGPoint {
            CGPoint(
                x: CGFloat(point.x) / CGFloat(blockSize) - CGFloat(firstBlockX),
                y: CGFloat(point.y) / CGFloat(blockSize) - CGFloat(firstBlockY)
            )
        }

        digest.beginPath()
        digest.move(to: digestPoint(first))
        for point in points.dropFirst() {
            digest.addLine(to: digestPoint(point))
        }
        if points.count == 1 {
            digest.addLine(to: digestPoint(first))
        }
        digest.strokePath()

        return digest
    }

    /// 把笔迹描成一条粗线，作为涂抹的局部覆盖掩码。
    ///
    /// 描线交给 CoreGraphics：它是高度优化的扫描线填充，比在 Swift 里
    /// 逐像素算距离快几个数量级，也不需要自己处理圆头、圆转角与重叠段。
    ///
    /// 掩码仅按笔迹在画布内的裁剪包围盒 `maskWidth × maskHeight` 分配，
    /// **非零即覆盖**，可将大图单笔涂抹内存开销降低百倍。
    private static func makeStrokeMask(
        points: [PixelPoint],
        radius: Double,
        originX: Int,
        originY: Int,
        maskOriginX: Int,
        maskOriginY: Int,
        maskWidth: Int,
        maskHeight: Int
    ) -> CGContext? {
        guard maskWidth > 0, maskHeight > 0, let first = points.first else {
            return nil
        }
        guard let mask = CGContext(
            data: nil,
            width: maskWidth,
            height: maskHeight,
            bitsPerComponent: 8,
            bytesPerRow: maskWidth,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        mask.setFillColor(gray: 0, alpha: 1)
        mask.fill(CGRect(x: 0, y: 0, width: maskWidth, height: maskHeight))
        mask.setStrokeColor(gray: 1, alpha: 1)
        // 直径 = 2 × 半径。半径可能小于 1（阈值下限），描出 0 宽度会什么都画不出。
        mask.setLineWidth(max(1, CGFloat(radius) * 2))
        mask.setLineCap(.round)
        mask.setLineJoin(.round)

        // 局部掩码坐标是（模型坐标 − 画布原点 − 局部包围盒偏移），
        // 而 CGContext 位图原点在左下，因此沿 maskHeight 翻转 Y 轴。
        mask.translateBy(x: 0, y: CGFloat(maskHeight))
        mask.scaleBy(x: 1, y: -1)

        let localOriginX = CGFloat(originX + maskOriginX)
        let localOriginY = CGFloat(originY + maskOriginY)
        func localPoint(_ point: PixelPoint) -> CGPoint {
            CGPoint(x: CGFloat(point.x) - localOriginX, y: CGFloat(point.y) - localOriginY)
        }

        mask.beginPath()
        mask.move(to: localPoint(first))
        for point in points.dropFirst() {
            mask.addLine(to: localPoint(point))
        }
        // 单点笔迹：补一段零长度线段，靠 round cap 画出一个圆盘。
        if points.count == 1 {
            mask.addLine(to: localPoint(first))
        }
        mask.strokePath()

        return mask
    }

    /// 为圆角矩形马赛克构建局部 8-bit 抗锯齿灰度掩码。
    private static func makeRoundedRectMask(
        rect: PixelRect,
        cornerRadius: Double,
        originX: Int,
        originY: Int,
        maskOriginX: Int,
        maskOriginY: Int,
        maskWidth: Int,
        maskHeight: Int
    ) -> CGContext? {
        guard maskWidth > 0, maskHeight > 0, rect.isNonEmpty else {
            return nil
        }
        guard let mask = CGContext(
            data: nil,
            width: maskWidth,
            height: maskHeight,
            bitsPerComponent: 8,
            bytesPerRow: maskWidth,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        mask.setFillColor(gray: 0, alpha: 1)
        mask.fill(CGRect(x: 0, y: 0, width: maskWidth, height: maskHeight))
        mask.setAllowsAntialiasing(true)
        mask.setShouldAntialias(true)

        mask.translateBy(x: 0, y: CGFloat(maskHeight))
        mask.scaleBy(x: 1, y: -1)

        let localRect = CGRect(
            x: CGFloat(rect.origin.x) - CGFloat(originX + maskOriginX),
            y: CGFloat(rect.origin.y) - CGFloat(originY + maskOriginY),
            width: CGFloat(rect.size.width),
            height: CGFloat(rect.size.height)
        )
        let clampedRadius = min(CGFloat(max(0, cornerRadius)), min(localRect.width, localRect.height) / 2)
        let path = CGPath(
            roundedRect: localRect,
            cornerWidth: clampedRadius,
            cornerHeight: clampedRadius,
            transform: nil
        )
        mask.addPath(path)
        mask.setFillColor(gray: 1, alpha: 1)
        mask.fillPath()

        return mask
    }

    /// 把画布上的一个小块像素化。
    ///
    /// 两遍扫描：先对**被覆盖的**像素求平均，再把这些像素统一写成平均值。
    ///
    /// - 只写回被覆盖的像素，因此马赛克形状与笔刷形状一致，
    ///   不会因为按块取整而外扩成方块。
    /// - 只有一次「读原始值 → 求平均 → 写回」，一笔内部重叠的点
    ///   不会把已经模糊过的结果再模糊一次。
    private static func pixelateBlock(
        x0: Int,
        x1: Int,
        y0: Int,
        y1: Int,
        coverage: MosaicCoverage,
        mask: UnsafeMutablePointer<UInt8>?,
        maskOriginX: Int,
        maskOriginY: Int,
        maskBytesPerRow: Int,
        originX: Int,
        originY: Int,
        buffer: UnsafeMutablePointer<UInt8>,
        bytesPerRow: Int
    ) {
        var sumB = 0
        var sumG = 0
        var sumR = 0
        var sumA = 0
        var count = 0

        /// 像素是否被马赛克覆盖。
        ///
        /// 涂抹走局部掩码查表（O(1)），矩形仍走几何判定（本身就是 O(1)）。
        /// 两者语义相同：掩码就是「几何判定」预先光栅化的结果。
        func isCovered(_ x: Int, _ y: Int) -> Bool {
            if let mask {
                return mask[(y - maskOriginY) * maskBytesPerRow + (x - maskOriginX)] != 0
            }
            return coverage.covers(
                backdropX: Double(x + originX),
                backdropY: Double(y + originY)
            )
        }

        for y in y0 ..< y1 {
            for x in x0 ..< x1 {
                guard isCovered(x, y) else { continue }
                // BGRA（byteOrder32Little + premultipliedFirst）
                let offset = y * bytesPerRow + x * 4
                sumB += Int(buffer[offset])
                sumG += Int(buffer[offset + 1])
                sumR += Int(buffer[offset + 2])
                sumA += Int(buffer[offset + 3])
                count += 1
            }
        }

        guard count > 0 else {
            return
        }

        let avgB = UInt8(sumB / count)
        let avgG = UInt8(sumG / count)
        let avgR = UInt8(sumR / count)
        let avgA = UInt8(sumA / count)

        for y in y0 ..< y1 {
            for x in x0 ..< x1 {
                guard isCovered(x, y) else { continue }
                let offset = y * bytesPerRow + x * 4
                buffer[offset] = avgB
                buffer[offset + 1] = avgG
                buffer[offset + 2] = avgR
                buffer[offset + 3] = avgA
            }
        }
    }

    // MARK: - 手绘微扰渲染辅助

    /// 基于标注 UUID 字节序列的确定性伪随机数生成器，保证重绘不抖动且跨进程一致。
    private struct SketchyRandom {
        private var state: UInt64

        init(seedID: UUID?) {
            if let uuid = seedID?.uuid {
                let hi = UInt64(uuid.0) << 56 | UInt64(uuid.1) << 48 | UInt64(uuid.2) << 40 | UInt64(uuid.3) << 32
                    | UInt64(uuid.4) << 24 | UInt64(uuid.5) << 16 | UInt64(uuid.6) << 8 | UInt64(uuid.7)
                let lo = UInt64(uuid.8) << 56 | UInt64(uuid.9) << 48 | UInt64(uuid.10) << 40 | UInt64(uuid.11) << 32
                    | UInt64(uuid.12) << 24 | UInt64(uuid.13) << 16 | UInt64(uuid.14) << 8 | UInt64(uuid.15)
                var mixed = hi ^ (lo &* 0x9E37_79B9_7F4A_7C15)
                mixed ^= mixed >> 30
                mixed &*= 0xBF58_476D_1CE4_E5B9
                mixed ^= mixed >> 27
                mixed &*= 0x94D0_49BB_1331_11EB
                mixed ^= mixed >> 31
                state = mixed == 0 ? 0x9E37_79B9_7F4A_7C15 : mixed
            } else {
                state = 0x9E37_79B9_7F4A_7C15
            }
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        /// 生成 `[-1.0, 1.0]` 范围内的确定性随机浮点数。
        mutating func nextUnit() -> Double {
            let value = Double(nextUInt64() >> 11) / Double(1 << 53)
            return value * 2.0 - 1.0
        }
    }

    /// 计算单笔手绘有机走形基准幅度（兼顾细线可读性与粗线形态稳定，避免弯曲失真）。
    private static func inkyWobbleAmplitude(for stroke: StrokeStyle, span: Double) -> Double {
        let base = max(2.2, min(9.5, span * 0.022))
        let strokeFloor = min(max(1.8, stroke.width * 0.36), 3.8)
        return min(max(base, strokeFloor), max(1.2, span * 0.068))
    }

    /// 采样一条干净的单笔手绘直线中心线：以笃定单拱手腕微弧为主，抑制高频蛇形波动。
    private static func sampleInkyLine(
        from a: CGPoint,
        to b: CGPoint,
        wobble: Double,
        overshoot: Double,
        jitterEndpoints: Bool,
        rng: inout SketchyRandom
    ) -> [CGPoint] {
        let dx = Double(b.x - a.x)
        let dy = Double(b.y - a.y)
        let len = hypot(dx, dy)
        guard len > 0.5 else { return [a, b] }
        let ux = dx / len
        let uy = dy / len
        let nx = -uy
        let ny = ux

        let endCap = jitterEndpoints ? min(wobble * 0.36, min(4.5, len * 0.032)) : 0
        let startExt = overshoot > 0 ? (0.35 + (rng.nextUnit() + 1.0) * 0.35) * overshoot : 0
        let endExt = overshoot > 0 ? (0.35 + (rng.nextUnit() + 1.0) * 0.35) * overshoot : 0
        let pStart = CGPoint(
            x: Double(a.x) - ux * startExt + (jitterEndpoints ? rng.nextUnit() * endCap : 0),
            y: Double(a.y) - uy * startExt + (jitterEndpoints ? rng.nextUnit() * endCap : 0)
        )
        let pEnd = CGPoint(
            x: Double(b.x) + ux * endExt + (jitterEndpoints ? rng.nextUnit() * endCap : 0),
            y: Double(b.y) + uy * endExt + (jitterEndpoints ? rng.nextUnit() * endCap : 0)
        )

        // 主弓弯（模拟手腕自然单拱）+ 极低频轻柔微摆（0.8~1.25 周期），彻底消除 S 扭结与软塌蛇形感。
        let mainBow = (rng.nextUnit() >= 0 ? 1.0 : -1.0) * (0.48 + abs(rng.nextUnit()) * 0.52) * wobble
        let waveAmp = wobble * 0.16
        let waveFreq = 0.80 + (rng.nextUnit() + 1.0) * 0.22
        let wavePhase = rng.nextUnit() * .pi

        let steps = min(44, max(14, Int((len / 12.0).rounded())))
        var pts: [CGPoint] = []
        pts.reserveCapacity(steps + 1)
        for i in 0 ... steps {
            let t = Double(i) / Double(steps)
            let env = Foundation.sin(.pi * t)
            let offset = mainBow * env + waveAmp * Foundation.sin(t * .pi * 2.0 * waveFreq + wavePhase) * env
            let x = Double(pStart.x) + (Double(pEnd.x) - Double(pStart.x)) * t + nx * offset
            let y = Double(pStart.y) + (Double(pEnd.y) - Double(pStart.y)) * t + ny * offset
            pts.append(CGPoint(x: x, y: y))
        }
        return pts
    }

    /// 采样一条干净的单笔手绘二次贝塞尔中心线（用于手绘曲线箭头杆身与单翼）。
    private static func sampleInkyQuadCurve(
        start: CGPoint,
        control: CGPoint,
        end: CGPoint,
        wobble: Double,
        rng: inout SketchyRandom
    ) -> [CGPoint] {
        let approxLen = hypot(Double(control.x - start.x), Double(control.y - start.y))
            + hypot(Double(end.x - control.x), Double(end.y - control.y))
        let steps = min(44, max(12, Int((approxLen / 12.0).rounded())))
        let waveAmp = wobble * 0.34
        let waveFreq = 0.85 + (rng.nextUnit() + 1.0) * 0.25
        let wavePhase = rng.nextUnit() * .pi
        let ctrlJitter = CGPoint(
            x: Double(control.x) + rng.nextUnit() * wobble * 0.45,
            y: Double(control.y) + rng.nextUnit() * wobble * 0.45
        )

        var pts: [CGPoint] = []
        pts.reserveCapacity(steps + 1)
        for i in 0 ... steps {
            let t = Double(i) / Double(steps)
            let omt = 1.0 - t
            let bx = omt * omt * Double(start.x) + 2 * omt * t * Double(ctrlJitter.x) + t * t * Double(end.x)
            let by = omt * omt * Double(start.y) + 2 * omt * t * Double(ctrlJitter.y) + t * t * Double(end.y)
            let tx = 2 * omt * (Double(ctrlJitter.x) - Double(start.x)) + 2 * t * (Double(end.x) - Double(ctrlJitter.x))
            let ty = 2 * omt * (Double(ctrlJitter.y) - Double(start.y)) + 2 * t * (Double(end.y) - Double(ctrlJitter.y))
            let tLen = max(0.001, hypot(tx, ty))
            let nx = -ty / tLen
            let ny = tx / tLen
            let env = Foundation.sin(.pi * t)
            let offset = waveAmp * Foundation.sin(t * .pi * 2.0 * waveFreq + wavePhase) * env
            pts.append(CGPoint(x: bx + nx * offset, y: by + ny * offset))
        }
        return pts
    }

    /// 采样单笔手绘椭圆中心线：一气呵成扫过 `1.06` 圈，具备灵动手绘椭圆韵律且收尾克制干净无细须。
    private static func sampleInkyEllipse(
        cx: Double,
        cy: Double,
        rx: Double,
        ry: Double,
        wobble: Double,
        rng: inout SketchyRandom
    ) -> [CGPoint] {
        let perimeter = .pi * (3 * (rx + ry) - ((3 * rx + ry) * (rx + 3 * ry)).squareRoot())
        let steps = min(72, max(28, Int((perimeter / 12.0).rounded())))
        let startAngle = -Double.pi * 0.5 + rng.nextUnit() * 0.6
        let overlap = 0.045 + (rng.nextUnit() + 1.0) * 0.015
        let totalSweep = (.pi * 2.0) * (1.0 + overlap)

        let phase2 = rng.nextUnit() * .pi
        let phase3 = rng.nextUnit() * .pi
        // 强化二阶柔和椭偏（1.25×）提升细线手绘随性感，同时收紧收笔外撇避免浮出多余细须。
        let harm2 = (rng.nextUnit() >= 0 ? 1.0 : -1.0) * (0.55 + abs(rng.nextUnit()) * 0.45) * wobble * 1.25
        let harm3 = rng.nextUnit() * wobble * 0.34
        let tailKickDir = rng.nextUnit() >= 0 ? 1.0 : -1.0
        let tailKickAmp = min(wobble * 0.45, max(1.2, min(rx, ry) * 0.025))

        var pts: [CGPoint] = []
        pts.reserveCapacity(steps + 1)
        for i in 0 ... steps {
            let t = Double(i) / Double(steps)
            let angle = startAngle + t * totalSweep
            let organic = harm2 * Foundation.sin(2 * angle + phase2)
                + harm3 * Foundation.cos(3 * angle + phase3)
            let tailProgress = max(0.0, (t - 0.90) / 0.10)
            let tailLift = tailKickDir * tailKickAmp * tailProgress * tailProgress
            let delta = organic + tailLift
            let sx = max(0.72, 1.0 + delta / max(14.0, rx))
            let sy = max(0.72, 1.0 + delta / max(14.0, ry))
            pts.append(CGPoint(
                x: cx + rx * sx * Foundation.cos(angle),
                y: cy + ry * sy * Foundation.sin(angle)
            ))
        }
        return pts
    }

    /// 采样单笔连贯手绘圆角矩形中心线：平滑四边 + 柔软圆角 + 克制干脆的起笔合口收锋。
    private static func sampleInkyRoundedRect(
        in rect: CGRect,
        radius: Double,
        wobble: Double,
        strokeWidth: Double,
        rng: inout SketchyRandom
    ) -> [CGPoint] {
        let r = min(radius, Double(min(rect.width, rect.height)) / 2)
        let minX = Double(rect.minX)
        let maxX = Double(rect.maxX)
        let minY = Double(rect.minY)
        let maxY = Double(rect.maxY)

        var base: [CGPoint] = []
        base.reserveCapacity(72)

        func appendSegment(_ p0: CGPoint, _ p1: CGPoint, edgeWobble: Double) {
            let len = hypot(Double(p1.x - p0.x), Double(p1.y - p0.y))
            guard len > 0.5 else { return }
            let nx = -Double(p1.y - p0.y) / len
            let ny = Double(p1.x - p0.x) / len
            let count = min(14, max(4, Int((len / 20.0).rounded())))
            let bow = (rng.nextUnit() >= 0 ? 1.0 : -1.0) * (0.42 + abs(rng.nextUnit()) * 0.50) * edgeWobble
            let startIdx = base.isEmpty ? 0 : 1
            for i in startIdx ... count {
                let t = Double(i) / Double(count)
                let env = Foundation.sin(.pi * t)
                base.append(CGPoint(
                    x: Double(p0.x) + (Double(p1.x) - Double(p0.x)) * t + nx * bow * env,
                    y: Double(p0.y) + (Double(p1.y) - Double(p0.y)) * t + ny * bow * env
                ))
            }
        }

        func appendCornerArc(cx: Double, cy: Double, startAngle: Double, endAngle: Double) {
            let arcSteps = max(4, min(8, Int((r / 6.0).rounded())))
            let rxJitter = r * (1.0 + rng.nextUnit() * 0.07)
            let ryJitter = r * (1.0 + rng.nextUnit() * 0.07)
            for i in 1 ... arcSteps {
                let t = Double(i) / Double(arcSteps)
                let ang = startAngle + (endAngle - startAngle) * t
                base.append(CGPoint(
                    x: cx + rxJitter * Foundation.cos(ang),
                    y: cy + ryJitter * Foundation.sin(ang)
                ))
            }
        }

        appendSegment(CGPoint(x: minX + r, y: minY), CGPoint(x: maxX - r, y: minY), edgeWobble: wobble)
        appendCornerArc(cx: maxX - r, cy: minY + r, startAngle: -.pi / 2, endAngle: 0)
        appendSegment(CGPoint(x: maxX, y: minY + r), CGPoint(x: maxX, y: maxY - r), edgeWobble: wobble)
        appendCornerArc(cx: maxX - r, cy: maxY - r, startAngle: 0, endAngle: .pi / 2)
        appendSegment(CGPoint(x: maxX - r, y: maxY), CGPoint(x: minX + r, y: maxY), edgeWobble: wobble)
        appendCornerArc(cx: minX + r, cy: maxY - r, startAngle: .pi / 2, endAngle: .pi)
        appendSegment(CGPoint(x: minX, y: maxY - r), CGPoint(x: minX, y: minY + r), edgeWobble: wobble)
        appendCornerArc(cx: minX + r, cy: minY + r, startAngle: .pi, endAngle: .pi * 1.5)

        // 克制合口搭接（1~2 点，法向偏移 <= strokeWidth * 0.25），干脆利落不拖细毛丝。
        if base.count > 3 {
            let maxShift = min(1.8, strokeWidth * 0.24)
            let overlapPts = base[1 ... 2].enumerated().map { idx, pt in
                let frac = Double(idx + 1) * 0.5
                return CGPoint(
                    x: Double(pt.x) + rng.nextUnit() * maxShift * 0.4,
                    y: Double(pt.y) + rng.nextUnit() * maxShift * frac
                )
            }
            base.append(contentsOf: overlapPts)
        }
        return base
    }

    /// 两笔独立干净的手写开放式箭头双翼（分别从箭尖甩向左右翼尖，舒展利落、绝不折返发胖粘连）。
    private static func drawInkyArrowWings(
        tip: CGPoint,
        ux: Double,
        uy: Double,
        nx: Double,
        ny: Double,
        halfWidth: Double,
        headLength: Double,
        stroke: StrokeStyle,
        rng: inout SketchyRandom,
        in context: CGContext
    ) {
        // 保证粗线宽与曲线末端下 V 形开口依然舒展清晰，绝不糊成团块。
        let effectiveHead = max(headLength, stroke.width * 3.0)
        let effectiveHalfWidth = max(halfWidth, stroke.width * 1.85) * 1.26
        let base = CGPoint(x: Double(tip.x) - ux * effectiveHead, y: Double(tip.y) - uy * effectiveHead)
        let wingJitter = min(max(1.4, stroke.width * 0.32), max(1.0, effectiveHead * 0.10))

        let leftTip = CGPoint(
            x: Double(base.x) + nx * effectiveHalfWidth + rng.nextUnit() * wingJitter * 0.4,
            y: Double(base.y) + ny * effectiveHalfWidth + rng.nextUnit() * wingJitter * 0.4
        )
        let rightTip = CGPoint(
            x: Double(base.x) - nx * effectiveHalfWidth + rng.nextUnit() * wingJitter * 0.4,
            y: Double(base.y) - ny * effectiveHalfWidth + rng.nextUnit() * wingJitter * 0.4
        )

        // 控制点轻微向外舒展，保持开放优雅的 V 形羽翼呼吸感。
        let leftCtrl = CGPoint(
            x: (Double(tip.x) + Double(leftTip.x)) * 0.5 + nx * effectiveHalfWidth * 0.14,
            y: (Double(tip.y) + Double(leftTip.y)) * 0.5 + ny * effectiveHalfWidth * 0.14
        )
        let rightCtrl = CGPoint(
            x: (Double(tip.x) + Double(rightTip.x)) * 0.5 - nx * effectiveHalfWidth * 0.14,
            y: (Double(tip.y) + Double(rightTip.y)) * 0.5 - ny * effectiveHalfWidth * 0.14
        )

        let wingStroke = StrokeStyle(
            color: stroke.color,
            width: max(1.4, stroke.width * 0.88),
            dash: nil,
            isSketchy: true
        )
        let wingLeft = sampleInkyQuadCurve(start: tip, control: leftCtrl, end: leftTip, wobble: wingJitter * 0.35, rng: &rng)
        let wingRight = sampleInkyQuadCurve(start: tip, control: rightCtrl, end: rightTip, wobble: wingJitter * 0.35, rng: &rng)

        fillInkyStroke(
            centerline: wingLeft,
            stroke: wingStroke,
            startTaper: 0.72,
            endTaper: 0.24,
            rng: &rng,
            in: context
        )
        fillInkyStroke(
            centerline: wingRight,
            stroke: wingStroke,
            startTaper: 0.72,
            endTaper: 0.24,
            rng: &rng,
            in: context
        )
    }

    /// 将已有折线（如历史自由画笔点列）按等弧长平滑重采样，供压感墨水引擎渲染。
    private static func resampleSmoothPolyline(_ points: [CGPoint], maxPoints: Int) -> [CGPoint] {
        guard points.count >= 2 else { return points }
        var lengths: [Double] = [0]
        lengths.reserveCapacity(points.count)
        for i in 1 ..< points.count {
            let d = hypot(Double(points[i].x - points[i - 1].x), Double(points[i].y - points[i - 1].y))
            lengths.append(lengths[i - 1] + d)
        }
        let total = lengths.last ?? 0
        guard total > 0.5 else { return points }

        let targetCount = min(maxPoints, max(12, Int((total / 8.0).rounded()) + 1))
        var out: [CGPoint] = []
        out.reserveCapacity(targetCount)
        var seg = 0
        for i in 0 ..< targetCount {
            let dist = total * Double(i) / Double(targetCount - 1)
            while seg + 1 < lengths.count - 1 && lengths[seg + 1] < dist {
                seg += 1
            }
            let segStart = lengths[seg]
            let segLen = max(0.0001, lengths[seg + 1] - segStart)
            let t = min(1.0, max(0.0, (dist - segStart) / segLen))
            let a = points[seg]
            let b = points[seg + 1]
            out.append(CGPoint(
                x: Double(a.x) + (Double(b.x) - Double(a.x)) * t,
                y: Double(a.y) + (Double(b.y) - Double(a.y)) * t
            ))
        }
        return out
    }

    /// 核心单笔变宽压感墨水轮廓渲染器：
    ///
    /// 采用低频平滑压感（细线鲜明、粗线收敛不蚯蚓化）+ 拐角温和顿墨 + 起收笔自然笔锋，
    /// 经二次贝塞尔中点平滑后一次 `fillPath()` 完成绘制（零重影、单笔极干净、耗时 < 0.05ms）。
    private static func fillInkyStroke(
        centerline: [CGPoint],
        stroke: StrokeStyle,
        startTaper: Double,
        endTaper: Double,
        rng: inout SketchyRandom,
        in context: CGContext
    ) {
        guard centerline.count >= 2, stroke.width > 0 else {
            return
        }

        // 若启用了虚线样式，将中心线按虚线段长拆分为多段独立墨水短笔画，每段自带轻盈笔锋。
        if let dash = stroke.dash, !dash.isEmpty {
            let segments = splitPolylineByDash(centerline, dash: dash)
            let solidStroke = StrokeStyle(color: stroke.color, width: stroke.width, dash: nil, isSketchy: true)
            for seg in segments where seg.count >= 2 {
                fillInkyStroke(
                    centerline: seg,
                    stroke: solidStroke,
                    startTaper: 0.48,
                    endTaper: 0.42,
                    rng: &rng,
                    in: context
                )
            }
            return
        }

        // 过滤极近重复点，防止切向量退化。
        var pts: [CGPoint] = [centerline[0]]
        pts.reserveCapacity(centerline.count)
        for pt in centerline.dropFirst() {
            if let last = pts.last, hypot(Double(pt.x - last.x), Double(pt.y - last.y)) > 0.35 {
                pts.append(pt)
            }
        }
        guard pts.count >= 2 else { return }

        // 计算累计弧长与总长。
        var cumLen: [Double] = [0]
        cumLen.reserveCapacity(pts.count)
        for i in 1 ..< pts.count {
            let d = hypot(Double(pts[i].x - pts[i - 1].x), Double(pts[i].y - pts[i - 1].y))
            cumLen.append(cumLen[i - 1] + d)
        }
        let totalLen = cumLen.last ?? 0
        guard totalLen > 0.5 else { return }

        // 大气低频手腕压感呼吸波（0.55~1.05 主周期，杜绝粗线高频鼓包蚯蚓感）。
        let freq1 = 0.55 + (rng.nextUnit() + 1.0) * 0.25
        let phase1 = rng.nextUnit() * .pi
        let freq2 = 1.15 + (rng.nextUnit() + 1.0) * 0.30
        let phase2 = rng.nextUnit() * .pi
        let asymPhase = rng.nextUnit() * .pi

        // 压感波动按线宽自适应：细线保持鲜明动态可读，粗线温和收敛确保轮廓挺括饱满。
        let thicknessRatio = min(1.0, max(0.0, (stroke.width - 4.0) / 4.0))
        let amp1 = 0.24 - 0.10 * thicknessRatio
        let amp2 = 0.08 - 0.03 * thicknessRatio

        let baseRadius = max(0.85, stroke.width * 0.52)
        let n = pts.count
        var leftHull: [CGPoint] = []
        var rightHull: [CGPoint] = []
        leftHull.reserveCapacity(n)
        rightHull.reserveCapacity(n)

        var prevUnit = CGPoint(x: 1, y: 0)
        for i in 0 ..< n {
            let u = cumLen[i] / totalLen

            let tx: Double
            let ty: Double
            var turnAngle = 0.0
            if i == 0 {
                let dx = Double(pts[1].x - pts[0].x)
                let dy = Double(pts[1].y - pts[0].y)
                let l = max(0.0001, hypot(dx, dy))
                tx = dx / l
                ty = dy / l
            } else if i == n - 1 {
                let dx = Double(pts[n - 1].x - pts[n - 2].x)
                let dy = Double(pts[n - 1].y - pts[n - 2].y)
                let l = max(0.0001, hypot(dx, dy))
                tx = dx / l
                ty = dy / l
            } else {
                let dx1 = Double(pts[i].x - pts[i - 1].x)
                let dy1 = Double(pts[i].y - pts[i - 1].y)
                let l1 = max(0.0001, hypot(dx1, dy1))
                let u1x = dx1 / l1
                let u1y = dy1 / l1

                let dx2 = Double(pts[i + 1].x - pts[i].x)
                let dy2 = Double(pts[i + 1].y - pts[i].y)
                let l2 = max(0.0001, hypot(dx2, dy2))
                let u2x = dx2 / l2
                let u2y = dy2 / l2

                let dotVal = min(1.0, max(-1.0, u1x * u2x + u1y * u2y))
                turnAngle = Foundation.acos(dotVal)

                let sx = u1x + u2x
                let sy = u1y + u2y
                let sl = hypot(sx, sy)
                if sl > 0.001 {
                    tx = sx / sl
                    ty = sy / sl
                } else {
                    tx = u1x
                    ty = u1y
                }
            }
            prevUnit = CGPoint(x: tx, y: ty)
            let nx = -ty
            let ny = tx

            // 1. 低频流畅压感起伏
            let pressure = 1.0
                + amp1 * Foundation.sin(u * .pi * 2.0 * freq1 + phase1)
                + amp2 * Foundation.cos(u * .pi * 2.0 * freq2 + phase2)

            // 2. 转角温和顿墨（仅对平缓圆弧转弯加微润 10%，不发胖）
            let cornerPool = 1.0 + 0.10 * min(1.0, turnAngle / 1.2)

            // 3. 起笔与收笔自然笔锋锥度
            var taper = 1.0
            let startZone = 0.13
            let endZone = 0.16
            if u < startZone {
                let s = u / startZone
                let ease = s * (2.0 - s)
                taper *= startTaper + (1.0 - startTaper) * ease
            }
            if u > (1.0 - endZone) {
                let s = (1.0 - u) / endZone
                let ease = s * (2.0 - s)
                taper *= endTaper + (1.0 - endTaper) * ease
            }

            // 4. 极细微左右岸有机不对称（0.025）
            let edgeAsym = 0.025 * Foundation.sin(u * .pi * 2.5 + asymPhase)
            let rCore = max(0.45, baseRadius * pressure * cornerPool * taper)
            let rLeft = rCore * (1.0 + edgeAsym)
            let rRight = rCore * (1.0 - edgeAsym)

            let p = pts[i]
            leftHull.append(CGPoint(x: Double(p.x) + nx * rLeft, y: Double(p.y) + ny * rLeft))
            rightHull.append(CGPoint(x: Double(p.x) - nx * rRight, y: Double(p.y) - ny * rRight))
        }

        // 构造带平滑圆弧起止笔帽的闭合轮廓点列。
        var outline: [CGPoint] = []
        outline.reserveCapacity(n * 2 + 10)
        outline.append(contentsOf: leftHull)

        let lastPt = pts[n - 1]
        let lastR = max(0.45, hypot(Double(leftHull[n - 1].x - lastPt.x), Double(leftHull[n - 1].y - lastPt.y)))
        let endBaseAngle = Foundation.atan2(Double(leftHull[n - 1].y - lastPt.y), Double(leftHull[n - 1].x - lastPt.x))
        for step in 1 ..< 4 {
            let ang = endBaseAngle - (.pi * Double(step) / 4.0)
            let tipExtend = step == 2 ? lastR * 0.18 : 0
            outline.append(CGPoint(
                x: Double(lastPt.x) + Foundation.cos(ang) * lastR + Double(prevUnit.x) * tipExtend,
                y: Double(lastPt.y) + Foundation.sin(ang) * lastR + Double(prevUnit.y) * tipExtend
            ))
        }

        outline.append(contentsOf: rightHull.reversed())

        let firstPt = pts[0]
        let firstR = max(0.45, hypot(Double(rightHull[0].x - firstPt.x), Double(rightHull[0].y - firstPt.y)))
        let startBaseAngle = Foundation.atan2(Double(rightHull[0].y - firstPt.y), Double(rightHull[0].x - firstPt.x))
        for step in 1 ..< 4 {
            let ang = startBaseAngle - (.pi * Double(step) / 4.0)
            outline.append(CGPoint(
                x: Double(firstPt.x) + Foundation.cos(ang) * firstR,
                y: Double(firstPt.y) + Foundation.sin(ang) * firstR
            ))
        }

        guard outline.count >= 3 else { return }

        let inkPath = CGMutablePath()
        let firstMid = CGPoint(
            x: (outline[0].x + outline[1].x) * 0.5,
            y: (outline[0].y + outline[1].y) * 0.5
        )
        inkPath.move(to: firstMid)
        for i in 1 ..< outline.count {
            let curr = outline[i]
            let next = outline[(i + 1) % outline.count]
            let mid = CGPoint(x: (curr.x + next.x) * 0.5, y: (curr.y + next.y) * 0.5)
            inkPath.addQuadCurve(to: mid, control: curr)
        }
        inkPath.addQuadCurve(to: firstMid, control: outline[0])
        inkPath.closeSubpath()

        context.addPath(inkPath)
        context.setFillColor(stroke.color.cgColor)
        context.fillPath()
    }

    /// 按虚线图案切分中心线，使虚线手绘同样享受单笔变宽压感笔锋。
    private static func splitPolylineByDash(_ points: [CGPoint], dash: [Double]) -> [[CGPoint]] {
        let pattern = dash.map { max(1.0, $0) }
        guard !pattern.isEmpty, points.count >= 2 else { return [points] }

        var result: [[CGPoint]] = []
        var current: [CGPoint] = []
        var patternIndex = 0
        var isDraw = true
        var remaining = pattern[0]

        var currPt = points[0]
        if isDraw { current.append(currPt) }

        for nextPt in points.dropFirst() {
            var segStart = currPt
            var segRem = hypot(Double(nextPt.x - segStart.x), Double(nextPt.y - segStart.y))
            guard segRem > 0.0001 else { continue }
            let ux = Double(nextPt.x - segStart.x) / segRem
            let uy = Double(nextPt.y - segStart.y) / segRem

            while segRem > 0.0001 {
                if segRem < remaining {
                    segStart = nextPt
                    remaining -= segRem
                    segRem = 0
                    if isDraw { current.append(nextPt) }
                } else {
                    let cut = CGPoint(x: Double(segStart.x) + ux * remaining, y: Double(segStart.y) + uy * remaining)
                    if isDraw {
                        current.append(cut)
                        if current.count >= 2 { result.append(current) }
                        current = []
                    }
                    segStart = cut
                    segRem -= remaining
                    patternIndex = (patternIndex + 1) % pattern.count
                    isDraw.toggle()
                    remaining = pattern[patternIndex]
                    if isDraw { current.append(cut) }
                }
            }
            currPt = nextPt
        }
        if isDraw && current.count >= 2 {
            result.append(current)
        }
        return result
    }

    /// 手绘斜线排线填充（Hachure Fill）：带角度微漂移、疏密随机起伏、参差内缩留白与双档轻重墨感。
    private static func fillSketchyHachure(
        in rect: CGRect,
        clipPath: CGPath,
        fillColor: RGBAColor,
        strokeWidth: Double,
        rng: inout SketchyRandom,
        in context: CGContext
    ) {
        context.saveGState()
        defer { context.restoreGState() }

        context.addPath(clipPath)
        context.clip()

        // 极淡底色保留图形面积辨识度。
        let wash = RGBAColor(r: fillColor.r, g: fillColor.g, b: fillColor.b, a: fillColor.a * 0.20)
        context.setFillColor(wash.cgColor)
        context.fill(rect)

        // 自适应疏朗间距（4K 大框上限 ~64 条，耗时 < 0.3ms），每条带微角度偏移与参差端点留白。
        let totalDiag = Double(rect.width + rect.height)
        let spacing = max(10.0, strokeWidth * 2.9, totalDiag / 64.0)
        let lineAmp = min(4.8, max(2.2, strokeWidth * 0.65))
        let primaryPath = CGMutablePath()
        let lightPath = CGMutablePath()
        let minX = Double(rect.minX)
        let maxX = Double(rect.maxX)
        let minY = Double(rect.minY)
        let maxY = Double(rect.maxY)
        var offset = spacing * 0.72
        var lineIndex = 0

        while offset < totalDiag {
            let jitterOffset = offset + rng.nextUnit() * spacing * 0.24
            let s = minX + minY + jitterOffset
            let rawStartX = max(minX, s - maxY)
            let rawStartY = s - rawStartX
            let rawEndX = min(maxX, s - minY)
            let rawEndY = s - rawEndX
            let len = hypot(rawEndX - rawStartX, rawEndY - rawStartY)
            if len >= 6.0 {
                let ux = (rawEndX - rawStartX) / len
                let uy = (rawEndY - rawStartY) / len
                let nx = -uy
                let ny = ux

                // 两端随机轻微内缩（1.5~4.5px）+ 角度微漂移（±3°），彻底摆脱机械矢量斜线贴边硬切感。
                let insetStart = min(len * 0.16, 1.5 + (rng.nextUnit() + 1.0) * 1.6)
                let insetEnd = min(len * 0.16, 1.5 + (rng.nextUnit() + 1.0) * 1.6)
                let angleSkew = rng.nextUnit() * min(len * 0.045, 5.0)
                let sx = rawStartX + ux * insetStart + nx * angleSkew
                let sy = rawStartY + uy * insetStart + ny * angleSkew
                let ex = rawEndX - ux * insetEnd - nx * angleSkew
                let ey = rawEndY - uy * insetEnd - ny * angleSkew

                let bow = rng.nextUnit() * lineAmp
                let midX = (sx + ex) * 0.5 + nx * bow
                let midY = (sy + ey) * 0.5 + ny * bow

                let targetPath = (lineIndex % 3 == 1) ? lightPath : primaryPath
                targetPath.move(to: CGPoint(x: sx, y: sy))
                targetPath.addQuadCurve(to: CGPoint(x: ex, y: ey), control: CGPoint(x: midX, y: midY))
            }
            offset += spacing * (0.86 + (rng.nextUnit() + 1.0) * 0.14)
            lineIndex += 1
        }

        let primaryAlpha = min(1.0, max(fillColor.a * 1.60, 0.58))
        let primaryStyle = StrokeStyle(
            color: RGBAColor(r: fillColor.r, g: fillColor.g, b: fillColor.b, a: primaryAlpha),
            width: max(1.3, strokeWidth * 0.56),
            dash: nil,
            isSketchy: false
        )
        context.addPath(primaryPath)
        configureStroke(primaryStyle, in: context)
        context.strokePath()

        let lightStyle = StrokeStyle(
            color: RGBAColor(r: fillColor.r, g: fillColor.g, b: fillColor.b, a: primaryAlpha * 0.72),
            width: max(1.0, strokeWidth * 0.44),
            dash: nil,
            isSketchy: false
        )
        context.addPath(lightPath)
        configureStroke(lightStyle, in: context)
        context.strokePath()
    }

    // MARK: - 连续曲率圆角、聚光灯双遮罩光学渐弱、降采样柔焦与多核直合

    /// 聚光灯原始卷积单通道缓冲。
    private struct SpotlightRawMaskBuffer {
        let width: Int
        let height: Int
        let bytes: [UInt8]
    }

    /// 聚光灯降采样柔焦背景 BGRA 缓冲。
    private struct SpotlightBlurredBGRA {
        let width: Int
        let height: Int
        let bytes: [UInt8]
    }

    /// 暗幕光学渐弱 256 级查找表（零内蚀清晰光界 + 外向舞台余光渐弱，彻底消除乳白雾圈）：
    /// - 输入为 3-Pass 盒滤波灰度 `v ∈ 0...255`（0 = 焦点深处，128 = 原始几何边界，255 = 焦点外远处）；
    /// - `t ≤ 0.47`：严格为 0（焦点内部直到紧贴边界 100% 原画全亮）；
    /// - `0.47 < t ≤ 0.56`：紧致顺滑爬坡至 `0.55`（立刻建立清晰但不生硬的舞台光圈界限感）；
    /// - `0.56 < t ≤ 1.00`：沿外向指数余光曲线平滑融入 `1.00`（呈现沉稳高级的光渐弱过渡）。
    private static let spotlightDimFalloffLUT: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for index in 0 ..< 256 {
            let t = Double(index) / 255.0
            let y: Double
            if t <= 0.47 {
                y = 0.0
            } else if t <= 0.56 {
                let s = (t - 0.47) / 0.09
                let smooth = s * s * (3.0 - 2.0 * s)
                y = 0.55 * smooth
            } else {
                let u = (t - 0.56) / 0.44
                y = 0.55 + 0.45 * (1.0 - Foundation.pow(1.0 - u, 2.25))
            }
            table[index] = UInt8(min(255, max(0, Int((y * 255.0).rounded()))))
        }
        return table
    }()

    /// 景深柔焦专用 256 级查找表（与暗幕遮罩彻底解耦）：
    /// - `t ≤ 0.50`：严格为 0（焦点内全部文字/边缘 100% 锐利不发虚）；
    /// - `0.50 < t ≤ 0.58`：3~5px 极干净柔边过渡至 `1.0`（滞后于暗幕起坡，杜绝白底溢色重影）。
    private static let spotlightBlurMaskLUT: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for index in 0 ..< 256 {
            let t = Double(index) / 255.0
            let y: Double
            if t <= 0.50 {
                y = 0.0
            } else if t <= 0.58 {
                let s = (t - 0.50) / 0.08
                y = s * s * (3.0 - 2.0 * s)
            } else {
                y = 1.0
            }
            table[index] = UInt8(min(255, max(0, Int((y * 255.0).rounded()))))
        }
        return table
    }()

    /// 生成降采样 3-Pass 盒滤波原始单通道羽化缓冲（4K 仅 ~500KB、< 0.3ms）。
    private static func makeSpotlightRawFeatherBuffer(
        focusPaths: [CGPath],
        canvasOrigin: PixelPoint,
        canvasWidth: Int,
        canvasHeight: Int,
        featherPx: Double
    ) -> SpotlightRawMaskBuffer? {
        guard !focusPaths.isEmpty, canvasWidth > 0, canvasHeight > 0 else {
            return nil
        }

        let maxDim = max(canvasWidth, canvasHeight)
        let downsample: Int = maxDim > 1200 ? 4 : (maxDim > 320 ? 2 : 1)
        let maskW = max(1, (canvasWidth + downsample - 1) / downsample)
        let maskH = max(1, (canvasHeight + downsample - 1) / downsample)
        let byteCount = maskW * maskH

        var pingBytes = [UInt8](repeating: 255, count: byteCount)
        var pongBytes = [UInt8](repeating: 255, count: byteCount)

        let graySpace = CGColorSpaceCreateDeviceGray()
        let renderedMask: Bool = pingBytes.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let maskCtx = CGContext(
                      data: ptr,
                      width: maskW,
                      height: maskH,
                      bitsPerComponent: 8,
                      bytesPerRow: maskW,
                      space: graySpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            maskCtx.translateBy(x: 0, y: CGFloat(maskH))
            maskCtx.scaleBy(
                x: CGFloat(maskW) / CGFloat(canvasWidth),
                y: -CGFloat(maskH) / CGFloat(canvasHeight)
            )
            maskCtx.translateBy(x: -CGFloat(canvasOrigin.x), y: -CGFloat(canvasOrigin.y))

            maskCtx.setFillColor(gray: 0, alpha: 1)
            for focusPath in focusPaths {
                maskCtx.addPath(focusPath)
                maskCtx.fillPath()
            }
            return true
        }
        guard renderedMask else {
            return nil
        }

        let scaledFeather = featherPx / Double(downsample)
        let boxRadius = max(2, min(24, Int((scaledFeather / 2.2).rounded())))
        let kernelSize = UInt32(boxRadius * 2 + 1)

        let blurError: vImage_Error = pingBytes.withUnsafeMutableBytes { rawPing in
            pongBytes.withUnsafeMutableBytes { rawPong in
                var pingBuf = vImage_Buffer(
                    data: rawPing.baseAddress,
                    height: vImagePixelCount(maskH),
                    width: vImagePixelCount(maskW),
                    rowBytes: maskW
                )
                var pongBuf = vImage_Buffer(
                    data: rawPong.baseAddress,
                    height: vImagePixelCount(maskH),
                    width: vImagePixelCount(maskW),
                    rowBytes: maskW
                )
                let tempSize = vImageBoxConvolve_Planar8(
                    &pingBuf,
                    &pongBuf,
                    nil,
                    0,
                    0,
                    kernelSize,
                    kernelSize,
                    255,
                    vImage_Flags(kvImageEdgeExtend | kvImageGetTempBufferSize)
                )
                guard tempSize >= 0 else { return tempSize }

                var tempBuffer = [UInt8](repeating: 0, count: max(1, tempSize))
                return tempBuffer.withUnsafeMutableBytes { rawTemp in
                    let tempPtr = tempSize > 0 ? rawTemp.baseAddress : nil
                    let flags = vImage_Flags(kvImageEdgeExtend)
                    let e1 = vImageBoxConvolve_Planar8(&pingBuf, &pongBuf, tempPtr, 0, 0, kernelSize, kernelSize, 255, flags)
                    guard e1 == kvImageNoError else { return e1 }
                    let e2 = vImageBoxConvolve_Planar8(&pongBuf, &pingBuf, tempPtr, 0, 0, kernelSize, kernelSize, 255, flags)
                    guard e2 == kvImageNoError else { return e2 }
                    return vImageBoxConvolve_Planar8(&pingBuf, &pongBuf, tempPtr, 0, 0, kernelSize, kernelSize, 255, flags)
                }
            }
        }
        guard blurError == kvImageNoError else {
            return nil
        }

        return SpotlightRawMaskBuffer(width: maskW, height: maskH, bytes: pongBytes)
    }

    /// 供非位图上下文回退使用的灰度遮罩图构造器。
    private static func makeSpotlightMaskCGImage(from rawMask: SpotlightRawMaskBuffer, lut: [UInt8]) -> CGImage? {
        var mapped = rawMask.bytes
        mapped.withUnsafeMutableBufferPointer { dst in
            lut.withUnsafeBufferPointer { table in
                for i in 0 ..< dst.count {
                    dst[i] = table[Int(dst[i])]
                }
            }
        }
        let data = Data(mapped)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: rawMask.width,
            height: rawMask.height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: rawMask.width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// 多核定点双线性直接像素合成聚光灯（支持双遮罩解耦柔焦 + 光学渐弱暗幕，绕过 CoreGraphics CPU Lanczos 瓶颈）。
    private static func compositeSpotlightDirectly(
        rawMask: SpotlightRawMaskBuffer,
        blurredBackground: SpotlightBlurredBGRA?,
        dimOpacity: Double,
        canvasWidth: Int,
        canvasHeight: Int,
        in context: CGContext
    ) {
        guard let rawCanvasData = context.data, canvasWidth > 0, canvasHeight > 0 else {
            return
        }

        let dstBytesPerRow = context.bytesPerRow
        let dimOp255 = min(255, max(0, Int((dimOpacity * 255.0).rounded())))
        let invFullDim255 = 255 - dimOp255

        let maskW = rawMask.width
        let maskH = rawMask.height
        let sameMaskSize = (maskW == canvasWidth && maskH == canvasHeight)

        // 16-bit 定点映射步长（将目标像素中心 `(x + 0.5)` 精确映射到源低分辨率图像坐标）。
        let maskStepX = (maskW << 16) / canvasWidth
        let maskStepY = (maskH << 16) / canvasHeight
        let maskMaxX = maskW - 1
        let maskMaxY = maskH - 1

        let hasBlur = blurredBackground != nil
        let blurW = blurredBackground?.width ?? 1
        let blurH = blurredBackground?.height ?? 1
        let blurRowBytes = blurW * 4
        let sameBlurSize = (hasBlur && blurW == canvasWidth && blurH == canvasHeight)
        let blurStepX = (blurW << 16) / canvasWidth
        let blurStepY = (blurH << 16) / canvasHeight
        let blurMaxX = blurW - 1
        let blurMaxY = blurH - 1

        let dimLUT = spotlightDimFalloffLUT
        let blurLUT = spotlightBlurMaskLUT

        nonisolated(unsafe) let dstBase = rawCanvasData.assumingMemoryBound(to: UInt8.self)

        rawMask.bytes.withUnsafeBufferPointer { maskBuf in
            dimLUT.withUnsafeBufferPointer { dimLutBuf in
                blurLUT.withUnsafeBufferPointer { blurLutBuf in
                    guard let maskPtr = maskBuf.baseAddress,
                          let dimLutPtr = dimLutBuf.baseAddress,
                          let blurLutPtr = blurLutBuf.baseAddress else {
                        return
                    }
                    nonisolated(unsafe) let uMaskPtr = maskPtr
                    nonisolated(unsafe) let uDimLut = dimLutPtr
                    nonisolated(unsafe) let uBlurLut = blurLutPtr

                    let runComposite: (UnsafePointer<UInt8>?) -> Void = { blurPtr in
                        nonisolated(unsafe) let uBlurPtr = blurPtr

                        let processRowRange: @Sendable (Int, Int) -> Void = { yStart, yEnd in
                            for y in yStart ..< yEnd {
                                let dstRow = dstBase + y * dstBytesPerRow

                                // 预计算当前行在 mask 空间的 Y 坐标与权重
                                let myFixed = max(0, ((y * maskStepY) + (maskStepY >> 1)) - 32768)
                                let my0 = min(maskMaxY, myFixed >> 16)
                                let my1 = min(maskMaxY, my0 + 1)
                                let fy = (myFixed >> 8) & 0xFF
                                let invFy = 256 - fy
                                let maskRow0 = uMaskPtr + (sameMaskSize ? y : my0) * maskW
                                let maskRow1 = uMaskPtr + (sameMaskSize ? y : my1) * maskW

                                // 预计算当前行在 blurred 背景空间的 Y 坐标与权重
                                let byFixed = max(0, ((y * blurStepY) + (blurStepY >> 1)) - 32768)
                                let by0 = min(blurMaxY, byFixed >> 16)
                                let by1 = min(blurMaxY, by0 + 1)
                                let bfy = (byFixed >> 8) & 0xFF
                                let invBfy = 256 - bfy
                                let blurRow0 = uBlurPtr.map { $0 + (sameBlurSize ? y : by0) * blurRowBytes }
                                let blurRow1 = uBlurPtr.map { $0 + (sameBlurSize ? y : by1) * blurRowBytes }

                                var mxFixed = (maskStepX >> 1) - 32768
                                var bxFixed = (blurStepX >> 1) - 32768

                                for x in 0 ..< canvasWidth {
                                    // 1. 采样原始高斯羽化灰度（0..255）
                                    let rawV: Int
                                    if sameMaskSize {
                                        rawV = Int(maskRow0[x])
                                    } else {
                                        let clampedMx = mxFixed < 0 ? 0 : mxFixed
                                        let mx0 = min(maskMaxX, clampedMx >> 16)
                                        let mx1 = min(maskMaxX, mx0 + 1)
                                        let fx = (clampedMx >> 8) & 0xFF
                                        let invFx = 256 - fx
                                        let top = Int(maskRow0[mx0]) * invFx + Int(maskRow0[mx1]) * fx
                                        let bot = Int(maskRow1[mx0]) * invFx + Int(maskRow1[mx1]) * fx
                                        rawV = (top * invFy + bot * fy + 32768) >> 16
                                    }
                                    mxFixed += maskStepX

                                    // 2. 焦点内部零开销跳过（t ≤ 0.47 时 dimLUT == 0 && blurLUT == 0）
                                    if rawV <= 119 {
                                        bxFixed += blurStepX
                                        continue
                                    }

                                    let p = dstRow + x * 4
                                    let dimWeight = Int(uDimLut[rawV])

                                    if let bRow0 = blurRow0, let bRow1 = blurRow1 {
                                        let blurWeight = Int(uBlurLut[rawV])
                                        let b: Int
                                        let g: Int
                                        let r: Int
                                        if blurWeight == 0 {
                                            b = Int(p[0])
                                            g = Int(p[1])
                                            r = Int(p[2])
                                        } else {
                                            let bb: Int
                                            let bg: Int
                                            let br: Int
                                            if sameBlurSize {
                                                let bp = bRow0 + x * 4
                                                bb = Int(bp[0])
                                                bg = Int(bp[1])
                                                br = Int(bp[2])
                                            } else {
                                                let clampedBx = bxFixed < 0 ? 0 : bxFixed
                                                let bx0 = min(blurMaxX, clampedBx >> 16)
                                                let bx1 = min(blurMaxX, bx0 + 1)
                                                let bfx = (clampedBx >> 8) & 0xFF
                                                let invBfx = 256 - bfx
                                                let p00 = bRow0 + bx0 * 4
                                                let p10 = bRow0 + bx1 * 4
                                                let p01 = bRow1 + bx0 * 4
                                                let p11 = bRow1 + bx1 * 4
                                                let w00 = invBfx * invBfy
                                                let w10 = bfx * invBfy
                                                let w01 = invBfx * bfy
                                                let w11 = bfx * bfy
                                                bb = (Int(p00[0]) * w00 + Int(p10[0]) * w10 + Int(p01[0]) * w01 + Int(p11[0]) * w11 + 32768) >> 16
                                                bg = (Int(p00[1]) * w00 + Int(p10[1]) * w10 + Int(p01[1]) * w01 + Int(p11[1]) * w11 + 32768) >> 16
                                                br = (Int(p00[2]) * w00 + Int(p10[2]) * w10 + Int(p01[2]) * w01 + Int(p11[2]) * w11 + 32768) >> 16
                                            }
                                            if blurWeight == 255 {
                                                b = bb
                                                g = bg
                                                r = br
                                            } else {
                                                let invBw = 255 - blurWeight
                                                b = (Int(p[0]) * invBw + bb * blurWeight + 127) / 255
                                                g = (Int(p[1]) * invBw + bg * blurWeight + 127) / 255
                                                r = (Int(p[2]) * invBw + br * blurWeight + 127) / 255
                                            }
                                        }
                                        let invDim = dimWeight == 255
                                            ? invFullDim255
                                            : (255 - ((dimWeight * dimOp255 + 127) / 255))
                                        p[0] = UInt8((b * invDim + 127) / 255)
                                        p[1] = UInt8((g * invDim + 127) / 255)
                                        p[2] = UInt8((r * invDim + 127) / 255)
                                    } else {
                                        let invDim = dimWeight == 255
                                            ? invFullDim255
                                            : (255 - ((dimWeight * dimOp255 + 127) / 255))
                                        p[0] = UInt8((Int(p[0]) * invDim + 127) / 255)
                                        p[1] = UInt8((Int(p[1]) * invDim + 127) / 255)
                                        p[2] = UInt8((Int(p[2]) * invDim + 127) / 255)
                                    }
                                    bxFixed += blurStepX
                                }
                            }
                        }

                        // 小图直接主线程顺序跑零调度开销；中大图按水平条带多核并行压榨 Apple Silicon 多核带宽。
                        let totalPixels = canvasWidth * canvasHeight
                        if totalPixels < 180_000 {
                            processRowRange(0, canvasHeight)
                        } else {
                            let chunks = min(12, max(2, canvasHeight / 64))
                            let rowsPerChunk = (canvasHeight + chunks - 1) / chunks
                            DispatchQueue.concurrentPerform(iterations: chunks) { chunkIndex in
                                let y0 = chunkIndex * rowsPerChunk
                                let y1 = min(canvasHeight, y0 + rowsPerChunk)
                                if y0 < y1 {
                                    processRowRange(y0, y1)
                                }
                            }
                        }
                    }

                    if let blurredBackground {
                        blurredBackground.bytes.withUnsafeBufferPointer { bBuf in
                            runComposite(bBuf.baseAddress)
                        }
                    } else {
                        runComposite(nil)
                    }
                }
            }
        }
    }

    /// 生成单个聚光灯焦点的矢量轮廓路径。
    private static func spotlightFocusPath(
        for rect: CGRect,
        cornerRadius: Double,
        shape: SpotlightShape
    ) -> CGPath {
        switch shape {
        case .ellipse:
            return CGPath(ellipseIn: rect, transform: nil)
        case .rectangle:
            let clampedRadius = min(max(0, cornerRadius), Double(min(rect.width, rect.height)) / 2)
            if clampedRadius > 0 {
                return continuousRoundedRectPath(rect, radius: CGFloat(clampedRadius))
            }
            return CGPath(rect: rect, transform: nil)
        }
    }

    /// Apple G2 连续曲率圆角矩形路径（与 UI 层 `CaptureFrameStyle` 共用同一解析公式，消除普通圆弧折点感）。
    private static func continuousRoundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        guard rect.width > 0, rect.height > 0 else {
            return CGPath(rect: rect, transform: nil)
        }
        let maxR = min(rect.width, rect.height) / 2
        let r = min(max(0, radius), maxR)
        guard r > 0 else {
            return CGPath(rect: rect, transform: nil)
        }

        let targetSmoothing: CGFloat = 0.6
        let sH = max(0, (rect.width - 2 * r) / (2 * r))
        let sV = max(0, (rect.height - 2 * r) / (2 * r))
        let s = min(targetSmoothing, sH, sV)
        let p = r * (1 + s)

        func appendCorner(
            to path: CGMutablePath,
            corner: CGPoint,
            u: CGVector,
            v: CGVector
        ) {
            func pt(_ a: CGFloat, _ b: CGFloat) -> CGPoint {
                CGPoint(x: corner.x + u.dx * a + v.dx * b, y: corner.y + u.dy * a + v.dy * b)
            }
            guard s > 0.001 else {
                path.addArc(tangent1End: corner, tangent2End: pt(0, r), radius: r)
                return
            }
            let theta = (.pi / 4) * s
            let halfTheta = theta / 2
            let sinT = sin(theta)
            let cosT = cos(theta)
            let tanHalf = tan(halfTheta)
            let cosHalf = cos(halfTheta)

            let d2 = r * tanHalf
            let c2 = r - d2
            let d1 = (3 * r * tanHalf) / (4 * cosHalf * cosHalf)
            let c1 = min(p - 0.0001, c2 + d1)

            let arcStart = pt(r * (1 - sinT), r * (1 - cosT))
            let arcEnd = pt(r * (1 - cosT), r * (1 - sinT))

            path.addCurve(to: arcStart, control1: pt(c1, 0), control2: pt(c2, 0))
            let arcAngle = (.pi / 2) - 2 * theta
            let kappa = (4.0 / 3.0) * tan(arcAngle / 4.0) * r
            let arcC1 = pt(r * (1 - sinT) - kappa * cosT, r * (1 - cosT) + kappa * sinT)
            let arcC2 = pt(r * (1 - cosT) + kappa * sinT, r * (1 - sinT) - kappa * cosT)
            path.addCurve(to: arcEnd, control1: arcC1, control2: arcC2)
            path.addCurve(to: pt(0, p), control1: pt(0, c2), control2: pt(0, c1))
        }

        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + p, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - p, y: rect.minY))
        appendCorner(to: path, corner: CGPoint(x: rect.maxX, y: rect.minY), u: CGVector(dx: -1, dy: 0), v: CGVector(dx: 0, dy: 1))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - p))
        appendCorner(to: path, corner: CGPoint(x: rect.maxX, y: rect.maxY), u: CGVector(dx: 0, dy: -1), v: CGVector(dx: -1, dy: 0))
        path.addLine(to: CGPoint(x: rect.minX + p, y: rect.maxY))
        appendCorner(to: path, corner: CGPoint(x: rect.minX, y: rect.maxY), u: CGVector(dx: 1, dy: 0), v: CGVector(dx: 0, dy: -1))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + p))
        appendCorner(to: path, corner: CGPoint(x: rect.minX, y: rect.minY), u: CGVector(dx: 0, dy: 1), v: CGVector(dx: 1, dy: 0))
        path.closeSubpath()
        return path
    }

    /// 降采样高速 3-Pass 盒滤波柔焦 BGRA 缓冲，供聚光灯多核直合使用（零 `CGImage` 额外拷贝与分配）。
    private static func makeSpotlightBlurredBuffer(
        canvasWidth: Int,
        canvasHeight: Int,
        in context: CGContext
    ) -> SpotlightBlurredBGRA? {
        guard let rawData = context.data, canvasWidth > 0, canvasHeight > 0 else {
            return nil
        }

        let maxDim = max(canvasWidth, canvasHeight)
        let downsample: Int = maxDim > 1200 ? 4 : (maxDim > 360 ? 2 : 1)
        let dstW = max(1, (canvasWidth + downsample - 1) / downsample)
        let dstH = max(1, (canvasHeight + downsample - 1) / downsample)
        let dstRowBytes = dstW * 4

        var pingBytes = [UInt8](repeating: 0, count: dstRowBytes * dstH)
        var pongBytes = [UInt8](repeating: 0, count: dstRowBytes * dstH)

        let srcBytesPerRow = context.bytesPerRow
        let prepError: vImage_Error = pingBytes.withUnsafeMutableBytes { rawPing in
            if downsample == 1 {
                guard let dstPtr = rawPing.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return kvImageMemoryAllocationError
                }
                let srcPtr = rawData.assumingMemoryBound(to: UInt8.self)
                for row in 0 ..< canvasHeight {
                    memcpy(dstPtr + row * dstRowBytes, srcPtr + row * srcBytesPerRow, dstRowBytes)
                }
                return kvImageNoError
            }
            var srcBuf = vImage_Buffer(
                data: rawData,
                height: vImagePixelCount(canvasHeight),
                width: vImagePixelCount(canvasWidth),
                rowBytes: srcBytesPerRow
            )
            var dstBuf = vImage_Buffer(
                data: rawPing.baseAddress,
                height: vImagePixelCount(dstH),
                width: vImagePixelCount(dstW),
                rowBytes: dstRowBytes
            )
            return vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
        }
        guard prepError == kvImageNoError else {
            return nil
        }

        let fullRadius = max(5.0, min(18.0, Double(min(canvasWidth, canvasHeight)) * 0.013))
        let boxRadius = max(2, min(14, Int((fullRadius / Double(downsample)).rounded())))
        let kernelSize = UInt32(boxRadius * 2 + 1)

        let blurError: vImage_Error = pingBytes.withUnsafeMutableBytes { rawPing in
            pongBytes.withUnsafeMutableBytes { rawPong in
                var pingBuf = vImage_Buffer(
                    data: rawPing.baseAddress,
                    height: vImagePixelCount(dstH),
                    width: vImagePixelCount(dstW),
                    rowBytes: dstRowBytes
                )
                var pongBuf = vImage_Buffer(
                    data: rawPong.baseAddress,
                    height: vImagePixelCount(dstH),
                    width: vImagePixelCount(dstW),
                    rowBytes: dstRowBytes
                )
                let tempSize = vImageBoxConvolve_ARGB8888(
                    &pingBuf,
                    &pongBuf,
                    nil,
                    0,
                    0,
                    kernelSize,
                    kernelSize,
                    nil,
                    vImage_Flags(kvImageEdgeExtend | kvImageGetTempBufferSize)
                )
                guard tempSize >= 0 else { return tempSize }

                var tempBuffer = [UInt8](repeating: 0, count: max(1, tempSize))
                return tempBuffer.withUnsafeMutableBytes { rawTemp in
                    let tempPtr = tempSize > 0 ? rawTemp.baseAddress : nil
                    let flags = vImage_Flags(kvImageEdgeExtend)
                    let e1 = vImageBoxConvolve_ARGB8888(&pingBuf, &pongBuf, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags)
                    guard e1 == kvImageNoError else { return e1 }
                    let e2 = vImageBoxConvolve_ARGB8888(&pongBuf, &pingBuf, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags)
                    guard e2 == kvImageNoError else { return e2 }
                    return vImageBoxConvolve_ARGB8888(&pingBuf, &pongBuf, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags)
                }
            }
        }
        guard blurError == kvImageNoError else {
            return nil
        }

        return SpotlightBlurredBGRA(width: dstW, height: dstH, bytes: pongBytes)
    }

    /// 均匀采样指定矩形覆盖区域的底图平均感知亮度（仅在位图上下文 BGRA 内存可用时返回）。
    private static func sampleRegionAverageLuminance(
        rect: PixelRect,
        canvasOrigin: PixelPoint,
        canvasWidth: Int,
        canvasHeight: Int,
        in context: CGContext
    ) -> Double? {
        guard let rawData = context.data, canvasWidth > 0, canvasHeight > 0 else {
            return nil
        }
        let x0 = max(0, Int(floor(rect.origin.x - canvasOrigin.x)))
        let y0 = max(0, Int(floor(rect.origin.y - canvasOrigin.y)))
        let x1 = min(canvasWidth, Int(ceil(rect.origin.x + rect.size.width - canvasOrigin.x)))
        let y1 = min(canvasHeight, Int(ceil(rect.origin.y + rect.size.height - canvasOrigin.y)))
        guard x1 > x0, y1 > y0 else {
            return nil
        }

        let buffer = rawData.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = context.bytesPerRow
        let gridX = min(5, x1 - x0)
        let gridY = min(5, y1 - y0)
        var totalLuma = 0.0
        var count = 0

        for gy in 0 ..< gridY {
            let y = y0 + (y1 - y0) * (gy * 2 + 1) / (gridY * 2)
            for gx in 0 ..< gridX {
                let x = x0 + (x1 - x0) * (gx * 2 + 1) / (gridX * 2)
                let offset = y * bytesPerRow + x * 4
                // 画布采用 little-endian premultipliedFirst（内存顺序 B, G, R, A）
                let b = Double(buffer[offset]) / 255.0
                let g = Double(buffer[offset + 1]) / 255.0
                let r = Double(buffer[offset + 2]) / 255.0
                totalLuma += 0.2126 * r + 0.7152 * g + 0.0722 * b
                count += 1
            }
        }
        return count > 0 ? totalLuma / Double(count) : nil
    }

    // MARK: - 描边配置

    private static func configureStroke(_ stroke: StrokeStyle, in context: CGContext) {
        context.setStrokeColor(stroke.color.cgColor)
        context.setLineWidth(max(0, stroke.width))
        context.setLineCap(.round)
        context.setLineJoin(.round)

        if let dash = stroke.dash, !dash.isEmpty {
            context.setLineDash(phase: 0, lengths: dash.map { CGFloat(max(0, $0)) })
        } else {
            context.setLineDash(phase: 0, lengths: [])
        }
    }
}

// MARK: - 模型到 CoreGraphics 的桥接

extension PixelPoint {
    /// 转换为 `CGPoint`。
    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

extension PixelSize {
    /// 转换为 `CGSize`。
    public var cgSize: CGSize {
        CGSize(width: width, height: height)
    }
}

extension PixelRect {
    /// 转换为 `CGRect`。
    public var cgRect: CGRect {
        CGRect(origin: origin.cgPoint, size: size.cgSize)
    }
}

extension RGBAColor {
    /// 转换为 `CGColor`（sRGB）。
    ///
    /// 模型使用的是非预乘的 sRGB 分量，与 `CGColor` 的语义一致，
    /// 因此这里不需要做任何预乘处理。
    public var cgColor: CGColor {
        CGColor(
            colorSpace: ImageColorSpace.sRGB,
            components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)]
        ) ?? CGColor(gray: 0, alpha: CGFloat(a))
    }
}
