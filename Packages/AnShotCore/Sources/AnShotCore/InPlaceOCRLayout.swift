//
//  InPlaceOCRLayout.swift
//  AnShotCore
//
//  原位 OCR / 翻译排版的纯数据与几何核。
//
//  ── 目标体验 ────────────────────────────────────────────────
//
//  截图 OCR 之后，用户希望直接「盖掉原文字、在原位置换上新文字」：
//  1. 每个 OCR 行映射成一个可覆盖的文本块；
//  2. 覆盖底色从原图文字周围的环带采样，做到看不出补丁；
//  3. 译文变长时标记需要多行重排；
//  4. 鼠标从 A 拖到 B，按**阅读顺序**提取跨块文本（可优先取译文）。
//
//  本文件只做纯数据与几何计算，不绘制、不依赖 AppKit/SwiftUI。
//  渲染层拿到 `InPlaceTextOverlayBlock` 后即可直接画层，无需再猜坐标。
//
//  ── 坐标系契约 ──────────────────────────────────────────────
//
//  全部使用 `PixelRect` / `PixelPoint`（底图像素坐标、原点左上、y 轴向下），
//  与 `OCRTextLine.boundingBox` 完全一致，不做任何二次翻转。
//

import CoreGraphics
import Foundation

// MARK: - 排版方向

/// 原位文本块的排版方向。
public enum InPlaceTextOrientation: String, Codable, Equatable, Sendable {
    /// 横排（宽大于高，或单字符）。
    case horizontal

    /// 竖排（高中宽窄且多字符——中文/日文古籍、侧边栏标签常见）。
    case vertical
}

// MARK: - 覆盖块模型

/// 一个可以直接覆盖到原图上的文本块。
///
/// 它是「原位置 + 原样式 + 采样底色」的完整快照：
/// 渲染层只要按 `pixelRect` 铺 `backgroundColor`、用 `foregroundColor` 画
/// `displayText`，就能得到无痕的原位替换效果。
public struct InPlaceTextOverlayBlock: Codable, Equatable, Sendable, Identifiable {

    /// 会话内唯一标识。
    public let id: UUID

    /// OCR 识别出的源文本。
    public var sourceText: String

    /// 可选译文（`nil` 表示未翻译或翻译失败）。
    public var translatedText: String?

    /// 图像像素矩形（原点左上）。
    public var pixelRect: PixelRect

    /// 自动判定的排版方向。
    public var orientation: InPlaceTextOrientation

    /// 推荐字号（像素）。
    public var fontSize: Double

    /// 译文/长文本是否需要多行重排。
    public var needsReflow: Bool

    /// 从源图文字边界环带采样得到的背景填充色（不透明）。
    public var backgroundColor: RGBAColor

    /// 依据 WCAG 对比度自动选出的高对比文字色（深炭灰或柔白）。
    public var foregroundColor: RGBAColor

    public init(
        id: UUID = UUID(),
        sourceText: String,
        translatedText: String? = nil,
        pixelRect: PixelRect,
        orientation: InPlaceTextOrientation,
        fontSize: Double,
        needsReflow: Bool,
        backgroundColor: RGBAColor,
        foregroundColor: RGBAColor
    ) {
        self.id = id
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.pixelRect = pixelRect
        self.orientation = orientation
        self.fontSize = fontSize
        self.needsReflow = needsReflow
        self.backgroundColor = backgroundColor
        self.foregroundColor = foregroundColor
    }

    /// 取用于展示/复制的文本。
    ///
    /// - Parameter preferTranslation: 为 `true` 且译文非空时优先返回译文。
    public func displayText(preferTranslation: Bool) -> String {
        if preferTranslation,
           let translatedText,
           !translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return translatedText
        }
        return sourceText
    }
}

/// 选区高亮片段：与 `InPlaceOCRLayoutEngine.selectedText` 共享同一套锚点与字符偏移换算，
/// 确保画布上的高亮区域与实际复制出来的字符严格对齐。
public struct InPlaceSelectionHighlightSegment: Equatable, Sendable {
    /// 在原始 `blocks` 数组中的下标。
    public let blockIndex: Int
    /// 沿排版轴的起始比例（`0...1`，已量化到字符边界）。
    public let startFraction: Double
    /// 沿排版轴的结束比例（`0...1`，已量化到字符边界）。
    public let endFraction: Double

    public init(blockIndex: Int, startFraction: Double, endFraction: Double) {
        self.blockIndex = blockIndex
        self.startFraction = startFraction
        self.endFraction = endFraction
    }
}

// MARK: - 排版引擎

/// 原位 OCR 覆盖块的构建、命中测试与跨块划词引擎。
public enum InPlaceOCRLayoutEngine {

    /// 推荐字号下限（像素）。
    public static let minimumFontSize: Double = 8

    /// 推荐字号上限（像素）。
    public static let maximumFontSize: Double = 256

    /// 深炭灰文字色（避免刺眼纯黑）。
    public static let darkCharcoal = RGBAColor(r: 0.12, g: 0.13, b: 0.15, a: 1)

    /// 柔白文字色（避免刺眼纯白）。
    public static let softWhite = RGBAColor(r: 0.96, g: 0.97, b: 0.98, a: 1)

    /// 无源图可采样时的兜底底色（近白）。
    public static let fallbackBackground = RGBAColor(r: 1, g: 1, b: 1, a: 1)

    // MARK: 构建

    /// 把 OCR 行映射为原位覆盖块。
    ///
    /// - Parameters:
    ///   - lines: 按识别顺序给出的 OCR 行（模型像素坐标）。
    ///   - translations: 可选译文数组，**与 `lines` 下标一一对应**；
    ///     越界或空字符串按「无译文」处理。
    ///   - image: 用于环带采样底色的源图；`nil` 时使用近白兜底色。
    ///   - imagePixelSize: OCR 包围盒的参照系尺寸。
    /// - Returns: 与有效 OCR 行一一对应的覆盖块（跳过空文本/零面积行）。
    public static func buildBlocks(
        from lines: [OCRTextLine],
        translations: [String?]? = nil,
        image: CGImage?,
        imagePixelSize: PixelSize
    ) -> [InPlaceTextOverlayBlock] {
        guard !lines.isEmpty else { return [] }

        // 尺寸契约：优先使用 OCR 结果自带的参照系；缺失时退回源图实际尺寸。
        let canvasSize: PixelSize
        if imagePixelSize.width > 0, imagePixelSize.height > 0 {
            canvasSize = imagePixelSize
        } else if let image, image.width > 0, image.height > 0 {
            canvasSize = PixelSize(width: Double(image.width), height: Double(image.height))
        } else {
            return []
        }

        var blocks: [InPlaceTextOverlayBlock] = []
        blocks.reserveCapacity(lines.count)

        // 批量场景：一次性提取所有行并集区域的共享 sRGB 像素表面，避免 100 行 × 4 环带创建 400 次 CGContext。
        let sharedSurface: InPlaceImageSampler.PixelSurface?
        if let image, lines.count >= 2 {
            let rects = lines.map { clipped($0.boundingBox, to: canvasSize) }.filter(\.isNonEmpty)
            sharedSurface = InPlaceImageSampler.makeSharedSurface(for: image, covering: rects, margin: 6)
        } else {
            sharedSurface = nil
        }

        for (index, line) in lines.enumerated() {
            let sourceText = line.text
            let translation = normalizedTranslation(at: index, in: translations)

            // 源文本与译文都为空的行没有覆盖意义。
            let displayLength = max(sourceText.count, translation?.count ?? 0)
            guard displayLength > 0 else { continue }

            let clippedRect = clipped(line.boundingBox, to: canvasSize)
            guard clippedRect.isNonEmpty else { continue }

            let orientation = detectOrientation(for: clippedRect, text: sourceText)
            let fontSize = recommendedFontSize(for: clippedRect, orientation: orientation)
            let reflow = needsReflow(
                sourceText: sourceText,
                translatedText: translation,
                rect: clippedRect,
                orientation: orientation,
                fontSize: fontSize
            )

            let background = sampledBackground(
                from: image,
                surface: sharedSurface,
                around: clippedRect
            ) ?? fallbackBackground
            let foreground = contrastingForegroundColor(for: background)

            blocks.append(
                InPlaceTextOverlayBlock(
                    sourceText: sourceText,
                    translatedText: translation,
                    pixelRect: clippedRect,
                    orientation: orientation,
                    fontSize: fontSize,
                    needsReflow: reflow,
                    backgroundColor: background,
                    foregroundColor: foreground
                )
            )
        }

        return blocks
    }

    /// 按自然段聚类构建原位译文覆盖块（整段无缝铺底 + 原单行一致字号 + 自动换行排布）。
    ///
    /// 多行软换行段落合并为一个连续覆盖区域，使译文具备统一字号、均匀行距与完整上下文语义，
    /// 彻底解决多行英文最后一行被孤立截断或字号缩放不一致的问题。
    public static func buildParagraphBlocks(
        from groups: [OCRParagraphGroup],
        translations: [String?]? = nil,
        image: CGImage?,
        imagePixelSize: PixelSize
    ) -> [InPlaceTextOverlayBlock] {
        guard !groups.isEmpty else { return [] }

        let canvasSize: PixelSize
        if imagePixelSize.width > 0, imagePixelSize.height > 0 {
            canvasSize = imagePixelSize
        } else if let image, image.width > 0, image.height > 0 {
            canvasSize = PixelSize(width: Double(image.width), height: Double(image.height))
        } else {
            return []
        }

        var blocks: [InPlaceTextOverlayBlock] = []
        blocks.reserveCapacity(groups.count)

        let sharedSurface: InPlaceImageSampler.PixelSurface?
        if let image, groups.count >= 2 {
            let rects = groups.map { clipped($0.unionBoundingBox, to: canvasSize) }.filter(\.isNonEmpty)
            sharedSurface = InPlaceImageSampler.makeSharedSurface(for: image, covering: rects, margin: 6)
        } else {
            sharedSurface = nil
        }

        for (index, group) in groups.enumerated() {
            let sourceText = group.mergedText
            let translation = normalizedTranslation(at: index, in: translations)
            let displayLength = max(sourceText.count, translation?.count ?? 0)
            guard displayLength > 0 else { continue }

            let clippedRect = clipped(group.unionBoundingBox, to: canvasSize)
            guard clippedRect.isNonEmpty else { continue }

            let isMultiLineGroup = group.lineCount > 1
            let orientation: InPlaceTextOrientation = isMultiLineGroup
                ? .horizontal
                : detectOrientation(for: clippedRect, text: sourceText)
            // 多行自然段必须按单行中位高度推算字号，绝不能用整段多行总高！
            let referenceRect = isMultiLineGroup
                ? PixelRect(
                    origin: clippedRect.origin,
                    size: PixelSize(
                        width: clippedRect.size.width,
                        height: min(clippedRect.size.height, max(1, group.medianLineHeight))
                    )
                )
                : clippedRect
            let fontSize = recommendedFontSize(for: referenceRect, orientation: orientation)
            let reflow = isMultiLineGroup || needsReflow(
                sourceText: sourceText,
                translatedText: translation,
                rect: clippedRect,
                orientation: orientation,
                fontSize: fontSize
            )

            let background = sampledBackground(
                from: image,
                surface: sharedSurface,
                around: clippedRect
            ) ?? fallbackBackground
            let foreground = contrastingForegroundColor(for: background)

            blocks.append(
                InPlaceTextOverlayBlock(
                    sourceText: sourceText,
                    translatedText: translation,
                    pixelRect: clippedRect,
                    orientation: orientation,
                    fontSize: fontSize,
                    needsReflow: reflow,
                    backgroundColor: background,
                    foregroundColor: foreground
                )
            )
        }

        return blocks
    }

    // MARK: 命中测试

    /// 命中测试：返回包含该像素点的第一个覆盖块下标。
    ///
    /// 覆盖块在正常 OCR 结果里互不重叠；若外部传入重叠块，
    /// 以数组顺序（先出现者）为优先，保证结果稳定可预期。
    public static func hitTest(
        pixelPoint: PixelPoint,
        in blocks: [InPlaceTextOverlayBlock]
    ) -> Int? {
        for (index, block) in blocks.enumerated() where contains(block.pixelRect, pixelPoint) {
            return index
        }
        return nil
    }

    // MARK: 跨块划词

    /// 按鼠标拖拽起止点提取文本。
    ///
    /// 行为：
    /// - 同块内按水平/竖直方向的相对位置做**字符级**部分选取；
    /// - 跨块时按阅读顺序（先上后下、同行先左后右）取起始块尾部、
    ///   中间整块、结束块头部，以换行符连接；
    /// - 拖拽方向（从右下往左上）不影响结果，几何先后关系会自动归一；
    /// - 端点落在空白处时，吸附到**阅读顺序上最近的**文本块；
    /// - `preferTranslation == true` 时优先使用译文。
    ///
    /// - Returns: 提取出的文本；没有可用块时返回空字符串。
    public static func selectedText(
        from startPoint: PixelPoint,
        to endPoint: PixelPoint,
        in blocks: [InPlaceTextOverlayBlock],
        preferTranslation: Bool
    ) -> String {
        guard !blocks.isEmpty else { return "" }
        let order = readingOrderIndices(of: blocks)
        guard !order.isEmpty else { return "" }

        guard let start = resolveAnchor(
            point: startPoint,
            blocks: blocks,
            order: order,
            preferTranslation: preferTranslation
        ), let end = resolveAnchor(
            point: endPoint,
            blocks: blocks,
            order: order,
            preferTranslation: preferTranslation
        ) else {
            return ""
        }

        let forward: Bool
        if start.order != end.order {
            forward = start.order < end.order
        } else {
            forward = start.offset <= end.offset
        }
        let first = forward ? start : end
        let last = forward ? end : start

        func text(of blockIndex: Int) -> String {
            blocks[blockIndex].displayText(preferTranslation: preferTranslation)
        }

        if first.blockIndex == last.blockIndex {
            return slice(
                text(of: first.blockIndex),
                from: first.offset,
                to: last.offset
            )
        }

        var pieces: [String] = []

        let firstText = text(of: first.blockIndex)
        let firstPiece = slice(firstText, from: first.offset, to: firstText.count)
        if !firstPiece.isEmpty {
            pieces.append(firstPiece)
        }

        if last.order - first.order > 1 {
            for position in (first.order + 1) ..< last.order {
                let middleText = text(of: order[position])
                if !middleText.isEmpty {
                    pieces.append(middleText)
                }
            }
        }

        let lastText = text(of: last.blockIndex)
        let lastPiece = slice(lastText, from: 0, to: last.offset)
        if !lastPiece.isEmpty {
            pieces.append(lastPiece)
        }

        return pieces.joined(separator: "\n")
    }

    /// 计算与 `selectedText` 严格同源的选区高亮片段。
    ///
    /// 端点块按字符偏移量化回 `0...1` 比例，避免「高亮覆盖了半个字却未复制」或
    /// 「实际复制了却未高亮」的视觉错位；中间块整段 `0...1` 高亮。
    public static func selectionHighlightSegments(
        from startPoint: PixelPoint,
        to endPoint: PixelPoint,
        in blocks: [InPlaceTextOverlayBlock],
        preferTranslation: Bool
    ) -> [InPlaceSelectionHighlightSegment] {
        guard !blocks.isEmpty else { return [] }
        let order = readingOrderIndices(of: blocks)
        guard !order.isEmpty else { return [] }

        guard let start = resolveAnchor(
            point: startPoint,
            blocks: blocks,
            order: order,
            preferTranslation: preferTranslation
        ), let end = resolveAnchor(
            point: endPoint,
            blocks: blocks,
            order: order,
            preferTranslation: preferTranslation
        ) else {
            return []
        }

        let forward: Bool
        if start.order != end.order {
            forward = start.order < end.order
        } else {
            forward = start.offset <= end.offset
        }
        let first = forward ? start : end
        let last = forward ? end : start

        func fraction(offset: Int, in blockIndex: Int) -> Double {
            let count = blocks[blockIndex].displayText(preferTranslation: preferTranslation).count
            guard count > 0 else { return 0 }
            return min(max(Double(offset) / Double(count), 0), 1)
        }

        if first.blockIndex == last.blockIndex {
            let fromFrac = fraction(offset: first.offset, in: first.blockIndex)
            let toFrac = fraction(offset: last.offset, in: last.blockIndex)
            guard toFrac > fromFrac else { return [] }
            return [
                InPlaceSelectionHighlightSegment(
                    blockIndex: first.blockIndex,
                    startFraction: fromFrac,
                    endFraction: toFrac
                ),
            ]
        }

        var segments: [InPlaceSelectionHighlightSegment] = []
        let firstStart = fraction(offset: first.offset, in: first.blockIndex)
        if firstStart < 1 {
            segments.append(InPlaceSelectionHighlightSegment(
                blockIndex: first.blockIndex,
                startFraction: firstStart,
                endFraction: 1
            ))
        }
        if last.order - first.order > 1 {
            for position in (first.order + 1) ..< last.order {
                segments.append(InPlaceSelectionHighlightSegment(
                    blockIndex: order[position],
                    startFraction: 0,
                    endFraction: 1
                ))
            }
        }
        let lastEnd = fraction(offset: last.offset, in: last.blockIndex)
        if lastEnd > 0 {
            segments.append(InPlaceSelectionHighlightSegment(
                blockIndex: last.blockIndex,
                startFraction: 0,
                endFraction: lastEnd
            ))
        }
        return segments
    }

    /// 命中测试（带容差）：优先返回精确命中块，否则在 `tolerance` 像素内返回最近块。
    /// 用于双击整行选中等高容错交互，不影响基础 `hitTest` 的精确语义。
    public static func hitTest(
        pixelPoint: PixelPoint,
        in blocks: [InPlaceTextOverlayBlock],
        tolerance: Double
    ) -> Int? {
        if let exact = hitTest(pixelPoint: pixelPoint, in: blocks) {
            return exact
        }
        guard tolerance > 0 else { return nil }
        let maxSquared = tolerance * tolerance
        var bestIndex: Int?
        var bestDistance = maxSquared
        for (index, block) in blocks.enumerated() {
            let distance = squaredDistance(from: pixelPoint, to: block.pixelRect)
            if distance <= bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    /// 返回覆盖单个文本块全文的起止像素锚点（供双击选中整行使用）。
    public static func fullSelectionAnchors(
        forBlockAt index: Int,
        in blocks: [InPlaceTextOverlayBlock]
    ) -> (start: PixelPoint, end: PixelPoint)? {
        guard blocks.indices.contains(index) else { return nil }
        let block = blocks[index]
        let rect = block.pixelRect
        switch block.orientation {
        case .horizontal:
            let midY = rect.origin.y + rect.size.height * 0.5
            return (
                PixelPoint(x: rect.origin.x, y: midY),
                PixelPoint(x: rect.origin.x + rect.size.width, y: midY)
            )
        case .vertical:
            let midX = rect.origin.x + rect.size.width * 0.5
            return (
                PixelPoint(x: midX, y: rect.origin.y),
                PixelPoint(x: midX, y: rect.origin.y + rect.size.height)
            )
        }
    }

    /// 返回覆盖全部文本块的起止像素锚点（供 `⌘A` 全选使用）。
    public static func fullSelectionAnchors(
        in blocks: [InPlaceTextOverlayBlock]
    ) -> (start: PixelPoint, end: PixelPoint)? {
        let order = readingOrderIndices(of: blocks)
        guard let firstIndex = order.first, let lastIndex = order.last,
              let firstAnchors = fullSelectionAnchors(forBlockAt: firstIndex, in: blocks),
              let lastAnchors = fullSelectionAnchors(forBlockAt: lastIndex, in: blocks) else {
            return nil
        }
        return (firstAnchors.start, lastAnchors.end)
    }

    // MARK: - 阅读顺序

    /// 计算文本块下标数组的阅读顺序：先上后下，同一行内先左后右。
    ///
    /// 采用与 `OCRResult.readingOrder` 一致的两阶段锚定行带聚类，
    /// 避免多栏阶梯框上两两比较器违反严格弱序造成随机错序。
    public static func readingOrderIndices(
        of blocks: [InPlaceTextOverlayBlock]
    ) -> [Int] {
        guard blocks.count > 1 else { return Array(blocks.indices) }

        let sortedByVerticalCenter = blocks.indices.sorted { lhs, rhs in
            let left = blocks[lhs].pixelRect
            let right = blocks[rhs].pixelRect
            let leftMidY = left.origin.y + left.size.height * 0.5
            let rightMidY = right.origin.y + right.size.height * 0.5
            if leftMidY != rightMidY {
                return leftMidY < rightMidY
            }
            if left.origin.x != right.origin.x {
                return left.origin.x < right.origin.x
            }
            return lhs < rhs
        }

        struct RowBand {
            let anchor: PixelRect
            var indices: [Int]
        }

        var bands: [RowBand] = []
        bands.reserveCapacity(sortedByVerticalCenter.count)

        for index in sortedByVerticalCenter {
            let rect = blocks[index].pixelRect
            if let lastIndex = bands.indices.last,
               overlapsVertically(bands[lastIndex].anchor, rect) {
                bands[lastIndex].indices.append(index)
            } else {
                bands.append(RowBand(anchor: rect, indices: [index]))
            }
        }

        var ordered: [Int] = []
        ordered.reserveCapacity(blocks.count)
        for band in bands {
            if band.indices.count == 1 {
                ordered.append(band.indices[0])
            } else {
                ordered.append(contentsOf: band.indices.sorted { lhs, rhs in
                    let left = blocks[lhs].pixelRect
                    let right = blocks[rhs].pixelRect
                    if left.origin.x != right.origin.x {
                        return left.origin.x < right.origin.x
                    }
                    if left.origin.y != right.origin.y {
                        return left.origin.y < right.origin.y
                    }
                    return lhs < rhs
                })
            }
        }
        return ordered
    }

    /// 两个包围盒在纵向是否属于同一行（重叠超过较矮者高度的一半）。
    private static func overlapsVertically(_ a: PixelRect, _ b: PixelRect) -> Bool {
        let aTop = a.origin.y
        let aBottom = a.origin.y + a.size.height
        let bTop = b.origin.y
        let bBottom = b.origin.y + b.size.height
        let overlap = min(aBottom, bBottom) - max(aTop, bTop)
        return overlap > min(a.size.height, b.size.height) * 0.5
    }

    // MARK: - 端点解析

    /// 拖拽端点解析结果：在阅读顺序中的位置 + 块内字符偏移。
    private struct SelectionAnchor {
        /// 在阅读顺序数组中的位置（0 为最靠前）。
        let order: Int

        /// 在原始 `blocks` 数组中的下标。
        let blockIndex: Int

        /// 块内字符偏移（0...字符数）。
        let offset: Int
    }

    private static func resolveAnchor(
        point: PixelPoint,
        blocks: [InPlaceTextOverlayBlock],
        order: [Int],
        preferTranslation: Bool
    ) -> SelectionAnchor? {
        guard !order.isEmpty else { return nil }

        var bestOrderPosition = 0
        var bestBlockIndex = order[0]
        var bestDistance = Double.infinity

        for (position, blockIndex) in order.enumerated() {
            let rect = blocks[blockIndex].pixelRect
            let distance = squaredDistance(from: point, to: rect)
            if distance < bestDistance {
                bestDistance = distance
                bestOrderPosition = position
                bestBlockIndex = blockIndex
            }
            if distance == 0 {
                // 已命中；阅读顺序上第一个命中者即终点。
                break
            }
        }

        let block = blocks[bestBlockIndex]
        let text = block.displayText(preferTranslation: preferTranslation)
        let offset = characterOffset(for: point, in: block, textLength: text.count)
        return SelectionAnchor(order: bestOrderPosition, blockIndex: bestBlockIndex, offset: offset)
    }

    /// 点到矩形的平方距离；点在矩形内时为 0。
    private static func squaredDistance(from point: PixelPoint, to rect: PixelRect) -> Double {
        let maxX = rect.origin.x + rect.size.width
        let maxY = rect.origin.y + rect.size.height
        let dx = point.x < rect.origin.x
            ? rect.origin.x - point.x
            : (point.x > maxX ? point.x - maxX : 0)
        let dy = point.y < rect.origin.y
            ? rect.origin.y - point.y
            : (point.y > maxY ? point.y - maxY : 0)
        return dx * dx + dy * dy
    }

    /// 按排版方向把端点位置换算为块内字符偏移。
    private static func characterOffset(
        for point: PixelPoint,
        in block: InPlaceTextOverlayBlock,
        textLength: Int
    ) -> Int {
        guard textLength > 0 else { return 0 }
        let fraction: Double
        switch block.orientation {
        case .horizontal:
            let width = block.pixelRect.size.width
            fraction = width > 0 ? (point.x - block.pixelRect.origin.x) / width : 0
        case .vertical:
            let height = block.pixelRect.size.height
            fraction = height > 0 ? (point.y - block.pixelRect.origin.y) / height : 0
        }
        // 先把比例夹进 0...1，避免端点远离图像时 Double→Int 溢出陷阱。
        let cappedFraction = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        let raw = (cappedFraction * Double(textLength)).rounded()
        guard raw.isFinite else { return 0 }
        return min(max(0, Int(raw)), textLength)
    }

    private static func contains(_ rect: PixelRect, _ point: PixelPoint) -> Bool {
        point.x >= rect.origin.x
            && point.x <= rect.origin.x + rect.size.width
            && point.y >= rect.origin.y
            && point.y <= rect.origin.y + rect.size.height
    }

    private static func slice(_ text: String, from start: Int, to end: Int) -> String {
        let count = text.count
        let lower = min(max(0, start), count)
        let upper = min(max(lower, end), count)
        guard lower < upper else { return "" }
        let startIndex = text.index(text.startIndex, offsetBy: lower)
        let endIndex = text.index(text.startIndex, offsetBy: upper)
        return String(text[startIndex ..< endIndex])
    }

    // MARK: - 文本度量估算

    /// 自动判别横排/竖排。
    ///
    /// 判据：高宽比 ≥ 1.25 且字符数 ≥ 2 视为竖排。
    /// 单字符永远按横排处理——单字长条更可能是被截断的横排标签。
    private static func detectOrientation(
        for rect: PixelRect,
        text: String
    ) -> InPlaceTextOrientation {
        guard rect.size.width > 0, text.count >= 2 else { return .horizontal }
        let aspect = rect.size.height / rect.size.width
        return aspect >= 1.25 ? .vertical : .horizontal
    }

    /// 推荐字号。
    ///
    /// 横排按行高约 72% 估算；竖排按列宽约 86% 估算（汉字近似满格）。
    private static func recommendedFontSize(
        for rect: PixelRect,
        orientation: InPlaceTextOrientation
    ) -> Double {
        let raw: Double
        switch orientation {
        case .horizontal:
            raw = rect.size.height * 0.72
        case .vertical:
            raw = rect.size.width * 0.86
        }
        guard raw.isFinite else { return minimumFontSize }
        return min(maximumFontSize, max(minimumFontSize, raw))
    }

    /// 是否需要多行重排。
    ///
    /// 译文（无译文时退回源文）按字宽估算沿排版轴的延展长度；
    /// 超出原始框 2% 或文本本身含显式换行，即标记需要重排。
    private static func needsReflow(
        sourceText: String,
        translatedText: String?,
        rect: PixelRect,
        orientation: InPlaceTextOrientation,
        fontSize: Double
    ) -> Bool {
        let displayText: String
        if let translatedText, !translatedText.isEmpty {
            displayText = translatedText
        } else {
            displayText = sourceText
        }
        guard !displayText.isEmpty else { return false }
        if displayText.contains("\n") || displayText.contains("\r") {
            return true
        }
        let estimatedExtent = estimatedTextExtent(
            displayText,
            fontSize: fontSize,
            orientation: orientation
        )
        let available = orientation == .vertical
            ? rect.size.height
            : rect.size.width
        guard available > 0 else { return true }
        return estimatedExtent > available * 1.02
    }

    /// 估算文本沿排版轴的长度。
    ///
    /// 中文/假名/韩文按 1 em，拉丁字母约 0.56 em，空格 0.3 em。
    /// 显式换行取最长行的宽度（横排）/ 高度（竖排）。
    private static func estimatedTextExtent(
        _ text: String,
        fontSize: Double,
        orientation: InPlaceTextOrientation
    ) -> Double {
        var current = 0.0
        var longest = 0.0
        for character in text {
            if character == "\n" || character == "\r" {
                longest = max(longest, current)
                current = 0
                continue
            }
            current += emWidth(of: character) * fontSize
        }
        longest = max(longest, current)
        // 竖排按列内字符逐个向下堆叠，延展长度与横排公式同构（都沿排版轴）。
        _ = orientation
        return longest
    }

    private static func emWidth(of character: Character) -> Double {
        guard let scalar = character.unicodeScalars.first else { return 0.56 }
        let value = scalar.value
        if value == 0x20 || value == 0x09 {
            return 0.3
        }
        // CJK 统一表意文字、扩展区、假名、韩文、全角标点。
        if (0x3000 ... 0x30FF).contains(value)
            || (0x3400 ... 0x4DBF).contains(value)
            || (0x4E00 ... 0x9FFF).contains(value)
            || (0xAC00 ... 0xD7AF).contains(value)
            || (0xF900 ... 0xFAFF).contains(value)
            || (0xFF00 ... 0xFFEF).contains(value) {
            return 1.0
        }
        return 0.56
    }

    // MARK: - 译文与矩形归一

    private static func normalizedTranslation(
        at index: Int,
        in translations: [String?]?
    ) -> String? {
        guard let translations, index >= 0, index < translations.count,
              let raw = translations[index] else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : raw
    }

    private static func clipped(_ rect: PixelRect, to size: PixelSize) -> PixelRect {
        guard size.width > 0, size.height > 0,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return .zero
        }
        let x0 = min(max(0, rect.origin.x), size.width)
        let y0 = min(max(0, rect.origin.y), size.height)
        let x1 = min(max(x0, rect.origin.x + rect.size.width), size.width)
        let y1 = min(max(y0, rect.origin.y + rect.size.height), size.height)
        return PixelRect(
            origin: PixelPoint(x: x0, y: y0),
            size: PixelSize(width: x1 - x0, height: y1 - y0)
        )
    }

    // MARK: - 颜色与 WCAG

    /// sRGB 相对亮度（WCAG 2.x 定义）。
    public static func relativeLuminance(of color: RGBAColor) -> Double {
        func linearized(_ component: Double) -> Double {
            let value = min(max(component, 0), 1)
            return value <= 0.04045
                ? value / 12.92
                : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearized(color.r)
            + 0.7152 * linearized(color.g)
            + 0.0722 * linearized(color.b)
    }

    /// 两个颜色的 WCAG 对比度（1...21）。
    public static func contrastRatio(between first: RGBAColor, and second: RGBAColor) -> Double {
        let firstLuminance = relativeLuminance(of: first)
        let secondLuminance = relativeLuminance(of: second)
        let lighter = max(firstLuminance, secondLuminance)
        let darker = min(firstLuminance, secondLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// 依据背景相对亮度自动挑选对比度更高的文字色。
    ///
    /// 候选只有深炭灰与柔白两个——刻意避开纯黑/纯白：
    /// 前者在深色背景上发死，后者在浅色背景上刺眼且易溢光。
    public static func contrastingForegroundColor(for background: RGBAColor) -> RGBAColor {
        let darkContrast = contrastRatio(between: darkCharcoal, and: background)
        let lightContrast = contrastRatio(between: softWhite, and: background)
        return darkContrast >= lightContrast ? darkCharcoal : softWhite
    }

    /// 在源图文字框外围环带采样中位色，作为无痕覆盖底色。
    ///
    /// 先采样**框外环带**——文字笔画不会进入该区域，颜色最接近真实背景；
    /// 框贴图像边缘导致外围无像素时，退回**框内边框环**；
    /// 再不行就采样整框。中位数对偶发的文字/图形干扰更稳健。
    private static func sampledBackground(
        from image: CGImage?,
        surface: InPlaceImageSampler.PixelSurface? = nil,
        around rect: PixelRect
    ) -> RGBAColor? {
        guard let image, image.width > 0, image.height > 0 else { return nil }

        // 采样环厚：随文字框短边自适应，限制在 1...4 像素，
        // 既避免采到远处无关内容，也避免细字被周边大色块吞掉。
        // 先与 4 取小再转 Int，异常大的矩形不会触发 Double→Int 溢出陷阱。
        let shortSide = min(rect.size.width, rect.size.height)
        let ringThickness = max(1, min(4, Int(min(shortSide * 0.12, 4).rounded())))

        let sampled: InPlaceImageSampler.SampledColor?
        if let surface {
            sampled = InPlaceImageSampler.borderRingMedianColor(
                in: surface,
                around: rect,
                ringThickness: ringThickness
            )
        } else {
            sampled = InPlaceImageSampler.borderRingMedianColor(
                of: image,
                around: rect,
                ringThickness: ringThickness
            )
        }
        guard let sampled else {
            return nil
        }
        // 采样值已反预乘；覆盖层必须不透明才能真正盖住原文字。
        return RGBAColor(r: sampled.red, g: sampled.green, b: sampled.blue, a: 1)
    }
}

// MARK: - 内部像素采样

/// 仅供 AnShotCore 内部使用的最小像素采样器。
///
/// 只裁出文字框附近的小块再读像素，绝不把整张 6K 图复制进内存。
/// `CGImage.cropping(to:)` 的矩形使用**左上原点**图像坐标（已在测试中锁定），
/// 与模型的 `PixelRect` 契约一致，无需翻转。
internal enum InPlaceImageSampler {

    struct SampledColor {
        let red: Double
        let green: Double
        let blue: Double
    }

    /// 一次性提取的共享 sRGB 预乘 RGBA 像素区域，供多行批量环带采样复用（1 次 CGContext 替代 4×N 次）。
    struct PixelSurface {
        let imageWidth: Int
        let imageHeight: Int
        let originX: Int
        let originY: Int
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    /// 为一批文字矩形构造覆盖其并集（外扩 margin 像素）的共享像素表面；若总面积超过 16M 像素则退回逐带裁剪以保护峰值内存。
    static func makeSharedSurface(
        for image: CGImage,
        covering rects: [PixelRect],
        margin: Int = 6
    ) -> PixelSurface? {
        let imageWidth = image.width
        let imageHeight = image.height
        guard imageWidth > 0, imageHeight > 0, !rects.isEmpty else { return nil }

        var minX = imageWidth
        var minY = imageHeight
        var maxX = 0
        var maxY = 0
        for rect in rects {
            guard rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.size.width.isFinite, rect.size.height.isFinite,
                  rect.size.width > 0, rect.size.height > 0 else { continue }
            let x0 = max(0, Int(min(max(rect.origin.x, 0), Double(imageWidth)).rounded(.down)) - margin)
            let y0 = max(0, Int(min(max(rect.origin.y, 0), Double(imageHeight)).rounded(.down)) - margin)
            let x1 = min(imageWidth, Int(min(max(rect.origin.x + rect.size.width, 0), Double(imageWidth)).rounded(.up)) + margin)
            let y1 = min(imageHeight, Int(min(max(rect.origin.y + rect.size.height, 0), Double(imageHeight)).rounded(.up)) + margin)
            if x0 < minX { minX = x0 }
            if y0 < minY { minY = y0 }
            if x1 > maxX { maxX = x1 }
            if y1 > maxY { maxY = y1 }
        }
        let width = maxX - minX
        let height = maxY - minY
        guard width > 0, height > 0, width * height <= 16_000_000 else { return nil }
        let cropRect = CGRect(x: minX, y: minY, width: width, height: height)
        guard let cropped = image.cropping(to: cropRect),
              let pixels = readPixels(of: cropped, width: width, height: height)
        else { return nil }
        return PixelSurface(
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            originX: minX,
            originY: minY,
            width: width,
            height: height,
            pixels: pixels
        )
    }

    static func borderRingMedianColor(
        in surface: PixelSurface,
        around rect: PixelRect,
        ringThickness: Int
    ) -> SampledColor? {
        let imageWidth = surface.imageWidth
        let imageHeight = surface.imageHeight
        guard imageWidth > 0, imageHeight > 0,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0 else {
            return nil
        }

        let rawRight = rect.origin.x + rect.size.width
        let rawBottom = rect.origin.y + rect.size.height
        let innerX0 = min(max(Int(min(max(rect.origin.x, 0), Double(imageWidth)).rounded(.down)), 0), imageWidth - 1)
        let innerY0 = min(max(Int(min(max(rect.origin.y, 0), Double(imageHeight)).rounded(.down)), 0), imageHeight - 1)
        let innerX1 = min(max(Int(min(max(rawRight, 0), Double(imageWidth)).rounded(.up)), innerX0 + 1), imageWidth)
        let innerY1 = min(max(Int(min(max(rawBottom, 0), Double(imageHeight)).rounded(.up)), innerY0 + 1), imageHeight)

        let ring = max(1, ringThickness)
        let outerX0 = max(0, innerX0 - ring)
        let outerY0 = max(0, innerY0 - ring)
        let outerX1 = min(imageWidth, innerX1 + ring)
        let outerY1 = min(imageHeight, innerY1 + ring)

        var reds: [Int] = []
        var greens: [Int] = []
        var blues: [Int] = []
        let estimated = max(32, ((outerX1 - outerX0) + (outerY1 - outerY0)) * 2 * ring)
        reds.reserveCapacity(estimated)
        greens.reserveCapacity(estimated)
        blues.reserveCapacity(estimated)

        let surfX0 = surface.originX
        let surfY0 = surface.originY
        let surfX1 = surfX0 + surface.width
        let surfY1 = surfY0 + surface.height
        let surfW = surface.width

        func sampleBandFromSurface(x0: Int, y0: Int, x1: Int, y1: Int) {
            let cx0 = max(x0, surfX0)
            let cy0 = max(y0, surfY0)
            let cx1 = min(x1, surfX1)
            let cy1 = min(y1, surfY1)
            guard cx0 < cx1, cy0 < cy1 else { return }
            surface.pixels.withUnsafeBufferPointer { buf in
                for y in cy0..<cy1 {
                    let rowBase = (y - surfY0) * surfW
                    for x in cx0..<cx1 {
                        let offset = (rowBase + (x - surfX0)) * 4
                        if let color = unpremultipliedRGB(
                            red: buf[offset],
                            green: buf[offset + 1],
                            blue: buf[offset + 2],
                            alpha: buf[offset + 3]
                        ) {
                            reds.append(color.0)
                            greens.append(color.1)
                            blues.append(color.2)
                        }
                    }
                }
            }
        }

        let outerBands: [(x0: Int, y0: Int, x1: Int, y1: Int)] = [
            (outerX0, outerY0, outerX1, innerY0),
            (outerX0, innerY1, outerX1, outerY1),
            (outerX0, innerY0, innerX0, innerY1),
            (innerX1, innerY0, outerX1, innerY1),
        ]
        for band in outerBands {
            sampleBandFromSurface(x0: band.x0, y0: band.y0, x1: band.x1, y1: band.y1)
        }

        if reds.isEmpty {
            let innerBands: [(x0: Int, y0: Int, x1: Int, y1: Int)] = [
                (innerX0, innerY0, innerX1, min(innerY1, innerY0 + ring)),
                (innerX0, max(innerY0, innerY1 - ring), innerX1, innerY1),
                (innerX0, innerY0, min(innerX1, innerX0 + ring), innerY1),
                (max(innerX0, innerX1 - ring), innerY0, innerX1, innerY1),
            ]
            for band in innerBands {
                sampleBandFromSurface(x0: band.x0, y0: band.y0, x1: band.x1, y1: band.y1)
            }
        }

        if reds.isEmpty {
            let stepX = max(1, (innerX1 - innerX0) / 64)
            let stepY = max(1, (innerY1 - innerY0) / 64)
            let cx0 = max(innerX0, surfX0)
            let cy0 = max(innerY0, surfY0)
            let cx1 = min(innerX1, surfX1)
            let cy1 = min(innerY1, surfY1)
            if cx0 < cx1, cy0 < cy1 {
                surface.pixels.withUnsafeBufferPointer { buf in
                    var y = cy0
                    while y < cy1 {
                        let rowBase = (y - surfY0) * surfW
                        var x = cx0
                        while x < cx1 {
                            let offset = (rowBase + (x - surfX0)) * 4
                            if let color = unpremultipliedRGB(
                                red: buf[offset],
                                green: buf[offset + 1],
                                blue: buf[offset + 2],
                                alpha: buf[offset + 3]
                            ) {
                                reds.append(color.0)
                                greens.append(color.1)
                                blues.append(color.2)
                            }
                            x += stepX
                        }
                        y += stepY
                    }
                }
            }
        }

        guard !reds.isEmpty else { return nil }
        reds.sort()
        greens.sort()
        blues.sort()
        let middle = reds.count / 2
        return SampledColor(
            red: Double(reds[middle]) / 255,
            green: Double(greens[middle]) / 255,
            blue: Double(blues[middle]) / 255
        )
    }

    /// 采样矩形外围环带的中位色。
    ///
    /// 只用「细条带裁剪」方式读取像素：无论文字框多大，
    /// 单次分配的位图都只有一条边的宽度 × 环厚，彻底避免整图/整框复制。
    /// 先取框外环带；框贴图像边缘导致外围无像素时退回框内边框环；
    /// 最后再把整框缩小后兜底采样。
    static func borderRingMedianColor(
        of image: CGImage,
        around rect: PixelRect,
        ringThickness: Int
    ) -> SampledColor? {
        let imageWidth = image.width
        let imageHeight = image.height
        guard imageWidth > 0, imageHeight > 0,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0 else {
            return nil
        }

        // 内框取整并夹进图像：坐标先夹后转 Int，异常输入不会触发 Int 溢出陷阱。
        let rawRight = rect.origin.x + rect.size.width
        let rawBottom = rect.origin.y + rect.size.height
        let innerX0 = min(
            max(Int(min(max(rect.origin.x, 0), Double(imageWidth)).rounded(.down)), 0),
            imageWidth - 1
        )
        let innerY0 = min(
            max(Int(min(max(rect.origin.y, 0), Double(imageHeight)).rounded(.down)), 0),
            imageHeight - 1
        )
        let innerX1 = min(
            max(Int(min(max(rawRight, 0), Double(imageWidth)).rounded(.up)), innerX0 + 1),
            imageWidth
        )
        let innerY1 = min(
            max(Int(min(max(rawBottom, 0), Double(imageHeight)).rounded(.up)), innerY0 + 1),
            imageHeight
        )

        let ring = max(1, ringThickness)
        let outerX0 = max(0, innerX0 - ring)
        let outerY0 = max(0, innerY0 - ring)
        let outerX1 = min(imageWidth, innerX1 + ring)
        let outerY1 = min(imageHeight, innerY1 + ring)

        var reds: [Int] = []
        var greens: [Int] = []
        var blues: [Int] = []

        func appendPixel(red: Int, green: Int, blue: Int) {
            reds.append(red)
            greens.append(green)
            blues.append(blue)
        }

        // 第一优先：框外环带（上、下、左、右四条细带）。
        let outerBands: [(x0: Int, y0: Int, x1: Int, y1: Int)] = [
            (outerX0, outerY0, outerX1, innerY0),
            (outerX0, innerY1, outerX1, outerY1),
            (outerX0, innerY0, innerX0, innerY1),
            (innerX1, innerY0, outerX1, innerY1),
        ]
        for band in outerBands {
            sampleBand(
                of: image,
                x0: band.x0, y0: band.y0, x1: band.x1, y1: band.y1,
                append: appendPixel
            )
        }

        // 第二优先：框内边框环（文字框贴满图像边缘时的兜底）。
        if reds.isEmpty {
            let innerBands: [(x0: Int, y0: Int, x1: Int, y1: Int)] = [
                (innerX0, innerY0, innerX1, min(innerY1, innerY0 + ring)),
                (innerX0, max(innerY0, innerY1 - ring), innerX1, innerY1),
                (innerX0, innerY0, min(innerX1, innerX0 + ring), innerY1),
                (max(innerX0, innerX1 - ring), innerY0, innerX1, innerY1),
            ]
            for band in innerBands {
                sampleBand(
                    of: image,
                    x0: band.x0, y0: band.y0, x1: band.x1, y1: band.y1,
                    append: appendPixel
                )
            }
        }

        // 最后兜底：整框缩放后采样（限制在 512×512 内，分配量可控）。
        if reds.isEmpty {
            sampleWholeRectScaled(
                of: image,
                x0: innerX0, y0: innerY0, x1: innerX1, y1: innerY1,
                append: appendPixel
            )
        }

        guard !reds.isEmpty else { return nil }
        reds.sort()
        greens.sort()
        blues.sort()
        let middle = reds.count / 2
        return SampledColor(
            red: Double(reds[middle]) / 255,
            green: Double(greens[middle]) / 255,
            blue: Double(blues[middle]) / 255
        )
    }

    // MARK: - 条带采样

    /// 裁出一条矩形带并把其中所有不透明像素的颜色回调出去。
    ///
    /// `CGImage.cropping(to:)` 使用左上原点图像坐标（已由测试锁定），
    /// 与模型 `PixelRect` 契约一致，不需要翻转。
    private static func sampleBand(
        of image: CGImage,
        x0: Int,
        y0: Int,
        x1: Int,
        y1: Int,
        append: (Int, Int, Int) -> Void
    ) {
        let width = x1 - x0
        let height = y1 - y0
        guard width > 0, height > 0,
              x0 >= 0, y0 >= 0,
              x1 <= image.width, y1 <= image.height else {
            return
        }

        let cropRect = CGRect(x: x0, y: y0, width: width, height: height)
        guard let cropped = image.cropping(to: cropRect) else { return }
        guard let pixels = readPixels(of: cropped, width: width, height: height) else {
            return
        }

        for y in 0 ..< height {
            for x in 0 ..< width {
                let offset = (y * width + x) * 4
                if let color = unpremultipliedRGB(
                    red: pixels[offset],
                    green: pixels[offset + 1],
                    blue: pixels[offset + 2],
                    alpha: pixels[offset + 3]
                ) {
                    append(color.0, color.1, color.2)
                }
            }
        }
    }

    /// 把整个文字框缩到最长边不超过 512 后均匀采样，作为最终兜底。
    private static func sampleWholeRectScaled(
        of image: CGImage,
        x0: Int,
        y0: Int,
        x1: Int,
        y1: Int,
        append: (Int, Int, Int) -> Void
    ) {
        let sourceWidth = x1 - x0
        let sourceHeight = y1 - y0
        guard sourceWidth > 0, sourceHeight > 0 else { return }

        let cropRect = CGRect(
            x: x0,
            y: y0,
            width: sourceWidth,
            height: sourceHeight
        )
        guard let cropped = image.cropping(to: cropRect) else { return }

        let longest = max(sourceWidth, sourceHeight)
        let scale = longest > 512 ? 512.0 / Double(longest) : 1
        let targetWidth = max(1, Int((Double(sourceWidth) * scale).rounded()))
        let targetHeight = max(1, Int((Double(sourceHeight) * scale).rounded()))

        let byteCount = targetWidth * targetHeight * 4
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: byteCount)
        buffer.initialize(repeating: 0, count: byteCount)
        defer { buffer.deallocate() }

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: buffer,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: ImageColorSpace.sRGB,
            bitmapInfo: bitmapInfo
        ) else {
            return
        }
        context.interpolationQuality = .medium
        context.draw(
            cropped,
            in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        )

        for y in 0 ..< targetHeight {
            for x in 0 ..< targetWidth {
                let offset = (y * targetWidth + x) * 4
                if let color = unpremultipliedRGB(
                    red: buffer[offset],
                    green: buffer[offset + 1],
                    blue: buffer[offset + 2],
                    alpha: buffer[offset + 3]
                ) {
                    append(color.0, color.1, color.2)
                }
            }
        }
    }

    // MARK: - 像素读取

    /// 把裁剪出的 `CGImage` 重绘到已知 RGBA 布局后读取原始字节。
    ///
    /// 重绘这一步不可省：源图可能是 BGRA / 灰度 / P3 / 16-bit，
    /// 直接读 `dataProvider` 会因布局未知而错通道。
    private static func readPixels(
        of image: CGImage,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        var didDraw = false
        buffer.withUnsafeMutableBytes { raw in
            guard let baseAddress = raw.baseAddress else { return }
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue
            guard let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: ImageColorSpace.sRGB,
                bitmapInfo: bitmapInfo
            ) else {
                return
            }
            context.interpolationQuality = .none
            context.draw(
                image,
                in: CGRect(x: 0, y: 0, width: width, height: height)
            )
            didDraw = true
        }
        return didDraw ? buffer : nil
    }

    /// 把预乘 RGBA 还原为直通 RGB（0...255）；全透明像素直接丢弃。
    private static func unpremultipliedRGB(
        red: UInt8,
        green: UInt8,
        blue: UInt8,
        alpha: UInt8
    ) -> (Int, Int, Int)? {
        if alpha == 255 {
            return (Int(red), Int(green), Int(blue))
        }
        guard alpha > 1 else { return nil }
        let alphaUnit = Double(alpha) / 255
        let resolvedRed = min(255, Int((Double(red) / alphaUnit).rounded()))
        let resolvedGreen = min(255, Int((Double(green) / alphaUnit).rounded()))
        let resolvedBlue = min(255, Int((Double(blue) / alphaUnit).rounded()))
        return (resolvedRed, resolvedGreen, resolvedBlue)
    }
}
