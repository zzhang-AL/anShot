import Foundation

/// 探测到的右侧叠加式滚动条水平窄带（像素闭区间 `[minX, maxX]`）。
public struct ScrollshotScrollbarBand: Equatable, Sendable {
    public let minX: Int
    public let maxX: Int

    public init(minX: Int, maxX: Int) {
        self.minX = minX
        self.maxX = maxX
    }

    public var width: Int { max(0, maxX - minX + 1) }
}

/// 从两帧的运动范围与固定分隔线识别正文视口，不把固定栏带进拼接坐标。
public struct ScrollshotViewport: Equatable, Sendable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// 只有出现足够广泛的运动才确定视口；鼠标、光标和悬浮按钮不能触发裁剪。
    /// 没有可信的固定分隔线时保留原边界，不根据正文文字的包围框裁剪。
    public static func detect(previous: ScrollshotImage, next: ScrollshotImage) -> Self? {
        guard previous.width == next.width, previous.height == next.height else { return nil }
        let width = previous.width
        let height = previous.height
        let stepX = max(1, width / 96)
        let stepY = max(1, height / 128)
        let xs = Array(stride(from: 1, to: width - 1, by: stepX))
        let ys = Array(stride(from: 1, to: height - 1, by: stepY))
        guard xs.count >= 8, ys.count >= 8 else { return nil }
        var rowChanges = [Int](repeating: 0, count: ys.count)
        var columnChanges = [Int](repeating: 0, count: xs.count)
        previous.withPixels { p in
            next.withPixels { n in
                for (row, y) in ys.enumerated() {
                    for (column, x) in xs.enumerated() {
                        let offset = (y * width + x) * 4
                        if difference(p, offset, n, offset) > 30 {
                            rowChanges[row] += 1
                            columnChanges[column] += 1
                        }
                    }
                }
            }
        }
        let movingRows = ys.indices.filter { rowChanges[$0] >= 2 }
        let movingColumns = xs.indices.filter { columnChanges[$0] >= 3 }
        guard let firstRow = movingRows.first, let lastRow = movingRows.last,
              let firstColumn = movingColumns.first, let lastColumn = movingColumns.last,
              movingRows.count >= max(3, ys.count / 32),
              ys[lastRow] - ys[firstRow] >= height / 8,
              movingColumns.count >= xs.count / 8 else { return nil }
        let motionTop = ys[firstRow]
        let motionBottom = ys[lastRow]
        let motionLeft = xs[firstColumn]
        let motionRight = xs[lastColumn]

        return previous.withPixels { p in
            next.withPixels { n in
                // 分隔线必须横跨运动区域，且在两帧同一屏幕位置保持不变。
                // 文字前后的纯色留白不是分隔线，不能据此切掉尚未出现的宽正文。
                func verticalBoundary(_ x: Int) -> Bool {
                    let samples = ys.filter { $0 >= motionTop && $0 <= motionBottom }
                    guard !samples.isEmpty else { return false }
                    let stableEdges = samples.filter { y in
                        let right = (y * width + x) * 4
                        let left = right - 4
                        return difference(p, left, p, right) >= 24
                            && difference(n, left, n, right) >= 24
                            && (difference(p, left, n, left) <= 9
                                || difference(p, right, n, right) <= 9)
                    }.count
                    return stableEdges * 4 >= samples.count * 3
                }
                // 柔和分隔线 / 明度台阶：覆盖 macOS 毛玻璃与浅灰/纯白现代侧边栏（如 SwiftUI Settings / Deck）。
                // 跨 2~3px 采样以兼容 Retina 抗锯齿细线，同时要求左侧像素高度稳定。
                func softVerticalBoundary(_ x: Int) -> Bool {
                    guard x >= 4, x + 3 < width else { return false }
                    let samples = ys.filter { $0 >= motionTop && $0 <= motionBottom }
                    guard !samples.isEmpty else { return false }
                    let stableEdges = samples.filter { y in
                        let rowBase = y * width
                        let leftOuter = (rowBase + x - 3) * 4
                        let leftInner = (rowBase + x - 1) * 4
                        let atX = (rowBase + x) * 4
                        let rightOuter = (rowBase + x + 3) * 4
                        // 左侧紧邻区必须在两帧间静止。
                        guard difference(p, leftOuter, n, leftOuter) <= 8 else { return false }
                        // 情况 A：存在柔和 1~2px 细竖线（x 处与左右都存在差异，且两帧稳定）。
                        let thinLineP = difference(p, atX, p, leftOuter) >= 6
                            && difference(p, atX, p, rightOuter) >= 6
                            && difference(p, atX, n, atX) <= 10
                        let thinLineN = difference(n, atX, n, leftOuter) >= 6
                            && difference(n, atX, n, rightOuter) >= 6
                        if thinLineP && thinLineN { return true }
                        // 情况 B：无显式描边，但左右面板存在稳定的底色明度阶跃（如纯白侧栏 vs 浅灰正文）。
                        let stepP = difference(p, leftOuter, p, rightOuter) >= 9
                            && difference(p, leftOuter, p, leftInner) <= 6
                        let stepN = difference(n, leftOuter, n, rightOuter) >= 9
                            && difference(n, leftOuter, n, leftInner) <= 6
                        return stepP && stepN
                    }.count
                    return stableEdges * 10 >= samples.count * 7
                }
                func horizontalBoundary(_ y: Int) -> Bool {
                    let samples = xs.filter { $0 >= motionLeft && $0 <= motionRight }
                    guard !samples.isEmpty else { return false }
                    let stableEdges = samples.filter { x in
                        let bottom = (y * width + x) * 4
                        let top = bottom - width * 4
                        return difference(p, top, p, bottom) >= 24
                            && difference(n, top, n, bottom) >= 24
                            && (difference(p, top, n, top) <= 9
                                || difference(p, bottom, n, bottom) <= 9)
                    }.count
                    return stableEdges * 4 >= samples.count * 3
                }
                func hasFixedTexture(xRange: Range<Int>, yRange: Range<Int>) -> Bool {
                    guard xRange.lowerBound + stepX < xRange.upperBound,
                          yRange.lowerBound + stepY < yRange.upperBound else { return false }
                    var features = 0
                    for y in stride(from: yRange.lowerBound + stepY, to: yRange.upperBound, by: stepY) {
                        for x in stride(from: xRange.lowerBound + stepX, to: xRange.upperBound, by: stepX) {
                            let pixel = (y * width + x) * 4
                            let contrast = max(
                                difference(p, pixel, p, pixel - stepX * 4),
                                difference(p, pixel, p, pixel - stepY * width * 4)
                            )
                            if contrast >= 24, difference(p, pixel, n, pixel) <= 9 {
                                features += 1
                                if features >= 5 { return true }
                            }
                        }
                    }
                    return false
                }
                func isMostlyStatic(xRange: Range<Int>, yRange: Range<Int>) -> Bool {
                    guard xRange.lowerBound < xRange.upperBound, yRange.lowerBound < yRange.upperBound else { return false }
                    var total = 0
                    var moved = 0
                    for y in stride(from: yRange.lowerBound, to: yRange.upperBound, by: stepY) {
                        for x in stride(from: xRange.lowerBound, to: xRange.upperBound, by: stepX) {
                            let pixel = (y * width + x) * 4
                            total += 1
                            if difference(p, pixel, n, pixel) > 24 {
                                moved += 1
                            }
                        }
                    }
                    guard total >= 16 else { return false }
                    return moved * 50 <= total // 运动点占比 ≤ 2%
                }
                // 图像或卡片也可能有直边；只有边外存在固定文字/按钮时才视为界面栏。
                let strictLeft = (1...motionLeft).last { x in
                    verticalBoundary(x)
                        && hasFixedTexture(xRange: 0..<x, yRange: motionTop..<(motionBottom + 1))
                }
                let left: Int
                if let strictLeft {
                    left = strictLeft
                } else {
                    let softLeftMax = min(motionLeft, width * 45 / 100)
                    let softLeft = softLeftMax >= 24 ? (24...softLeftMax).last { x in
                        softVerticalBoundary(x)
                            && isMostlyStatic(xRange: 0..<x, yRange: motionTop..<(motionBottom + 1))
                            && hasFixedTexture(xRange: 0..<x, yRange: motionTop..<(motionBottom + 1))
                    } : nil
                    left = softLeft ?? 0
                }
                let strictRight = ((motionRight + 1)..<width).first { x in
                    verticalBoundary(x)
                        && hasFixedTexture(xRange: x..<width, yRange: motionTop..<(motionBottom + 1))
                }
                var right: Int
                if let strictRight {
                    right = strictRight
                } else {
                    let minRight = max(motionRight + 1, width * 55 / 100)
                    let maxRight = width - 24
                    let softRight = minRight < maxRight ? (minRight..<maxRight).first { x in
                        softVerticalBoundary(x)
                            && isMostlyStatic(xRange: x..<width, yRange: motionTop..<(motionBottom + 1))
                            && hasFixedTexture(xRange: x..<width, yRange: motionTop..<(motionBottom + 1))
                    } : nil
                    right = softRight ?? width
                }
                let top = (1...motionTop).last { y in
                    horizontalBoundary(y) && hasFixedTexture(xRange: 0..<width, yRange: 0..<y)
                } ?? 0
                let bottom = ((motionBottom + 1)..<height).first { y in
                    horizontalBoundary(y) && hasFixedTexture(xRange: 0..<width, yRange: y..<height)
                } ?? height
                // 叠加式滚动条没有贯穿整屏的分隔线；单独识别右缘窄、实心、
                // 灰度且只小幅上下移动的滑块，避免把它逐段贴进正文。
                if right == width, let edge = scrollbarEdge(
                    previous: p, next: n, width: width, height: height, top: top, bottom: bottom
                ) {
                    right = edge
                }
                // 视口必须仍能容纳运动范围；极小分隔区域不能成为正文。
                guard right - left >= width / 4, bottom - top >= height / 3 else {
                    return Self(x: 0, y: 0, width: width, height: height)
                }
                return Self(x: left, y: top, width: right - left, height: bottom - top)
            }
        }
    }

    /// 所有帧使用同一裁剪矩形，避免视口尺寸或坐标在采集中途漂移。
    public func crop(_ image: ScrollshotImage) -> ScrollshotImage? {
        guard x >= 0, y >= 0, width > 0, height > 0,
              x + width <= image.width, y + height <= image.height else { return nil }
        if x == 0, y == 0, width == image.width, height == image.height { return image }
        var data = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            let start = ((y + row) * image.width + x) * 4
            let destination = row * width * 4
            data.replaceSubrange(destination..<(destination + width * 4),
                                 with: image.data[start..<(start + width * 4)])
        }
        return ScrollshotImage(width: width, height: height, data: data)
    }

    private static func difference(
        _ a: UnsafeBufferPointer<UInt8>, _ ai: Int,
        _ b: UnsafeBufferPointer<UInt8>, _ bi: Int
    ) -> Int {
        abs(Int(a[ai]) - Int(b[bi])) + abs(Int(a[ai + 1]) - Int(b[bi + 1]))
            + abs(Int(a[ai + 2]) - Int(b[bi + 2]))
    }

    private static func scrollbarEdge(
        previous: UnsafeBufferPointer<UInt8>, next: UnsafeBufferPointer<UInt8>,
        width: Int, height: Int, top: Int, bottom: Int
    ) -> Int? {
        let margin = min(32, width / 20)
        guard margin >= 8, bottom > top else { return nil }
        func thumb(_ pixels: UnsafeBufferPointer<UInt8>) -> (x: Int, y: Int, endY: Int)? {
            var minX = width
            var maxX = 0
            var minY = bottom
            var maxY = top
            var count = 0
            for y in top..<bottom {
                let reference = (y * width + width - margin - 1) * 4
                for x in (width - margin)..<width {
                    let pixel = (y * width + x) * 4
                    guard abs(Int(pixels[pixel]) - Int(pixels[pixel + 1])) <= 8,
                          abs(Int(pixels[pixel]) - Int(pixels[pixel + 2])) <= 8,
                          difference(pixels, pixel, pixels, reference) > 60 else { continue }
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                    count += 1
                }
            }
            let thumbWidth = maxX - minX + 1
            let thumbHeight = maxY - minY + 1
            guard thumbWidth >= 4, thumbWidth <= margin - 2,
                  thumbHeight >= 8, thumbHeight <= height / 3,
                  count * 10 >= thumbWidth * thumbHeight * 7 else { return nil }
            return (minX, minY, maxY)
        }
        guard let a = thumb(previous), let b = thumb(next), abs(a.x - b.x) <= 2,
              max(a.endY - a.y, b.endY - b.y) >= max(24, height / 40) else { return nil }
        let movement = max(abs(a.y - b.y), abs(a.endY - b.endY))
        guard movement > 0, movement <= height / 12 else { return nil }
        return min(a.x, b.x)
    }

    /// 在指定水平候选区间内搜索最可信的柔和/清晰竖直侧栏分隔线（供多帧列静止追踪精准吸附边界）。
    public static func findSidebarDividerX(
        previous: ScrollshotImage,
        next: ScrollshotImage,
        searchRange: Range<Int>,
        yRange: Range<Int>,
        preferRightmost: Bool
    ) -> Int? {
        guard previous.width == next.width, previous.height == next.height else { return nil }
        let width = previous.width
        let height = previous.height
        let lowerX = max(4, searchRange.lowerBound)
        let upperX = min(width - 4, searchRange.upperBound)
        let lowerY = max(4, yRange.lowerBound)
        let upperY = min(height - 4, yRange.upperBound)
        guard lowerX < upperX, upperY - lowerY >= 32 else { return nil }

        let stepY = max(2, (upperY - lowerY) / 48)
        let ys = Array(stride(from: lowerY, to: upperY, by: stepY))
        guard ys.count >= 8 else { return nil }

        return previous.withPixels { p in
            next.withPixels { n in
                var bestX: Int?
                var bestScore = 0
                let xs = preferRightmost ? Array((lowerX..<upperX).reversed()) : Array(lowerX..<upperX)
                for x in xs {
                    var strongHits = 0
                    var softHits = 0
                    for y in ys {
                        let row = y * width
                        let atX = (row + x) * 4
                        let left1 = (row + x - 1) * 4
                        let left3 = (row + x - 3) * 4
                        let right3 = (row + x + 3) * 4
                        let staticAnchor = preferRightmost
                            ? difference(p, left3, n, left3) <= 8
                            : difference(p, right3, n, right3) <= 8
                        guard staticAnchor else { continue }
                        if difference(p, left1, p, atX) >= 20 && difference(n, left1, n, atX) >= 20 {
                            strongHits += 1
                            softHits += 1
                        } else {
                            let thinLine = difference(p, atX, p, left3) >= 6
                                && difference(p, atX, p, right3) >= 6
                                && difference(n, atX, n, left3) >= 6
                                && difference(n, atX, n, right3) >= 6
                                && difference(p, atX, n, atX) <= 10
                            let colorStep = difference(p, left3, p, right3) >= 8
                                && difference(n, left3, n, right3) >= 8
                                && (preferRightmost
                                    ? difference(p, left3, p, left1) <= 6
                                    : difference(p, right3, p, (row + x + 1) * 4) <= 6)
                            if thinLine || colorStep {
                                softHits += 1
                            }
                        }
                    }
                    let threshold = (ys.count * 7) / 10
                    if strongHits >= threshold {
                        return x
                    }
                    if softHits >= threshold && softHits > bestScore {
                        bestScore = softHits
                        bestX = x
                    }
                }
                return bestX
            }
        }
    }

    /// 探测紧贴窗口右缘的叠加式滚动条水平窄带。
    ///
    /// macOS 叠加滚动条在静止时常自动淡出、滚动时才出现，因此同时支持：
    /// 1. 两帧均出现滑块且滑块垂直位移不同步（或发生移动）；
    /// 2. 仅其中一帧在右缘出现典型实心灰滑块、另一帧同一位置为与左邻一致的纯净底色。
    public static func detectOverlayScrollbarBand(
        previous: ScrollshotImage,
        next: ScrollshotImage,
        top: Int = 0,
        bottom: Int? = nil
    ) -> ScrollshotScrollbarBand? {
        guard previous.width == next.width, previous.height == next.height,
              previous.width >= 160, previous.height >= 120 else { return nil }
        let width = previous.width
        let height = previous.height
        let scanTop = max(0, min(height - 1, top))
        let scanBottom = max(scanTop + 1, min(height, bottom ?? height))
        let margin = min(36, max(16, width / 18))
        guard margin >= 10, scanBottom - scanTop >= 60 else { return nil }

        return previous.withPixels { p in
            next.withPixels { n in
                struct ThumbBox {
                    let minX: Int
                    let maxX: Int
                    let minY: Int
                    let maxY: Int
                }
                func detectThumb(_ pixels: UnsafeBufferPointer<UInt8>) -> ThumbBox? {
                    let xStart = width - margin
                    let xEnd = width - 1
                    let colCount = xEnd - xStart
                    guard colCount >= 4 else { return nil }

                    // 按列计算纵向中位色作为该列的轨道底色：滚动条滑块高度不超过半屏，
                    // 因此同列中位色天然是精准轨道背景，绝不受左侧紧邻的正文卡片或文字干扰。
                    var colBgR = [UInt8](repeating: 0, count: colCount)
                    var colBgG = [UInt8](repeating: 0, count: colCount)
                    var colBgB = [UInt8](repeating: 0, count: colCount)
                    let bgStepY = max(2, (scanBottom - scanTop) / 36)
                    for c in 0..<colCount {
                        let x = xStart + c
                        var rs: [UInt8] = [], gs: [UInt8] = [], bs: [UInt8] = []
                        for y in stride(from: scanTop, to: scanBottom, by: bgStepY) {
                            let px = (y * width + x) * 4
                            rs.append(pixels[px]); gs.append(pixels[px + 1]); bs.append(pixels[px + 2])
                        }
                        guard !rs.isEmpty else { continue }
                        rs.sort(); gs.sort(); bs.sort()
                        let mid = rs.count / 2
                        colBgR[c] = rs[mid]; colBgG[c] = gs[mid]; colBgB[c] = bs[mid]
                    }

                    var rowHasThumb = [Bool](repeating: false, count: scanBottom - scanTop)
                    var rowMinX = [Int](repeating: width, count: scanBottom - scanTop)
                    var rowMaxX = [Int](repeating: 0, count: scanBottom - scanTop)

                    for y in scanTop..<scanBottom {
                        // 在右缘窄带内找最靠右的连续中性灰滑块片段（避开左侧可能伸入 margin 的正文边缘）。
                        var bestSpanStart = -1
                        var bestSpanEnd = -1
                        var curStart = -1
                        for c in 0..<colCount {
                            let x = xStart + c
                            let px = (y * width + x) * 4
                            let r = Int(pixels[px])
                            let g = Int(pixels[px + 1])
                            let b = Int(pixels[px + 2])
                            let isNeutral = abs(r - g) <= 18 && abs(r - b) <= 18 && abs(g - b) <= 18
                            let diffBg = abs(r - Int(colBgR[c])) + abs(g - Int(colBgG[c])) + abs(b - Int(colBgB[c]))
                            if isNeutral && diffBg >= 36 {
                                if curStart < 0 { curStart = x }
                            } else {
                                if curStart >= 0 {
                                    let segEnd = x - 1
                                    let span = segEnd - curStart + 1
                                    if span >= 4 && span <= 20 {
                                        bestSpanStart = curStart
                                        bestSpanEnd = segEnd
                                    }
                                    curStart = -1
                                }
                            }
                        }
                        if curStart >= 0 {
                            let segEnd = xEnd - 1
                            let span = segEnd - curStart + 1
                            if span >= 4 && span <= 20 {
                                bestSpanStart = curStart
                                bestSpanEnd = segEnd
                            }
                        }
                        if bestSpanStart >= 0 {
                            let idx = y - scanTop
                            rowHasThumb[idx] = true
                            rowMinX[idx] = bestSpanStart
                            rowMaxX[idx] = bestSpanEnd
                        }
                    }

                    // 找最长连续垂直滑块段，避免把零散的按钮或圆角边框误当滑块。
                    var bestStart = 0
                    var bestLen = 0
                    var curStart = 0
                    var curLen = 0
                    for idx in rowHasThumb.indices {
                        if rowHasThumb[idx] {
                            if curLen == 0 { curStart = idx }
                            curLen += 1
                            if curLen > bestLen {
                                bestLen = curLen
                                bestStart = curStart
                            }
                        } else {
                            curLen = 0
                        }
                    }
                    let minThumbHeight = max(20, height / 36)
                    let maxThumbHeight = (scanBottom - scanTop) * 2 / 3
                    guard bestLen >= minThumbHeight, bestLen <= maxThumbHeight else { return nil }

                    var minX = width
                    var maxX = 0
                    for idx in bestStart..<(bestStart + bestLen) {
                        minX = min(minX, rowMinX[idx])
                        maxX = max(maxX, rowMaxX[idx])
                    }
                    let thumbW = maxX - minX + 1
                    guard thumbW >= 4, thumbW <= 22, minX >= xStart else { return nil }
                    return ThumbBox(
                        minX: minX,
                        maxX: maxX,
                        minY: scanTop + bestStart,
                        maxY: scanTop + bestStart + bestLen - 1
                    )
                }

                let a = detectThumb(p)
                let b = detectThumb(n)
                switch (a, b) {
                case let (.some(tbA), .some(tbB)):
                    guard abs(tbA.minX - tbB.minX) <= 3, abs(tbA.maxX - tbB.maxX) <= 3 else { return nil }
                    // 滑块自身高度稳定且在两帧间出现明显位置变化（或贴边驻留）。
                    let moved = max(abs(tbA.minY - tbB.minY), abs(tbA.maxY - tbB.maxY))
                    guard moved > 0, moved <= height / 4 else { return nil }
                    return ScrollshotScrollbarBand(
                        minX: max(0, min(tbA.minX, tbB.minX) - 2),
                        maxX: min(width - 1, max(tbA.maxX, tbB.maxX) + 2)
                    )
                case let (.some(tb), nil):
                    // 仅前一帧有滑块：验证下一帧同一区间回归为左邻底色（系统自动隐藏滚动条）。
                    let refX = max(0, tb.minX - 3)
                    var matchedClean = 0
                    let sampleStep = max(1, (tb.maxY - tb.minY) / 16)
                    var total = 0
                    for y in stride(from: tb.minY, through: tb.maxY, by: sampleStep) {
                        let midX = (tb.minX + tb.maxX) / 2
                        total += 1
                        if difference(n, (y * width + midX) * 4, n, (y * width + refX) * 4) <= 14 {
                            matchedClean += 1
                        }
                    }
                    guard total >= 4, matchedClean * 10 >= total * 8 else { return nil }
                    return ScrollshotScrollbarBand(
                        minX: max(0, tb.minX - 2),
                        maxX: min(width - 1, tb.maxX + 2)
                    )
                case let (nil, .some(tb)):
                    // 仅后一帧有滑块：验证前一帧同一区间为左邻底色（开始滚动时滑块淡入）。
                    let refX = max(0, tb.minX - 3)
                    var matchedClean = 0
                    let sampleStep = max(1, (tb.maxY - tb.minY) / 16)
                    var total = 0
                    for y in stride(from: tb.minY, through: tb.maxY, by: sampleStep) {
                        let midX = (tb.minX + tb.maxX) / 2
                        total += 1
                        if difference(p, (y * width + midX) * 4, p, (y * width + refX) * 4) <= 14 {
                            matchedClean += 1
                        }
                    }
                    guard total >= 4, matchedClean * 10 >= total * 8 else { return nil }
                    return ScrollshotScrollbarBand(
                        minX: max(0, tb.minX - 2),
                        maxX: min(width - 1, tb.maxX + 2)
                    )
                case (nil, nil):
                    return nil
                }
            }
        }
    }

    /// 探测窗口底部左右圆角（及窗底阴影圆弧）所占的像素高度。
    ///
    /// macOS 窗口底部有 10~12pt（20~24px @2x）圆角，直接按满帧高拼接会把圆角底色/桌布黑角
    /// 带入长图中段接缝。本方法对比滚动前后两帧底部左右 `4...24px` 角区：
    /// 若角点在两帧间保持静止（不随内容滚动）且与紧邻上方正文内侧存在显著色彩突变（或透明 Alpha），
    /// 则返回探测到的圆角行高（上限 `24px`），供会话自动归入底帽安全区。
    public static func detectBottomCornerHeight(
        previous: ScrollshotImage,
        next: ScrollshotImage,
        maxRadius: Int = 24
    ) -> Int {
        guard previous.width == next.width,
              previous.height == next.height,
              previous.width >= 80,
              previous.height >= 80 else {
            return 0
        }
        let width = previous.width
        let height = previous.height
        let scan = min(maxRadius, min(width / 6, height / 6))
        guard scan >= 4 else { return 0 }

        return previous.withPixels { p in
            next.withPixels { n in
                // 检查左下与右下两个最外角点是否透明或相对内部正文静止突变。
                let refY = max(0, height - scan - 6)
                let leftRef = (refY * width + min(width - 1, scan + 4)) * 4
                let rightRef = (refY * width + max(0, width - scan - 5)) * 4

                func cornerBandRows(isRight: Bool) -> Int {
                    var rows = 0
                    for dy in 0..<scan {
                        let y = height - 1 - dy
                        let x = isRight ? (width - 1) : 0
                        let edgeIndex = (y * width + x) * 4
                        let innerX = isRight ? max(0, width - 1 - scan) : min(width - 1, scan)
                        let innerIndex = (y * width + innerX) * 4
                        let refIndex = isRight ? rightRef : leftRef

                        // 透明圆角（含 Alpha < 245）直接归入底角。
                        let isTransparentCorner = p[edgeIndex + 3] < 245 && n[edgeIndex + 3] < 245
                        // 不透明截屏下的桌面底角：边缘在两帧间完全静止且与窗口内部/参考背景色差显著。
                        let staticEdge = difference(p, edgeIndex, n, edgeIndex) <= 6
                        let contrastsInner = difference(p, edgeIndex, p, innerIndex) >= 24
                            && difference(p, edgeIndex, p, refIndex) >= 24
                        if isTransparentCorner || (staticEdge && contrastsInner) {
                            rows = dy + 1
                        } else if rows > 0 {
                            break
                        }
                    }
                    return rows
                }

                let leftRows = cornerBandRows(isRight: false)
                let rightRows = cornerBandRows(isRight: true)
                // 左右两侧均检测到圆角特征才采信，防止单侧恰好有深色按钮或滚动条误触发。
                guard leftRows >= 4, rightRows >= 4 else { return 0 }
                return min(scan, max(leftRows, rightRows))
            }
        }
    }
}
