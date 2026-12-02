//
//  SelectionChromeRenderer.swift
//  AnShotUI
//
//  选区外观的绘制：边框、圆角、缩放手柄、像素尺寸标签。
//
//  ── 与 `AnnotationRenderer` 的分工 ─────────────────────────
//
//  `AnnotationRenderer`（AnShotCore）画的是**标注内容**：箭头、方框、马赛克等，
//  与选区本身无关。这里画的是**选区怎么呈现**：边框、八个手柄、尺寸标签。
//  两者都只接收值、不持有视图状态，因此渲染结果可以脱离视图验证。
//
//  ── 为什么输入是一个结构而不是一长串参数 ───────────────────
//
//  九个参数的调用点读不出谁是谁，而 `isConfirmed` 与 `isCreating` 这类
//  同类型相邻参数一旦传反，编译器不会报警（两者都是 `Bool`），
//  只有在屏幕上才能看出来。具名结构把每个值的含义绑在调用点上。
//

import AnShotCapture
import AnShotCore
import AppKit
import CoreText

// MARK: - 导出圆角偏好

/// 选区导出圆角（透明四角）的档位、步进与偏好读写。
///
/// 与 `CaptureFrameStyle` 的**装饰圆角**（固定 12pt、贴屏角时读取屏幕圆角）严格区分：
/// - `exportCornerRadius == 0`：维持既有装饰圆角预览与直角导出，行为零变化；
/// - `exportCornerRadius > 0`：预览与导出都精确使用该半径（Apple G2 连续曲率）。
///
/// 取值按 2pt 网格量化，滚轮微调范围 `0...48`，单击在常用档位间循环。
enum SelectionCornerRadiusPreference {

    /// 单击徽章循环的常用档位（顺序即步进顺序）。
    static let presets: [Double] = [0, 8, 12, 16, 24]

    /// 滚轮精细调节的合法范围（逻辑点）。
    static let range: ClosedRange<Double> = 0 ... 48

    /// 滚轮每一档的步长（逻辑点）。
    static let wheelStep: Double = 2

    /// 独立偏好键：与 `AppSettings` / `EditorStyleStore` 的数据互不干扰。
    static let defaultsKey = "editor.exportCornerRadius"

    /// 夹取并量化到 2pt 网格（保证界面读数与真实半径一致）。
    static func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let bounded = min(max(value, range.lowerBound), range.upperBound)
        return (bounded / wheelStep).rounded() * wheelStep
    }

    /// 从偏好中读取（缺失或损坏时回退 0 = 保持既有直角行为）。
    static func load(from defaults: UserDefaults) -> Double {
        guard defaults.object(forKey: defaultsKey) != nil else { return 0 }
        return clamped(defaults.double(forKey: defaultsKey))
    }

    /// 写入偏好。半径 0 也写入（它表示用户明确选择「直角」）。
    static func save(_ value: Double, to defaults: UserDefaults) {
        defaults.set(clamped(value), forKey: defaultsKey)
    }

    /// 单击徽章时的下一个档位：`0 → 8 → 12 → 16 → 24 → 0`。
    ///
    /// 当前值不在预设档位上（例如滚轮微调到 10）时，取下一个更大档位；
    /// 已到最大档位则回到 0，语义与「循环」一致。
    static func nextPreset(after current: Double) -> Double {
        let value = clamped(current)
        if let next = presets.first(where: { $0 > value + 0.001 }) {
            return next
        }
        return presets.first ?? 0
    }

    /// 滚轮微调一档（`direction > 0` 增大，`< 0` 减小），结果夹在 `0...48`。
    static func stepped(_ current: Double, direction: Double) -> Double {
        let base = clamped(current)
        let delta = direction > 0 ? wheelStep : (direction < 0 ? -wheelStep : 0)
        return clamped(base + delta)
    }
}

/// 选区的边框、手柄与尺寸标签。
@MainActor
enum SelectionChromeRenderer {

    /// 一次绘制所需的全部状态（都是值，绘制期间不再改变）。
    struct Chrome {
        /// 原始选区，**本视图坐标（左上原点）**。
        let selection: CGRect
        /// 本视图（= 本屏）边界：尺寸标签避让与贴屏幕角判定都读它。
        let viewBounds: CGRect
        /// 本视图所在显示器，决定贴角时读谁的物理圆角。
        let displayID: CGDirectDisplayID
        /// 逻辑点 → 像素缩放（尺寸标签显示像素）。
        let scaleFactor: CGFloat
        let decoration: SelectionDecoration
        /// 选区是否已由用户确认。
        let isConfirmed: Bool
        /// 是否正在拖拽创建。
        let isCreating: Bool
        let activeHandle: SelectionHandle?
        let hoveredHandle: SelectionHandle?
        /// 屏幕顶部安全边距（避开刘海/菜单栏）。
        var topSafeInset: CGFloat = 0
        /// 光标是否正悬停在尺寸胶囊平移把手上。
        var isSizeLabelHovered: Bool = false
        /// 是否正在按住尺寸胶囊平移整个选区。
        var isSizeLabelActive: Bool = false
        /// 当前覆盖层是否为深色外观（用于尺寸胶囊共享 `AnShotTheme.GlassPalette`）。
        var isDarkAppearance: Bool = true
        /// 导出圆角（逻辑点）。`0` 表示保持既有装饰圆角与直角导出。
        var exportCornerRadius: Double = 0
        /// 光标是否悬停在圆角调节徽章上。
        var isCornerBadgeHovered: Bool = false
        /// 是否正在按压圆角调节徽章。
        var isCornerBadgeActive: Bool = false
    }

    /// 绘制边框、手柄与尺寸标签。
    static func draw(_ chrome: Chrome, in context: CGContext) {
        drawBorder(for: chrome, in: context)
        // 缩放手柄只在**已确认**后出现。候选态画出八个控件等于宣告
        // 「选区已定」，而它随时会被下一次识别替换；也正因如此，
        // 候选态的按下拖拽含义是重新框选而不是调整——两者必须一致，
        // 否则又是「看不见却能点中」。
        if !chrome.isCreating, chrome.isConfirmed {
            drawHandles(for: chrome, in: context)
        }
        drawSizeLabel(for: chrome, in: context)
        // 圆角调节徽章挂在尺寸胶囊右侧，只在选区确认后出现；
        // 与尺寸胶囊同属「选区级控件」，创建/候选阶段一律不显示。
        if !chrome.isCreating, chrome.isConfirmed {
            drawCornerBadge(for: chrome, in: context)
        }
    }

    private static let sizeLabelFont: CTFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium) as CTFont

    /// 构造纯 CoreText 尺寸文本行（绕开 AppKit `NSString.size(withAttributes:)` 高频重绘触发的字典深拷贝异常）。
    private static func makeSizeLabelLine(
        _ text: String,
        color: CGColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    ) -> (line: CTLine, width: CGFloat, height: CGFloat, ascent: CGFloat) {
        let cfText = text as CFString
        let attrStr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
        CFAttributedStringReplaceString(attrStr, CFRange(location: 0, length: 0), cfText)
        let range = CFRange(location: 0, length: CFAttributedStringGetLength(attrStr))
        CFAttributedStringSetAttribute(attrStr, range, kCTFontAttributeName, sizeLabelFont)
        CFAttributedStringSetAttribute(attrStr, range, kCTForegroundColorAttributeName, color)
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return (line, width, ascent + descent, ascent)
    }

    /// 绘制选区边框（未确认候选态对局部控件/窗口附加极轻主题色微光填充，
    /// 整屏兜底候选仅绘制清晰边界不铺整屏蓝雾，配合全屏原亮度静止实现零闪烁呈现）。
    private static func drawBorder(for chrome: Chrome, in context: CGContext) {
        let decorated = SelectionHandleLayout.decoratedRect(for: chrome.selection)
        let cornerRadii = radii(for: chrome)
        let isFullScreenCandidate = !chrome.isConfirmed && !chrome.isCreating
            && chrome.viewBounds.width > 0 && chrome.viewBounds.height > 0
            && chrome.selection.width >= chrome.viewBounds.width - 4
            && chrome.selection.height >= chrome.viewBounds.height - 4
        if !chrome.isConfirmed, !chrome.isCreating, !isFullScreenCandidate {
            let fillPath = CaptureFrameStyle.roundedPath(in: decorated, radii: cornerRadii)
            context.saveGState()
            context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.06).cgColor)
            context.addPath(fillPath)
            context.fillPath()
            context.restoreGState()
        }
        CaptureFrameStyle.drawBorder(
            in: decorated,
            color: CaptureFrameStyle.selection,
            lineWidth: CaptureFrameStyle.selectionStrokeWidth,
            radii: cornerRadii,
            dash: chrome.isConfirmed ? nil : CaptureFrameStyle.candidateDashPattern,
            drawsInnerSheen: chrome.isConfirmed,
            in: context
        )
    }

    /// 本选区的四角圆角，确保「选框曲率、遮罩挖空、角抓手、导出裁切」四者 100% 严格对应。
    ///
    /// - 显式导出圆角 `> 0`：预览、描边外缘与最终导出统一采用该精确逻辑点半径（Apple G2 连续曲率），
    ///   绝不被屏幕物理圆角或装饰默认半径覆盖；
    /// - 已确认选区且 `exportCornerRadius == 0`：采用严格 0pt 直角（与直角导出 100% 所见即所得），
    ///   仅当选区角恰好紧贴显示器物理圆角时按屏幕物理半径贴合；
    /// - 未确认候选态且 `exportCornerRadius == 0`：维持既有候选窗口/贴屏装饰圆角。
    static func borderRadii(
        for selection: CGRect,
        viewBounds: CGRect,
        displayID: CGDirectDisplayID,
        exportCornerRadius: Double,
        isConfirmed: Bool,
        isCreating: Bool
    ) -> CaptureFrameStyle.CornerRadii {
        let decorated = SelectionHandleLayout.decoratedRect(for: selection)
        let strokeInset = decorated.minX - selection.minX

        if exportCornerRadius > 0 {
            let pathRadius = CaptureFrameStyle.concentricRadius(
                screenRadius: CGFloat(SelectionCornerRadiusPreference.clamped(exportCornerRadius)),
                strokeInset: strokeInset
            )
            return CaptureFrameStyle.clamped(.uniform(pathRadius), to: decorated.size)
        }

        // 已确认且导出圆角为 0：严格对应真实直角导出，避免「徽章写 0 却画 12pt 大圆角」的认知错位。
        if isConfirmed && !isCreating {
            var radii = CaptureFrameStyle.CornerRadii.uniform(0)
            if let screen = DisplayCornerGeometry.radii(for: displayID) {
                let minXGap = selection.minX - viewBounds.minX
                let maxXGap = viewBounds.maxX - selection.maxX
                let minYGap = selection.minY - viewBounds.minY
                let maxYGap = viewBounds.maxY - selection.maxY
                func align(_ corner: CaptureFrameStyle.Corner, _ screenR: CGFloat) {
                    guard CaptureFrameStyle.isCornerAligned(
                        corner,
                        minXGap: minXGap,
                        maxXGap: maxXGap,
                        minYGap: minYGap,
                        maxYGap: maxYGap
                    ) else { return }
                    radii = CaptureFrameStyle.alignedRadius(
                        for: corner,
                        in: radii,
                        screenRadius: screenR,
                        strokeInset: strokeInset
                    )
                }
                align(.minXMinY, screen.topLeft)
                align(.maxXMinY, screen.topRight)
                align(.minXMaxY, screen.bottomLeft)
                align(.maxXMaxY, screen.bottomRight)
            }
            return CaptureFrameStyle.clamped(radii, to: decorated.size)
        }

        return SelectionHandleLayout.cornerRadii(
            for: selection,
            viewBounds: viewBounds,
            displayID: displayID
        )
    }

    private static func radii(for chrome: Chrome) -> CaptureFrameStyle.CornerRadii {
        borderRadii(
            for: chrome.selection,
            viewBounds: chrome.viewBounds,
            displayID: chrome.displayID,
            exportCornerRadius: chrome.exportCornerRadius,
            isConfirmed: chrome.isConfirmed,
            isCreating: chrome.isCreating
        )
    }

    /// 遮罩挖空选区的路径（与 `ContinuousCornerClip` 导出路径共用同一套 G2 超椭圆几何）。
    ///
    /// - `exportCornerRadius > 0`：直接调用 `ContinuousCornerClip.continuousRoundedPath`，与导出图透明四角逐像素一致；
    /// - `exportCornerRadius == 0` 且已确认：使用严格直角挖空（仅贴屏角按物理半径贴合），所见即所得；
    /// - `exportCornerRadius == 0` 且未确认候选态：沿用 `SelectionHandleLayout.maskPath`。
    static func selectionMaskPath(
        selection: CGRect,
        viewBounds: CGRect,
        displayID: CGDirectDisplayID,
        exportCornerRadius: Double,
        isConfirmed: Bool = true
    ) -> CGPath {
        if exportCornerRadius > 0 {
            let radius = SelectionCornerRadiusPreference.clamped(exportCornerRadius)
            return ContinuousCornerClip.continuousRoundedPath(in: selection, cornerRadius: radius)
        }
        if isConfirmed {
            let decorated = SelectionHandleLayout.decoratedRect(for: selection)
            let inset = decorated.minX - selection.minX
            let innerRadii = borderRadii(
                for: selection,
                viewBounds: viewBounds,
                displayID: displayID,
                exportCornerRadius: 0,
                isConfirmed: true,
                isCreating: false
            )
            // 若四角均为 0 则直接输出精确直角路径；若有贴屏角则加回 strokeInset 还原外缘。
            if innerRadii == .uniform(0) {
                return CGPath(rect: selection, transform: nil)
            }
            let outerRadii = CaptureFrameStyle.CornerRadii(
                minXMinY: innerRadii.minXMinY > 0 ? innerRadii.minXMinY + inset : 0,
                maxXMinY: innerRadii.maxXMinY > 0 ? innerRadii.maxXMinY + inset : 0,
                minXMaxY: innerRadii.minXMaxY > 0 ? innerRadii.minXMaxY + inset : 0,
                maxXMaxY: innerRadii.maxXMaxY > 0 ? innerRadii.maxXMaxY + inset : 0
            )
            return CaptureFrameStyle.roundedPath(in: selection, radii: outerRadii)
        }
        return SelectionHandleLayout.maskPath(
            for: selection,
            viewBounds: viewBounds,
            displayID: displayID
        )
    }

    /// 本选区的手柄布局（与绘制、命中测试、光标严格共用同一份圆角半径）。
    private static func items(for chrome: Chrome) -> [SelectionHandleLayout.Item] {
        let decorated = SelectionHandleLayout.decoratedRect(for: chrome.selection)
        let currentRadii = radii(for: chrome)
        return SelectionHandleLayout.items(
            decoratedRect: decorated,
            radii: currentRadii,
            decoration: chrome.decoration,
            activeHandle: chrome.activeHandle
        )
    }

    private static func drawHandles(for chrome: Chrome, in context: CGContext) {
        let decorated = SelectionHandleLayout.decoratedRect(for: chrome.selection)
        let size = decorated.size
        // 角弧与边框共用同一套连续曲率半径和平滑系数，像素级严格重合。
        let radii = radii(for: chrome)

        for item in items(for: chrome) {
            let isActive = item.handle == chrome.activeHandle
            let isHovered = item.handle == chrome.hoveredHandle
            let isHighlighted = isActive || isHovered
            let strokeWidth = isHighlighted
                ? CaptureFrameStyle.handleHighlightStrokeWidth
                : CaptureFrameStyle.handleStrokeWidth

            if SelectionHandleLayout.isCorner(item.handle) {
                let corner = frameCorner(for: item.handle)
                let radius = SelectionHandleLayout.radius(of: item.handle, in: radii)
                let smoothing = CaptureFrameStyle.cornerSmoothing(for: corner, in: size, radii: radii)
                drawCornerBracket(
                    item,
                    cornerRadius: radius,
                    smoothing: smoothing,
                    armLength: chrome.decoration.armLength(for: size, cornerRadius: radius),
                    isHovered: isHovered,
                    isActive: isActive,
                    strokeWidth: strokeWidth,
                    in: context
                )
            } else {
                drawMidpointGrip(
                    item,
                    isHovered: isHovered,
                    isActive: isActive,
                    decoration: chrome.decoration,
                    in: context
                )
            }
        }
    }

    private static func frameCorner(for handle: SelectionHandle) -> CaptureFrameStyle.Corner {
        switch handle {
        case .topLeft: return .minXMinY
        case .topRight: return .maxXMinY
        case .bottomLeft: return .minXMaxY
        case .bottomRight: return .maxXMaxY
        default: return .minXMinY
        }
    }

    /// 连续曲率角弧抓手：直接复用 `CaptureFrameStyle.appendContinuousCorner`，
    /// 使四角抓手与选框的 Apple Squircle 曲线 100% 像素重合，并配柔和微影与强调色悬停光晕。
    private static func drawCornerBracket(
        _ item: SelectionHandleLayout.Item,
        cornerRadius: CGFloat,
        smoothing: CGFloat,
        armLength: CGFloat,
        isHovered: Bool,
        isActive: Bool,
        strokeWidth: CGFloat,
        in context: CGContext
    ) {
        let handle = item.handle
        let corner = item.center
        // 沿两条相邻边界向选区内部延伸的单位向量
        let dx: CGFloat = handle.movesLeftEdge ? 1 : -1
        let dy: CGFloat = handle.movesTopEdge ? 1 : -1

        let radius = min(cornerRadius, armLength)
        let maxAllowedSmoothing = radius > 0 ? max(0, armLength / radius - 1) : 0
        let effectiveSmoothing = min(smoothing, maxAllowedSmoothing)
        let spread = CaptureFrameStyle.continuousCornerSpread(radius: radius, smoothing: effectiveSmoothing)
        let finalArm = max(armLength, spread)

        let path = CGMutablePath()
        let startPt = CGPoint(x: corner.x + dx * finalArm, y: corner.y)
        let curveEntryPt = CGPoint(x: corner.x + dx * spread, y: corner.y)
        let endPt = CGPoint(x: corner.x, y: corner.y + dy * finalArm)

        path.move(to: startPt)
        if finalArm > spread + 0.01 {
            path.addLine(to: curveEntryPt)
        }
        CaptureFrameStyle.appendContinuousCorner(
            to: path,
            corner: corner,
            incomingDir: CGVector(dx: dx, dy: 0),
            outgoingDir: CGVector(dx: 0, dy: dy),
            radius: radius,
            smoothing: effectiveSmoothing
        )
        if finalArm > spread + 0.01 {
            path.addLine(to: endPt)
        }

        let isHighlighted = isHovered || isActive
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)

        if isHighlighted {
            // 悬停 / 拖动：外层柔和强调色发光晕 + 主高亮色弧 + 纤细晶白高光芯
            context.saveGState()
            context.setShadow(
                offset: .zero,
                blur: isActive ? 6.5 : 5.0,
                color: NSColor.controlAccentColor.withAlphaComponent(isActive ? 0.55 : 0.40).cgColor
            )
            context.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.95).cgColor)
            context.setLineWidth(strokeWidth + 0.8)
            context.addPath(path)
            context.strokePath()
            context.restoreGState()

            context.setStrokeColor(NSColor.white.withAlphaComponent(0.96).cgColor)
            context.setLineWidth(max(1.4, strokeWidth - 1.1))
            context.addPath(path)
            context.strokePath()
        } else {
            // 常态：柔和空气阴影 + 极克制微暗衬底 + 晶透纯白精密角弧
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 1),
                blur: 3.5,
                color: NSColor.black.withAlphaComponent(0.30).cgColor
            )
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.24).cgColor)
            context.setLineWidth(strokeWidth + 0.85)
            context.addPath(path)
            context.strokePath()
            context.restoreGState()

            context.setStrokeColor(CaptureFrameStyle.idleHandle.cgColor)
            context.setLineWidth(strokeWidth)
            context.addPath(path)
            context.strokePath()
        }

        context.restoreGState()
    }

    /// 静态缓存常态中点拖拽胶囊微光泽渐变，避免 120Hz 重绘反复创建色彩空间与 CGGradient。
    private static let midpointIdleGradient: CGGradient? = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        colors: [
            NSColor.white.withAlphaComponent(0.99).cgColor,
            NSColor(srgbRed: 0.92, green: 0.935, blue: 0.96, alpha: 0.96).cgColor,
        ] as CFArray,
        locations: [0, 1]
    )

    /// 中点缩放抓手：修长精密的悬浮玻璃拨片胶囊（常态纤细亮白微渐变 + 柔影；悬停/拖动平滑舒展并点亮系统强调色光环）。
    private static func drawMidpointGrip(
        _ item: SelectionHandleLayout.Item,
        isHovered: Bool,
        isActive: Bool,
        decoration: SelectionDecoration,
        in context: CGContext
    ) {
        let center = item.center
        let isHorizontalEdge = item.handle.movesTopEdge || item.handle.movesBottomEdge
        let scale: CGFloat
        if isActive {
            scale = decoration.midpointGripActiveScale
        } else if isHovered {
            scale = decoration.midpointGripHoverScale
        } else {
            scale = 1.0
        }
        let length = decoration.midpointGripLength * scale
        let thickness = decoration.midpointGripThickness * scale
        let size = CGSize(
            width: isHorizontalEdge ? length : thickness,
            height: isHorizontalEdge ? thickness : length
        )
        let rect = CGRect(
            x: center.x - size.width / 2,
            y: center.y - size.height / 2,
            width: size.width,
            height: size.height
        )
        let cornerRadius = thickness / 2
        let path = CGPath(
            roundedRect: rect,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )

        context.saveGState()
        if isActive || isHovered {
            // 悬停 / 拖动：通透系统强调色拨片 + 同色柔和外晕 + 亮白精锐收边
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 1),
                blur: isActive ? 7.0 : 5.0,
                color: NSColor.controlAccentColor.withAlphaComponent(isActive ? 0.52 : 0.36).cgColor
            )
            context.setFillColor(NSColor.controlAccentColor.cgColor)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()

            context.setStrokeColor(NSColor.white.withAlphaComponent(0.94).cgColor)
            context.setLineWidth(1.0)
            context.addPath(path)
            context.strokePath()
        } else {
            // 常态：柔和投影 + 晶白微光泽渐变填充 + 0.65pt 克制冷灰细边（浅/深背景均通透立体）
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 1),
                blur: 4.0,
                color: NSColor.black.withAlphaComponent(0.28).cgColor
            )
            context.setFillColor(NSColor.white.withAlphaComponent(0.96).cgColor)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()

            context.saveGState()
            context.addPath(path)
            context.clip()
            if let gradient = Self.midpointIdleGradient {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: rect.midX, y: rect.minY),
                    end: CGPoint(x: rect.midX, y: rect.maxY),
                    options: []
                )
            }
            context.restoreGState()

            context.setStrokeColor(NSColor.black.withAlphaComponent(0.18).cgColor)
            context.setLineWidth(0.65)
            context.addPath(path)
            context.strokePath()
        }
        context.restoreGState()
    }

    // MARK: - 圆角调节徽章

    /// 徽章数字字体：与尺寸胶囊同级清晰度，等宽数字防跳动。
    private static let cornerBadgeFont: CTFont =
        NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium) as CTFont

    /// 徽章读数文案（供诊断与无障碍读取）：`╭0`、`╭8`、`╭24`。
    static func cornerBadgeText(for radius: Double) -> String {
        "╭\(Int(SelectionCornerRadiusPreference.clamped(radius).rounded()))"
    }

    /// 徽章内实际绘制的纯数字文本（图标由矢量精绘，告别模糊 Unicode 字符）。
    private static func cornerBadgeNumericText(for radius: Double) -> String {
        "\(Int(SelectionCornerRadiusPreference.clamped(radius).rounded()))"
    }

    private static func makeCornerBadgeLine(
        _ text: String,
        color: CGColor
    ) -> (line: CTLine, width: CGFloat, height: CGFloat, ascent: CGFloat) {
        let attrStr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
        CFAttributedStringReplaceString(attrStr, CFRange(location: 0, length: 0), text as CFString)
        let range = CFRange(location: 0, length: CFAttributedStringGetLength(attrStr))
        CFAttributedStringSetAttribute(attrStr, range, kCTFontAttributeName, cornerBadgeFont)
        CFAttributedStringSetAttribute(attrStr, range, kCTForegroundColorAttributeName, color)
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return (line, width, ascent + descent, ascent)
    }

    /// 圆角徽章尺寸：与尺寸胶囊严格等高（24pt），左侧 9pt 矢量圆角图标 + 4pt 间距 + 读数。
    static func cornerBadgeSize(for chrome: Chrome) -> CGSize {
        let measured = makeCornerBadgeLine(
            cornerBadgeNumericText(for: chrome.exportCornerRadius),
            color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        )
        let iconReserve: CGFloat = 13 // 9pt 矢量角弧图标 + 4pt 间距
        let padX: CGFloat = 9
        return CGSize(
            width: max(42, ceil(measured.width) + iconReserve + padX * 2),
            height: chrome.decoration.labelHeight
        )
    }

    /// 圆角徽章矩形：紧贴尺寸胶囊右侧（水平间隔 5pt），垂直中线完全对齐。
    static func cornerBadgeRect(for chrome: Chrome) -> CGRect {
        let label = sizeLabelRect(for: chrome)
        let size = cornerBadgeSize(for: chrome)
        let gap: CGFloat = 5
        let margin: CGFloat = 4
        var x = label.maxX + gap
        if x + size.width > chrome.viewBounds.maxX - margin {
            x = label.minX - gap - size.width
        }
        x = max(chrome.viewBounds.minX + margin, x)
        let y = label.midY - size.height / 2
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// 绘制 9×9pt 矢量角轮廓图标：`0` 显示锐利直角，`> 0` 按比例展现圆润连续曲率角弧。
    private static func drawCornerGlyphIcon(
        in rect: CGRect,
        exportRadius: Double,
        color: CGColor,
        in context: CGContext
    ) {
        context.saveGState()
        context.setStrokeColor(color)
        context.setLineWidth(1.35)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        let path = CGMutablePath()
        let cornerPt = CGPoint(x: rect.minX, y: rect.minY)
        let rightEnd = CGPoint(x: rect.maxX, y: rect.minY)
        let bottomEnd = CGPoint(x: rect.minX, y: rect.maxY)

        if exportRadius <= 0 {
            path.move(to: bottomEnd)
            path.addLine(to: cornerPt)
            path.addLine(to: rightEnd)
        } else {
            // 按当前导出半径映射可见弧度（3.5pt...6.8pt），直观反映圆角大小
            let t = CGFloat(min(1, max(0, exportRadius / 24.0)))
            let r = 3.6 + t * 3.0
            path.move(to: bottomEnd)
            path.addArc(tangent1End: cornerPt, tangent2End: rightEnd, radius: r)
            path.addLine(to: rightEnd)
        }
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    /// 绘制圆角指示/调节徽章：与尺寸胶囊完全同源等高的原生玻璃胶囊 + 矢量角标 + 清晰数字读数。
    private static func drawCornerBadge(for chrome: Chrome, in context: CGContext) {
        let rect = cornerBadgeRect(for: chrome)
        guard rect.width > 0, rect.height > 0 else { return }
        let palette = AnShotTheme.GlassPalette.resolve(isDark: chrome.isDarkAppearance)
        let isRounded = chrome.exportCornerRadius > 0
        let isHighlighted = chrome.isCornerBadgeActive || chrome.isCornerBadgeHovered
        let textColor: CGColor = isHighlighted
            ? NSColor.white.cgColor
            : (isRounded ? palette.primaryInk.cgColor : palette.secondaryInk.cgColor)
        let iconColor: CGColor = isHighlighted
            ? NSColor.white.cgColor
            : (isRounded ? NSColor.controlAccentColor.cgColor : palette.secondaryInk.cgColor)
        let measured = makeCornerBadgeLine(
            cornerBadgeNumericText(for: chrome.exportCornerRadius),
            color: textColor
        )
        let radius = max(AnShotTheme.controlRadius, chrome.decoration.labelCornerRadius)
        let path = CaptureFrameStyle.continuousRoundedRect(rect, radius: radius)

        context.saveGState()
        if isHighlighted {
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 1.5),
                blur: 6.0,
                color: NSColor.controlAccentColor.withAlphaComponent(
                    chrome.isCornerBadgeActive ? 0.45 : 0.34
                ).cgColor
            )
            context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(
                chrome.isCornerBadgeActive ? 0.95 : 0.86
            ).cgColor)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()

            context.setStrokeColor(NSColor.white.withAlphaComponent(0.46).cgColor)
            context.setLineWidth(0.9)
            context.addPath(path)
            context.strokePath()
        } else {
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 1.5),
                blur: 5.5,
                color: palette.shadowColor.cgColor
            )
            context.setFillColor(palette.barBottom.cgColor)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()

            let borderColor = isRounded
                ? NSColor.controlAccentColor.withAlphaComponent(0.45)
                : palette.border
            AnShotTheme.drawGlassSurface(
                path: path,
                bounds: rect,
                palette: palette,
                isSecondaryPanel: false,
                borderColor: borderColor,
                borderWidth: isRounded ? 0.95 : 0.85,
                drawsTopHighlight: true,
                highlightCornerRadius: radius,
                isFlipped: true,
                in: context
            )
        }

        let iconSize: CGFloat = 8.5
        let iconGap: CGFloat = 4.5
        let contentWidth = iconSize + iconGap + measured.width
        let startX = rect.midX - contentWidth / 2
        let iconRect = CGRect(
            x: startX,
            y: rect.midY - iconSize / 2,
            width: iconSize,
            height: iconSize
        )
        drawCornerGlyphIcon(
            in: iconRect,
            exportRadius: chrome.exportCornerRadius,
            color: iconColor,
            in: context
        )

        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(
            x: startX + iconSize + iconGap,
            y: rect.midY - measured.height / 2 + measured.ascent
        )
        CTLineDraw(measured.line, context)
        context.restoreGState()
    }

    /// 计算像素尺寸胶囊矩形（绘制与鼠标拖动命中共用同一份几何，绝不漂移）。
    ///
    /// 布局策略：优先放在**选区正上方外侧居中**（与下方标注工具栏自然上下分离、一眼可见）；
    /// 上方放不下时翻到选区正下方外侧；上下都放不下（如整屏选区）时落于底边内侧居中，避开顶部工具栏。
    static func sizeLabelRect(for chrome: Chrome) -> CGRect {
        let pixelSize = CoordinateConversion.pixelRect(
            fromLogical: chrome.selection,
            scaleFactor: chrome.scaleFactor
        ).size
        let text = "\(Int(pixelSize.width.rounded())) × \(Int(pixelSize.height.rounded()))"
        let measured = makeSizeLabelLine(text)

        let showsDragGrip = chrome.isConfirmed && !chrome.isCreating
        // 预留 11pt 矢量四向移动图标 + 6pt 间距
        let gripReserve: CGFloat = showsDragGrip ? 17 : 0
        let horizontalPadding: CGFloat = 10
        let labelSize = CGSize(
            // 下限取两倍高度，保证极窄的内容（如 "9 × 9"）也得到胶囊而非圆
            width: max(ceil(measured.width) + gripReserve + horizontalPadding * 2, chrome.decoration.labelHeight * 2),
            height: chrome.decoration.labelHeight
        )

        let gap: CGFloat = 8
        let topMinY = max(4, chrome.topSafeInset + 4)
        var y = chrome.selection.minY - labelSize.height - gap
        if y < topMinY {
            y = chrome.selection.maxY + gap
        }
        if y + labelSize.height > chrome.viewBounds.maxY - 4 {
            y = chrome.viewBounds.maxY - labelSize.height - 6
        }

        // 水平：跟随选区居中，贴屏幕左右边缘时收进来。
        let margin: CGFloat = 4
        let x = min(
            max(margin, chrome.selection.midX - labelSize.width / 2),
            max(margin, chrome.viewBounds.maxX - labelSize.width - margin)
        )

        return CGRect(origin: CGPoint(x: x, y: y), size: labelSize)
    }

    /// 绘制精致 10×10pt 纤细矢量四向移动图标（圆润收口，优雅提示可抓握平移整个选区）。
    private static func drawMoveArrowsIcon(
        centeredAt center: CGPoint,
        color: CGColor,
        in context: CGContext
    ) {
        let arm: CGFloat = 4.4
        let tip: CGFloat = 1.85
        context.saveGState()
        context.setStrokeColor(color)
        context.setLineWidth(1.15)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        // 横竖十字轴
        context.move(to: CGPoint(x: center.x - arm, y: center.y))
        context.addLine(to: CGPoint(x: center.x + arm, y: center.y))
        context.move(to: CGPoint(x: center.x, y: center.y - arm))
        context.addLine(to: CGPoint(x: center.x, y: center.y + arm))

        // 上箭头
        context.move(to: CGPoint(x: center.x - tip, y: center.y - arm + tip))
        context.addLine(to: CGPoint(x: center.x, y: center.y - arm))
        context.addLine(to: CGPoint(x: center.x + tip, y: center.y - arm + tip))
        // 下箭头
        context.move(to: CGPoint(x: center.x - tip, y: center.y + arm - tip))
        context.addLine(to: CGPoint(x: center.x, y: center.y + arm))
        context.addLine(to: CGPoint(x: center.x + tip, y: center.y + arm - tip))
        // 左箭头
        context.move(to: CGPoint(x: center.x - arm + tip, y: center.y - tip))
        context.addLine(to: CGPoint(x: center.x - arm, y: center.y))
        context.addLine(to: CGPoint(x: center.x - arm + tip, y: center.y + tip))
        // 右箭头
        context.move(to: CGPoint(x: center.x + arm - tip, y: center.y - tip))
        context.addLine(to: CGPoint(x: center.x + arm, y: center.y))
        context.addLine(to: CGPoint(x: center.x + arm - tip, y: center.y + tip))

        context.strokePath()
        context.restoreGState()
    }

    /// 绘制像素尺寸平移胶囊（连续曲率微光泽胶囊 + 细腻四向移动抓手，跟随浅/深外观）。
    private static func drawSizeLabel(for chrome: Chrome, in context: CGContext) {
        let pixelSize = CoordinateConversion.pixelRect(
            fromLogical: chrome.selection,
            scaleFactor: chrome.scaleFactor
        ).size
        let text = "\(Int(pixelSize.width.rounded())) × \(Int(pixelSize.height.rounded()))"
        let palette = AnShotTheme.GlassPalette.resolve(isDark: chrome.isDarkAppearance)
        let textColor: CGColor = chrome.isSizeLabelActive
            ? NSColor.white.cgColor
            : palette.primaryInk.cgColor
        let measured = makeSizeLabelLine(text, color: textColor)

        let showsDragGrip = chrome.isConfirmed && !chrome.isCreating
        let labelRect = sizeLabelRect(for: chrome)
        let radius = max(AnShotTheme.controlRadius, chrome.decoration.labelCornerRadius)
        // 使用连续曲率路径，与选框及全软件 12pt 连续曲率圆角语言完全统一。
        let path = CaptureFrameStyle.continuousRoundedRect(labelRect, radius: radius)

        if chrome.isSizeLabelActive {
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 1.5),
                blur: 6.5,
                color: NSColor.controlAccentColor.withAlphaComponent(0.42).cgColor
            )
            context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.95).cgColor)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()

            context.saveGState()
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.46).cgColor)
            context.setLineWidth(0.9)
            context.addPath(path)
            context.strokePath()
            context.restoreGState()
        } else {
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 1.5),
                blur: 5.5,
                color: palette.shadowColor.cgColor
            )
            context.setFillColor(palette.barBottom.cgColor)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()

            let borderColor = chrome.isSizeLabelHovered
                ? NSColor.controlAccentColor.withAlphaComponent(0.72)
                : palette.border
            AnShotTheme.drawGlassSurface(
                path: path,
                bounds: labelRect,
                palette: palette,
                isSecondaryPanel: false,
                borderColor: borderColor,
                borderWidth: chrome.isSizeLabelHovered ? 1.05 : 0.85,
                drawsTopHighlight: true,
                highlightCornerRadius: radius,
                isFlipped: true,
                in: context
            )
        }

        let textTopY = labelRect.midY - measured.height / 2
        if showsDragGrip {
            let iconSize: CGFloat = 10
            let iconGap: CGFloat = 6
            let contentWidth = iconSize + iconGap + measured.width
            let startX = labelRect.midX - contentWidth / 2
            let iconColor: CGColor
            if chrome.isSizeLabelActive {
                iconColor = NSColor.white.cgColor
            } else if chrome.isSizeLabelHovered {
                iconColor = NSColor.controlAccentColor.cgColor
            } else {
                iconColor = palette.secondaryInk.cgColor
            }
            drawMoveArrowsIcon(
                centeredAt: CGPoint(x: startX + iconSize / 2, y: labelRect.midY),
                color: iconColor,
                in: context
            )

            context.saveGState()
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.textPosition = CGPoint(x: startX + iconSize + iconGap, y: textTopY + measured.ascent)
            CTLineDraw(measured.line, context)
            context.restoreGState()
        } else {
            context.saveGState()
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.textPosition = CGPoint(x: labelRect.midX - measured.width / 2, y: textTopY + measured.ascent)
            CTLineDraw(measured.line, context)
            context.restoreGState()
        }
    }
}
