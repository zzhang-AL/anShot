//
//  ImageCollageComposer.swift
//  AnShotCore
//
//  轻量多图拼图合成器。
//
//  ── 设计边界 ────────────────────────────────────────────────
//
//  - 纯 CoreGraphics，不依赖 AppKit / SwiftUI / 第三方库；
//  - 只负责「几何排布 + 圆角裁切 + 合成」，不做文件编码（交给 Exporter）；
//  - 三种布局共用同一套边界校验与 OOM 防护，绝不因一张异常大图把进程撑爆。
//
//  ── 布局语义 ────────────────────────────────────────────────
//
//  - `vertical`：所有图统一缩放到内容宽度，自上而下堆叠（长截图纵拼）；
//  - `horizontal`：所有图统一缩放到内容高度，自左向右排列（多窗口横拼）；
//  - `grid`：按固定列数自动换行，单元格内支持 `.aspectFill` 裁切填充
//    与 `.aspectFit` 完整留白两种模式。
//
//  `targetWidth` 表示**最终输出图像宽度**（含外边距）。纵拼时图片按内容宽度
//  等比缩放；横拼/网格时整体布局按比例缩放到该宽度。
//

import CoreGraphics
import Foundation

/// 多图拼图合成器。
public enum ImageCollageComposer {

    // MARK: - 配置类型

    /// 拼图布局。
    public enum Layout: Equatable, Sendable {
        /// 长图纵拼。
        case vertical

        /// 横拼。
        case horizontal

        /// 自定义网格；`columns` 必须 ≥ 1。
        case grid(columns: Int)
    }

    /// 单元格内的图片填充模式（仅 `grid` 生效）。
    public enum FillMode: Equatable, Sendable {
        /// 等比填满单元格，超出部分裁切。
        case aspectFill

        /// 等比完整放入单元格，不足部分留白/透明。
        case aspectFit
    }

    /// 拼图参数。
    public struct Options: Equatable, Sendable {
        /// 布局方式。
        public var layout: Layout

        /// 四周外边距（像素）。
        public var outerPadding: Double

        /// 图与图之间的间距（像素）。
        public var spacing: Double

        /// 每张图的 Apple G2 连续曲率圆角半径（像素）；`0` 为直角。
        public var itemCornerRadius: Double

        /// 背景色；`nil` 表示透明底。
        public var backgroundColor: RGBAColor?

        /// 最终输出宽度（像素，含外边距）；`nil` 由内容自适应。
        public var targetWidth: Int?

        /// 网格填充模式。
        public var fillMode: FillMode

        public init(
            layout: Layout = .vertical,
            outerPadding: Double = 0,
            spacing: Double = 8,
            itemCornerRadius: Double = 0,
            backgroundColor: RGBAColor? = nil,
            targetWidth: Int? = nil,
            fillMode: FillMode = .aspectFill
        ) {
            self.layout = layout
            self.outerPadding = outerPadding
            self.spacing = spacing
            self.itemCornerRadius = itemCornerRadius
            self.backgroundColor = backgroundColor
            self.targetWidth = targetWidth
            self.fillMode = fillMode
        }
    }

    // MARK: - 安全上限

    /// 输出最大像素总数（约 256 MB RGBA 位图）。
    ///
    /// 超过该值的拼图几乎必然导致内存压力甚至被系统终止，
    /// 因此宁可返回 `nil` 让上层提示「图片过大」，也不冒险分配。
    public static let maxOutputPixelCount = 64_000_000

    /// 输出单边最大像素。
    public static let maxOutputDimension = 65_535

    // MARK: - 合成入口

    /// 把多张图按给定参数合成为一张高保真位图。
    ///
    /// - Parameters:
    ///   - images: 源图数组；空数组返回 `nil`。
    ///   - options: 布局与样式参数。
    /// - Returns: 合成后的 RGBA 位图（带 alpha）；参数非法、超出安全上限或上下文创建失败时返回 `nil`。
    public static func compose(
        images: [CGImage],
        options: Options = Options()
    ) -> CGImage? {
        guard !images.isEmpty else { return nil }

        // targetWidth 非法（非正）按未指定处理；超过单边上限直接拒绝。
        var targetWidth: Int?
        if let requested = options.targetWidth {
            if requested > maxOutputDimension {
                return nil
            }
            if requested > 0 {
                targetWidth = requested
            }
        }

        // 先夹取 Double 再转 Int：异常大的边距/间距不会触发 Int 转换陷阱。
        let padding = sanitizedPixelLength(options.outerPadding)
        let spacing = sanitizedPixelLength(options.spacing)
        let cornerRadius = options.itemCornerRadius.isFinite
            ? max(0, options.itemCornerRadius)
            : 0

        let plan: CollagePlan
        switch options.layout {
        case .vertical:
            guard let vertical = makeVerticalPlan(
                images: images,
                targetWidth: targetWidth,
                padding: padding,
                spacing: spacing
            ) else {
                return nil
            }
            plan = vertical
        case .horizontal:
            guard let horizontal = makeHorizontalPlan(
                images: images,
                targetWidth: targetWidth,
                padding: padding,
                spacing: spacing
            ) else {
                return nil
            }
            plan = horizontal
        case let .grid(columns):
            guard let grid = makeGridPlan(
                images: images,
                columns: columns,
                targetWidth: targetWidth,
                padding: padding,
                spacing: spacing,
                fillMode: options.fillMode
            ) else {
                return nil
            }
            plan = grid
        }

        guard isSafeOutputSize(width: plan.width, height: plan.height) else {
            return nil
        }

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: plan.width,
            height: plan.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: ImageColorSpace.sRGB,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.setAllowsAntialiasing(true)
        context.interpolationQuality = .high

        if let backgroundColor = options.backgroundColor {
            context.setFillColor(backgroundColor.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: plan.width, height: plan.height))
        }

        for item in plan.items {
            drawItem(
                item.image,
                inTopLeftRect: item.rect,
                fillMode: item.fillMode,
                cornerRadius: cornerRadius,
                canvasHeight: plan.height,
                in: context
            )
        }

        return context.makeImage()
    }

    /// 便捷入口：只指定布局，其余参数取默认值。
    public static func compose(images: [CGImage], layout: Layout) -> CGImage? {
        compose(images: images, options: Options(layout: layout))
    }

    // MARK: - 布局计划

    /// 单个待绘制项（左上原点像素坐标）。
    private struct PlannedItem {
        let image: CGImage
        let rect: CGRect
        let fillMode: FillMode
    }

    /// 完整布局计划。
    private struct CollagePlan {
        let width: Int
        let height: Int
        let items: [PlannedItem]
    }

    private static func makeVerticalPlan(
        images: [CGImage],
        targetWidth: Int?,
        padding: Int,
        spacing: Int
    ) -> CollagePlan? {
        let maxSourceWidth = images.map(\.width).max() ?? 0
        guard maxSourceWidth > 0 else { return nil }

        let finalWidth = targetWidth ?? (maxSourceWidth + padding * 2)
        let contentWidth = finalWidth - padding * 2
        guard contentWidth > 0 else { return nil }

        var heights: [Int] = []
        heights.reserveCapacity(images.count)
        var totalHeight = padding * 2 + spacing * max(0, images.count - 1)
        for image in images {
            guard image.width > 0, image.height > 0 else { return nil }
            let height = max(
                1,
                Int((Double(image.height) * Double(contentWidth) / Double(image.width)).rounded())
            )
            heights.append(height)
            totalHeight += height
        }

        guard isSafeOutputSize(width: finalWidth, height: totalHeight) else { return nil }

        var items: [PlannedItem] = []
        items.reserveCapacity(images.count)
        var top = CGFloat(padding)
        for (index, image) in images.enumerated() {
            let height = CGFloat(heights[index])
            let rect = CGRect(
                x: CGFloat(padding),
                y: top,
                width: CGFloat(contentWidth),
                height: height
            )
            items.append(PlannedItem(image: image, rect: rect, fillMode: .aspectFit))
            top += height + CGFloat(spacing)
        }

        return CollagePlan(width: finalWidth, height: totalHeight, items: items)
    }

    private static func makeHorizontalPlan(
        images: [CGImage],
        targetWidth: Int?,
        padding: Int,
        spacing: Int
    ) -> CollagePlan? {
        guard let commonHeight = images.map(\.height).max(), commonHeight > 0 else {
            return nil
        }

        // 先按「统一内容高度」排出自然尺寸。
        var naturalWidths: [Int] = []
        naturalWidths.reserveCapacity(images.count)
        var naturalContentWidth = 0
        for image in images {
            guard image.width > 0, image.height > 0 else { return nil }
            let width = max(
                1,
                Int((Double(image.width) * Double(commonHeight) / Double(image.height)).rounded())
            )
            naturalWidths.append(width)
            naturalContentWidth += width
        }
        naturalContentWidth += spacing * max(0, images.count - 1)
        guard naturalContentWidth > 0 else { return nil }

        // targetWidth 给出时，整体内容按比例缩放；否则自然宽度 + 外边距。
        let finalWidth = targetWidth ?? (naturalContentWidth + padding * 2)
        let contentWidth = finalWidth - padding * 2
        guard contentWidth > 0, finalWidth > 0 else { return nil }

        let scale = Double(contentWidth) / Double(naturalContentWidth)
        let scaledHeights = Int((Double(commonHeight) * scale).rounded())
        let finalHeight = padding * 2 + max(1, scaledHeights)

        // 重新按比例分配每张图宽度，并把舍入余量交给最后一张，保证严丝合缝。
        var widths: [Int] = []
        widths.reserveCapacity(images.count)
        var usedWidth = spacing * max(0, images.count - 1)
        for index in 0 ..< (images.count - 1) {
            let width = max(1, Int((Double(naturalWidths[index]) * scale).rounded()))
            widths.append(width)
            usedWidth += width
        }
        let lastWidth = contentWidth - usedWidth
        guard lastWidth > 0 else { return nil }
        widths.append(lastWidth)

        guard isSafeOutputSize(width: finalWidth, height: finalHeight) else { return nil }

        var items: [PlannedItem] = []
        items.reserveCapacity(images.count)
        var left = CGFloat(padding)
        let itemHeight = CGFloat(max(1, scaledHeights))
        for (index, image) in images.enumerated() {
            let rect = CGRect(
                x: left,
                y: CGFloat(padding),
                width: CGFloat(widths[index]),
                height: itemHeight
            )
            items.append(PlannedItem(image: image, rect: rect, fillMode: .aspectFit))
            left += CGFloat(widths[index]) + CGFloat(spacing)
        }

        return CollagePlan(width: finalWidth, height: finalHeight, items: items)
    }

    private static func makeGridPlan(
        images: [CGImage],
        columns: Int,
        targetWidth: Int?,
        padding: Int,
        spacing: Int,
        fillMode: FillMode
    ) -> CollagePlan? {
        // 列数上限与单边像素上限一致：再多也必然每格不足 1 px，且乘法会失控。
        guard columns >= 1, columns <= maxOutputDimension else { return nil }
        guard let maxSourceWidth = images.map(\.width).max(), maxSourceWidth > 0 else {
            return nil
        }

        let naturalWidth = maxSourceWidth * columns
            + spacing * (columns - 1)
            + padding * 2
        let finalWidth = targetWidth ?? naturalWidth
        let contentWidth = finalWidth - padding * 2
        let totalGap = spacing * (columns - 1)
        guard contentWidth > totalGap else { return nil }

        // 单元格宽度取整；剩余的几个像素通过居中偏移吸收，避免右侧多出一条黑边。
        let cellWidth = (contentWidth - totalGap) / columns
        guard cellWidth >= 1 else { return nil }
        let usedGridWidth = cellWidth * columns + totalGap
        let horizontalOffset = padding + (contentWidth - usedGridWidth) / 2

        // 单元格高度取「按单元格宽度等比缩放后的最大高度」，
        // 保证 `.aspectFit` 下所有图都完整、`.aspectFill` 下统一裁切基准。
        var cellHeight = 1
        for image in images {
            guard image.width > 0, image.height > 0 else { return nil }
            let scaledHeight = Int(
                (Double(image.height) * Double(cellWidth) / Double(image.width)).rounded()
            )
            cellHeight = max(cellHeight, min(scaledHeight, maxOutputDimension))
        }

        let rows = (images.count + columns - 1) / columns
        let finalHeight = padding * 2
            + rows * cellHeight
            + spacing * max(0, rows - 1)
        guard isSafeOutputSize(width: finalWidth, height: finalHeight) else { return nil }

        var items: [PlannedItem] = []
        items.reserveCapacity(images.count)
        for (index, image) in images.enumerated() {
            let row = index / columns
            let column = index % columns
            let rect = CGRect(
                x: CGFloat(horizontalOffset + column * (cellWidth + spacing)),
                y: CGFloat(padding + row * (cellHeight + spacing)),
                width: CGFloat(cellWidth),
                height: CGFloat(cellHeight)
            )
            items.append(PlannedItem(image: image, rect: rect, fillMode: fillMode))
        }

        return CollagePlan(width: finalWidth, height: finalHeight, items: items)
    }

    // MARK: - 绘制

    private static func drawItem(
        _ image: CGImage,
        inTopLeftRect topLeftRect: CGRect,
        fillMode: FillMode,
        cornerRadius: Double,
        canvasHeight: Int,
        in context: CGContext
    ) {
        // 左上原点 → CoreGraphics 左下原点。
        let targetRect = CGRect(
            x: topLeftRect.minX,
            y: CGFloat(canvasHeight) - topLeftRect.maxY,
            width: topLeftRect.width,
            height: topLeftRect.height
        )
        guard targetRect.width > 0, targetRect.height > 0 else { return }

        context.saveGState()
        defer { context.restoreGState() }

        if cornerRadius > 0 {
            context.addPath(
                ContinuousCornerClip.continuousRoundedPath(
                    in: targetRect,
                    cornerRadius: cornerRadius
                )
            )
            context.clip()
        }

        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        guard imageWidth > 0, imageHeight > 0 else { return }

        let horizontalScale = targetRect.width / imageWidth
        let verticalScale = targetRect.height / imageHeight
        let scale: CGFloat
        switch fillMode {
        case .aspectFit:
            scale = min(horizontalScale, verticalScale)
        case .aspectFill:
            scale = max(horizontalScale, verticalScale)
        }

        let drawWidth = imageWidth * scale
        let drawHeight = imageHeight * scale
        let drawRect = CGRect(
            x: targetRect.midX - drawWidth / 2,
            y: targetRect.midY - drawHeight / 2,
            width: drawWidth,
            height: drawHeight
        )
        context.draw(image, in: drawRect)
    }

    // MARK: - 校验

    /// 把边距/间距 Double 归一为安全像素值：非有限/负数归零，超大值夹到单边上限。
    private static func sanitizedPixelLength(_ value: Double) -> Int {
        guard value.isFinite, value > 0 else { return 0 }
        return min(Int(value.rounded()), maxOutputDimension)
    }

    /// 输出尺寸安全校验：单边与总像素数都必须在上限内。
    private static func isSafeOutputSize(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        guard width <= maxOutputDimension, height <= maxOutputDimension else {
            return false
        }
        return Int64(width) * Int64(height) <= Int64(maxOutputPixelCount)
    }
}
