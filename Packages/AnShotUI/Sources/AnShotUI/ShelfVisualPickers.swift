//
//  ShelfVisualPickers.swift
//  AnShotUI
//
//  暂存坞设置页的可视化示意图选择器：
//  1. `ShelfPlacementVisualPicker`：5 格迷你 Mac 桌面停靠位置示意图（顶部刘海 / 底部托盘 / 居中浮窗 / 左侧抽屉 / 右侧抽屉）；
//  2. `ShelfThemeVisualPicker`：3 格真实材质微缩主题预览卡（液态玻璃 / 暖意晾衣绳 / 黑曜石）。
//
//  全部采用纯 CoreGraphics 矢量绘制，2x/3x Retina 任意倍率像素锐利、深浅系统外观实时自适应、零常驻 Timer。
//

import AnShotCore
import AppKit
import QuartzCore

// MARK: - 停靠位置可视化选择器

@MainActor
final class ShelfPlacementVisualPicker: NSView {

    var onSelect: ((TopDockShelfPlacement) -> Void)?

    var selectedPlacement: TopDockShelfPlacement {
        didSet {
            guard oldValue != selectedPlacement else { return }
            syncSelectionState()
        }
    }

    /// 联动当前外观主题：让 5 张迷你桌面里的暂存坞配色实时跟随所选主题（液态玻璃 / 暖意晾衣绳 / 黑曜石）。
    var previewTheme: TopDockShelfTheme {
        didSet {
            guard oldValue != previewTheme else { return }
            for tile in tiles {
                tile.previewTheme = previewTheme
            }
        }
    }

    /// 动态展示用户当前绑定的快捷键文案（如 `"⌥V"`），让位置摘要与实际快捷键始终保持一致。
    var shortcutDisplayText: String? {
        didSet {
            guard oldValue != shortcutDisplayText else { return }
            syncSelectionState()
        }
    }

    #if DEBUG
    /// 供测试观测：当前展示的位置摘要文本。
    var summaryTextForTesting: String { summaryLabel.stringValue }
    #endif

    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            for tile in tiles {
                tile.isEnabled = isEnabled
            }
            alphaValue = isEnabled ? 1.0 : 0.60
        }
    }

    private let summaryLabel = NSTextField(labelWithString: "")
    private var tiles: [ShelfPlacementPreviewTile] = []

    init(
        selected: TopDockShelfPlacement,
        theme: TopDockShelfTheme = .liquidGlass,
        shortcutDisplayText: String? = nil,
        help: String? = nil
    ) {
        self.selectedPlacement = selected
        self.previewTheme = theme
        self.shortcutDisplayText = shortcutDisplayText
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "显示位置与形态")
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        summaryLabel.font = .systemFont(ofSize: 11.5)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.alignment = .right
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        var headerViews: [NSView] = [titleLabel]
        if let help {
            headerViews.append(SettingsHelpHintButton(detail: help))
        }
        headerViews.append(headerSpacer)
        headerViews.append(summaryLabel)

        let headerRow = NSStackView(views: headerViews)
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let grid = NSStackView()
        grid.orientation = .horizontal
        grid.alignment = .top
        grid.distribution = .fillEqually
        grid.spacing = 8
        grid.translatesAutoresizingMaskIntoConstraints = false

        for option in TopDockShelfPlacement.allCases {
            let tile = ShelfPlacementPreviewTile(placement: option, previewTheme: theme)
            tile.isSelected = (option == selected)
            tile.onSelect = { [weak self] chosen in
                guard let self, self.isEnabled else { return }
                self.selectedPlacement = chosen
                self.onSelect?(chosen)
            }
            tiles.append(tile)
            grid.addArrangedSubview(tile)
        }

        let stack = NSStackView(views: [headerRow, grid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        syncSelectionState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    private func syncSelectionState() {
        for tile in tiles {
            tile.isSelected = (tile.placement == selectedPlacement)
        }
        summaryLabel.stringValue = Self.summary(for: selectedPlacement, shortcutText: shortcutDisplayText)
    }

    private static func summary(for placement: TopDockShelfPlacement, shortcutText: String?) -> String {
        let keyHint: String
        if let shortcutText, !shortcutText.isEmpty {
            keyHint = placement.supportsEdgeHover ? "悬停或按 \(shortcutText) 呼出" : "按 \(shortcutText) 呼出"
        } else {
            keyHint = placement.supportsEdgeHover ? "支持悬停与快捷键" : "通过菜单栏或绑定快捷键呼出"
        }
        switch placement {
        case .topNotch: return "贴合顶部物理刘海 · \(keyHint)"
        case .bottomDock: return "避让系统 Dock · \(keyHint)"
        case .floatingCenter: return "桌面居中独立浮窗 · \(keyHint)"
        case .leftEdge: return "贴合左侧壁双列抽屉 · \(keyHint)"
        case .rightEdge: return "贴合右侧壁双列抽屉 · \(keyHint)"
        }
    }

    #if DEBUG
    /// 测试辅助：模拟点击某位置预览卡片。
    func simulateSelectForTesting(_ placement: TopDockShelfPlacement) {
        guard isEnabled else { return }
        selectedPlacement = placement
        onSelect?(placement)
    }
    #endif
}

/// 单个停靠位置迷你桌面示意卡片。
@MainActor
private final class ShelfPlacementPreviewTile: NSView {

    let placement: TopDockShelfPlacement
    var onSelect: ((TopDockShelfPlacement) -> Void)?

    var isSelected: Bool = false {
        didSet {
            guard oldValue != isSelected else { return }
            needsDisplay = true
            setAccessibilityValue(isSelected ? 1 : 0)
        }
    }

    var previewTheme: TopDockShelfTheme {
        didSet {
            guard oldValue != previewTheme else { return }
            needsDisplay = true
        }
    }

    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            if !isEnabled {
                isHovered = false
                isPressed = false
            }
            needsDisplay = true
        }
    }

    private var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            needsDisplay = true
        }
    }

    private var isPressed = false {
        didSet {
            guard oldValue != isPressed else { return }
            updatePressScale()
            needsDisplay = true
        }
    }

    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 104, height: 90) }

    init(placement: TopDockShelfPlacement, previewTheme: TopDockShelfTheme = .liquidGlass) {
        self.placement = placement
        self.previewTheme = previewTheme
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        toolTip = placement.displayName
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(placement.displayName)
        heightAnchor.constraint(equalToConstant: 90).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    private var shortTitle: String {
        switch placement {
        case .topNotch: return "顶部刘海"
        case .bottomDock: return "底部托盘"
        case .floatingCenter: return "居中浮窗"
        case .leftEdge: return "左侧抽屉"
        case .rightEdge: return "右侧抽屉"
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        guard isEnabled, wasPressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onSelect?(placement)
        }
    }

    override func resetCursorRects() {
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func updatePressScale() {
        guard let layer else { return }
        let scale: CGFloat = isPressed ? 0.975 : 1.0
        let cx = bounds.midX
        let cy = bounds.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx * (1 - scale), cy * (1 - scale), 0)
        t = CATransform3DScale(t, scale, scale, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(AnShotMotion.prefersReducedMotion)
        CATransaction.setAnimationDuration(0.10)
        layer.transform = t
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 40 else { return }
        let dark = AnShotTheme.isDark(for: effectiveAppearance)

        let previewRect = NSRect(x: 2, y: 2, width: bounds.width - 4, height: 64)
        let previewRadius: CGFloat = 8.5

        // 1. 迷你 Mac 桌面屏幕画布（带柔和壁纸渐变 + 顶部菜单栏与物理刘海 + 底部微缩系统 Dock）
        ctx.saveGState()
        let clipPath = NSBezierPath(roundedRect: previewRect, xRadius: previewRadius, yRadius: previewRadius)
        clipPath.addClip()

        let topWallpaper = dark
            ? NSColor(srgbRed: 0.14, green: 0.16, blue: 0.21, alpha: 1)
            : NSColor(srgbRed: 0.87, green: 0.91, blue: 0.96, alpha: 1)
        let bottomWallpaper = dark
            ? NSColor(srgbRed: 0.19, green: 0.22, blue: 0.28, alpha: 1)
            : NSColor(srgbRed: 0.94, green: 0.95, blue: 0.98, alpha: 1)
        if let grad = NSGradient(starting: topWallpaper, ending: bottomWallpaper) {
            grad.draw(in: previewRect, angle: 90)
        }

        // 柔和壁纸光晕（让预览画面更有真实 macOS 桌面空气感）
        let glowColor = (dark ? AnShotTheme.accent.withAlphaComponent(0.16) : AnShotTheme.accent.withAlphaComponent(0.12))
        let glowRect = NSRect(
            x: previewRect.minX + previewRect.width * 0.18,
            y: previewRect.minY + 12,
            width: previewRect.width * 0.64,
            height: 36
        )
        glowColor.setFill()
        NSBezierPath(ovalIn: glowRect).fill()

        // 顶部细菜单栏 + 居中黑刘海
        let menuBarH: CGFloat = 5.5
        let menuBarRect = NSRect(x: previewRect.minX, y: previewRect.minY, width: previewRect.width, height: menuBarH)
        (dark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 1, alpha: 0.58)).setFill()
        menuBarRect.fill()

        let notchW: CGFloat = 16
        let notchRect = NSRect(
            x: previewRect.midX - notchW / 2,
            y: previewRect.minY,
            width: notchW,
            height: 4.5
        )
        let notchPath = NSBezierPath(roundedRect: notchRect, xRadius: 1.5, yRadius: 1.5)
        NSColor(white: dark ? 0.04 : 0.14, alpha: 0.92).setFill()
        notchPath.fill()

        // 底部微缩系统 Dock（清晰传达底部托盘对系统 Dock 的避让关系）
        let dockW = min(34, previewRect.width * 0.36)
        let dockH: CGFloat = 4.5
        let dockRect = NSRect(
            x: previewRect.midX - dockW / 2,
            y: previewRect.maxY - dockH - 2,
            width: dockW,
            height: dockH
        )
        (dark ? NSColor(white: 1, alpha: 0.18) : NSColor(white: 1, alpha: 0.72)).setFill()
        NSBezierPath(roundedRect: dockRect, xRadius: 2.2, yRadius: 2.2).fill()
        let dotCount = 4
        let dotStep = dockW / CGFloat(dotCount + 1)
        for i in 1...dotCount {
            let dotRect = NSRect(
                x: dockRect.minX + dotStep * CGFloat(i) - 1.1,
                y: dockRect.midY - 1.1,
                width: 2.2,
                height: 2.2
            )
            (dark ? NSColor(white: 1, alpha: 0.42) : NSColor(white: 0.28, alpha: 0.36)).setFill()
            NSBezierPath(ovalIn: dotRect).fill()
        }

        // 2. 当前停靠形态的迷你暂存坞示意主体
        drawMiniatureShelf(in: previewRect, dark: dark)

        // 悬停柔光叠层
        if isHovered && !isSelected {
            (dark ? NSColor(white: 1, alpha: 0.05) : NSColor.black.withAlphaComponent(0.03)).setFill()
            previewRect.fill()
        }
        ctx.restoreGState()

        // 3. 外框描边（选中态高辨识度系统强调蓝边框 + 右上角原生勾选徽章）
        if isSelected {
            let outerStroke = NSBezierPath(
                roundedRect: previewRect.insetBy(dx: -0.5, dy: -0.5),
                xRadius: previewRadius + 0.5,
                yRadius: previewRadius + 0.5
            )
            AnShotTheme.accent.setStroke()
            outerStroke.lineWidth = 2.0
            outerStroke.stroke()
            drawSelectionCheckBadge(in: previewRect)
        } else {
            let borderColor = dark
                ? NSColor(white: 1, alpha: isHovered ? 0.24 : 0.12)
                : NSColor.black.withAlphaComponent(isHovered ? 0.22 : 0.11)
            let strokePath = NSBezierPath(
                roundedRect: previewRect.insetBy(dx: 0.5, dy: 0.5),
                xRadius: previewRadius,
                yRadius: previewRadius
            )
            borderColor.setStroke()
            strokePath.lineWidth = 1.0
            strokePath.stroke()
        }

        // 4. 底部中文短标题
        let labelColor: NSColor = isSelected ? AnShotTheme.accent : .secondaryLabelColor
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: isSelected ? .semibold : .medium),
            .foregroundColor: labelColor,
        ]
        let textSize = (shortTitle as NSString).size(withAttributes: attrs)
        (shortTitle as NSString).draw(
            at: NSPoint(x: floor((bounds.width - textSize.width) / 2), y: previewRect.maxY + 6),
            withAttributes: attrs
        )
    }

    private func drawMiniatureShelf(in screenRect: NSRect, dark: Bool) {
        // 实时联动当前选中的外观主题配色，让位置示意图与真实暂存坞材质「所见即所得」。
        let shelfFill: NSColor
        let shelfStroke: NSColor
        let miniCardFill: NSColor
        switch previewTheme {
        case .liquidGlass:
            shelfFill = isSelected
                ? (dark ? NSColor(srgbRed: 0.20, green: 0.32, blue: 0.52, alpha: 0.94) : NSColor(white: 1.0, alpha: 0.96))
                : (dark ? NSColor(white: 0.88, alpha: 0.82) : NSColor(white: 1.0, alpha: 0.93))
            shelfStroke = isSelected
                ? AnShotTheme.accent.withAlphaComponent(0.70)
                : (dark ? NSColor(white: 1, alpha: 0.28) : NSColor.black.withAlphaComponent(0.14))
            miniCardFill = isSelected
                ? AnShotTheme.accent.withAlphaComponent(dark ? 0.45 : 0.22)
                : (dark ? NSColor(white: 0.20, alpha: 0.26) : NSColor.black.withAlphaComponent(0.09))
        case .clothesline:
            shelfFill = dark
                ? NSColor(srgbRed: 0.25, green: 0.22, blue: 0.18, alpha: 0.96)
                : NSColor(srgbRed: 0.985, green: 0.968, blue: 0.925, alpha: 0.98)
            shelfStroke = isSelected
                ? AnShotTheme.accent.withAlphaComponent(0.75)
                : NSColor(srgbRed: 0.62, green: 0.53, blue: 0.42, alpha: 0.42)
            miniCardFill = dark
                ? NSColor(srgbRed: 0.36, green: 0.32, blue: 0.26, alpha: 0.90)
                : NSColor(white: 1.0, alpha: 0.95)
        case .obsidian:
            shelfFill = NSColor(srgbRed: 0.10, green: 0.105, blue: 0.12, alpha: 0.96)
            shelfStroke = isSelected
                ? AnShotTheme.accent.withAlphaComponent(0.85)
                : NSColor(white: 1, alpha: 0.24)
            miniCardFill = NSColor(white: 1, alpha: 0.16)
        }

        let shelfRect: NSRect
        let shelfRadius: CGFloat
        let isGrid: Bool

        switch placement {
        case .topNotch:
            let w = screenRect.width * 0.66
            shelfRect = NSRect(x: screenRect.midX - w / 2, y: screenRect.minY, width: w, height: 19)
            shelfRadius = 4.5
            isGrid = false
        case .bottomDock:
            let w = screenRect.width * 0.66
            shelfRect = NSRect(x: screenRect.midX - w / 2, y: screenRect.maxY - 27.5, width: w, height: 18)
            shelfRadius = 4.5
            isGrid = false
        case .floatingCenter:
            let w = screenRect.width * 0.68
            shelfRect = NSRect(x: screenRect.midX - w / 2, y: screenRect.midY - 9.5, width: w, height: 19)
            shelfRadius = 5.0
            isGrid = false
        case .leftEdge:
            let w = max(24, screenRect.width * 0.30)
            let h = screenRect.height - 16
            shelfRect = NSRect(x: screenRect.minX, y: screenRect.minY + 8, width: w, height: h)
            shelfRadius = 4.5
            isGrid = true
        case .rightEdge:
            let w = max(24, screenRect.width * 0.30)
            let h = screenRect.height - 16
            shelfRect = NSRect(x: screenRect.maxX - w, y: screenRect.minY + 8, width: w, height: h)
            shelfRadius = 4.5
            isGrid = true
        }

        // 柔和投影
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.45 : 0.18)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        let path = NSBezierPath(roundedRect: shelfRect, xRadius: shelfRadius, yRadius: shelfRadius)
        shelfFill.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        shelfStroke.setStroke()
        path.lineWidth = 0.65
        path.stroke()

        // 暖意晾衣绳主题下额外绘制极细暖褐细绳，一眼辨识材质联动。
        if previewTheme == .clothesline {
            let ropeColor = NSColor(srgbRed: 0.66, green: 0.56, blue: 0.44, alpha: 0.88)
            let ropeY = isGrid ? (shelfRect.minY + 6.0) : (shelfRect.minY + (placement == .topNotch ? 5.2 : 3.8))
            let rope = NSBezierPath()
            rope.move(to: NSPoint(x: shelfRect.minX + 2.5, y: ropeY))
            rope.line(to: NSPoint(x: shelfRect.maxX - 2.5, y: ropeY))
            rope.lineWidth = 0.75
            ropeColor.setStroke()
            rope.stroke()
        }

        // 内部迷你卡片示意（横排 3 卡 / 侧边抽屉 2×3 双列卡）
        miniCardFill.setFill()
        if isGrid {
            let pad: CGFloat = 3.2
            let gap: CGFloat = 2.2
            let topOffset: CGFloat = 6.5
            let colW = (shelfRect.width - pad * 2 - gap) / 2
            let cardH: CGFloat = 10.5
            // 迷你顶部搜索条
            let barRect = NSRect(x: shelfRect.minX + pad, y: shelfRect.minY + 2.6, width: shelfRect.width - pad * 2, height: 2.0)
            NSBezierPath(roundedRect: barRect, xRadius: 1, yRadius: 1).fill()
            for row in 0..<3 {
                for col in 0..<2 {
                    let cx = shelfRect.minX + pad + CGFloat(col) * (colW + gap)
                    let cy = shelfRect.minY + topOffset + CGFloat(row) * (cardH + gap)
                    guard cy + cardH <= shelfRect.maxY - 2 else { continue }
                    let r = NSRect(x: cx, y: cy, width: colW, height: cardH)
                    NSBezierPath(roundedRect: r, xRadius: 2.0, yRadius: 2.0).fill()
                }
            }
        } else {
            let pad: CGFloat = 4.0
            let gap: CGFloat = 3.0
            let topOffset: CGFloat = placement == .topNotch ? 5.5 : 4.0
            let cardW = (shelfRect.width - pad * 2 - gap * 2) / 3
            let cardH = shelfRect.height - topOffset - 3.0
            for idx in 0..<3 {
                let r = NSRect(
                    x: shelfRect.minX + pad + CGFloat(idx) * (cardW + gap),
                    y: shelfRect.minY + topOffset,
                    width: cardW,
                    height: max(5, cardH)
                )
                NSBezierPath(roundedRect: r, xRadius: 2.2, yRadius: 2.2).fill()
            }
        }
    }
}

// MARK: - 外观主题可视化预览选择器

@MainActor
final class ShelfThemeVisualPicker: NSView {

    var onSelect: ((TopDockShelfTheme) -> Void)?

    var selectedTheme: TopDockShelfTheme {
        didSet {
            guard oldValue != selectedTheme else { return }
            syncSelectionState()
        }
    }

    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            for tile in tiles {
                tile.isEnabled = isEnabled
            }
            alphaValue = isEnabled ? 1.0 : 0.60
        }
    }

    private let summaryLabel = NSTextField(labelWithString: "")
    private var tiles: [ShelfThemePreviewTile] = []

    init(selected: TopDockShelfTheme) {
        self.selectedTheme = selected
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "暂存坞外观主题")
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        summaryLabel.font = .systemFont(ofSize: 11.5)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.alignment = .right
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let headerRow = NSStackView(views: [titleLabel, spacer, summaryLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let grid = NSStackView()
        grid.orientation = .horizontal
        grid.alignment = .top
        grid.distribution = .fillEqually
        grid.spacing = 10
        grid.translatesAutoresizingMaskIntoConstraints = false

        for option in TopDockShelfTheme.allCases {
            let tile = ShelfThemePreviewTile(theme: option)
            tile.isSelected = (option == selected)
            tile.onSelect = { [weak self] chosen in
                guard let self, self.isEnabled else { return }
                self.selectedTheme = chosen
                self.onSelect?(chosen)
            }
            tiles.append(tile)
            grid.addArrangedSubview(tile)
        }

        let stack = NSStackView(views: [headerRow, grid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        syncSelectionState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    private func syncSelectionState() {
        for tile in tiles {
            tile.isSelected = (tile.theme == selectedTheme)
        }
        summaryLabel.stringValue = Self.summary(for: selectedTheme)
    }

    private static func summary(for theme: TopDockShelfTheme) -> String {
        switch theme {
        case .liquidGlass: return "原生清透毛玻璃 · 连续曲率圆角"
        case .clothesline: return "奶油亚麻质感 · 微垂细绳与衣夹"
        case .obsidian: return "深邃炭黑工作室 · 极细高光描边"
        }
    }

    #if DEBUG
    /// 测试辅助：模拟点击某主题预览卡片。
    func simulateSelectForTesting(_ theme: TopDockShelfTheme) {
        guard isEnabled else { return }
        selectedTheme = theme
        onSelect?(theme)
    }
    #endif
}

/// 单个外观主题微缩实景卡片。
@MainActor
private final class ShelfThemePreviewTile: NSView {

    let theme: TopDockShelfTheme
    var onSelect: ((TopDockShelfTheme) -> Void)?

    var isSelected: Bool = false {
        didSet {
            guard oldValue != isSelected else { return }
            needsDisplay = true
            setAccessibilityValue(isSelected ? 1 : 0)
        }
    }

    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            if !isEnabled {
                isHovered = false
                isPressed = false
            }
            needsDisplay = true
        }
    }

    private var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            needsDisplay = true
        }
    }

    private var isPressed = false {
        didSet {
            guard oldValue != isPressed else { return }
            updatePressScale()
            needsDisplay = true
        }
    }

    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 170, height: 96) }

    init(theme: TopDockShelfTheme) {
        self.theme = theme
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        toolTip = theme.displayName
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(theme.displayName)
        heightAnchor.constraint(equalToConstant: 96).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        guard isEnabled, wasPressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onSelect?(theme)
        }
    }

    override func resetCursorRects() {
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func updatePressScale() {
        guard let layer else { return }
        let scale: CGFloat = isPressed ? 0.98 : 1.0
        let cx = bounds.midX
        let cy = bounds.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx * (1 - scale), cy * (1 - scale), 0)
        t = CATransform3DScale(t, scale, scale, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(AnShotMotion.prefersReducedMotion)
        CATransaction.setAnimationDuration(0.10)
        layer.transform = t
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 60 else { return }
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let previewRect = NSRect(x: 2, y: 2, width: bounds.width - 4, height: 68)
        let previewRadius: CGFloat = 9.0

        ctx.saveGState()
        NSBezierPath(roundedRect: previewRect, xRadius: previewRadius, yRadius: previewRadius).addClip()

        switch theme {
        case .liquidGlass:
            drawLiquidGlassPreview(in: previewRect, dark: dark)
        case .clothesline:
            drawClotheslinePreview(in: previewRect, dark: dark)
        case .obsidian:
            drawObsidianPreview(in: previewRect)
        }

        if isHovered && !isSelected {
            (dark ? NSColor(white: 1, alpha: 0.05) : NSColor.black.withAlphaComponent(0.025)).setFill()
            previewRect.fill()
        }
        ctx.restoreGState()

        // 选中高亮环 + 右上角系统蓝勾选徽章 / 常态微边框
        if isSelected {
            let ring = NSBezierPath(
                roundedRect: previewRect.insetBy(dx: -0.5, dy: -0.5),
                xRadius: previewRadius + 0.5,
                yRadius: previewRadius + 0.5
            )
            AnShotTheme.accent.setStroke()
            ring.lineWidth = 2.0
            ring.stroke()
            drawSelectionCheckBadge(in: previewRect)
        } else {
            let border = dark
                ? NSColor(white: 1, alpha: isHovered ? 0.24 : 0.12)
                : NSColor.black.withAlphaComponent(isHovered ? 0.20 : 0.10)
            let ring = NSBezierPath(
                roundedRect: previewRect.insetBy(dx: 0.5, dy: 0.5),
                xRadius: previewRadius,
                yRadius: previewRadius
            )
            border.setStroke()
            ring.lineWidth = 1.0
            ring.stroke()
        }

        // 主题中文标题
        let title = theme.displayName
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: isSelected ? .semibold : .medium),
            .foregroundColor: isSelected ? AnShotTheme.accent : .secondaryLabelColor,
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(
            at: NSPoint(x: floor((bounds.width - size.width) / 2), y: previewRect.maxY + 6),
            withAttributes: attrs
        )
    }

    private func drawLiquidGlassPreview(in rect: NSRect, dark: Bool) {
        // 柔和壁纸透射底 + 半透明液态磨砂层
        let top = dark
            ? NSColor(srgbRed: 0.16, green: 0.19, blue: 0.25, alpha: 1)
            : NSColor(srgbRed: 0.90, green: 0.94, blue: 0.99, alpha: 1)
        let bottom = dark
            ? NSColor(srgbRed: 0.13, green: 0.14, blue: 0.18, alpha: 1)
            : NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1)
        NSGradient(starting: top, ending: bottom)?.draw(in: rect, angle: 90)

        // 透过磨砂的柔和彩晕
        let orb1 = NSRect(x: rect.minX + 12, y: rect.minY + 14, width: 52, height: 36)
        AnShotTheme.accent.withAlphaComponent(dark ? 0.20 : 0.14).setFill()
        NSBezierPath(ovalIn: orb1).fill()

        let orb2 = NSRect(x: rect.maxX - 58, y: rect.minY + 24, width: 48, height: 34)
        NSColor(srgbRed: 0.56, green: 0.44, blue: 0.94, alpha: dark ? 0.16 : 0.10).setFill()
        NSBezierPath(ovalIn: orb2).fill()

        // 顶部 1pt 玻璃折射高光
        (dark ? NSColor(white: 1, alpha: 0.22) : NSColor(white: 1, alpha: 0.90)).setFill()
        NSRect(x: rect.minX + 10, y: rect.minY + 1, width: rect.width - 20, height: 1).fill()

        // 顶部迷你图标分段胶囊示意
        drawMiniTopBar(in: rect, pillColor: dark ? NSColor(white: 1, alpha: 0.14) : NSColor.black.withAlphaComponent(0.06))

        // 3 张清透玻璃小卡片
        let cardFill = dark ? NSColor(white: 1, alpha: 0.11) : NSColor(white: 1, alpha: 0.86)
        let cardBorder = dark ? NSColor(white: 1, alpha: 0.18) : NSColor.black.withAlphaComponent(0.08)
        let lineInk = dark ? NSColor(white: 1, alpha: 0.42) : NSColor(white: 0.30, alpha: 0.30)
        drawThreeMiniCards(
            in: rect,
            topY: rect.minY + 21,
            cardFill: cardFill,
            cardBorder: cardBorder,
            lineInk: lineInk,
            accent: AnShotTheme.accent,
            rotations: [0, 0, 0],
            withClothespins: false,
            noteFill: dark ? NSColor(srgbRed: 0.28, green: 0.25, blue: 0.18, alpha: 0.92) : NSColor(srgbRed: 1.0, green: 0.97, blue: 0.84, alpha: 0.95)
        )
    }

    private func drawClotheslinePreview(in rect: NSRect, dark: Bool) {
        let top = dark
            ? NSColor(srgbRed: 0.20, green: 0.18, blue: 0.15, alpha: 1)
            : NSColor(srgbRed: 0.975, green: 0.96, blue: 0.925, alpha: 1)
        let bottom = dark
            ? NSColor(srgbRed: 0.16, green: 0.14, blue: 0.12, alpha: 1)
            : NSColor(srgbRed: 0.95, green: 0.925, blue: 0.875, alpha: 1)
        NSGradient(starting: top, ending: bottom)?.draw(in: rect, angle: 90)

        drawMiniTopBar(
            in: rect,
            pillColor: dark ? NSColor(white: 1, alpha: 0.10) : NSColor(srgbRed: 0.52, green: 0.44, blue: 0.34, alpha: 0.12)
        )

        // 微垂细绳与两端小绳结
        let ropeY = rect.minY + 22.5
        let ropeColor = dark
            ? NSColor(srgbRed: 0.68, green: 0.58, blue: 0.46, alpha: 0.92)
            : NSColor(srgbRed: 0.68, green: 0.59, blue: 0.47, alpha: 0.92)
        let rope = NSBezierPath()
        rope.move(to: NSPoint(x: rect.minX + 8, y: ropeY))
        rope.curve(
            to: NSPoint(x: rect.maxX - 8, y: ropeY),
            controlPoint1: NSPoint(x: rect.minX + rect.width * 0.33, y: ropeY + 2.4),
            controlPoint2: NSPoint(x: rect.minX + rect.width * 0.67, y: ropeY + 2.4)
        )
        rope.lineWidth = 1.1
        ropeColor.setStroke()
        rope.stroke()
        for knotX in [rect.minX + 9.5, rect.maxX - 9.5] {
            ropeColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: knotX - 1.5, y: ropeY - 1.5, width: 3, height: 3)).fill()
        }

        // 3 张微偏转 + 银灰衣夹小卡片
        let cardFill = dark ? NSColor(srgbRed: 0.25, green: 0.23, blue: 0.19, alpha: 1) : NSColor(white: 1, alpha: 0.98)
        let cardBorder = dark ? NSColor(white: 1, alpha: 0.12) : NSColor(srgbRed: 0.56, green: 0.48, blue: 0.38, alpha: 0.18)
        let lineInk = dark ? NSColor(white: 0.85, alpha: 0.42) : NSColor(srgbRed: 0.34, green: 0.28, blue: 0.22, alpha: 0.32)
        drawThreeMiniCards(
            in: rect,
            topY: rect.minY + 24.5,
            cardFill: cardFill,
            cardBorder: cardBorder,
            lineInk: lineInk,
            accent: NSColor(srgbRed: 0.25, green: 0.54, blue: 0.92, alpha: 1),
            rotations: [-2.4, 2.0, -1.6],
            withClothespins: true,
            noteFill: dark ? NSColor(srgbRed: 0.30, green: 0.26, blue: 0.16, alpha: 1) : NSColor(srgbRed: 1.0, green: 0.96, blue: 0.80, alpha: 1)
        )
    }

    private func drawObsidianPreview(in rect: NSRect) {
        let top = NSColor(srgbRed: 0.085, green: 0.088, blue: 0.098, alpha: 1)
        let bottom = NSColor(srgbRed: 0.12, green: 0.125, blue: 0.14, alpha: 1)
        NSGradient(starting: top, ending: bottom)?.draw(in: rect, angle: 90)

        // 顶部极细冷白折光
        NSColor(white: 1, alpha: 0.24).setFill()
        NSRect(x: rect.minX + 10, y: rect.minY + 1, width: rect.width - 20, height: 0.9).fill()

        drawMiniTopBar(in: rect, pillColor: NSColor(white: 1, alpha: 0.10))

        drawThreeMiniCards(
            in: rect,
            topY: rect.minY + 21,
            cardFill: NSColor(srgbRed: 0.155, green: 0.16, blue: 0.18, alpha: 1),
            cardBorder: NSColor(white: 1, alpha: 0.14),
            lineInk: NSColor(white: 1, alpha: 0.36),
            accent: NSColor(srgbRed: 0.34, green: 0.66, blue: 1.0, alpha: 1),
            rotations: [0, 0, 0],
            withClothespins: false,
            noteFill: NSColor(srgbRed: 0.22, green: 0.20, blue: 0.14, alpha: 1)
        )
    }

    private func drawMiniTopBar(in rect: NSRect, pillColor: NSColor) {
        let barRect = NSRect(x: rect.minX + 10, y: rect.minY + 8, width: rect.width * 0.44, height: 6.5)
        pillColor.setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 3.2, yRadius: 3.2).fill()

        // 选中胶囊小高亮
        let activePill = NSRect(x: barRect.minX + 1.5, y: barRect.minY + 1.2, width: 12, height: 4.1)
        NSColor(white: 1, alpha: 0.55).setFill()
        NSBezierPath(roundedRect: activePill, xRadius: 2.0, yRadius: 2.0).fill()

        // 右侧两个小圆点（主题/操作）
        for offset in [CGFloat(22), CGFloat(13)] {
            let dot = NSRect(x: rect.maxX - offset, y: rect.minY + 9, width: 4.5, height: 4.5)
            pillColor.setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }

    private func drawThreeMiniCards(
        in rect: NSRect,
        topY: CGFloat,
        cardFill: NSColor,
        cardBorder: NSColor,
        lineInk: NSColor,
        accent: NSColor,
        rotations: [CGFloat],
        withClothespins: Bool,
        noteFill: NSColor
    ) {
        let pad: CGFloat = 10
        let gap: CGFloat = 6
        let cardW = (rect.width - pad * 2 - gap * 2) / 3
        let cardH = max(24, rect.maxY - topY - 7)

        for idx in 0..<3 {
            let cardRect = NSRect(
                x: rect.minX + pad + CGFloat(idx) * (cardW + gap),
                y: topY,
                width: cardW,
                height: cardH
            )
            let angle = rotations[idx % rotations.count]

            NSGraphicsContext.saveGraphicsState()
            if abs(angle) > 0.01 {
                let xform = NSAffineTransform()
                xform.translateX(by: cardRect.midX, yBy: cardRect.minY)
                xform.rotate(byDegrees: angle)
                xform.translateX(by: -cardRect.midX, yBy: -cardRect.minY)
                xform.concat()
            }

            let fill = (idx == 2) ? noteFill : cardFill
            let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 4.5, yRadius: 4.5)
            fill.setFill()
            cardPath.fill()
            cardBorder.setStroke()
            cardPath.lineWidth = 0.7
            cardPath.stroke()

            // 卡内微缩内容：卡0图片块 / 卡1文字行 / 卡2便签折角与文字
            if idx == 0 {
                let imgRect = NSRect(x: cardRect.minX + 4, y: cardRect.minY + 5, width: cardRect.width - 8, height: cardRect.height - 15)
                accent.withAlphaComponent(0.26).setFill()
                NSBezierPath(roundedRect: imgRect, xRadius: 2.5, yRadius: 2.5).fill()
                lineInk.setFill()
                NSBezierPath(roundedRect: NSRect(x: cardRect.minX + 4, y: cardRect.maxY - 6.5, width: cardRect.width * 0.55, height: 2.2), xRadius: 1.1, yRadius: 1.1).fill()
            } else if idx == 1 {
                accent.withAlphaComponent(0.65).setFill()
                NSBezierPath(ovalIn: NSRect(x: cardRect.minX + 4.5, y: cardRect.minY + 6, width: 4.5, height: 4.5)).fill()
                lineInk.setFill()
                for row in 0..<3 {
                    let w = cardRect.width - (row == 2 ? 14 : 9)
                    let line = NSRect(x: cardRect.minX + 4.5, y: cardRect.minY + 14 + CGFloat(row) * 5.2, width: max(6, w), height: 2.0)
                    NSBezierPath(roundedRect: line, xRadius: 1, yRadius: 1).fill()
                }
            } else {
                lineInk.setFill()
                for row in 0..<3 {
                    let w = cardRect.width - (row == 2 ? 16 : 9)
                    let line = NSRect(x: cardRect.minX + 4.5, y: cardRect.minY + 7 + CGFloat(row) * 5.5, width: max(6, w), height: 2.0)
                    NSBezierPath(roundedRect: line, xRadius: 1, yRadius: 1).fill()
                }
            }

            if withClothespins {
                let pinRect = NSRect(x: cardRect.midX - 2.2, y: cardRect.minY - 4.2, width: 4.4, height: 6.8)
                NSColor(white: 0.72, alpha: 0.96).setFill()
                NSBezierPath(roundedRect: pinRect, xRadius: 1.1, yRadius: 1.1).fill()
                NSColor(white: 0.42, alpha: 0.60).setStroke()
                let pinPath = NSBezierPath(roundedRect: pinRect, xRadius: 1.1, yRadius: 1.1)
                pinPath.lineWidth = 0.5
                pinPath.stroke()
            }

            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

/// 在可视化预览卡右上角绘制精致的原生 macOS 系统蓝实心勾选徽章（带微白外环，浅深背景皆清晰锐利）。
private func drawSelectionCheckBadge(in previewRect: NSRect) {
    let badgeSize: CGFloat = 15
    let badgeRect = NSRect(
        x: previewRect.maxX - badgeSize - 4.5,
        y: previewRect.minY + 4.5,
        width: badgeSize,
        height: badgeSize
    )
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
    shadow.shadowBlurRadius = 3
    shadow.shadowOffset = NSSize(width: 0, height: -0.8)
    shadow.set()
    AnShotTheme.accent.setFill()
    NSBezierPath(ovalIn: badgeRect).fill()
    NSGraphicsContext.restoreGraphicsState()

    NSColor.white.withAlphaComponent(0.92).setStroke()
    let outer = NSBezierPath(ovalIn: badgeRect.insetBy(dx: -0.4, dy: -0.4))
    outer.lineWidth = 1.1
    outer.stroke()

    let check = NSBezierPath()
    check.move(to: NSPoint(x: badgeRect.minX + 4.1, y: badgeRect.minY + 7.7))
    check.line(to: NSPoint(x: badgeRect.minX + 6.5, y: badgeRect.minY + 10.2))
    check.line(to: NSPoint(x: badgeRect.minX + 11.1, y: badgeRect.minY + 5.2))
    check.lineWidth = 1.65
    check.lineCapStyle = .round
    check.lineJoinStyle = .round
    NSColor.white.setStroke()
    check.stroke()
}
