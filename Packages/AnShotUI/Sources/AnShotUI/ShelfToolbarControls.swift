//
//  ShelfToolbarControls.swift
//  AnShotUI
//
//  灵动暂存坞顶栏按钮、分段筛选胶囊、收藏夹条、便签输入与触发装饰视图。
//

import AnShotCore
import AppKit
import ApplicationServices
import QuartzCore

// MARK: - 顶栏胶囊按钮

/// 顶栏的极性反色胶囊 / 图标按钮。
final class ShelfPillButton: NSView {

    enum Style {
        case pill
        case icon
        case plain
        /// 分段胶囊里的单段：选中底由外部分段条的滑动层绘制，这里只负责文字反色。
        case segment
    }

    var onPress: (() -> Void)?

    var isSelectedStyle = false {
        didSet {
            needsDisplay = true
            refreshTint()
        }
    }

    /// 分段条选中态：文字反色为极性前景，悬停底色让位给滑动胶囊。
    var isActiveSegment = false {
        didSet {
            guard oldValue != isActiveSegment else { return }
            needsDisplay = true
            refreshTint()
        }
    }

    /// 选中时使用系统强调色实心填充（用于便签保存等主动作）。
    var isEmphasized = false {
        didSet {
            needsDisplay = true
            refreshTint()
        }
    }

    private(set) var title: String
    private(set) var symbolName: String?
    let style: Style

    private let label: NSTextField
    private let iconView = NSImageView()
    private var isHovered = false {
        didSet {
            needsDisplay = true
            refreshTint()
        }
    }
    private var isPressed = false {
        didSet { needsDisplay = true }
    }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(
        title: String,
        symbolName: String? = nil,
        style: Style = .pill,
        accessibilityTitle: String? = nil
    ) {
        self.title = title
        self.symbolName = symbolName
        self.style = style
        self.label = NSTextField(labelWithString: title)
        super.init(frame: .zero)

        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.isEditable = false
        label.isBezeled = false
        label.drawsBackground = false
        addSubview(label)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
        updateSymbolImage()

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityTitle ?? title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize {
        switch style {
        case .pill:
            var width = label.intrinsicContentSize.width + 20
            if symbolName != nil { width += 16 }
            return NSSize(width: ceil(width), height: 24)
        case .icon:
            return NSSize(width: 26, height: 26)
        case .plain:
            return NSSize(width: ceil(label.intrinsicContentSize.width + 10), height: 22)
        case .segment:
            if title.isEmpty && symbolName != nil {
                return NSSize(width: 34, height: 22)
            }
            // `NSTextField` 的 cell 会为自己预留几 pt 水平内边距：
            // 只按 `intrinsicContentSize` 算宽会让两字标签被截成「…」。
            let measured = max(
                label.intrinsicContentSize.width,
                label.cell?.cellSize.width ?? 0
            )
            let extra: CGFloat = symbolName != nil ? 30 : 18
            return NSSize(width: ceil(measured + extra), height: 22)
        }
    }

    func update(title: String, symbolName: String?) {
        self.title = title
        self.symbolName = symbolName
        label.stringValue = title
        updateSymbolImage()
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    private func updateSymbolImage() {
        guard let symbolName else {
            iconView.image = nil
            return
        }
        let pointSize: CGFloat = (style == .segment) ? 12.0 : 11.0
        let weight: NSFont.Weight = (style == .segment && isActiveSegment) ? .semibold : .medium
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    override func layout() {
        super.layout()
        switch style {
        case .pill:
            if symbolName != nil {
                iconView.frame = NSRect(x: 9, y: (bounds.height - 12) / 2, width: 12, height: 12)
                label.frame = NSRect(
                    x: 24,
                    y: (bounds.height - label.intrinsicContentSize.height) / 2,
                    width: max(0, bounds.width - 30),
                    height: label.intrinsicContentSize.height
                )
            } else {
                label.frame = NSRect(
                    x: 8,
                    y: (bounds.height - label.intrinsicContentSize.height) / 2,
                    width: max(0, bounds.width - 16),
                    height: label.intrinsicContentSize.height
                )
            }
        case .icon:
            iconView.frame = NSRect(
                x: (bounds.width - 14) / 2,
                y: (bounds.height - 14) / 2,
                width: 14,
                height: 14
            )
            label.frame = .zero
        case .plain:
            iconView.frame = .zero
            label.frame = NSRect(
                x: 5,
                y: (bounds.height - label.intrinsicContentSize.height) / 2,
                width: max(0, bounds.width - 10),
                height: label.intrinsicContentSize.height
            )
        case .segment:
            if title.isEmpty && symbolName != nil {
                iconView.frame = NSRect(
                    x: floor((bounds.width - 15) / 2),
                    y: floor((bounds.height - 15) / 2),
                    width: 15,
                    height: 15
                )
                label.frame = .zero
            } else if !title.isEmpty && symbolName != nil {
                // 灵动选中分段：图标 + 极简短名居中排布，在侧边 348pt 下绝不截断。
                let textSize = label.intrinsicContentSize
                let iconSize: CGFloat = 13
                let gap: CGFloat = 3.5
                let contentW = min(bounds.width - 10, iconSize + gap + ceil(textSize.width))
                let startX = max(5, floor((bounds.width - contentW) / 2))
                iconView.frame = NSRect(
                    x: startX,
                    y: floor((bounds.height - iconSize) / 2),
                    width: iconSize,
                    height: iconSize
                )
                let labelW = max(0, bounds.width - (startX + iconSize + gap) - 5)
                label.frame = NSRect(
                    x: startX + iconSize + gap,
                    y: floor((bounds.height - textSize.height) / 2),
                    width: labelW,
                    height: textSize.height
                )
            } else {
                iconView.frame = .zero
                label.frame = NSRect(
                    x: 9,
                    y: (bounds.height - label.intrinsicContentSize.height) / 2,
                    width: max(0, bounds.width - 18),
                    height: label.intrinsicContentSize.height
                )
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        guard wasPressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onPress?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        switch style {
        case .pill:
            let radius = bounds.height / 2
            let path = NSBezierPath(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                xRadius: radius,
                yRadius: radius
            )
            if isSelectedStyle {
                let fill = isEmphasized ? AnShotTheme.accent : AnShotTheme.polarSelectedBackground
                fill.setFill()
                path.fill()
            } else if isPressed || isHovered {
                let fill =
                    isPressed
                    ? AnShotTheme.hoverSurface.withAlphaComponent(dark ? 0.18 : 0.12)
                    : AnShotTheme.hoverSurface
                fill.setFill()
                path.fill()
            }
        case .icon:
            let radius: CGFloat = 7
            let path = NSBezierPath(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                xRadius: radius,
                yRadius: radius
            )
            if isSelectedStyle {
                AnShotTheme.accentSoft.setFill()
                path.fill()
                AnShotTheme.accent.withAlphaComponent(0.35).setStroke()
                path.lineWidth = 0.8
                path.stroke()
            } else if isHovered || isPressed {
                AnShotTheme.hoverSurface.setFill()
                path.fill()
            }
        case .plain:
            if isHovered {
                let path = NSBezierPath(
                    roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                    xRadius: 6,
                    yRadius: 6
                )
                AnShotTheme.hoverSurface.setFill()
                path.fill()
            }
        case .segment:
            // 选中胶囊由 `ShelfFilterBarView` 的 CALayer 滑行绘制：
            // 这里只在未选中段上补一层克制的悬停底，避免和滑行胶囊打架。
            guard !isActiveSegment, isHovered || isPressed else { break }
            let radius = bounds.height / 2 - 0.5
            let path = NSBezierPath(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                xRadius: radius,
                yRadius: radius
            )
            let fill =
                isPressed
                ? AnShotTheme.hoverSurface.withAlphaComponent(dark ? 0.18 : 0.12)
                : AnShotTheme.hoverSurface
            fill.setFill()
            path.fill()
        }
    }

    private func refreshTint() {
        switch style {
        case .pill:
            if isSelectedStyle {
                let ink = isEmphasized ? NSColor.white : AnShotTheme.polarSelectedForeground
                label.textColor = ink
                iconView.contentTintColor = ink
            } else {
                label.textColor = AnShotTheme.polarIdleForeground
                iconView.contentTintColor = AnShotTheme.polarIdleForeground
            }
        case .icon:
            let ink = isSelectedStyle ? AnShotTheme.accent : AnShotTheme.secondaryIcon
            iconView.contentTintColor = ink
        case .plain:
            label.textColor = isHovered ? AnShotTheme.accent : AnShotTheme.polarIdleForeground
        case .segment:
            let dark = AnShotTheme.isDark(for: effectiveAppearance)
            label.font = .systemFont(ofSize: 11, weight: isActiveSegment ? .semibold : .medium)
            if symbolName != nil {
                updateSymbolImage()
            }
            let ink: NSColor
            if isActiveSegment {
                ink = dark ? NSColor(white: 0.98, alpha: 1) : NSColor(white: 0.10, alpha: 1)
            } else if isHovered {
                ink = dark ? NSColor(white: 0.88, alpha: 1) : NSColor(white: 0.22, alpha: 1)
            } else {
                ink = dark
                    ? NSColor(white: 0.68, alpha: 1)
                    : NSColor(white: 0.40, alpha: 1)
            }
            label.textColor = ink
            iconView.contentTintColor = ink
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTint()
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

// MARK: - 极性反色弹性滑动分段胶囊

/// 顶栏图标筛选条：「全部 / 图片 / 文本 / 链接 / 色值 / 文件 / 便签」。
///
/// 采用精炼纯 SF Symbol 图标分段（带中文悬停提示与无障碍标签），彻底消除窄抽屉下的中文截断省略号；
/// 选中胶囊是一条独立的 `CALayer`，在分类之间做弹簧滑行。
final class ShelfFilterBarView: NSView {

    /// 用户点击某一分类（nil = 全部）。
    var onSelect: ((ClipboardItemKind?) -> Void)?

    /// 是否在当前容器宽度内均分铺满 7 个图标分段（左右侧边抽屉开启，使轨道与上下全宽控件对齐）。
    var distributesEqually = false {
        didSet {
            guard oldValue != distributesEqually else { return }
            needsLayout = true
        }
    }

    static let controlHeight: CGFloat = 26

    private struct Segment {
        let kind: ClipboardItemKind?
        let title: String
        let symbolName: String
        let button: ShelfPillButton
    }

    static let definitions: [(kind: ClipboardItemKind?, title: String, symbolName: String)] = [
        (nil, "全部", "square.grid.2x2"),
        (.image, "图片", "photo"),
        (.text, "文本", "text.alignleft"),
        (.link, "链接", "link"),
        (.color, "色值", "paintpalette"),
        (.file, "文件", "doc"),
        (.note, "便签", "note.text"),
    ]

    private static let spacing: CGFloat = 2

    private var segments: [Segment] = []
    private let selectionLayer = CALayer()
    private(set) var selectedKind: ClipboardItemKind?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        selectionLayer.cornerCurve = .continuous
        selectionLayer.masksToBounds = false
        selectionLayer.shadowColor = NSColor.black.cgColor
        selectionLayer.shadowOpacity = 0.12
        selectionLayer.shadowRadius = 2.5
        selectionLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        selectionLayer.isHidden = true
        layer?.insertSublayer(selectionLayer, at: 0)

        for def in Self.definitions {
            let initialSelected = (def.kind == nil)
            let button = ShelfPillButton(
                title: initialSelected ? def.title : "",
                symbolName: def.symbolName,
                style: .segment,
                accessibilityTitle: def.title
            )
            button.isActiveSegment = initialSelected
            button.toolTip = def.title
            button.onPress = { [weak self] in
                self?.onSelect?(def.kind)
            }
            addSubview(button)
            segments.append(Segment(kind: def.kind, title: def.title, symbolName: def.symbolName, button: button))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize {
        let widths = segments.map { ceil($0.button.intrinsicContentSize.width) }
        let total = widths.reduce(0, +) + CGFloat(max(0, segments.count - 1)) * Self.spacing
        return NSSize(width: max(1, total + 6), height: Self.controlHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // 原生 macOS 柔和磨砂分段轨道：低对比度轻托起白色/玻璃浮块，告别厚重死黑边框。
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        guard rect.width > 2, rect.height > 2 else { return }
        let radius = rect.height / 2
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let trackFill = isDark
            ? NSColor(white: 1, alpha: 0.075)
            : NSColor.black.withAlphaComponent(0.055)
        let trackStroke = isDark
            ? NSColor(white: 1, alpha: 0.08)
            : NSColor.black.withAlphaComponent(0.06)
        AnShotTheme.fillRoundedRect(rect, radius: radius, color: trackFill, in: context)
        AnShotTheme.strokeRoundedRect(rect, radius: radius, color: trackStroke, lineWidth: 0.65, in: context)
    }

    override func layout() {
        super.layout()
        guard !segments.isEmpty else { return }
        let height = min(Self.controlHeight - 4, bounds.height)
        let gaps = CGFloat(max(0, segments.count - 1)) * Self.spacing
        let available = max(1, bounds.width - 6 - gaps)

        if distributesEqually {
            // 侧边抽屉均分模式：为当前选中的「图标 + 短名」分段优先保留舒适宽，其余纯图标段严丝合缝均分剩余宽度。
            let activeIdx = segments.firstIndex(where: { $0.kind == selectedKind })
            let iconOnlyCount = max(1, segments.count - (activeIdx == nil ? 0 : 1))
            let desiredActiveW: CGFloat = activeIdx.map {
                min(max(62, ceil(segments[$0].button.intrinsicContentSize.width) + 6), max(62, available * 0.25))
            } ?? 0
            let remaining = max(CGFloat(iconOnlyCount), available - desiredActiveW)
            let baseIconW = floor(remaining / CGFloat(iconOnlyCount))
            var remainder = max(0, Int((remaining - baseIconW * CGFloat(iconOnlyCount)).rounded()))

            var x: CGFloat = 3
            for (idx, segment) in segments.enumerated() {
                let width: CGFloat
                if idx == activeIdx {
                    width = floor(desiredActiveW)
                } else {
                    let extra: CGFloat = remainder > 0 ? 1 : 0
                    if remainder > 0 { remainder -= 1 }
                    width = baseIconW + extra
                }
                segment.button.frame = NSRect(
                    x: x,
                    y: (bounds.height - height) / 2,
                    width: width,
                    height: height
                )
                x += width + Self.spacing
            }
        } else {
            let idealWidths = segments.map { ceil($0.button.intrinsicContentSize.width) }
            let totalIdeal = idealWidths.reduce(0, +)
            let scale: CGFloat = (totalIdeal > available && totalIdeal > 0) ? (available / totalIdeal) : 1.0
            var x: CGFloat = 3
            for (idx, segment) in segments.enumerated() {
                let width = floor(idealWidths[idx] * scale)
                segment.button.frame = NSRect(
                    x: x,
                    y: (bounds.height - height) / 2,
                    width: width,
                    height: height
                )
                x += width + Self.spacing
            }
        }
        updateSelectionLayer(animated: false)
    }

    /// 同步选中分类；仅当前选中项展示「图标 + 极简短名」，其余保持纯图标，选中胶囊以弹簧曲线滑行伸缩。
    func apply(selectedKind: ClipboardItemKind?, animated: Bool) {
        self.selectedKind = selectedKind
        for segment in segments {
            let isSelected = segment.kind == selectedKind
            segment.button.isActiveSegment = isSelected
            let desiredTitle = isSelected ? segment.title : ""
            if segment.button.title != desiredTitle {
                segment.button.update(title: desiredTitle, symbolName: segment.symbolName)
                segment.button.setAccessibilityLabel(segment.title)
            }
        }
        invalidateIntrinsicContentSize()
        // 先重新排布各段宽度，再对滑行胶囊执行带弹性伸缩的位置动画。
        if bounds.width > 1 {
            let height = min(Self.controlHeight - 4, bounds.height)
            let gaps = CGFloat(max(0, segments.count - 1)) * Self.spacing
            let available = max(1, bounds.width - 6 - gaps)
            if distributesEqually {
                let activeIdx = segments.firstIndex(where: { $0.kind == selectedKind })
                let iconOnlyCount = max(1, segments.count - (activeIdx == nil ? 0 : 1))
                let desiredActiveW: CGFloat = activeIdx.map {
                    min(max(62, ceil(segments[$0].button.intrinsicContentSize.width) + 6), max(62, available * 0.25))
                } ?? 0
                let remaining = max(CGFloat(iconOnlyCount), available - desiredActiveW)
                let baseIconW = floor(remaining / CGFloat(iconOnlyCount))
                var remainder = max(0, Int((remaining - baseIconW * CGFloat(iconOnlyCount)).rounded()))
                var x: CGFloat = 3
                for (idx, segment) in segments.enumerated() {
                    let width: CGFloat
                    if idx == activeIdx {
                        width = floor(desiredActiveW)
                    } else {
                        let extra: CGFloat = remainder > 0 ? 1 : 0
                        if remainder > 0 { remainder -= 1 }
                        width = baseIconW + extra
                    }
                    segment.button.frame = NSRect(x: x, y: (bounds.height - height) / 2, width: width, height: height)
                    segment.button.layoutSubtreeIfNeeded()
                    x += width + Self.spacing
                }
            } else {
                let idealWidths = segments.map { ceil($0.button.intrinsicContentSize.width) }
                let totalIdeal = idealWidths.reduce(0, +)
                let scale: CGFloat = (totalIdeal > available && totalIdeal > 0) ? (available / totalIdeal) : 1.0
                var x: CGFloat = 3
                for (idx, segment) in segments.enumerated() {
                    let width = floor(idealWidths[idx] * scale)
                    segment.button.frame = NSRect(x: x, y: (bounds.height - height) / 2, width: width, height: height)
                    segment.button.layoutSubtreeIfNeeded()
                    x += width + Self.spacing
                }
            }
        }
        updateSelectionLayer(animated: animated)
    }

    private func selectedFrame() -> CGRect? {
        segments.first { $0.kind == selectedKind }?.button.frame
    }

    private func updateSelectionLayer(animated: Bool) {
        guard let target = selectedFrame(), target.width > 0 else {
            selectionLayer.isHidden = true
            return
        }

        let wasHidden = selectionLayer.isHidden
        selectionLayer.isHidden = false
        selectionLayer.cornerRadius = target.height / 2
        selectionLayer.backgroundColor = resolvedSelectionColor()
        selectionLayer.shadowColor = resolvedShadowColor()

        let targetBounds = CGRect(origin: .zero, size: target.size)
        let targetPosition = CGPoint(x: target.midX, y: target.midY)

        let canAnimate =
            animated
            && !AnShotMotion.prefersReducedMotion
            && !wasHidden
            && selectionLayer.bounds.width > 1

        if canAnimate {
            if abs(selectionLayer.position.x - targetPosition.x) > 0.25 {
                let slide = CASpringAnimation(keyPath: "position.x")
                slide.fromValue = selectionLayer.position.x
                slide.toValue = targetPosition.x
                slide.stiffness = 430
                slide.damping = 32
                slide.mass = 0.8
                slide.duration = slide.settlingDuration
                slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
                selectionLayer.add(slide, forKey: "shelf-filter-slide")
            }
            if abs(selectionLayer.bounds.width - targetBounds.width) > 0.5 {
                let resize = CASpringAnimation(keyPath: "bounds")
                resize.fromValue = NSValue(rect: selectionLayer.bounds)
                resize.toValue = NSValue(rect: targetBounds)
                resize.stiffness = 430
                resize.damping = 32
                resize.mass = 0.8
                resize.duration = resize.settlingDuration
                selectionLayer.add(resize, forKey: "shelf-filter-resize")
            }
        }

        selectionLayer.bounds = targetBounds
        selectionLayer.position = targetPosition
    }

    private func resolvedSelectionColor() -> CGColor {
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        // 原生 macOS 浮起分段胶囊：浅色晶白微浮 + 深色柔和亮灰玻璃，彻底告别刺眼黑白块。
        if isDark {
            selectionLayer.borderWidth = 0.6
            selectionLayer.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
            return NSColor(white: 1, alpha: 0.18).cgColor
        } else {
            selectionLayer.borderWidth = 0.5
            selectionLayer.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
            return NSColor(white: 1, alpha: 0.96).cgColor
        }
    }

    private func resolvedShadowColor() -> CGColor {
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        return NSColor.black.withAlphaComponent(isDark ? 0.32 : 0.14).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelectionLayer(animated: false)
        needsDisplay = true
        for segment in segments {
            segment.button.needsDisplay = true
        }
    }
}

// MARK: - 分组收藏胶囊条 & 轻量内联编辑气泡

/// 生成实心彩色圆点小图标（用于菜单与色点按钮，替代汉字色名）。
@MainActor
func makeShelfColorDotImage(hex: String, diameter: CGFloat = 10, selected: Bool = false) -> NSImage {
    let size = NSSize(width: diameter + 4, height: diameter + 4)
    let image = NSImage(size: size, flipped: false) { rect in
        let color = ClipboardColorParser.color(fromHex: hex).map {
            NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1)
        } ?? NSColor.controlAccentColor
        let inset: CGFloat = selected ? 3.0 : 2.0
        let dotRect = rect.insetBy(dx: inset, dy: inset)
        color.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        if selected {
            color.withAlphaComponent(0.7).setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 1.0, dy: 1.0))
            ring.lineWidth = 1.4
            ring.stroke()
        } else {
            NSColor.black.withAlphaComponent(0.10).setStroke()
            let border = NSBezierPath(ovalIn: dotRect)
            border.lineWidth = 0.5
            border.stroke()
        }
        return true
    }
    image.isTemplate = false
    return image
}

/// 分组色点选择按钮（纯视觉色点图标，零汉字标签）。
@MainActor
private final class ShelfColorSwatchButton: NSView {
    let colorHex: String
    var isSelected: Bool {
        didSet { if oldValue != isSelected { needsDisplay = true } }
    }
    var onSelect: ((String) -> Void)?

    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(colorHex: String, isSelected: Bool) {
        self.colorHex = colorHex
        self.isSelected = isSelected
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        onSelect?(colorHex)
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = ClipboardColorParser.color(fromHex: colorHex).map {
            NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1)
        } ?? NSColor.controlAccentColor

        if isSelected {
            let outer = bounds.insetBy(dx: 1.5, dy: 1.5)
            color.withAlphaComponent(0.75).setStroke()
            let ring = NSBezierPath(ovalIn: outer)
            ring.lineWidth = 1.6
            ring.stroke()
        } else if isHovered {
            let outer = bounds.insetBy(dx: 2.0, dy: 2.0)
            color.withAlphaComponent(0.32).setStroke()
            let ring = NSBezierPath(ovalIn: outer)
            ring.lineWidth = 1.2
            ring.stroke()
        }

        let inset: CGFloat = isSelected ? 4.5 : (isHovered ? 3.5 : 4.2)
        let dotRect = bounds.insetBy(dx: inset, dy: inset)
        color.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        if isSelected {
            // 选中色点中心轻绘极细白勾，不依赖任何汉字即可一眼识别。
            let check = NSBezierPath()
            check.move(to: NSPoint(x: bounds.midX - 3.0, y: bounds.midY + 0.2))
            check.line(to: NSPoint(x: bounds.midX - 0.8, y: bounds.midY + 2.4))
            check.line(to: NSPoint(x: bounds.midX + 3.2, y: bounds.midY - 2.0))
            check.lineWidth = 1.6
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            NSColor.white.setStroke()
            check.stroke()
        }
    }
}

/// 分组名称与色点图标轻量内联编辑气泡（建好即编辑，无需填写模态框）。
@MainActor
final class ShelfCollectionEditorViewController: NSViewController, NSTextFieldDelegate {

    private var collection: ShelfCollection
    private let onRename: (String) -> Void
    private let onColorChange: (String) -> Void
    private let onDelete: () -> Void
    private let onClose: () -> Void

    private let nameField = NSTextField()
    private var swatches: [ShelfColorSwatchButton] = []

    init(
        collection: ShelfCollection,
        onRename: @escaping (String) -> Void,
        onColorChange: @escaping (String) -> Void,
        onDelete: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.collection = collection
        self.onRename = onRename
        self.onColorChange = onColorChange
        self.onDelete = onDelete
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 224, height: 108))

        nameField.frame = NSRect(x: 12, y: 72, width: 200, height: 24)
        nameField.stringValue = collection.name
        nameField.placeholderString = "输入分组名称"
        nameField.font = .systemFont(ofSize: 12.5, weight: .medium)
        nameField.bezelStyle = .roundedBezel
        nameField.delegate = self
        nameField.target = self
        nameField.action = #selector(commitAndClose)
        root.addSubview(nameField)

        // 一排 8 枚真实彩色圆点图标（零汉字颜色名）
        let swatchStack = NSStackView()
        swatchStack.orientation = .horizontal
        swatchStack.alignment = .centerY
        swatchStack.spacing = 4
        swatchStack.frame = NSRect(x: 12, y: 40, width: 200, height: 24)
        for preset in ShelfCollection.presetColors {
            let isSelected = collection.colorHex.caseInsensitiveCompare(preset.hex) == .orderedSame
            let swatch = ShelfColorSwatchButton(colorHex: preset.hex, isSelected: isSelected)
            swatch.translatesAutoresizingMaskIntoConstraints = false
            swatch.widthAnchor.constraint(equalToConstant: 22).isActive = true
            swatch.heightAnchor.constraint(equalToConstant: 22).isActive = true
            swatch.onSelect = { [weak self] hex in
                self?.selectColor(hex)
            }
            swatches.append(swatch)
            swatchStack.addArrangedSubview(swatch)
        }
        root.addSubview(swatchStack)

        let hint = NSTextField(labelWithString: "回车完成")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .tertiaryLabelColor
        hint.frame = NSRect(x: 14, y: 12, width: 90, height: 16)
        root.addSubview(hint)

        let deleteBtn = NSButton(title: "删除分组", target: self, action: #selector(deleteTapped))
        deleteBtn.isBordered = false
        deleteBtn.font = .systemFont(ofSize: 11, weight: .medium)
        deleteBtn.contentTintColor = .systemRed
        deleteBtn.frame = NSRect(x: 148, y: 10, width: 64, height: 20)
        root.addSubview(deleteBtn)

        self.view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(nameField)
        nameField.currentEditor()?.selectAll(nil)
    }

    private func selectColor(_ hex: String) {
        collection.colorHex = hex
        for swatch in swatches {
            swatch.isSelected = swatch.colorHex.caseInsensitiveCompare(hex) == .orderedSame
        }
        onColorChange(hex)
    }

    private func commitNameIfChanged() {
        let trimmed = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != collection.name else { return }
        collection.name = trimmed
        onRename(trimmed)
    }

    @objc private func commitAndClose() {
        commitNameIfChanged()
        onClose()
    }

    @objc private func deleteTapped() {
        onDelete()
        onClose()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitNameIfChanged()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onClose()
            return true
        }
        return false
    }
}

/// 暂存坞「收藏 / 置顶 / 自定义分组」快捷切换条：支持一键直建分组、双击/右键内联改名与纯色点换色。
final class ShelfCollectionBarView: NSView {

    var onSelectScope: ((ShelfScopeFilter) -> Void)?
    var onCreateCollection: (() -> Void)?
    var onEditCollection: ((ShelfCollection, NSView) -> Void)?
    var onDeleteCollection: ((ShelfCollection) -> Void)?
    var onContextMenuLock: ((Bool) -> Void)?

    private final class ScopeChipView: NSView {
        let scope: ShelfScopeFilter?
        let title: String
        let symbolName: String?
        let dotColor: NSColor?
        let countText: String?
        let collection: ShelfCollection?
        var isSelected: Bool {
            didSet { if oldValue != isSelected { needsDisplay = true } }
        }
        var onPress: (() -> Void)?
        var onDoubleClick: ((NSView) -> Void)?
        var onMenu: ((NSEvent, NSView) -> NSMenu?)?
        var onContextMenuLock: ((Bool) -> Void)?

        private var isHovered = false {
            didSet { if oldValue != isHovered { needsDisplay = true } }
        }
        private var tracking: NSTrackingArea?

        override var isFlipped: Bool { true }

        init(
            scope: ShelfScopeFilter?,
            title: String,
            symbolName: String? = nil,
            dotColor: NSColor? = nil,
            countText: String? = nil,
            collection: ShelfCollection? = nil,
            isSelected: Bool = false
        ) {
            self.scope = scope
            self.title = title
            self.symbolName = symbolName
            self.dotColor = dotColor
            self.countText = countText
            self.collection = collection
            self.isSelected = isSelected
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("不支持从 nib 构造")
        }

        private var displayString: String {
            if let countText, !countText.isEmpty {
                return "\(title) \(countText)"
            }
            return title
        }

        override var intrinsicContentSize: NSSize {
            let font = NSFont.systemFont(ofSize: 10.5, weight: isSelected ? .semibold : .medium)
            let textW = ceil((displayString as NSString).size(withAttributes: [.font: font]).width)
            let leadingIconW: CGFloat = (symbolName != nil || dotColor != nil) ? 14 : 0
            return NSSize(width: max(36, textW + leadingIconW + 16), height: 21)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self
            )
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { isHovered = true }
        override func mouseExited(with event: NSEvent) { isHovered = false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseUp(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return }
            if event.clickCount >= 2, let onDoubleClick {
                onDoubleClick(self)
                return
            }
            onPress?()
        }

        override func rightMouseDown(with event: NSEvent) {
            guard let menu = onMenu?(event, self) else {
                super.rightMouseDown(with: event)
                return
            }
            onContextMenuLock?(true)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            onContextMenuLock?(false)
        }

        override func draw(_ dirtyRect: NSRect) {
            let isDark = AnShotTheme.isDark(for: effectiveAppearance)
            let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let radius = rect.height / 2
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

            let accent = dotColor ?? NSColor.controlAccentColor
            let fill: NSColor
            let stroke: NSColor
            let ink: NSColor
            if isSelected {
                fill = accent.withAlphaComponent(isDark ? 0.28 : 0.16)
                stroke = accent.withAlphaComponent(isDark ? 0.55 : 0.42)
                ink = isDark ? NSColor.white.withAlphaComponent(0.96) : accent
            } else if isHovered {
                fill = isDark ? NSColor(white: 1, alpha: 0.11) : NSColor.black.withAlphaComponent(0.06)
                stroke = isDark ? NSColor(white: 1, alpha: 0.12) : NSColor.black.withAlphaComponent(0.08)
                ink = isDark ? NSColor.white.withAlphaComponent(0.90) : NSColor.black.withAlphaComponent(0.84)
            } else {
                fill = isDark ? NSColor(white: 1, alpha: 0.045) : NSColor.black.withAlphaComponent(0.03)
                stroke = isDark ? NSColor(white: 1, alpha: 0.08) : NSColor.black.withAlphaComponent(0.055)
                ink = isDark ? NSColor.white.withAlphaComponent(0.72) : NSColor.black.withAlphaComponent(0.68)
            }
            fill.setFill()
            path.fill()
            stroke.setStroke()
            path.lineWidth = 0.7
            path.stroke()

            var cursorX: CGFloat = 8
            if let dotColor {
                let dot = NSRect(x: cursorX, y: (bounds.height - 7.0) / 2, width: 7.0, height: 7.0)
                dotColor.setFill()
                NSBezierPath(ovalIn: dot).fill()
                cursorX += 11.5
            } else if let symbolName {
                let iconColor: NSColor
                if symbolName.contains("star") {
                    iconColor = isSelected ? NSColor.systemOrange : NSColor.systemOrange.withAlphaComponent(0.85)
                } else if symbolName.contains("pin") {
                    iconColor = isSelected ? NSColor.controlAccentColor : ink
                } else {
                    iconColor = ink
                }
                let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [iconColor]))
                if let icon = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                    .withSymbolConfiguration(config)
                {
                    let sz = icon.size
                    icon.draw(
                        in: NSRect(
                            x: cursorX,
                            y: (bounds.height - sz.height) / 2,
                            width: sz.width,
                            height: sz.height
                        ),
                        from: .zero,
                        operation: .sourceOver,
                        fraction: 1,
                        respectFlipped: true,
                        hints: nil
                    )
                    cursorX += max(11, sz.width + 3)
                }
            }

            let font = NSFont.systemFont(ofSize: 10.5, weight: isSelected ? .semibold : .medium)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
            let textSize = (displayString as NSString).size(withAttributes: attrs)
            (displayString as NSString).draw(
                at: NSPoint(x: cursorX, y: (bounds.height - textSize.height) / 2),
                withAttributes: attrs
            )
        }
    }

    private let scrollView = ShelfHorizontalScrollView()
    private let stackView = NSStackView()
    private var chipViews: [ScopeChipView] = []
    /// 横向内容超出可视宽度时，在左右边缘施加 14pt 轻柔渐隐遮罩提示可横向滑动。
    private let edgeFadeMaskLayer = CAGradientLayer()
    private nonisolated(unsafe) var scrollBoundsObserver: NSObjectProtocol?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        scrollView.wantsLayer = true
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .none
        scrollView.borderType = .noBorder

        edgeFadeMaskLayer.startPoint = CGPoint(x: 0, y: 0.5)
        edgeFadeMaskLayer.endPoint = CGPoint(x: 1, y: 0.5)

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 5
        scrollView.documentView = stackView
        addSubview(scrollView)

        scrollView.onDidScroll = { [weak self] in
            self?.updateEdgeFadeMask()
        }
        scrollBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateEdgeFadeMask()
            }
        }
    }

    deinit {
        if let observer = scrollBoundsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        let fitting = stackView.fittingSize
        stackView.frame = NSRect(
            x: 0,
            y: 0,
            width: max(bounds.width, fitting.width),
            height: bounds.height
        )
        updateEdgeFadeMask()
    }

    /// 根据当前内容是否超出容器宽度及滚动位置，动态更新左右边缘 14pt 渐隐遮罩（零溢出时撤掉遮罩保持零合成开销）。
    func updateEdgeFadeMask() {
        let viewW = scrollView.bounds.width
        let contentW = stackView.frame.width
        guard viewW > 24, contentW > viewW + 1.5 else {
            if scrollView.layer?.mask != nil {
                scrollView.layer?.mask = nil
            }
            return
        }
        let offsetX = scrollView.contentView.bounds.origin.x
        let maxOffsetX = max(0, contentW - viewW)
        let fadeLeft = offsetX > 1.5
        let fadeRight = offsetX < maxOffsetX - 1.5
        guard fadeLeft || fadeRight else {
            scrollView.layer?.mask = nil
            return
        }

        let fadeFrac = min(0.18, 14.0 / viewW)
        let clear = NSColor.clear.cgColor
        let opaque = NSColor.black.cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeFadeMaskLayer.frame = scrollView.bounds
        edgeFadeMaskLayer.colors = [
            fadeLeft ? clear : opaque,
            opaque,
            opaque,
            fadeRight ? clear : opaque,
        ]
        edgeFadeMaskLayer.locations = [
            0.0,
            NSNumber(value: Double(fadeLeft ? fadeFrac : 0)),
            NSNumber(value: Double(fadeRight ? (1.0 - fadeFrac) : 1.0)),
            1.0,
        ]
        if scrollView.layer?.mask !== edgeFadeMaskLayer {
            scrollView.layer?.mask = edgeFadeMaskLayer
        }
        CATransaction.commit()
    }

    #if DEBUG
    /// 供测试观测：当前分组条是否已启用边缘渐隐遮罩。
    var hasEdgeFadeMaskForTesting: Bool {
        scrollView.layer?.mask != nil
    }
    #endif

    /// 查找指定分组 ID 对应的芯片视图（供新建后自动弹出内联编辑气泡锚定）。
    func chipView(forCollectionID id: UUID) -> NSView? {
        chipViews.first { $0.collection?.id == id }
    }

    func update(
        selectedScope: ShelfScopeFilter,
        favoritesCount: Int,
        pinnedCount: Int,
        collections: [(collection: ShelfCollection, count: Int)]
    ) {
        for view in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        chipViews.removeAll()

        func appendChip(_ chip: ScopeChipView) {
            chip.translatesAutoresizingMaskIntoConstraints = false
            let size = chip.intrinsicContentSize
            chip.widthAnchor.constraint(equalToConstant: size.width).isActive = true
            chip.heightAnchor.constraint(equalToConstant: size.height).isActive = true
            stackView.addArrangedSubview(chip)
            chipViews.append(chip)
        }

        let allChip = ScopeChipView(
            scope: .all,
            title: "不限空间",
            isSelected: selectedScope == .all
        )
        allChip.onPress = { [weak self] in self?.onSelectScope?(.all) }
        appendChip(allChip)

        let favChip = ScopeChipView(
            scope: .favorites,
            title: "收藏",
            symbolName: "star.fill",
            countText: favoritesCount > 0 ? "\(favoritesCount)" : nil,
            isSelected: selectedScope == .favorites
        )
        favChip.onPress = { [weak self] in self?.onSelectScope?(.favorites) }
        appendChip(favChip)

        let pinChip = ScopeChipView(
            scope: .pinned,
            title: "置顶",
            symbolName: "pin.fill",
            countText: pinnedCount > 0 ? "\(pinnedCount)" : nil,
            isSelected: selectedScope == .pinned
        )
        pinChip.onPress = { [weak self] in self?.onSelectScope?(.pinned) }
        appendChip(pinChip)

        for entry in collections {
            let collection = entry.collection
            let dot = collection.rgbaColor.map {
                NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1)
            } ?? NSColor.controlAccentColor
            let chip = ScopeChipView(
                scope: .collection(collection.id),
                title: collection.name,
                dotColor: dot,
                countText: entry.count > 0 ? "\(entry.count)" : nil,
                collection: collection,
                isSelected: selectedScope == .collection(collection.id)
            )
            chip.toolTip = "单击筛选，双击或右键可改名与更换颜色"
            chip.onPress = { [weak self] in self?.onSelectScope?(.collection(collection.id)) }
            chip.onDoubleClick = { [weak self] anchor in
                self?.onEditCollection?(collection, anchor)
            }
            chip.onContextMenuLock = { [weak self] locked in self?.onContextMenuLock?(locked) }
            chip.onMenu = { [weak self] _, anchor in
                guard let self else { return nil }
                let menu = NSMenu()
                menu.addItem(ShelfMenuAction(title: "编辑名称与颜色…", symbolName: "slider.horizontal.3") { [weak self] in
                    self?.onEditCollection?(collection, anchor)
                })
                menu.addItem(.separator())
                menu.addItem(ShelfMenuAction(title: "删除分组", symbolName: "trash") { [weak self] in
                    self?.onDeleteCollection?(collection)
                })
                return menu
            }
            appendChip(chip)
        }

        let addChip = ScopeChipView(
            scope: nil,
            title: "新建分组",
            symbolName: "plus",
            isSelected: false
        )
        addChip.toolTip = "一键新建分组，建好后可直接改名与选择颜色"
        addChip.onPress = { [weak self] in self?.onCreateCollection?() }
        appendChip(addChip)

        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        chipViews.forEach { $0.needsDisplay = true }
    }
}

// MARK: - 便签输入条

/// 面板内嵌的轻量便签输入条（回车保存、Esc 取消）。
final class ShelfNoteComposerView: NSView, NSTextFieldDelegate {

    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let field = NSTextField()
    private let saveButton = ShelfPillButton(title: "保存", style: .pill)
    private let cancelButton = ShelfPillButton(title: "取消", style: .plain)

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true

        field.placeholderString = "写一条便签，回车保存"
        field.font = .systemFont(ofSize: 12)
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.target = self
        field.action = #selector(commitTapped)
        addSubview(field)

        saveButton.isSelectedStyle = true
        saveButton.isEmphasized = true
        saveButton.onPress = { [weak self] in self?.commit() }
        addSubview(saveButton)

        cancelButton.onPress = { [weak self] in self?.cancel() }
        addSubview(cancelButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    var text: String { field.stringValue }

    func reset() {
        field.stringValue = ""
    }

    func focus(in window: NSWindow?) {
        window?.makeFirstResponder(field)
    }

    override func layout() {
        super.layout()
        let buttonHeight: CGFloat = 22
        let saveWidth: CGFloat = 46
        let cancelWidth: CGFloat = 42
        let y = (bounds.height - buttonHeight) / 2
        cancelButton.frame = NSRect(x: bounds.width - cancelWidth - 8, y: y, width: cancelWidth, height: buttonHeight)
        saveButton.frame = NSRect(
            x: cancelButton.frame.minX - saveWidth - 6,
            y: y,
            width: saveWidth,
            height: buttonHeight
        )
        field.frame = NSRect(
            x: 10,
            y: (bounds.height - 22) / 2,
            width: max(0, saveButton.frame.minX - 18),
            height: 22
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let path = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            xRadius: 9,
            yRadius: 9
        )
        let fill =
            dark
            ? NSColor(white: 1, alpha: 0.06)
            : NSColor(white: 0, alpha: 0.04)
        fill.setFill()
        path.fill()
        AnShotTheme.cardBorder.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private func commit() {
        onCommit?(field.stringValue)
    }

    private func cancel() {
        onCancel?()
    }

    @objc private func commitTapped() {
        commit()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancel()
            return true
        }
        return false
    }
}

// MARK: - 顶边触发条

/// 屏幕顶部 / 物理刘海区域的透明悬停触发条。默认完全不可见，悬停时仅在底缘浮现极克制柔光指示。
final class ShelfTriggerView: NSView {

    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?

    /// 防误触开启且等待按键时，降低指示条透明度为极微弱待命光（不打扰视觉）。
    var isWaitingForModifier = false {
        didSet {
            guard oldValue != isWaitingForModifier else { return }
            needsDisplay = true
        }
    }

    private var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            needsDisplay = true
        }
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
    }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        onEnter?()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        onExit?()
    }

    override func draw(_ dirtyRect: NSRect) {
        // 铺设肉眼不可见的 0.2% alpha 命中底，确保 macOS WindowServer 对非激活透明触发条 100% 即时派发悬停事件。
        NSColor(white: 0, alpha: 0.002).setFill()
        dirtyRect.fill()

        guard isHovered, bounds.width > 24, bounds.height > 0 else { return }
        let barThickness: CGFloat = 2.5
        let barWidth = min(bounds.width * 0.48, 86)
        let barRect = NSRect(
            x: (bounds.width - barWidth) / 2,
            y: max(0, bounds.height - barThickness - 1),
            width: barWidth,
            height: barThickness
        )
        let path = NSBezierPath(
            roundedRect: barRect,
            xRadius: barThickness / 2,
            yRadius: barThickness / 2
        )
        let color = isWaitingForModifier
            ? NSColor.labelColor.withAlphaComponent(0.36)
            : NSColor.controlAccentColor.withAlphaComponent(0.62)
        color.setFill()
        path.fill()
        if isWaitingForModifier {
            // 极淡微白外沿确保在黑刘海与纯白窗口边缘均克制可见
            NSColor.white.withAlphaComponent(0.26).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
    }
}

// MARK: - 面板填充与装饰

/// 面板纵向渐变染色层（形状裁剪与轮廓描边由外层 `ShelfRootView` 的刘海耳翼 `CAShapeLayer` 统一负责）。
final class ShelfFillView: NSView {

    var theme: TopDockShelfTheme = .liquidGlass {
        didSet {
            needsDisplay = true
            updateGradientVisibility()
        }
    }

    private let gradientLayer = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(gradientLayer)
        updateGradientVisibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: theme, isDark: dark)
        layer?.cornerRadius = 0
        layer?.borderWidth = 0
        layer?.backgroundColor =
            theme == .obsidian
            ? palette.panelTop.cgColor
            : palette.panelBottom.cgColor
        gradientLayer.colors = [palette.panelTop.cgColor, palette.panelBottom.cgColor]
    }

    override func layout() {
        super.layout()
        gradientLayer.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func updateGradientVisibility() {
        // 液态玻璃、亚麻晾衣绳与黑曜石均使用柔和纵向渐变，保证真实磨砂之上始终拥有高级材质光影。
        gradientLayer.isHidden = false
    }
}

/// 自绘原生玻璃胶囊搜索框容器：内嵌无边框 `NSSearchField`，彻底消除系统白底硬边框的割裂感。
final class ShelfSearchCapsuleView: NSView {

    let searchField: NSSearchField
    private let iconView = NSImageView()
    private var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            needsDisplay = true
        }
    }
    /// 搜索框是否处于键盘输入聚焦态（绘制精致强调蓝微光环，清晰区分「打字搜索」与「卡片网格导航」）。
    var isFocused = false {
        didSet {
            guard oldValue != isFocused else { return }
            needsDisplay = true
        }
    }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(searchField: NSSearchField) {
        self.searchField = searchField
        super.init(frame: .zero)
        wantsLayer = true

        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        iconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "搜索")?
            .withSymbolConfiguration(config)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        searchField.isBezeled = false
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        if let cell = searchField.cell as? NSSearchFieldCell {
            cell.searchButtonCell = nil
            cell.cancelButtonCell = nil
            cell.usesSingleLineMode = true
            cell.isScrollable = true
        }
        addSubview(searchField)
        refreshColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 126, height: 24)
    }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 8, y: (bounds.height - 12) / 2, width: 12, height: 12)
        let fieldH: CGFloat = 16
        searchField.frame = NSRect(
            x: 24,
            y: (bounds.height - fieldH) / 2,
            width: max(0, bounds.width - 32),
            height: fieldH
        )
    }

    func refreshColors() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        iconView.contentTintColor = dark
            ? NSColor(white: 0.62, alpha: 1)
            : NSColor(white: 0.45, alpha: 1)
        searchField.textColor = dark
            ? NSColor(white: 0.94, alpha: 1)
            : NSColor(white: 0.12, alpha: 1)
        searchField.placeholderAttributedString = NSAttributedString(
            string: "搜索",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor(white: 0.52, alpha: 1),
            ]
        )
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let fill: NSColor
        if isFocused {
            fill = dark ? NSColor(white: 1, alpha: 0.125) : NSColor(white: 1, alpha: 0.72)
        } else if dark {
            fill = NSColor(white: 1, alpha: isHovered ? 0.11 : 0.075)
        } else {
            fill = NSColor.black.withAlphaComponent(isHovered ? 0.075 : 0.05)
        }
        fill.setFill()
        path.fill()
        if isFocused {
            AnShotTheme.accent.withAlphaComponent(dark ? 0.78 : 0.65).setStroke()
            path.lineWidth = 1.2
        } else {
            let border = dark
                ? NSColor(white: 1, alpha: isHovered ? 0.16 : 0.09)
                : NSColor.black.withAlphaComponent(isHovered ? 0.12 : 0.065)
            border.setStroke()
            path.lineWidth = 0.65
        }
        path.stroke()
    }
}

/// 空态呼吸感引导视图：居中微玻璃圆环图标 + 主副两行克制说明。
final class ShelfEmptyStateView: NSView {

    var theme: TopDockShelfTheme = .liquidGlass {
        didSet { needsDisplay = true }
    }

    private(set) var hasActiveFilter: Bool = false
    private(set) var totalStoredCount: Int = 0

    /// 区分「暂存坞本身无记录」与「存在记录但被当前搜索/分类筛选隐藏」，避免误导用户以为数据丢失。
    func update(hasActiveFilter: Bool, totalStoredCount: Int) {
        guard self.hasActiveFilter != hasActiveFilter || self.totalStoredCount != totalStoredCount else {
            return
        }
        self.hasActiveFilter = hasActiveFilter
        self.totalStoredCount = totalStoredCount
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: theme, isDark: dark)

        let centerX = bounds.midX
        let centerY = bounds.midY - 6

        let ringSize: CGFloat = 38
        let ringRect = NSRect(x: centerX - ringSize / 2, y: centerY - 30, width: ringSize, height: ringSize)
        let ringPath = NSBezierPath(ovalIn: ringRect)
        (dark ? NSColor(white: 1, alpha: 0.07) : NSColor.black.withAlphaComponent(0.045)).setFill()
        ringPath.fill()
        palette.cardBorder.setStroke()
        ringPath.lineWidth = 0.8
        ringPath.stroke()

        let isFilteredEmpty = hasActiveFilter && totalStoredCount > 0
        let symbolName = isFilteredEmpty ? "line.3.horizontal.decrease.circle" : "tray.and.arrow.down"
        let symConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [palette.secondaryInk]))
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symConfig)
        {
            let s = img.size
            img.draw(
                in: NSRect(x: ringRect.midX - s.width / 2, y: ringRect.midY - s.height / 2, width: s.width, height: s.height),
                from: .zero,
                operation: .sourceOver,
                fraction: 0.9,
                respectFlipped: true,
                hints: nil
            )
        }

        let title = isFilteredEmpty ? "未找到匹配内容" : "暂存坞暂无内容"
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: palette.primaryInk.withAlphaComponent(0.85),
        ]
        let titleSize = (title as NSString).size(withAttributes: titleAttrs)
        (title as NSString).draw(
            at: NSPoint(x: centerX - titleSize.width / 2, y: ringRect.maxY + 10),
            withAttributes: titleAttrs
        )

        let subtitle = isFilteredEmpty
            ? "当前共有 \(totalStoredCount) 条记录，按 Esc 清空搜索或切回「全部」即可查看"
            : "复制文字、色值、链接或截图后会自动收纳于此，拖出即可使用"
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 2.5
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: palette.tertiaryInk,
            .paragraphStyle: paragraph,
        ]
        let maxSubWidth = max(120, bounds.width - 16)
        let subRect = NSRect(
            x: (bounds.width - maxSubWidth) / 2,
            y: ringRect.maxY + 30,
            width: maxSubWidth,
            height: 36
        )
        (subtitle as NSString).draw(in: subRect, withAttributes: subAttrs)
    }
}

/// 面板装饰层：顶边内反光 + 晾衣绳（横向模式下绘制全局细绳；竖向抽屉交由卡片容器逐行随滚绘制）。
final class ShelfDecorationView: NSView {

    var theme: TopDockShelfTheme = .liquidGlass {
        didSet { needsDisplay = true }
    }

    var placement: TopDockShelfPlacement = .topNotch {
        didSet {
            guard oldValue != placement else { return }
            needsDisplay = true
        }
    }

    /// 晾衣绳在视图坐标系里的高度（由根视图按滚动区位置注入，仅横向模式使用）。
    var ropeY: CGFloat = 58 {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 40 else { return }
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: theme, isDark: dark)

        // 顶边内反光：一条水平渐隐的 1pt 折光，两端收淡，中段最亮，
        // 像玻璃上缘把环境光轻轻折进来，而不是一条生硬白线。
        drawTopRefraction(palette: palette)

        guard theme == .clothesline, !placement.isVerticalLayout else { return }
        drawRope(palette: palette)
    }

    /// 顶部折光：按贴壁侧精确留出圆角净空，绝不溢出大圆角产生亮尖。
    private func drawTopRefraction(palette: ShelfPalette) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let leadingInset: CGFloat
        let trailingInset: CGFloat
        switch placement {
        case .topNotch:
            leadingInset = 18
            trailingInset = 18
        case .bottomDock, .floatingCenter:
            leadingInset = 22
            trailingInset = 22
        case .leftEdge:
            leadingInset = 4
            trailingInset = 22
        case .rightEdge:
            leadingInset = 22
            trailingInset = 4
        }
        let band = NSRect(
            x: leadingInset,
            y: 1,
            width: max(0, bounds.width - leadingInset - trailingInset),
            height: 1.1
        )
        guard band.width > 8 else { return }

        var highlight = palette.panelHighlight.cgColor
        var transparent = palette.panelHighlight.withAlphaComponent(0).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            highlight = palette.panelHighlight.cgColor
            transparent = palette.panelHighlight.withAlphaComponent(0).cgColor
        }

        context.saveGState()
        context.clip(to: band)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [transparent, highlight, highlight, transparent] as CFArray,
            locations: [0, 0.18, 0.82, 1]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: band.minX, y: band.midY),
                end: CGPoint(x: band.maxX, y: band.midY),
                options: []
            )
        }
        // 中央再叠一道极细的柔光，让顶边看起来有 1px 的玻璃厚度。
        context.setFillColor(palette.panelHighlight.withAlphaComponent(0.35).cgColor)
        context.fill(
            CGRect(
                x: leadingInset + band.width * 0.18,
                y: 2.1,
                width: band.width * 0.64,
                height: 0.6
            ))
        context.restoreGState()
    }

    private func drawRope(palette: ShelfPalette) {
        let y = ropeY
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 20, y: y))
        path.curve(
            to: NSPoint(x: bounds.width - 20, y: y),
            controlPoint1: NSPoint(x: bounds.width * 0.33, y: y + 3.2),
            controlPoint2: NSPoint(x: bounds.width * 0.67, y: y + 3.2)
        )

        // 极淡环境投影：绳下方一圈几乎看不见的暖灰，让它「悬」在面板上。
        let ambient = path.copy() as? NSBezierPath
        ambient?.lineWidth = 3.4
        palette.rope.withAlphaComponent(0.10).setStroke()
        ambient?.stroke()

        // 深一档的绳影层。
        let shadowPath = path.copy() as? NSBezierPath
        shadowPath?.lineWidth = 2.0
        palette.rope.withAlphaComponent(0.26).setStroke()
        shadowPath?.stroke()

        // 纤细温润的绳身。
        path.lineWidth = 1.05
        palette.rope.setStroke()
        path.stroke()

        // 上缘一道更亮的丝光，形成「双层细绳」的立体感。
        let sheen = path.copy() as? NSBezierPath
        sheen?.lineWidth = 0.45
        let sheenColor = palette.rope.blended(withFraction: 0.55, of: .white) ?? palette.rope
        sheenColor.withAlphaComponent(0.55).setStroke()
        sheen?.stroke()

        // 两端小绳结：细腻的同心圆结，不抢卡片。
        for x in [CGFloat(24), bounds.width - 24] {
            let knot = NSRect(x: x - 1.7, y: y - 1.7, width: 3.4, height: 3.4)
            palette.rope.withAlphaComponent(0.92).setFill()
            NSBezierPath(ovalIn: knot).fill()
            let glint = NSRect(x: x - 0.6, y: y - 0.6, width: 1.2, height: 1.2)
            NSColor.white.withAlphaComponent(0.35).setFill()
            NSBezierPath(ovalIn: glint).fill()
        }
    }
}

