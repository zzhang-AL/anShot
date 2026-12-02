//
//  ScrollshotProgressBar.swift
//  AnShotUI
//
//  长截图实时交互界面：
//    1. `42pt` 紧凑单行药丸主控制栏（接入 AnShotTheme 动态浅/深表面、非激活饱满高对比按钮、
//       动态尺寸居中并按屏幕可见区钳制防越界、避让 Dock、鼠标移入防抖、实时 W×H 像素尺寸、
//       自动翻页控制、速度切换、无权限内联「授权」、撤销、预览开关、OCR/标注直达、高亮完成/取消）；
//    2. 选区外侧独立可穿透/可折叠预览卡（整幅导航 + 定位框 + 高质量抗锯齿细节放大、
//       无重叠顶栏与微胶囊按钮、动态适配 1x/2x 屏缩放、空态图文居中与横向朝向修正）。
//
//  两个浮窗均声明 `sharingType = .none`，绝不会被抓进长图。
//

import AnShotCapture
import AnShotCore
import AppKit

/// 滚动截图浮层要显示的预览内容。
struct ScrollshotPreviewContent {
    /// 导航图：**整幅长图**等比 contain 进导航区。
    let navigatorImage: CGImage
    let navigatorPixelWidth: Int
    let navigatorPixelHeight: Int
    /// 长图源像素宽度（放大栏据此换算「一屏装多少世界行」）。
    let worldWidth: Int
    /// 导航图纵向覆盖的世界行区间 `[worldStart, worldStart + worldHeight)`。
    let worldStart: Int
    let worldHeight: Int
    /// 当前屏幕视口在**世界坐标**里的行区间；无法确定时为 nil。
    let viewportWorldRows: Range<Int>?
    /// 长截图滚动轴（竖向或横向），用于预览卡正确朝向与尺寸展示。
    let axis: ScrollAxis

    init(
        navigatorImage: CGImage,
        navigatorPixelWidth: Int,
        navigatorPixelHeight: Int,
        worldWidth: Int,
        worldStart: Int,
        worldHeight: Int,
        viewportWorldRows: Range<Int>?,
        axis: ScrollAxis = .vertical
    ) {
        self.navigatorImage = navigatorImage
        self.navigatorPixelWidth = navigatorPixelWidth
        self.navigatorPixelHeight = navigatorPixelHeight
        self.worldWidth = worldWidth
        self.worldStart = worldStart
        self.worldHeight = worldHeight
        self.viewportWorldRows = viewportWorldRows
        self.axis = axis
    }
}

/// 专为 42pt 微光泽玻璃控制栏与侧边预览卡定制的轻量现代按钮：
/// 长截图控制栏与预览卡内复用微按钮（01 精修版：无框微透底 + 7pt 同心圆角 + 系统蓝主动作）。
private final class ScrollshotBarButton: NSButton {

    enum Style {
        case primary
        case secondary
        case ghost
        case warning
        case destructiveGhost
    }

    var buttonStyle: Style {
        didSet { if oldValue != buttonStyle { needsDisplay = true } }
    }

    var symbolName: String? {
        didSet {
            if oldValue != symbolName {
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
        }
    }

    var isActiveHighlight = false {
        didSet { if oldValue != isActiveHighlight { needsDisplay = true } }
    }

    override var title: String {
        didSet {
            if oldValue != title {
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
        }
    }

    override var isEnabled: Bool {
        didSet { if oldValue != isEnabled { needsDisplay = true } }
    }

    override var isHighlighted: Bool {
        didSet { if oldValue != isHighlighted { needsDisplay = true } }
    }

    private let buttonHeight: CGFloat
    private let horizontalPadding: CGFloat
    private let fontSize: CGFloat
    private let cornerRadius: CGFloat
    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    init(
        title: String,
        symbolName: String? = nil,
        style: Style = .secondary,
        height: CGFloat = 26,
        horizontalPadding: CGFloat = 8,
        fontSize: CGFloat = 11.5,
        cornerRadius: CGFloat = AnShotTheme.controlRadius,
        toolTip: String = "",
        target: AnyObject? = nil,
        action: Selector? = nil
    ) {
        self.buttonStyle = style
        self.symbolName = symbolName
        self.buttonHeight = height
        self.horizontalPadding = horizontalPadding
        self.fontSize = fontSize
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        self.title = title
        self.toolTip = toolTip
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .default
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    private var palette: AnShotTheme.GlassPalette {
        AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
    }

    private var textColor: NSColor {
        let p = palette
        if isActiveHighlight {
            return AnShotTheme.accent
        }
        switch buttonStyle {
        case .primary:
            return p.accentInk
        case .warning:
            return p.warningInk
        case .destructiveGhost:
            return isHovered ? p.dangerInk : p.secondaryInk
        case .secondary:
            return p.primaryInk
        case .ghost:
            return isHovered ? p.primaryInk : p.secondaryInk
        }
    }

    private var titleAttributes: [NSAttributedString.Key: Any] {
        let baseColor = textColor
        let resolvedColor = isEnabled ? baseColor : baseColor.withAlphaComponent(0.38)
        return [
            .font: NSFont.systemFont(ofSize: fontSize, weight: buttonStyle == .primary ? .semibold : .medium),
            .foregroundColor: resolvedColor,
        ]
    }

    override var intrinsicContentSize: NSSize {
        let textWidth = title.isEmpty ? 0 : (title as NSString).size(withAttributes: titleAttributes).width
        let hasSymbol = symbolName != nil
        let iconWidth: CGFloat = hasSymbol ? 11.5 : 0
        let gap: CGFloat = (hasSymbol && !title.isEmpty) ? 4 : 0
        return NSSize(
            width: ceil(textWidth + iconWidth + gap) + horizontalPadding * 2,
            height: buttonHeight
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let p = palette
        let stateAlpha: CGFloat = isEnabled ? (isHighlighted ? 0.76 : 1.0) : 0.45

        let bg: NSColor
        if isActiveHighlight {
            bg = isHovered ? AnShotTheme.accent.withAlphaComponent(0.20) : AnShotTheme.accentSoft
        } else {
            switch buttonStyle {
            case .primary:
                bg = isHovered ? p.accentHoverFill : p.accentFill
            case .secondary:
                bg = isHovered ? p.hoverFill : p.controlFill
            case .ghost:
                bg = isHovered ? p.hoverFill : .clear
            case .warning:
                bg = isHovered ? p.warningHoverFill : p.warningIdleFill
            case .destructiveGhost:
                bg = isHovered ? p.dangerHoverFill : .clear
            }
        }

        if bg.alphaComponent > 0 {
            AnShotTheme.fillRoundedRect(
                bounds,
                radius: cornerRadius,
                color: bg.withAlphaComponent(bg.alphaComponent * stateAlpha),
                in: ctx
            )
        }

        let attributed = NSAttributedString(string: title, attributes: titleAttributes)
        let textSize = title.isEmpty ? .zero : attributed.size()

        var symbolImage: NSImage?
        if let symbolName {
            let tint = isEnabled ? textColor : textColor.withAlphaComponent(0.38)
            let config = NSImage.SymbolConfiguration(pointSize: max(10, fontSize - 1), weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
            symbolImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }

        let iconW = symbolImage?.size.width ?? 0
        let gap: CGFloat = (iconW > 0 && textSize.width > 0) ? 4 : 0
        let totalW = iconW + gap + textSize.width
        var cursorX = bounds.midX - totalW / 2

        if let symbolImage {
            let s = symbolImage.size
            symbolImage.draw(in: CGRect(
                x: cursorX,
                y: bounds.midY - s.height / 2,
                width: s.width,
                height: s.height
            ))
            cursorX += s.width + gap
        }

        if !title.isEmpty {
            attributed.draw(at: CGPoint(
                x: cursorX,
                y: bounds.midY - textSize.height / 2
            ))
        }
    }
}

/// 高质量抗锯齿图像视图：启用 `.high` 插值并按比例绘制，消除长图缩略图的锯齿毛刺。
private final class ScrollshotHighQualityImageView: NSView {
    var cgImage: CGImage? {
        didSet { needsDisplay = true }
    }
    var drawsAspectFit: Bool = true {
        didSet { needsDisplay = true }
    }
    var drawsBorder: Bool = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current else { return }
        let cg = context.cgContext
        cg.saveGState()
        cg.setFillColor(AnShotTheme.previewCanvasBackground.cgColor)
        cg.fill(bounds)

        if let cgImage, cgImage.width > 0, cgImage.height > 0 {
            context.imageInterpolation = .high
            cg.interpolationQuality = .high
            let drawRect: CGRect
            if drawsAspectFit {
                let imgW = CGFloat(cgImage.width)
                let imgH = CGFloat(cgImage.height)
                let scale = min(bounds.width / imgW, bounds.height / imgH)
                let targetW = imgW * scale
                let targetH = imgH * scale
                drawRect = CGRect(
                    x: (bounds.width - targetW) / 2,
                    y: (bounds.height - targetH) / 2,
                    width: targetW,
                    height: targetH
                )
            } else {
                drawRect = bounds
            }
            cg.draw(cgImage, in: drawRect)
        }
        if drawsBorder {
            AnShotTheme.strokeRoundedRect(
                bounds,
                radius: 6,
                color: AnShotTheme.cardBorder,
                lineWidth: 1,
                in: cg
            )
        }
        cg.restoreGState()
    }
}

/// 导航栏：整幅长图缩略图 + 可上下拖动的定位框（自适应 1x/2x 屏比例与抗锯齿渲染）。
private final class ScrollshotNavigatorView: NSView {

    var onFocusChange: (@MainActor (Int) -> Void)?

    private let thumbnailView = ScrollshotHighQualityImageView(frame: .zero)
    private let focusView = NSView()

    private var thumbnailPixelSize = CGSize.zero
    private var worldStart = 0
    private var worldHeight = 0
    private var focusWorldRow = 0
    private var focusWindowRows = 1

    private static let minimumFocusHeight: CGFloat = 14

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        thumbnailView.drawsAspectFit = false
        addSubview(thumbnailView)

        focusView.wantsLayer = true
        focusView.layer?.borderWidth = 1.5
        focusView.layer?.cornerRadius = 3
        focusView.layer?.cornerCurve = .continuous
        focusView.isHidden = true
        addSubview(focusView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.previewCanvasBackground.cgColor
        layer?.borderColor = AnShotTheme.cardBorder.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        focusView.layer?.backgroundColor = AnShotTheme.accent.withAlphaComponent(0.20).cgColor
        focusView.layer?.borderColor = AnShotTheme.accent.withAlphaComponent(0.95).cgColor
    }

    /// 根据当前视图尺寸与所在屏 `backingScaleFactor` 计算缩略图等比显示框（彻底修复 1x 屏硬编码 0.5 问题）。
    private var imageFrame: CGRect {
        guard thumbnailPixelSize.width > 0, thumbnailPixelSize.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let rawW = thumbnailPixelSize.width / scale
        let rawH = thumbnailPixelSize.height / scale
        let fit = min(1, min(bounds.width / rawW, bounds.height / rawH))
        let displayW = max(1, rawW * fit)
        let displayH = max(1, rawH * fit)
        return CGRect(
            x: (bounds.width - displayW) / 2,
            y: (bounds.height - displayH) / 2,
            width: displayW,
            height: displayH
        )
    }

    func update(content: ScrollshotPreviewContent?, focusWorldRow: Int, windowRows: Int) {
        guard let content else {
            thumbnailPixelSize = .zero
            worldStart = 0
            worldHeight = 0
            thumbnailView.cgImage = nil
            focusView.isHidden = true
            needsLayout = true
            return
        }
        thumbnailPixelSize = CGSize(
            width: content.navigatorPixelWidth,
            height: content.navigatorPixelHeight
        )
        worldStart = content.worldStart
        worldHeight = content.worldHeight
        thumbnailView.cgImage = content.navigatorImage
        self.focusWorldRow = focusWorldRow
        self.focusWindowRows = windowRows
        focusView.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func layout() {
        super.layout()
        thumbnailView.frame = imageFrame
        layoutFocusView()
    }

    private func layoutFocusView() {
        guard !focusView.isHidden, worldHeight > 0 else { return }
        let frame = imageFrame
        guard frame.height > 0 else { return }

        let pointsPerRow = frame.height / CGFloat(worldHeight)
        let height = min(frame.height, max(Self.minimumFocusHeight, CGFloat(focusWindowRows) * pointsPerRow))
        let centerY = frame.minY + CGFloat(focusWorldRow - worldStart) * pointsPerRow
        let top = min(max(frame.minY, centerY - height / 2), max(frame.minY, frame.maxY - height))
        focusView.frame = CGRect(x: 0, y: top, width: bounds.width, height: height)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    #if DEBUG
    var thumbnailFrameForDiagnostics: CGRect { imageFrame }
    var focusFrameForDiagnostics: CGRect? { focusView.isHidden ? nil : focusView.frame }
    #endif

    override func mouseDown(with event: NSEvent) {
        moveFocus(toViewY: convert(event.locationInWindow, from: nil).y)
    }

    override func mouseDragged(with event: NSEvent) {
        moveFocus(toViewY: convert(event.locationInWindow, from: nil).y)
    }

    private func moveFocus(toViewY y: CGFloat) {
        let frame = imageFrame
        guard worldHeight > 0, frame.height > 0 else { return }
        let clampedY = min(max(y, frame.minY), frame.maxY)
        let ratio = (clampedY - frame.minY) / frame.height
        onFocusChange?(worldStart + Int((ratio * CGFloat(worldHeight)).rounded()))
    }
}

/// 动态语义分隔线（跟随系统浅/深外观实时重解析，不在 `init` 中冻结 `.cgColor`）。
private final class ScrollshotDynamicDividerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance).separator.cgColor
    }
}

/// 预览卡空态提示容器（居中图标 + 两行引导文案）。
private final class ScrollshotDetailEmptyView: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 20, weight: .light)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.tertiaryLabelColor]))
        icon.image = NSImage(systemSymbolName: "arrow.up.and.down.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)

        let label = NSTextField(wrappingLabelWithString: "滚动页面开始拼接\n拖动蓝框查看细节")
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.maximumNumberOfLines = 3

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }
}

/// 长截图 `42pt` 轻量悬浮控制栏 + 独立侧边预览卡。
@MainActor
final class ScrollshotProgressBar {

    // MARK: - 尺寸常量

    /// 主控制栏高度（42pt 紧凑单行药丸，契约 `ux-polish/plan.md` §4.3）。
    static let controlBarHeight: CGFloat = 42
    static let controlBarMinWidth: CGFloat = 620
    /// 独立侧边预览卡尺寸。
    static let previewCardSize = CGSize(width: 300, height: 280)

    /// 导航图的像素尺寸（按 2x 屏生成，1x 屏由 `ScrollshotNavigatorView` 动态 fit）。
    static let navigatorPixelSize = CGSize(width: 144, height: 440)
    /// 放大详情图的像素宽度。
    static let detailPixelWidth = 420

    // 侧边预览卡内部子区坐标（左下原点；顶栏状态按钮与右侧两颗微按钮严格保持 4pt+ 安全间距，杜绝重叠）
    private static let navigatorFrame = CGRect(x: 10, y: 10, width: 72, height: 224)
    private static let detailFrame = CGRect(x: 90, y: 10, width: 200, height: 224)
    private static let statusFrame = CGRect(x: 10, y: 242, width: 178, height: 26)
    private static let clickThroughFrame = CGRect(x: 192, y: 244, width: 46, height: 22)
    private static let collapsePreviewFrame = CGRect(x: 244, y: 244, width: 46, height: 22)

    private static var warningTextColor: NSColor {
        AnShotTheme.dynamic(
            light: NSColor(srgbRed: 0.68, green: 0.34, blue: 0.0, alpha: 1),
            dark: NSColor(srgbRed: 1.0, green: 0.74, blue: 0.30, alpha: 1)
        )
    }

    // MARK: - 窗口与控件

    private let panel: NSPanel
    private let barSurface: AnShotGlassSurfaceView
    private let statusDot = NSView()
    private let dimensionsLabel = NSTextField(labelWithString: "0 × 0")
    private let guideLabel = NSTextField(labelWithString: "")
    private let authorizeButton: ScrollshotBarButton
    private let autoScrollButton: ScrollshotBarButton
    private let speedButton: ScrollshotBarButton
    private let undoButton: ScrollshotBarButton
    private let previewToggleButton: ScrollshotBarButton
    private let ocrButton: ScrollshotBarButton
    private let editButton: ScrollshotBarButton
    private let finishButton: ScrollshotBarButton
    private let cancelButton: ScrollshotBarButton

    // 选区外侧独立可穿透/可折叠预览卡
    private let previewPanel: NSPanel
    private let previewSurface: AnShotGlassSurfaceView
    private let navigatorView: ScrollshotNavigatorView
    private let detailView: ScrollshotHighQualityImageView
    private let detailEmptyView = ScrollshotDetailEmptyView()
    private let statusButton: NSButton
    private let clickThroughButton: ScrollshotBarButton
    private let collapsePreviewButton: ScrollshotBarButton

    // 状态
    private var content: ScrollshotPreviewContent?
    private var focusWorldRow = 0
    private var isPinned = false
    private(set) var isPreviewVisible = true
    private(set) var isPreviewClickThrough = false
    private var lastSelectionScreenRect: CGRect = .zero
    /// 非告警状态下状态圆点应呈现的颜色，确保短暂告警恢复后圆点同步变回蓝/绿而非卡死在橙色。
    private var normalStatusDotColor: NSColor = .systemBlue

    // MARK: - 回调

    var onDetailRequest: (@MainActor (Range<Int>, Int) -> CGImage?)?
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?
    var onOCR: (() -> Void)?
    var onEdit: (() -> Void)?
    var onUndo: (() -> Void)?
    var onToggleAutoScroll: (() -> Void)?
    var onCycleAutoScrollSpeed: (() -> Void)?
    var onRequestAccessibility: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    /// 主控制栏窗口号（诊断/排除用）。
    var windowID: Int? {
        panel.windowNumber > 0 ? panel.windowNumber : nil
    }

    /// 侧边预览卡窗口号（诊断与 ScreenCaptureKit 显式排除用），未上屏时为 nil。
    ///
    /// 与 `windowID` 对称：主控制栏与预览卡是两个独立浮窗，都必须能交给
    /// 抓帧链路排除，否则 `.region` 截图的合成画面里会出现它们自己的身影。
    var previewWindowID: Int? {
        previewPanel.windowNumber > 0 ? previewPanel.windowNumber : nil
    }

    var isVisible: Bool { panel.isVisible }

    /// 主控制栏当前高度与原生真毛玻璃表面状态（供测试校验统一视觉契约）。
    var controlBarHeightForTesting: CGFloat { panel.frame.height }
    var usesUnifiedGlassSurfaceForTesting: Bool {
        guard let bar = panel.contentView as? AnShotGlassSurfaceView,
              let preview = previewPanel.contentView as? AnShotGlassSurfaceView
        else { return false }
        return bar.cornerRadius == AnShotTheme.toolbarRadius
            && preview.cornerRadius == AnShotTheme.toolbarRadius
            && bar.hasRealBackdropBlurForTesting
            && preview.hasRealBackdropBlurForTesting
            && panel.appearance == nil
            && previewPanel.appearance == nil
    }

    /// 独立预览卡当前是否可见（供测试校验折叠/展开）。
    var isPreviewCardWindowVisibleForTesting: Bool { previewPanel.isVisible }

    /// 独立预览卡当前是否处于穿透态（供测试校验）。
    var isPreviewCardClickThroughForTesting: Bool { previewPanel.ignoresMouseEvents }

    /// 预览卡顶栏状态与右侧按钮区域是否严格无碰撞（供单测守护）。
    var isPreviewCardHeaderNonOverlappingForTesting: Bool {
        !Self.statusFrame.intersects(Self.clickThroughFrame)
            && !Self.clickThroughFrame.intersects(Self.collapsePreviewFrame)
            && !Self.statusFrame.intersects(Self.collapsePreviewFrame)
            && CGRect(origin: .zero, size: Self.previewCardSize).contains(Self.collapsePreviewFrame)
    }

    init() {
        // ── 1. 构建 42pt 轻量自适配主控制栏 ────────────────────
        let initialBarSize = CGSize(width: Self.controlBarMinWidth, height: Self.controlBarHeight)
        panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: initialBarSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // ARC 下必须显式关闭「关闭即释放」：否则 `discard()` 里的 `close()`
        // 会让窗口在对象仍被引用时被 AppKit 提前 release，形成野指针。
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.sharingType = .none

        barSurface = AnShotGlassSurfaceView(
            frame: CGRect(origin: .zero, size: initialBarSize),
            cornerRadius: AnShotTheme.toolbarRadius,
            isSecondaryPanel: false,
            showsDragHandle: true
        )

        // ── 2. 构建选区外侧独立可穿透/可折叠预览卡 ─────────────
        previewPanel = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.previewCardSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        previewPanel.isReleasedWhenClosed = false
        previewPanel.isFloatingPanel = true
        previewPanel.hidesOnDeactivate = false
        previewPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        previewPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        previewPanel.becomesKeyOnlyIfNeeded = true
        previewPanel.isMovable = true
        previewPanel.isMovableByWindowBackground = true
        previewPanel.backgroundColor = .clear
        previewPanel.isOpaque = false
        previewPanel.hasShadow = true
        previewPanel.sharingType = .none

        previewSurface = AnShotGlassSurfaceView(
            frame: CGRect(origin: .zero, size: Self.previewCardSize),
            cornerRadius: AnShotTheme.toolbarRadius,
            isSecondaryPanel: true
        )

        navigatorView = ScrollshotNavigatorView(frame: Self.navigatorFrame)
        detailView = ScrollshotHighQualityImageView(frame: Self.detailFrame)
        statusButton = NSButton(title: "", target: nil, action: nil)

        authorizeButton = ScrollshotBarButton(
            title: "授权",
            symbolName: "lock.shield",
            style: .warning,
            height: 24,
            horizontalPadding: 8,
            fontSize: 11,
            cornerRadius: AnShotTheme.controlRadius,
            toolTip: "授予辅助功能权限后自动平滑翻页"
        )
        autoScrollButton = ScrollshotBarButton(
            title: "暂停",
            symbolName: "pause.fill",
            style: .secondary,
            toolTip: "暂停 / 继续自动翻页（Space）"
        )
        speedButton = ScrollshotBarButton(
            title: "标准",
            symbolName: nil,
            style: .secondary,
            horizontalPadding: 8,
            toolTip: "切换自动翻页速度（慢 / 标准 / 快）"
        )
        undoButton = ScrollshotBarButton(
            title: "撤销",
            symbolName: "arrow.uturn.backward",
            style: .ghost,
            toolTip: "撤销上一段拼接（⌘Z）"
        )
        previewToggleButton = ScrollshotBarButton(
            title: "预览",
            symbolName: "sidebar.right",
            style: .ghost,
            toolTip: "展开 / 折叠侧边实时预览卡"
        )
        ocrButton = ScrollshotBarButton(
            title: "OCR",
            symbolName: "text.viewfinder",
            style: .ghost,
            toolTip: "完成并识别长图文字 (OCR)"
        )
        editButton = ScrollshotBarButton(
            title: "标注",
            symbolName: "pencil.tip",
            style: .ghost,
            toolTip: "完成并进入标注编辑"
        )
        finishButton = ScrollshotBarButton(
            title: "完成",
            symbolName: "checkmark",
            style: .primary,
            horizontalPadding: 11,
            toolTip: "完成长截图（Enter）"
        )
        cancelButton = ScrollshotBarButton(
            title: "取消",
            symbolName: "xmark",
            style: .destructiveGhost,
            horizontalPadding: 8,
            toolTip: "取消长截图（Esc）"
        )

        clickThroughButton = ScrollshotBarButton(
            title: "穿透",
            symbolName: nil,
            style: .secondary,
            height: 22,
            horizontalPadding: 6,
            fontSize: 10.5,
            cornerRadius: 6,
            toolTip: "开启鼠标穿透（不遮挡滚轮操作，可在主控制栏点击「预览」恢复）"
        )
        collapsePreviewButton = ScrollshotBarButton(
            title: "收起",
            symbolName: nil,
            style: .ghost,
            height: 22,
            horizontalPadding: 6,
            fontSize: 10.5,
            cornerRadius: 6,
            toolTip: "折叠预览卡"
        )

        configureControlBarUI()
        configurePreviewCardUI()

        barSurface.onHoverChanged = { [weak self] hovered in
            self?.onHoverChanged?(hovered)
        }
        navigatorView.onFocusChange = { [weak self] worldRow in
            self?.handleFocusChange(worldRow)
        }

        updateStatus()
        updateGuide(Self.guideScrolling)
        updateAutoScrollState(.idle, speed: .normal)
        updateUndoAvailability(false)
        previewToggleButton.isActiveHighlight = true
    }

    private func configureControlBarUI() {
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.layer?.backgroundColor = NSColor.systemBlue.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        dimensionsLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        dimensionsLabel.textColor = .labelColor
        dimensionsLabel.setContentHuggingPriority(.required, for: .horizontal)
        dimensionsLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        dimensionsLabel.translatesAutoresizingMaskIntoConstraints = false

        guideLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        guideLabel.textColor = .secondaryLabelColor
        guideLabel.lineBreakMode = .byTruncatingTail
        guideLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // 提高抗压缩优先级，空间充足时完整呈现引导文案而非在 96pt 处被过早截出省略号。
        guideLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        guideLabel.translatesAutoresizingMaskIntoConstraints = false

        authorizeButton.isHidden = true
        authorizeButton.target = self
        authorizeButton.action = #selector(handleAuthorize)

        autoScrollButton.target = self
        autoScrollButton.action = #selector(handleToggleAutoScroll)

        speedButton.target = self
        speedButton.action = #selector(handleCycleSpeed)

        undoButton.target = self
        undoButton.action = #selector(handleUndo)

        previewToggleButton.target = self
        previewToggleButton.action = #selector(handleTogglePreviewCard)

        ocrButton.target = self
        ocrButton.action = #selector(handleOCR)

        editButton.target = self
        editButton.action = #selector(handleEdit)

        finishButton.target = self
        finishButton.action = #selector(handleFinish)
        finishButton.keyEquivalent = "\r"

        cancelButton.target = self
        cancelButton.action = #selector(handleCancel)

        let leftDivider = makeDivider()
        let rightDivider = makeDivider()

        let row = NSStackView(views: [
            statusDot,
            dimensionsLabel,
            guideLabel,
            authorizeButton,
            leftDivider,
            autoScrollButton,
            speedButton,
            undoButton,
            previewToggleButton,
            ocrButton,
            editButton,
            rightDivider,
            finishButton,
            cancelButton,
        ])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        row.setCustomSpacing(8, after: dimensionsLabel)
        row.setCustomSpacing(8, after: leftDivider)
        row.setCustomSpacing(8, after: rightDivider)
        row.translatesAutoresizingMaskIntoConstraints = false

        barSurface.addSubview(row)
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),
            guideLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),
            guideLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 230),

            row.leadingAnchor.constraint(equalTo: barSurface.leadingAnchor, constant: 20),
            row.trailingAnchor.constraint(equalTo: barSurface.trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: barSurface.centerYAnchor),
        ])

        panel.contentView = barSurface
        resizeBarToFit()
    }

    private func makeDivider() -> NSView {
        let view = ScrollshotDynamicDividerView()
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 1),
            view.heightAnchor.constraint(equalToConstant: 16),
        ])
        return view
    }

    private func configurePreviewCardUI() {
        previewSurface.addSubview(navigatorView)

        detailView.wantsLayer = true
        detailView.layer?.cornerRadius = AnShotTheme.controlRadius
        detailView.layer?.cornerCurve = .continuous
        detailView.layer?.masksToBounds = true
        detailView.drawsBorder = true
        previewSurface.addSubview(detailView)

        detailView.addSubview(detailEmptyView)
        NSLayoutConstraint.activate([
            detailEmptyView.centerXAnchor.constraint(equalTo: detailView.centerXAnchor),
            detailEmptyView.centerYAnchor.constraint(equalTo: detailView.centerYAnchor),
            detailEmptyView.leadingAnchor.constraint(greaterThanOrEqualTo: detailView.leadingAnchor, constant: 10),
            detailEmptyView.trailingAnchor.constraint(lessThanOrEqualTo: detailView.trailingAnchor, constant: -10),
        ])

        statusButton.isBordered = false
        statusButton.font = .systemFont(ofSize: 11, weight: .medium)
        statusButton.alignment = .left
        statusButton.lineBreakMode = .byTruncatingTail
        statusButton.frame = Self.statusFrame
        statusButton.target = self
        statusButton.action = #selector(handleFollowCurrent)
        previewSurface.addSubview(statusButton)

        clickThroughButton.frame = Self.clickThroughFrame
        clickThroughButton.target = self
        clickThroughButton.action = #selector(handleTogglePreviewClickThrough)
        previewSurface.addSubview(clickThroughButton)

        collapsePreviewButton.frame = Self.collapsePreviewFrame
        collapsePreviewButton.target = self
        collapsePreviewButton.action = #selector(handleTogglePreviewCard)
        previewSurface.addSubview(collapsePreviewButton)

        previewPanel.contentView = previewSurface
    }

    private func resizeBarToFit() {
        barSurface.layoutSubtreeIfNeeded()
        let fittingWidth = max(Self.controlBarMinWidth, ceil(barSurface.fittingSize.width))
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let finalWidth = min(fittingWidth, max(480, visible.width - 24))
        var frame = panel.frame
        let centerX = frame.midX
        frame.size = CGSize(width: finalWidth, height: Self.controlBarHeight)
        if frame.origin != .zero {
            let minX = visible.minX + 12
            let maxX = max(minX, visible.maxX - finalWidth - 12)
            frame.origin.x = min(max(minX, (centerX - finalWidth / 2).rounded()), maxX)
        }
        panel.setFrame(frame, display: true)
    }

    // MARK: - 定位计算（纯函数，避让 Dock 与选区）

    /// 计算 42pt 主控制栏的最佳落点：优先选区下方居中，不够翻上方，均不够则贴屏幕可见区底部（避让 Dock）。
    static func preferredControlBarFrame(
        near selectionScreenRect: CGRect,
        barSize: CGSize,
        visibleFrame: CGRect,
        gap: CGFloat = 12
    ) -> CGRect {
        let clampedX = min(
            max(visibleFrame.minX + gap, selectionScreenRect.midX - barSize.width / 2),
            max(visibleFrame.minX + gap, visibleFrame.maxX - barSize.width - gap)
        )
        let belowY = selectionScreenRect.minY - barSize.height - gap
        let aboveY = selectionScreenRect.maxY + gap
        let y: CGFloat
        if belowY >= visibleFrame.minY + gap {
            y = belowY
        } else if aboveY + barSize.height <= visibleFrame.maxY - gap {
            y = aboveY
        } else {
            y = visibleFrame.minY + gap
        }
        return CGRect(origin: CGPoint(x: clampedX, y: y), size: barSize)
    }

    /// 计算侧边独立预览卡的最佳落点：优先选区右侧，放不下翻左侧，均放不下靠可见区右缘。
    static func preferredPreviewCardFrame(
        near selectionScreenRect: CGRect,
        cardSize: CGSize,
        visibleFrame: CGRect,
        gap: CGFloat = 12
    ) -> CGRect {
        let minY = visibleFrame.minY + gap
        let maxY = max(minY, visibleFrame.maxY - cardSize.height - gap)
        let y = min(max(selectionScreenRect.maxY - cardSize.height, minY), maxY)

        let rightX = selectionScreenRect.maxX + gap
        if rightX + cardSize.width <= visibleFrame.maxX - gap {
            return CGRect(origin: CGPoint(x: rightX, y: y), size: cardSize)
        }
        let leftX = selectionScreenRect.minX - cardSize.width - gap
        if leftX >= visibleFrame.minX + gap {
            return CGRect(origin: CGPoint(x: leftX, y: y), size: cardSize)
        }
        let fallbackX = max(visibleFrame.minX + gap, visibleFrame.maxX - cardSize.width - gap)
        return CGRect(origin: CGPoint(x: fallbackX, y: y), size: cardSize)
    }

    /// 预览卡是否与选区**显著重叠**（交集宽高都大于 8pt）。
    ///
    /// 大选区（接近整屏宽）时，侧边卡无论翻左还是翻右都只能压在选区上：
    /// 它即使半透明，也会吞掉落点处的滚轮事件，让页面「滚不动」。
    /// 8pt 的容差用于放过只是边缘贴住的正常摆法，避免轻微擦碰就误开穿透。
    static func shouldAutoClickThroughPreview(
        cardFrame: CGRect,
        selectionScreenRect: CGRect
    ) -> Bool {
        let overlap = cardFrame.intersection(selectionScreenRect)
        guard !overlap.isNull, !overlap.isEmpty else { return false }
        return overlap.width > 8 && overlap.height > 8
    }

    // MARK: - 展示与状态更新

    func show(near selectionScreenRect: CGRect) {
        lastSelectionScreenRect = selectionScreenRect
        isPreviewVisible = true
        previewToggleButton.isActiveHighlight = true

        let screen = NSScreen.screens.first { $0.frame.intersects(selectionScreenRect) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        resizeBarToFit()
        let barFrame = Self.preferredControlBarFrame(
            near: selectionScreenRect,
            barSize: panel.frame.size,
            visibleFrame: visible
        )
        panel.setFrame(barFrame, display: true)
        panel.orderFrontRegardless()

        let cardFrame = Self.preferredPreviewCardFrame(
            near: selectionScreenRect,
            cardSize: Self.previewCardSize,
            visibleFrame: visible
        )
        previewPanel.setFrame(cardFrame, display: true)
        previewPanel.orderFrontRegardless()

        // 大选区时侧边卡被迫压进选区：自动开启半透明鼠标穿透，
        // 绝不挡住选区内容、也不吞掉页面滚轮；用户仍可在主控制栏点「预览」恢复交互。
        setPreviewClickThrough(
            Self.shouldAutoClickThroughPreview(
                cardFrame: cardFrame,
                selectionScreenRect: selectionScreenRect
            )
        )

        updateGuide(Self.guidePreparing)
    }

    /// 引导文案常量（保持语义稳定，兼容既有诊断校验）。
    static let guidePreparing = "准备首帧…"
    static let guideScrolling = "滚动页面，自动捕获更多内容"
    static let guideAutoScrolling = "自动翻页中 · 空格暂停"
    static let guidePaused = "已暂停 · 可继续滚动或空格恢复"
    static let guideReachedBottom = "已自动触底 · 可按回车完成"
    static let guideNeedsAccessibility = "手动滚动（授权可自动翻页）"
    static let guideStalled = "暂未对齐，回滚重叠区可继续滚动"
    static let guideHeightLimit = "已达长度上限，可按回车保存"
    static let guideFrameLimit = "已达抓帧上限，正在生成长图"

    /// 更新实时像素尺寸显示（如 `1280 × 3420`）。
    func updateDimensions(width: Int, height: Int) {
        dimensionsLabel.stringValue = "\(width) × \(height)"
    }

    /// 更新分段撤销按钮可用性。
    func updateUndoAvailability(_ canUndo: Bool) {
        undoButton.isEnabled = canUndo
    }

    /// 更新自动翻页状态与速度按钮视觉。
    func updateAutoScrollState(_ state: AutoScrollState, speed: AutoScrollSpeed) {
        speedButton.title = speed.displayName
        switch state {
        case .running:
            normalStatusDotColor = .systemGreen
            statusDot.layer?.backgroundColor = normalStatusDotColor.cgColor
            autoScrollButton.title = "暂停"
            autoScrollButton.symbolName = "pause.fill"
            autoScrollButton.isActiveHighlight = true
            authorizeButton.isHidden = true
            updateGuide(Self.guideAutoScrolling)
        case .pausedForHover:
            normalStatusDotColor = .systemYellow
            statusDot.layer?.backgroundColor = normalStatusDotColor.cgColor
            autoScrollButton.title = "悬停"
            autoScrollButton.symbolName = "pause.fill"
            autoScrollButton.isActiveHighlight = false
            authorizeButton.isHidden = true
        case .pausedByUser:
            normalStatusDotColor = .systemOrange
            statusDot.layer?.backgroundColor = normalStatusDotColor.cgColor
            autoScrollButton.title = "自动"
            autoScrollButton.symbolName = "play.fill"
            autoScrollButton.isActiveHighlight = false
            authorizeButton.isHidden = true
            updateGuide(Self.guidePaused)
        case .reachedBottom:
            normalStatusDotColor = .systemGreen
            statusDot.layer?.backgroundColor = normalStatusDotColor.cgColor
            autoScrollButton.title = "继续"
            autoScrollButton.symbolName = "play.fill"
            autoScrollButton.isActiveHighlight = false
            authorizeButton.isHidden = true
            updateGuide(Self.guideReachedBottom)
        case .needsAccessibilityPermission:
            normalStatusDotColor = .systemOrange
            statusDot.layer?.backgroundColor = normalStatusDotColor.cgColor
            autoScrollButton.title = "手动"
            autoScrollButton.symbolName = "hand.draw"
            autoScrollButton.isActiveHighlight = false
            authorizeButton.isHidden = false
            updateGuide(Self.guideNeedsAccessibility, isWarning: true)
        case .idle:
            normalStatusDotColor = .systemBlue
            statusDot.layer?.backgroundColor = normalStatusDotColor.cgColor
            autoScrollButton.title = "自动"
            autoScrollButton.symbolName = "play.fill"
            autoScrollButton.isActiveHighlight = false
            authorizeButton.isHidden = true
        }
        resizeBarToFit()
    }

    /// 更新引导文案；非告警态恢复正常圆点颜色并自适应宽度避免长提示被截断。
    func updateGuide(_ text: String, isWarning: Bool = false) {
        guideLabel.stringValue = text
        guideLabel.font = .systemFont(ofSize: 11.5, weight: isWarning ? .medium : .regular)
        guideLabel.textColor = isWarning ? Self.warningTextColor : .secondaryLabelColor
        statusDot.layer?.backgroundColor = (isWarning ? NSColor.systemOrange : normalStatusDotColor).cgColor
        resizeBarToFit()
    }

    /// 切换侧边预览卡的展开 / 折叠。
    func setPreviewVisible(_ visible: Bool) {
        isPreviewVisible = visible
        previewToggleButton.isActiveHighlight = visible
        if visible {
            if isPreviewClickThrough {
                setPreviewClickThrough(false)
            }
            if panel.isVisible {
                previewPanel.orderFrontRegardless()
            }
            previewToggleButton.title = "预览"
        } else {
            previewPanel.orderOut(nil)
            previewToggleButton.title = "显图"
        }
    }

    /// 切换侧边预览卡鼠标穿透（避免在窄屏上遮挡底部应用滚轮交互）。
    func setPreviewClickThrough(_ clickThrough: Bool) {
        isPreviewClickThrough = clickThrough
        previewPanel.ignoresMouseEvents = clickThrough
        previewPanel.alphaValue = clickThrough ? 0.65 : 1.0
        clickThroughButton.title = clickThrough ? "锁定" : "穿透"
        clickThroughButton.isActiveHighlight = clickThrough
    }

    /// 更新预览：整幅导航图 + 定位框 + 放大详情 + 实时像素宽高。
    func updatePreview(_ content: ScrollshotPreviewContent?) {
        self.content = content
        guard let content else {
            focusWorldRow = 0
            isPinned = false
            navigatorView.update(content: nil, focusWorldRow: 0, windowRows: 1)
            detailView.cgImage = nil
            detailEmptyView.isHidden = false
            updateStatus()
            return
        }
        if content.axis == .horizontal {
            updateDimensions(width: content.worldHeight, height: content.worldWidth)
        } else {
            updateDimensions(width: content.worldWidth, height: content.worldHeight)
        }
        if !isPinned, let viewport = content.viewportWorldRows {
            focusWorldRow = viewport.lowerBound + viewport.count / 2
        }
        refreshFocus()
    }

    private var detailWindowRows: Int {
        guard let content else { return 1 }
        let rows = Double(Self.detailFrame.height) * Double(content.worldWidth)
            / Double(Self.detailFrame.width)
        return max(1, Int(rows.rounded()))
    }

    private func focusWindow() -> Range<Int>? {
        guard let content, content.worldHeight > 0 else { return nil }
        let rows = min(detailWindowRows, content.worldHeight)
        let start = min(
            max(content.worldStart, focusWorldRow - rows / 2),
            content.worldStart + content.worldHeight - rows
        )
        return start..<(start + rows)
    }

    private func refreshFocus() {
        guard let content, let window = focusWindow() else { return }
        focusWorldRow = window.lowerBound + window.count / 2
        navigatorView.update(
            content: content,
            focusWorldRow: focusWorldRow,
            windowRows: window.count
        )
        refreshDetail(window: window)
        updateStatus()
    }

    private func refreshDetail(window: Range<Int>) {
        guard let image = onDetailRequest?(window, Self.detailPixelWidth) else {
            detailView.cgImage = nil
            detailEmptyView.isHidden = false
            return
        }
        detailView.cgImage = image
        detailEmptyView.isHidden = true
    }

    private func handleFocusChange(_ worldRow: Int) {
        guard content != nil else { return }
        isPinned = true
        focusWorldRow = worldRow
        refreshFocus()
    }

    @objc private func handleFollowCurrent() {
        guard let content else { return }
        isPinned = false
        if let viewport = content.viewportWorldRows {
            focusWorldRow = viewport.lowerBound + viewport.count / 2
        }
        refreshFocus()
    }

    private func updateStatus() {
        guard content != nil else {
            statusButton.title = "等待首帧…"
            statusButton.isEnabled = false
            statusButton.contentTintColor = .tertiaryLabelColor
            return
        }
        if isPinned {
            statusButton.title = "已锁定 · 点此跟随"
            statusButton.isEnabled = true
            statusButton.contentTintColor = .controlAccentColor
        } else {
            statusButton.title = "实时跟随中"
            statusButton.isEnabled = false
            statusButton.contentTintColor = .secondaryLabelColor
        }
    }

    func hide() {
        isPinned = false
        content = nil
        panel.orderOut(nil)
        previewPanel.orderOut(nil)
    }

    /// 解除全部交互回调。
    ///
    /// 浮层被丢弃前必须调用：按钮的 target-action 仍可能在 AppKit 的追踪
    /// 循环里，残留闭包会在会话结束后继续尝试驱动已经不存在的滚动截图。
    func clearCallbacksForTeardown() {
        onDetailRequest = nil
        onFinish = nil
        onCancel = nil
        onOCR = nil
        onEdit = nil
        onUndo = nil
        onToggleAutoScroll = nil
        onCycleAutoScrollSpeed = nil
        onRequestAccessibility = nil
        onHoverChanged = nil
    }

    /// 彻底销毁主控制栏与预览卡两个窗口。
    ///
    /// 调用方应先把本实例从自己的存储里移除，再（延迟一拍）调用本方法，
    /// 避免在按钮自身的 action 调用栈里把宿主对象释放掉。
    func discard() {
        clearCallbacksForTeardown()
        isPinned = false
        content = nil
        panel.orderOut(nil)
        previewPanel.orderOut(nil)
        panel.close()
        previewPanel.close()
    }

    // MARK: - 诊断支持

    #if DEBUG
    var guideTextForDiagnostics: String { guideLabel.stringValue }

    func placeForDiagnostics(at frame: CGRect) {
        panel.setFrame(CGRect(origin: frame.origin, size: CGSize(width: max(Self.controlBarMinWidth, frame.width), height: Self.controlBarHeight)), display: true)
        panel.orderFrontRegardless()
        previewPanel.setFrame(
            CGRect(origin: CGPoint(x: frame.minX, y: frame.minY + Self.controlBarHeight + 12), size: Self.previewCardSize),
            display: true
        )
        previewPanel.orderFrontRegardless()
    }

    var frameForDiagnostics: CGRect { panel.frame }

    func focusForDiagnostics(worldRow: Int) {
        handleFocusChange(worldRow)
    }

    var focusWindowForDiagnostics: Range<Int>? { focusWindow() }
    var isPinnedForDiagnostics: Bool { isPinned }

    var layoutFramesForDiagnostics: (
        navigator: CGRect, detail: CGRect, status: CGRect, guide: CGRect, cancel: CGRect, finish: CGRect
    ) {
        (
            Self.navigatorFrame,
            Self.detailFrame,
            Self.statusFrame,
            guideLabel.frame,
            cancelButton.frame,
            finishButton.frame
        )
    }

    var navigatorFramesForDiagnostics: (thumbnail: CGRect, focus: CGRect?) {
        let container = navigatorView.superview
        let thumbnail = navigatorView.convert(navigatorView.thumbnailFrameForDiagnostics, to: container)
        let focus = navigatorView.focusFrameForDiagnostics.map {
            navigatorView.convert($0, to: container)
        }
        return (thumbnail, focus)
    }

    func followCurrentForDiagnostics() { handleFollowCurrent() }
    var contentViewForDiagnostics: NSView? { panel.contentView }
    var previewContentViewForDiagnostics: NSView? { previewPanel.contentView }
    #endif

    // MARK: - 按钮动作

    @objc private func handleFinish() { onFinish?() }
    @objc private func handleCancel() { onCancel?() }
    @objc private func handleOCR() { onOCR?() }
    @objc private func handleEdit() { onEdit?() }
    @objc private func handleUndo() { onUndo?() }
    @objc private func handleToggleAutoScroll() { onToggleAutoScroll?() }
    @objc private func handleCycleSpeed() { onCycleAutoScrollSpeed?() }
    @objc private func handleAuthorize() { onRequestAccessibility?() }
    @objc private func handleTogglePreviewCard() { setPreviewVisible(!isPreviewVisible) }
    @objc private func handleTogglePreviewClickThrough() { setPreviewClickThrough(!isPreviewClickThrough) }
}
