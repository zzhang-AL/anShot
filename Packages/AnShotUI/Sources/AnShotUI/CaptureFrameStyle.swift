//
//  CaptureFrameStyle.swift
//  AnShotUI
//
//  截图选框与录制范围框共用的视觉样式：调色板、圆角几何、双层描边绘制。
//
//  ── 为什么需要共享 ────────────────────────────────────────────
//
//  两处边框此前各自硬编码颜色与线宽。它们出现在同一场会话里（准备面板弹起时
//  录制预览框与截图选框会同时/相继可见），分开维护迟早会出现「同一套 chrome
//  两种外观」——尤其录制预览与截图选框本就是同一个视觉语义（蓝＝待截/待录）。
//
//  ── 为什么是双层描边 ──────────────────────────────────────────
//
//  边框可能落在任何画面内容上，从纯黑终端到白色网页。单一描边只要与底色亮度
//  接近就直接消失，而用户无从判断「框还在不在」。故先铺一层略宽的半透明深色，
//  再把彩色线压在上面：浅底上深色层提供分离，深底上彩色线自身发亮。
//
//  ── 为什么圆角只是装饰 ────────────────────────────────────────
//
//  截图选区的裁剪几何是严格的矩形（`SelectionGeometry` 与导出路径都不看这里
//  的路径）。圆角只影响这一圈线的画法，半径上限 8pt 且不超过短边的四分之一，
//  就是为了把「看着是圆角、截出来是直角」的认知偏差压到看不出来。
//

import AnShotCapture
import AnShotCore
import AppKit

/// 覆盖层边框的共享视觉样式。
///
/// 刻意不做可配置主题：目前只有一套皮肤，多一层抽象只会增加阅读成本。
enum CaptureFrameStyle {

    // MARK: - 调色板

    /// 截图选框、录制预览（尚未开始录制）。
    ///
    /// 校准为纯净通透的现代 Apple Blue，与全软件系统强调色浮层保持一致。
    static let selection = RGBAColor(r: 0.08, g: 0.54, b: 1.00, a: 1.0)

    /// 录制中（克制苹果红）。
    static let recording = RGBAColor(r: 1.000, g: 0.290, b: 0.265, a: 1.0)

    /// 暂停（柔和琥珀金）。
    static let paused = RGBAColor(r: 0.980, g: 0.680, b: 0.160, a: 1.0)

    /// 未悬停的调整手柄（高纯度晶透白，在浅/深底均靠柔影与极细微边清晰立起）。
    static let idleHandle = RGBAColor(r: 1.0, g: 1.0, b: 1.0, a: 0.98)

    /// 悬停 / 拖动中的手柄（通透亮强调蓝，配合柔光晕与白芯/白边高辨识反馈）。
    static let highlightHandle = RGBAColor(r: 0.220, g: 0.620, b: 1.000, a: 1.0)

    // MARK: - 线宽（逻辑点）

    /// 截图选框线宽：1.75pt（2x 屏 3.5px），精致利落不笨重。
    static let selectionStrokeWidth: CGFloat = 1.75

    /// 录制范围框线宽：2.25pt，余光可清晰辨识且延续轻盈精密线条感。
    static let recordingStrokeWidth: CGFloat = 2.25

    /// 手柄描边宽度（连续曲率角弧）。
    static let handleStrokeWidth: CGFloat = 2.5

    /// 悬停 / 拖动中的手柄描边宽度（平滑加粗 0.75pt，手感细腻不突兀跳动）。
    static let handleHighlightStrokeWidth: CGFloat = 3.25

    /// 深色对比层比主描边**总**宽出的量（两侧各 0.5pt），配合轻柔投影在白底清晰分离且绝不发脏。
    static let contrastExtraWidth: CGFloat = 1.0

    /// 深色对比层不透明度（克制柔暗，告别旧版厚重黑晕）。
    static let contrastAlpha: CGFloat = 0.28

    // MARK: - 圆角与 Apple 连续曲率（Squircle）

    /// 圆角半径上限（逻辑点）：与全软件原生毛玻璃主浮层 `AnShotTheme.toolbarRadius`（12pt）同源。
    static let preferredCornerRadius: CGFloat = 12

    /// Apple 连续曲率超椭圆标准平滑系数（单一真相源位于 `AnShotCore.ContinuousCornerClip`）。
    static let continuousCornerSmoothing: CGFloat = CGFloat(ContinuousCornerClip.standardSmoothing)

    /// 圆角半径上限＝短边的八分之一（短边 < 96pt 时自动按比例收窄，小选区绝不压成胶囊）。
    private static let cornerRadiusShortSideRatio: CGFloat = 0.125

    /// 角括号的臂长上限＝短边的四分之一，确保小选区每条边仍保留清晰的选框边界。
    static let bracketArmShortSideRatio: CGFloat = 0.25

    /// **基准**圆角半径：只按尺寸收窄，不看你是否贴屏幕边缘。
    static func cornerRadius(for size: CGSize) -> CGFloat {
        let shortSide = min(size.width, size.height)
        guard shortSide > 0 else { return 0 }
        return min(preferredCornerRadius, shortSide * cornerRadiusShortSideRatio)
    }

    /// 矩形四边到**所在屏幕边缘**的距离：已删除。
    ///
    /// 曾经的实现按「离屏幕边越近半径越小、贴边即直角」收窄。这条策略是**错的**：
    /// Mac 的屏幕本身不是直角，把它收成直角反而更不贴合。正确的做法是
    /// 在选框的角与屏幕角对齐时，采用**该屏幕角的实际圆角半径**
    /// （见 `DisplayCornerGeometry`）。

    /// 四个角各自的圆角半径（复用 `AnShotCore.ContinuousCornerClip.CornerRadii` 单一模型）。
    typealias CornerRadii = ContinuousCornerClip.CornerRadii

    /// 基准圆角（四角同值）：只按尺寸收窄，不涉及屏幕。
    static func cornerRadii(for size: CGSize) -> CornerRadii {
        .uniform(cornerRadius(for: size))
    }

    /// 与屏幕圆角**共圆心**所需的路径半径。
    ///
    /// 描边画在内缩了半个最外层线宽的矩形上（内缩量 `strokeInset`）。若直接拿屏幕
    /// 半径 R 去画，圆弧圆心会落在屏幕角内侧 R + strokeInset 处，与屏幕圆角的
    /// 圆心（角内侧 R 处）差一个 strokeInset。
    ///
    /// 取 `R - strokeInset` 后：圆心回到角内侧 R 处（与屏幕圆弧共圆心），
    /// 而描边外缘向外扩 strokeInset，正好等于 R——**外缘与屏幕圆弧重合**。
    ///
    /// 也就是说，贴合的是描边的外缘；描边本体整个落在屏幕圆弧内侧，不会被裁掉。
    /// （小半径时夹到 0，退化为直线角，这是屏幕圆角本身就很小的情形。）
    static func concentricRadius(screenRadius: CGFloat, strokeInset: CGFloat) -> CGFloat {
        max(0, screenRadius - strokeInset)
    }

    /// 一个角在绘图坐标系里的位置（复用 `AnShotCore.ContinuousCornerClip.Corner`）。
    typealias Corner = ContinuousCornerClip.Corner

    /// 把某个角设为「贴屏幕角」时的路径半径（含同心换算）。
    ///
    /// - Parameters:
    ///   - corner: 绘图坐标系下的角。
    ///   - screenRadius: 该角对应的**屏幕**半径。
    ///   - strokeInset: 描边的内缩量（见 `concentricRadius`）。
    static func alignedRadius(
        for corner: Corner,
        in radii: CornerRadii,
        screenRadius: CGFloat,
        strokeInset: CGFloat
    ) -> CornerRadii {
        let value = concentricRadius(screenRadius: screenRadius, strokeInset: strokeInset)
        var result = radii
        switch corner {
        case .minXMinY: result.minXMinY = value
        case .maxXMinY: result.maxXMinY = value
        case .minXMaxY: result.minXMaxY = value
        case .maxXMaxY: result.maxXMaxY = value
        }
        return result
    }

    /// 夹取到半边长以内：屏幕圆角可能大于很小的框，半径过大会让路径自交。
    static func clamped(_ radii: CornerRadii, to size: CGSize) -> CornerRadii {
        ContinuousCornerClip.clamped(radii, to: size)
    }

    /// 某个角所在两条边是否都贴到屏幕（决定是否采用该屏幕角）。
    ///
    /// 只贴一条边不算：屏幕在那里是**直线**，用屏幕圆角反而会把框的角
    /// 提前弯向屏幕内部。
    static func isCornerAligned(
        _ corner: Corner,
        minXGap: CGFloat,
        maxXGap: CGFloat,
        minYGap: CGFloat,
        maxYGap: CGFloat,
        tolerance: CGFloat = 1
    ) -> Bool {
        let atMinX = minXGap <= tolerance
        let atMaxX = maxXGap <= tolerance
        let atMinY = minYGap <= tolerance
        let atMaxY = maxYGap <= tolerance
        switch corner {
        case .minXMinY: return atMinX && atMinY
        case .maxXMinY: return atMaxX && atMinY
        case .minXMaxY: return atMinX && atMaxY
        case .maxXMaxY: return atMaxX && atMaxY
        }
    }

    // MARK: - 连续曲率路径与几何（统一委托 AnShotCore.ContinuousCornerClip 单源实现）

    /// 计算矩形中某个角在给定四角半径下的实际连续曲率平滑系数 `s ∈ [0, continuousCornerSmoothing]`。
    static func cornerSmoothing(
        for corner: Corner,
        in size: CGSize,
        radii: CornerRadii
    ) -> CGFloat {
        ContinuousCornerClip.cornerSmoothing(for: corner, in: size, radii: radii)
    }

    /// 连续曲率角沿单边距角点的起始延伸距离 `(1 + s) * r`。
    static func continuousCornerSpread(radius: CGFloat, smoothing: CGFloat) -> CGFloat {
        ContinuousCornerClip.cornerSpread(radius: radius, smoothing: smoothing)
    }

    /// 估算单个给定圆角半径在标准满平滑下的连续曲率延伸距离。
    static func continuousCornerSpread(for radius: CGFloat) -> CGFloat {
        continuousCornerSpread(radius: radius, smoothing: continuousCornerSmoothing)
    }

    /// Apple 连续曲率圆角矩形路径，允许四角半径各不相同。
    static func roundedPath(in rect: CGRect, radii: CornerRadii) -> CGPath {
        ContinuousCornerClip.continuousRoundedPath(in: rect, radii: radii)
    }

    /// 便捷四角同值 Apple 连续曲率圆角矩形路径（供尺寸胶囊、覆盖层浮标等共用）。
    static func continuousRoundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
        ContinuousCornerClip.continuousRoundedPath(in: rect, radii: .uniform(max(0, radius)))
    }

    /// 向路径追加一个严格 G2 连续曲率超椭圆转角（委托 `AnShotCore.ContinuousCornerClip` 单源实现）。
    static func appendContinuousCorner(
        to path: CGMutablePath,
        corner: CGPoint,
        incomingDir u: CGVector,
        outgoingDir v: CGVector,
        radius r: CGFloat,
        smoothing s: CGFloat
    ) {
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: corner,
            incomingDirection: u,
            outgoingDirection: v,
            radius: r,
            smoothing: Double(s)
        )
    }

    /// 让一条描边**完全落在** `rect` 内所需的内缩量。
    ///
    /// 描边以路径为中心向两侧各扩半个线宽，因此外缘落在 rect 边缘要求
    /// 路径内缩半个线宽。录制范围框必须走这一步：窗口边缘是硬裁剪，
    /// 超出部分不是被压暗而是直接不存在，画面上会表现为边框缺一段。
    static func strokeInset(lineWidth: CGFloat) -> CGFloat {
        lineWidth / 2
    }

    // MARK: - 绘制

    /// 虚线图案（实线段长度、空段长度）：配合圆端收口轻盈精致，清晰区分候选态与已确认态。
    static let candidateDashPattern: [CGFloat] = [7, 5]

    /// 描一条路径：双层极轻柔同心暗晕（零 CPU 离屏阴影缓存）+ 主彩色线。
    ///
    /// 刻意不在大选框路径上使用 `CGContext.setShadow`：在 4K/5K 选区 120Hz 拖拽中，
    /// CoreGraphics 对大包围盒路径做阴影模糊会分配 ~30MB 瞬时离屏位图并使帧耗时增加近 3 倍；
    /// 改用两层同心递减不透明度细描边，在白/黑背景均保持柔和分离且零额外内存分配。
    static func strokePath(
        _ path: CGPath,
        color: RGBAColor,
        lineWidth: CGFloat,
        lineCap: CGLineCap = .round,
        lineJoin: CGLineJoin = .round,
        dash: [CGFloat]? = nil,
        in context: CGContext
    ) {
        context.saveGState()
        context.setLineCap(lineCap)
        context.setLineJoin(lineJoin)
        // 各层共用同一套虚线相位，避免虚线空段露出深色底。
        if let dash {
            context.setLineDash(phase: 0, lengths: dash)
        }

        // 1. 极轻柔外扩散晕（模拟柔和空气阴影，零离屏位图开销）
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.08).cgColor)
        context.setLineWidth(lineWidth + contrastExtraWidth + 1.4)
        context.addPath(path)
        context.strokePath()

        // 2. 紧贴主线的 0.5pt 侧向柔暗衬边（保证纯白背景清晰立起）
        context.setStrokeColor(NSColor.black.withAlphaComponent(contrastAlpha).cgColor)
        context.setLineWidth(lineWidth + contrastExtraWidth)
        context.addPath(path)
        context.strokePath()

        // 3. 主色精锐描边
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.addPath(path)
        context.strokePath()

        context.restoreGState()
    }

    /// 填充一个实心形状，并在其外缘补一层柔和阴影与极细对比边（替代旧版死黑粗描边）。
    static func fillPathWithContrast(
        _ path: CGPath,
        color: RGBAColor,
        in context: CGContext
    ) {
        context.saveGState()
        context.setLineJoin(.round)

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 4.0,
            color: NSColor.black.withAlphaComponent(0.28).cgColor
        )
        context.setFillColor(color.cgColor)
        context.addPath(path)
        context.fillPath()
        context.restoreGState()

        context.setStrokeColor(NSColor.black.withAlphaComponent(0.18).cgColor)
        context.setLineWidth(0.75)
        context.addPath(path)
        context.strokePath()

        context.restoreGState()
    }

    /// 绘制一圈连续曲率圆角边框（截图选框 / 录制范围框的主绘制入口）。
    static func drawBorder(
        in rect: CGRect,
        color: RGBAColor,
        lineWidth: CGFloat,
        radii: CornerRadii,
        dash: [CGFloat]? = nil,
        drawsInnerSheen: Bool = false,
        in context: CGContext
    ) {
        let path = roundedPath(in: rect, radii: radii)
        strokePath(
            path,
            color: color,
            lineWidth: lineWidth,
            lineCap: .round,
            dash: dash,
            in: context
        )
        // 已确认实线边框内侧叠极细晶光高光，增强与原生毛玻璃工具栏的光学层次感。
        if drawsInnerSheen, dash == nil, rect.width > 8, rect.height > 8 {
            let inset = max(0.5, lineWidth * 0.45)
            let innerRect = rect.insetBy(dx: inset, dy: inset)
            let innerRadii = CornerRadii(
                minXMinY: max(0, radii.minXMinY - inset),
                maxXMinY: max(0, radii.maxXMinY - inset),
                minXMaxY: max(0, radii.minXMaxY - inset),
                maxXMaxY: max(0, radii.maxXMaxY - inset)
            )
            let innerPath = roundedPath(in: innerRect, radii: innerRadii)
            context.saveGState()
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.24).cgColor)
            context.setLineWidth(0.5)
            context.addPath(innerPath)
            context.strokePath()
            context.restoreGState()
        }
    }
}

// MARK: - 颜色桥接

extension RGBAColor {

    /// sRGB 的 AppKit 颜色。
    ///
    /// 显式声明 sRGB 而非走 `NSColor(red:green:blue:alpha:)`（设备 RGB）：
    /// 后者在广色域显示器上会被当作显示器的原生空间解释，同一个 0.3 在
    /// P3 与 sRGB 屏上看起来是两个颜色。取色器与工具栏也是同一约定。
    var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(r),
            green: CGFloat(g),
            blue: CGFloat(b),
            alpha: CGFloat(a)
        )
    }

    /// 供 `CGContext` 直接使用的颜色。
    var cgColor: CGColor {
        nsColor.cgColor
    }
}
