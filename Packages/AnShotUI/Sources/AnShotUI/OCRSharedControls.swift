//
//  OCRSharedControls.swift
//  AnShotUI
//
//  OCR 与翻译浮窗（`OCRResultPanel` / `InPlaceOCROverlayWindow`）共享的现代 macOS 控件库。
//
//  ── 设计原则 ─────────────────────────────────────────────────
//  1. 视觉同源：严格复用 `AnShotTheme` 语义令牌、`AnShotMotion` 动效原语与
//     `AnShotHoverFade` 120ms 平滑悬停插值，两个 OCR 浮窗保持同一工艺水准；
//  2. 动态外观：全部 CALayer 与自绘色在 `updateLayer()` / `draw(_:)` 中实时解析，
//     浅色 / 深色模式切换零残影、零冻结；
//  3. 状态完整：所有交互控件均具备默认、悬停、按压、激活、禁用与瞬态成功反馈态。
//

import AppKit

// MARK: - 顶栏语义徽章

/// 顶栏 22×22 精致语义柔底符号徽章（与设置页线性圆角符号语言同源，克制无塑料渐变）。
final class OCRHeaderBadgeView: NSView {

    var symbolName: String {
        didSet { if oldValue != symbolName { needsDisplay = true } }
    }

    var badgeColor: NSColor {
        didSet { needsDisplay = true }
    }

    init(symbolName: String, badgeColor: NSColor) {
        self.symbolName = symbolName
        self.badgeColor = badgeColor
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let fill = badgeColor.withAlphaComponent(isDark ? 0.22 : 0.13)
        let border = badgeColor.withAlphaComponent(isDark ? 0.34 : 0.22)
        AnShotTheme.drawNeutralGlyphTile(
            in: bounds,
            radius: 6.5,
            fillColor: fill,
            borderColor: border,
            symbolName: symbolName,
            symbolPointSize: 11,
            symbolWeight: .semibold,
            symbolTint: badgeColor,
            in: ctx
        )
    }
}

// MARK: - 统一胶囊按钮

/// OCR 浮窗通用现代胶囊按钮：
/// - 四档视觉层级（`ghost` / `subtle` / `accent` / `primary`）；
/// - 三档规范高度（`compact` 24pt / `toolbar` 26pt / `footer` 30pt）；
/// - 内置 `AnShotHoverFade` 平滑悬停、`AnShotMotion.animateMicroPress` 微按压与原地「✓ 已复制」动画。
final class OCRPillButton: NSButton {

    enum Style {
        /// 无底微动作按钮（悬停显轻柔底面，适用于卡片头部微动作、顶栏图标按钮）。
        case ghost
        /// 次要实心面按钮（柔和底色 + 1px 细描边，适用于次要交付与恢复操作）。
        case subtle
        /// 强调柔底按钮（强调色微底 + 强调色文字，适用于引导切换或打开链接）。
        case accent
        /// 核心主操作按钮（实心强调色 + 高对比白字，适用于复制等主交付）。
        case primary
    }

    enum Size {
        /// 24pt 高：卡内微操作、二维码行动作、加载取消。
        case compact
        /// 26pt 高：顶栏 / 工具条动作与图标按钮。
        case toolbar
        /// 30pt 高：底栏主次操作与失败恢复操作（与 `ScrollshotResultController` 严格同高）。
        case footer

        var height: CGFloat {
            switch self {
            case .compact: return 24
            case .toolbar: return 26
            case .footer: return 30
            }
        }

        var cornerRadius: CGFloat {
            switch self {
            case .compact: return 6.5
            case .toolbar: return 7
            case .footer: return 8
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .compact: return 11.5
            case .toolbar: return 11.5
            case .footer: return 12.5
            }
        }

        var symbolPointSize: CGFloat {
            switch self {
            case .compact: return 10.5
            case .toolbar: return 11
            case .footer: return 11.5
            }
        }

        var horizontalPadding: CGFloat {
            switch self {
            case .compact: return 8
            case .toolbar: return 9
            case .footer: return 13
            }
        }

        var minimumWidth: CGFloat {
            switch self {
            case .compact: return 24
            case .toolbar: return 26
            case .footer: return 72
            }
        }
    }

    var buttonStyle: Style {
        didSet {
            if oldValue != buttonStyle {
                needsDisplay = true
            }
        }
    }

    let buttonSize: Size

    /// 激活态（如「合并换行」已开启、「置顶」已激活）。
    var isActiveState: Bool = false {
        didSet {
            if oldValue != isActiveState {
                needsDisplay = true
            }
        }
    }

    /// 供测试断言当前是否处于「✓ 已复制」瞬态反馈窗口期。
    var isShowingSuccessForTesting: Bool { isShowingSuccess }

    /// 瞬态成功反馈的动画插值进度（0 = 常态，1 = 绿底成功态）。
    @objc dynamic var feedbackFraction: CGFloat = 0 {
        didSet { if abs(oldValue - feedbackFraction) > 0.0005 { needsDisplay = true } }
    }

    private var symbolName: String?
    private var isShowingSuccess = false
    private var successTitle = "已复制"
    private var resetTask: Task<Void, Never>?
    private lazy var hoverFade = AnShotHoverFade(host: self)

    init(
        title: String,
        symbolName: String? = nil,
        style: Style = .ghost,
        size: Size = .toolbar,
        target: AnyObject?,
        action: Selector?
    ) {
        self.buttonStyle = style
        self.buttonSize = size
        self.symbolName = symbolName
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        wantsLayer = true
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: size.height).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    override var title: String {
        didSet {
            if oldValue != title {
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
        }
    }

    override var isEnabled: Bool {
        didSet {
            if oldValue != isEnabled {
                if !isEnabled {
                    hoverFade.reset(to: 0)
                }
                needsDisplay = true
            }
        }
    }

    override var isHighlighted: Bool {
        didSet {
            if oldValue != isHighlighted {
                if isEnabled {
                    AnShotMotion.animateMicroPress(layer, pressed: isHighlighted)
                }
                needsDisplay = true
            }
        }
    }

    func setSymbolName(_ symbol: String?) {
        guard symbolName != symbol else { return }
        symbolName = symbol
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        if key == "feedbackFraction" {
            let animation = CABasicAnimation()
            animation.timingFunction = AnShotMotion.snappyEaseOut
            return animation
        }
        return super.defaultAnimation(forKey: key)
    }

    /// 触发原地「✓ 已复制」反馈，1.2 秒后自动回落。
    func flashCopiedFeedback(message: String = "已复制") {
        successTitle = message
        resetTask?.cancel()
        if isShowingSuccess {
            scheduleFeedbackReset()
            return
        }
        isShowingSuccess = true
        invalidateIntrinsicContentSize()
        animateFeedback(to: 1, duration: 0.14)
        scheduleFeedbackReset()
    }

    func resetFeedback() {
        resetTask?.cancel()
        resetTask = nil
        if feedbackFraction != 0 || isShowingSuccess {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                animator().feedbackFraction = 0
            }
            feedbackFraction = 0
        }
        if isShowingSuccess {
            isShowingSuccess = false
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }

    private func scheduleFeedbackReset() {
        resetTask?.cancel()
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            self.isShowingSuccess = false
            self.invalidateIntrinsicContentSize()
            self.animateFeedback(to: 0, duration: 0.18)
        }
    }

    private func animateFeedback(to value: CGFloat, duration: TimeInterval) {
        guard window != nil, !AnShotMotion.prefersReducedMotion else {
            feedbackFraction = value
            needsDisplay = true
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = AnShotMotion.snappyEaseOut
            animator().feedbackFraction = value
        }
    }

    private var activeTitle: String {
        isShowingSuccess ? successTitle : title
    }

    private var activeSymbol: String? {
        isShowingSuccess ? "checkmark" : symbolName
    }

    private var labelWeight: NSFont.Weight {
        if isShowingSuccess || buttonStyle == .primary || buttonStyle == .accent || isActiveState {
            return .semibold
        }
        return .medium
    }

    override var intrinsicContentSize: NSSize {
        let shownTitle = activeTitle
        let font = NSFont.systemFont(ofSize: buttonSize.fontSize, weight: labelWeight)
        let textWidth = shownTitle.isEmpty
            ? 0
            : ceil((shownTitle as NSString).size(withAttributes: [.font: font]).width)
        let hasIcon = activeSymbol != nil
        let iconWidth: CGFloat = hasIcon ? (buttonSize == .footer ? 14 : 13) : 0
        let gap: CGFloat = (textWidth > 0 && hasIcon) ? (buttonSize == .footer ? 5 : 4) : 0
        if textWidth == 0 {
            return NSSize(width: max(buttonSize.height, buttonSize.minimumWidth), height: buttonSize.height)
        }
        let width = textWidth + iconWidth + gap + buttonSize.horizontalPadding * 2
        return NSSize(width: max(buttonSize.minimumWidth, ceil(width)), height: buttonSize.height)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(
            roundedRect: bounds,
            xRadius: buttonSize.cornerRadius,
            yRadius: buttonSize.cornerRadius
        ).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        hoverFade.setTarget(1)
    }

    override func mouseExited(with event: NSEvent) {
        hoverFade.setTarget(0)
    }

    override func resetCursorRects() {
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let enabled = isEnabled
        let hover = enabled ? hoverFade.value : 0
        let successMix = min(max(feedbackFraction, 0), 1)
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let pressDim: CGFloat = (enabled && isHighlighted) ? 0.84 : 1.0

        // 1. 解析常态背景、描边与前景
        let baseBg: NSColor
        let baseBorder: NSColor?
        let baseFg: NSColor
        // 深色模式下柔和强调蓝前景适当提亮，保证在半透明暗蓝底上清澈高对比。
        let readableAccentInk: NSColor = isDark
            ? (AnShotTheme.accent.blended(withFraction: 0.30, of: .white) ?? AnShotTheme.accent)
            : AnShotTheme.accent

        if isActiveState {
            baseBg = AnShotMotion.blend(
                AnShotTheme.accentSoft,
                AnShotTheme.accent.withAlphaComponent(isDark ? 0.30 : 0.18),
                progress: hover,
                appearance: effectiveAppearance
            )
            baseBorder = AnShotTheme.accent.withAlphaComponent(isDark ? 0.42 : 0.28)
            baseFg = readableAccentInk
        } else {
            switch buttonStyle {
            case .ghost:
                baseBg = AnShotMotion.blend(
                    .clear,
                    AnShotTheme.hoverSurface,
                    progress: hover,
                    appearance: effectiveAppearance
                )
                baseBorder = nil
                let idleInk = isDark ? NSColor(white: 0.82, alpha: 1) : NSColor(white: 0.28, alpha: 1)
                baseFg = AnShotMotion.blend(idleInk, .labelColor, progress: hover, appearance: effectiveAppearance)

            case .subtle:
                // 浅色模式下用清透柔白抬升底面，避免与毛玻璃外壳灰灰融混。
                let subtleIdle = isDark
                    ? AnShotTheme.insetBackground.withAlphaComponent(0.84)
                    : NSColor(white: 1.0, alpha: 0.82)
                let subtleHover = isDark
                    ? AnShotTheme.insetHoverBackground
                    : NSColor(white: 1.0, alpha: 0.96)
                baseBg = AnShotMotion.blend(
                    subtleIdle,
                    subtleHover,
                    progress: hover,
                    appearance: effectiveAppearance
                )
                baseBorder = isDark
                    ? NSColor.white.withAlphaComponent(0.11)
                    : NSColor.black.withAlphaComponent(0.10)
                baseFg = .labelColor

            case .accent:
                baseBg = AnShotMotion.blend(
                    AnShotTheme.accentSoft,
                    AnShotTheme.accent.withAlphaComponent(isDark ? 0.30 : 0.19),
                    progress: hover,
                    appearance: effectiveAppearance
                )
                baseBorder = AnShotTheme.accent.withAlphaComponent(isDark ? 0.38 : 0.22)
                baseFg = readableAccentInk

            case .primary:
                if !enabled {
                    // 禁用态主按钮大幅去饱和降级为中性灰面，绝不在失败页等场景里强蓝抢戏。
                    baseBg = isDark
                        ? NSColor.white.withAlphaComponent(0.09)
                        : NSColor.black.withAlphaComponent(0.07)
                    baseBorder = isDark
                        ? NSColor.white.withAlphaComponent(0.08)
                        : NSColor.black.withAlphaComponent(0.07)
                    baseFg = .secondaryLabelColor
                } else {
                    let hoverAccent = isDark
                        ? (AnShotTheme.accent.blended(withFraction: 0.12, of: .white) ?? AnShotTheme.accent)
                        : (AnShotTheme.accent.blended(withFraction: 0.10, of: .black) ?? AnShotTheme.accent)
                    baseBg = AnShotMotion.blend(
                        AnShotTheme.accent,
                        hoverAccent,
                        progress: hover,
                        appearance: effectiveAppearance
                    )
                    baseBorder = nil
                    baseFg = AnShotTheme.onAccent
                }
            }
        }

        // 2. 叠加成功反馈态（主按钮翻转为实心成功绿，轻量按钮翻转为柔和成功绿胶囊）
        let successBg: NSColor = (buttonStyle == .primary)
            ? AnShotTheme.success
            : AnShotTheme.success.withAlphaComponent(isDark ? 0.22 : 0.15)
        let successFg: NSColor = (buttonStyle == .primary)
            ? .white
            : AnShotTheme.dynamic(
                light: NSColor(srgbRed: 0.06, green: 0.48, blue: 0.26, alpha: 1),
                dark: NSColor(srgbRed: 0.38, green: 0.90, blue: 0.58, alpha: 1)
            )

        let resolvedBg = AnShotMotion.blend(baseBg, successBg, progress: successMix, appearance: effectiveAppearance)
        let resolvedFg = AnShotMotion.blend(baseFg, successFg, progress: successMix, appearance: effectiveAppearance)
        let bgAlphaScale: CGFloat = (enabled ? 1.0 : (buttonStyle == .primary ? 1.0 : 0.60)) * pressDim

        if resolvedBg.alphaComponent > 0.002 {
            AnShotTheme.fillRoundedRect(
                bounds,
                radius: buttonSize.cornerRadius,
                color: resolvedBg.withAlphaComponent(resolvedBg.alphaComponent * bgAlphaScale),
                in: ctx
            )
        }
        if let baseBorder, successMix < 0.98 {
            AnShotTheme.strokeRoundedRect(
                bounds,
                radius: buttonSize.cornerRadius,
                color: baseBorder.withAlphaComponent(baseBorder.alphaComponent * (1 - successMix) * (enabled ? 1 : 0.65)),
                lineWidth: 1,
                in: ctx
            )
        }
        if successMix > 0.02, buttonStyle != .primary {
            AnShotTheme.strokeRoundedRect(
                bounds,
                radius: buttonSize.cornerRadius,
                color: AnShotTheme.success.withAlphaComponent(0.28 * successMix),
                lineWidth: 1,
                in: ctx
            )
        }

        // 3. 绘制居中图标与文字（禁用态保留至少 0.52 不透明度，避免浅/深色下隐身消失）
        let finalInk = resolvedFg.withAlphaComponent(resolvedFg.alphaComponent * (enabled ? 1.0 : 0.52))
        let font = NSFont.systemFont(ofSize: buttonSize.fontSize, weight: labelWeight)
        let titleText = activeTitle
        let attr = NSAttributedString(string: titleText, attributes: [
            .font: font,
            .foregroundColor: finalInk,
        ])
        let textSize = titleText.isEmpty ? .zero : attr.size()

        var icon: NSImage?
        if let sym = activeSymbol {
            let cfg = NSImage.SymbolConfiguration(pointSize: buttonSize.symbolPointSize, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [finalInk]))
            icon = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg)
        }

        let iconW = icon?.size.width ?? 0
        let gap: CGFloat = (!titleText.isEmpty && icon != nil) ? (buttonSize == .footer ? 5 : 4) : 0
        let totalW = iconW + gap + textSize.width
        var x = bounds.midX - totalW / 2

        if let icon {
            let s = icon.size
            icon.draw(in: CGRect(
                x: x,
                y: bounds.midY - s.height / 2,
                width: s.width,
                height: s.height
            ))
            x += s.width + gap
        }
        if !titleText.isEmpty {
            attr.draw(at: CGPoint(x: x, y: bounds.midY - textSize.height / 2))
        }
    }
}

// MARK: - 「对比原图」按住透视 / 单击保持按钮

/// 「对比原图」按钮：按住即透视，短按则切换保持态，长按松手不改保持态。
///
/// 相比旧版修复了外部直接改 `isLatched` 后 `isComparing` 仍卡死在 `true` 的同步 Bug。
final class OCRCompareHoldButton: NSButton {

    private lazy var hoverFade = AnShotHoverFade(host: self)
    private var isHolding = false
    private var pressStartedAt: Date?

    var isLatched = false {
        didSet {
            refreshComparingState(notify: false)
        }
    }

    /// 实际是否正在对比原图（按住或保持）。
    private(set) var isComparing = false

    /// 对比态变化回调。
    var onComparingChanged: ((Bool) -> Void)?

    static let height: CGFloat = 26

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        toolTip = "按住透视原图，点击保持对比（或按住空格键）"
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    override var isEnabled: Bool {
        didSet {
            if oldValue != isEnabled {
                if !isEnabled {
                    hoverFade.reset(to: 0)
                    resetComparingState(notify: false)
                }
                needsDisplay = true
            }
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 28, height: Self.height)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
    }

    /// 彻底复位按住、保持与对比状态（供切回原文模式 / 重加载 / 销毁时调用）。
    func resetComparingState(notify: Bool = false) {
        isHolding = false
        pressStartedAt = nil
        isLatched = false
        refreshComparingState(notify: notify)
    }

    /// 测试辅助：同步设置保持态与显示态。
    func setLatchedForTesting(_ latched: Bool) {
        isHolding = false
        pressStartedAt = nil
        isLatched = latched
        refreshComparingState(notify: false)
    }

    /// 销毁前静默解绑并归零。
    func resetFeedbackForDiscard() {
        onComparingChanged = nil
        resetComparingState(notify: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        hoverFade.setTarget(1)
    }

    override func mouseExited(with event: NSEvent) {
        hoverFade.setTarget(0)
    }

    override func resetCursorRects() {
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isHolding = true
        pressStartedAt = Date()
        AnShotMotion.animateMicroPress(layer, pressed: true)
        refreshComparingState(notify: true)
    }

    override func mouseDragged(with event: NSEvent) {
        // 拖出按钮仍保持透视，符合「按住看原图」的直觉。
    }

    override func mouseUp(with event: NSEvent) {
        AnShotMotion.animateMicroPress(layer, pressed: false)
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let heldDuration = pressStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        isHolding = false
        pressStartedAt = nil
        if inside, heldDuration < 0.35 {
            isLatched.toggle()
        }
        refreshComparingState(notify: true)
    }

    private func refreshComparingState(notify: Bool) {
        let next = isHolding || isLatched
        if next != isComparing {
            isComparing = next
            needsDisplay = true
            if notify {
                onComparingChanged?(next)
            }
        } else {
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let enabled = isEnabled
        let hover = enabled ? hoverFade.value : 0
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)

        if isComparing {
            let fill = AnShotMotion.blend(
                AnShotTheme.accentSoft,
                AnShotTheme.accent.withAlphaComponent(isDark ? 0.28 : 0.18),
                progress: hover,
                appearance: effectiveAppearance
            )
            AnShotTheme.fillRoundedRect(bounds, radius: 7, color: fill, in: ctx)
            AnShotTheme.strokeRoundedRect(
                bounds,
                radius: 7,
                color: AnShotTheme.accent.withAlphaComponent(isDark ? 0.36 : 0.28),
                lineWidth: 1,
                in: ctx
            )
        } else if hover > 0.002 {
            AnShotTheme.fillRoundedRect(
                bounds,
                radius: 7,
                color: AnShotMotion.blend(.clear, AnShotTheme.hoverSurface, progress: hover, appearance: effectiveAppearance),
                in: ctx
            )
        }

        let idleInk = isDark ? NSColor(white: 0.78, alpha: 1) : NSColor(white: 0.30, alpha: 1)
        let baseTint: NSColor = isComparing
            ? AnShotTheme.accent
            : AnShotMotion.blend(idleInk, .labelColor, progress: hover, appearance: effectiveAppearance)
        let tint = enabled ? baseTint : baseTint.withAlphaComponent(0.36)
        let symbol = isComparing ? "eye.fill" : "eye"
        let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        guard let image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: isComparing ? "正在对比原图" : "对比原图"
        )?.withSymbolConfiguration(config) else { return }
        let size = image.size
        image.draw(in: CGRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        ))
    }
}

// MARK: - 统一胶囊下拉外壳

/// 精致内嵌胶囊外壳，包裹无边框 `NSPopUpButton`（带平滑悬停提亮、动态高度切换与深浅外观）。
final class OCRCompactPopUpContainer: NSView {

    let popUp: NSPopUpButton
    private lazy var hoverFade = AnShotHoverFade(host: self)
    private var heightConstraint: NSLayoutConstraint!
    private var cornerRadiusValue: CGFloat = 7

    init(
        popUp: NSPopUpButton,
        leadingSymbol: String? = nil,
        minWidth: CGFloat = 78,
        height: CGFloat = 26
    ) {
        self.popUp = popUp
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        popUp.isBordered = false
        popUp.bezelStyle = .inline
        popUp.controlSize = .small
        popUp.font = .systemFont(ofSize: 11.5, weight: .medium)
        popUp.setContentHuggingPriority(.required, for: .horizontal)
        popUp.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        popUp.translatesAutoresizingMaskIntoConstraints = false

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let leadingSymbol {
            let icon = NSImageView()
            let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor]))
            icon.image = NSImage(systemSymbolName: leadingSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            icon.setContentHuggingPriority(.required, for: .horizontal)
            icon.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(icon)
        }
        stack.addArrangedSubview(popUp)
        addSubview(stack)

        heightConstraint = heightAnchor.constraint(equalToConstant: height)
        NSLayoutConstraint.activate([
            heightConstraint,
            widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingSymbol == nil ? 9 : 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    /// 随宿主位置（底栏 30pt vs 桥梁条 24pt）动态同步高度、圆角与字号，保证同排控件严丝合缝。
    func setMetrics(height: CGFloat, cornerRadius: CGFloat, fontSize: CGFloat) {
        heightConstraint.constant = height
        cornerRadiusValue = cornerRadius
        popUp.font = .systemFont(ofSize: fontSize, weight: .medium)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    /// 下拉框容器边缘交互不应触发窗口背景拖动。
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        guard popUp.isEnabled else { return }
        hoverFade.setTarget(1)
    }

    override func mouseExited(with event: NSEvent) {
        hoverFade.setTarget(0)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let enabled = popUp.isEnabled
        let hover = enabled ? hoverFade.value : 0
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let baseFill = isDark
            ? AnShotTheme.insetBackground.withAlphaComponent(0.84)
            : NSColor(white: 1.0, alpha: 0.84)
        let hoverFill = isDark
            ? AnShotTheme.insetHoverBackground
            : NSColor(white: 1.0, alpha: 0.96)
        let fill = AnShotMotion.blend(
            baseFill,
            hoverFill,
            progress: hover,
            appearance: effectiveAppearance
        )
        let borderColor = isDark
            ? NSColor.white.withAlphaComponent(enabled ? 0.11 : 0.06)
            : NSColor.black.withAlphaComponent(enabled ? 0.10 : 0.05)
        AnShotTheme.fillRoundedRect(
            bounds,
            radius: cornerRadiusValue,
            color: fill.withAlphaComponent(fill.alphaComponent * (enabled ? 1 : 0.56)),
            in: ctx
        )
        AnShotTheme.strokeRoundedRect(
            bounds,
            radius: cornerRadiusValue,
            color: borderColor,
            lineWidth: 1,
            in: ctx
        )
    }
}

// MARK: - 统一极性反色弹性分段胶囊

private final class OCRSegmentedLabelOverlay: NSView {
    var drawLabels: ((CGContext) -> Void)?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawLabels?(ctx)
    }
}

/// 顶栏「原文 / 译文」弹性滑行分段胶囊，复用全站统一 `AnShotMotion.animateSlidingPill`。
final class OCRSegmentedControl: NSView {

    struct Segment {
        let title: String
        let symbolName: String
    }

    var onSelectionChanged: ((Int) -> Void)?
    private(set) var selectedIndex: Int = 0

    private let segments: [Segment]
    private let indicator = CALayer()
    private let labelOverlay = OCRSegmentedLabelOverlay()
    private var segmentEnabled: [Bool]
    private var hoveredIndex: Int?
    private var hasLaidOutIndicator = false

    private static let height: CGFloat = 28
    private static let outerRadius: CGFloat = 8.5
    private static let innerInset: CGFloat = 2
    private static let iconPointSize: CGFloat = 10.5
    private static let segmentPadding: CGFloat = 11
    private static let iconGap: CGFloat = 4

    init(segments: [Segment], selectedIndex: Int = 0) {
        self.segments = segments
        self.selectedIndex = min(max(selectedIndex, 0), max(0, segments.count - 1))
        self.segmentEnabled = Array(repeating: true, count: segments.count)
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        wantsLayer = true
        layer?.masksToBounds = false

        indicator.cornerCurve = .continuous
        indicator.cornerRadius = Self.outerRadius - Self.innerInset
        indicator.masksToBounds = false
        layer?.addSublayer(indicator)
        refreshIndicatorAppearance()

        labelOverlay.autoresizingMask = [.width, .height]
        labelOverlay.drawLabels = { [weak self] ctx in self?.drawLabels(in: ctx) }
        addSubview(labelOverlay)

        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("展示模式")
        if segments.indices.contains(selectedIndex) {
            setAccessibilityValue(segments[selectedIndex].title)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func setSelectedIndex(_ index: Int, notify: Bool = false, animated: Bool = true) {
        guard segments.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        needsDisplay = true
        labelOverlay.needsDisplay = true
        updateIndicatorFrame(animated: animated)
        setAccessibilityValue(segments[index].title)
        guard notify else { return }
        onSelectionChanged?(index)
    }

    func setSegmentEnabled(_ enabled: Bool, at index: Int) {
        guard segmentEnabled.indices.contains(index), segmentEnabled[index] != enabled else { return }
        segmentEnabled[index] = enabled
        if !enabled, hoveredIndex == index {
            hoveredIndex = nil
        }
        needsDisplay = true
        labelOverlay.needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    var selectedIndexForTesting: Int { selectedIndex }

    func isSegmentEnabledForTesting(at index: Int) -> Bool {
        segmentEnabled.indices.contains(index) ? segmentEnabled[index] : false
    }

    private func segmentRect(_ index: Int) -> CGRect {
        guard !segments.isEmpty else { return .zero }
        let track = bounds.insetBy(dx: Self.innerInset, dy: Self.innerInset)
        guard track.width > 0, track.height > 0 else { return .zero }
        let width = track.width / CGFloat(segments.count)
        return CGRect(
            x: track.minX + CGFloat(index) * width,
            y: track.minY,
            width: width,
            height: track.height
        )
    }

    private func segmentContentWidth(_ segment: Segment) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let textWidth = ceil((segment.title as NSString).size(withAttributes: [.font: font]).width)
        return Self.segmentPadding * 2 + 13 + Self.iconGap + textWidth
    }

    override var intrinsicContentSize: NSSize {
        let widest = segments.map(segmentContentWidth).max() ?? 0
        let width = widest * CGFloat(max(1, segments.count))
        return NSSize(width: max(48, ceil(width)), height: Self.height)
    }

    override var isFlipped: Bool { true }
    /// 分段胶囊内部响应点击切换，不能触发窗口背景拖动。
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        labelOverlay.frame = bounds
        refreshIndicatorAppearance()
        updateIndicatorFrame(animated: hasLaidOutIndicator)
        hasLaidOutIndicator = true
    }

    private func updateIndicatorFrame(animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        AnShotMotion.animateSlidingPill(
            indicator,
            to: segmentRect(selectedIndex),
            animated: animated && hasLaidOutIndicator
        )
    }

    private func refreshIndicatorAppearance() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if dark {
            indicator.backgroundColor = NSColor(white: 1, alpha: 0.19).cgColor
            indicator.borderWidth = 0.6
            indicator.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
            indicator.shadowColor = NSColor.black.cgColor
            indicator.shadowOpacity = 0.25
            indicator.shadowRadius = 2.5
            indicator.shadowOffset = CGSize(width: 0, height: -0.5)
        } else {
            indicator.backgroundColor = NSColor(white: 1, alpha: 0.98).cgColor
            indicator.borderWidth = 0.5
            indicator.borderColor = NSColor.black.withAlphaComponent(0.07).cgColor
            indicator.shadowColor = NSColor.black.cgColor
            indicator.shadowOpacity = 0.08
            indicator.shadowRadius = 2.5
            indicator.shadowOffset = CGSize(width: 0, height: -0.5)
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshIndicatorAppearance()
        needsDisplay = true
        labelOverlay.needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshIndicatorAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    private func segmentIndex(at point: CGPoint) -> Int? {
        guard bounds.contains(point) else { return nil }
        return segments.indices.first { segmentRect($0).contains(point) }
    }

    override func mouseMoved(with event: NSEvent) {
        let raw = segmentIndex(at: convert(event.locationInWindow, from: nil))
        let index = raw.flatMap { segmentEnabled.indices.contains($0) && segmentEnabled[$0] ? $0 : nil }
        guard index != hoveredIndex else { return }
        hoveredIndex = index
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        guard hoveredIndex != nil else { return }
        hoveredIndex = nil
        needsDisplay = true
    }

    override func resetCursorRects() {
        for index in segments.indices where segmentEnabled[index] {
            addCursorRect(segmentRect(index), cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let index = segmentIndex(at: convert(event.locationInWindow, from: nil)),
              segmentEnabled.indices.contains(index), segmentEnabled[index],
              index != selectedIndex else { return }
        setSelectedIndex(index, notify: true, animated: true)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        AnShotTheme.fillRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.polarTrackBackground.withAlphaComponent(0.85),
            in: ctx
        )
        AnShotTheme.strokeRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.cardBorder,
            lineWidth: 0.85,
            in: ctx
        )

        if let hoveredIndex,
           hoveredIndex != selectedIndex,
           segmentEnabled.indices.contains(hoveredIndex),
           segmentEnabled[hoveredIndex] {
            AnShotTheme.fillRoundedRect(
                segmentRect(hoveredIndex),
                radius: Self.outerRadius - Self.innerInset,
                color: AnShotTheme.hoverSurface,
                in: ctx
            )
        }
    }

    private func drawLabels(in ctx: CGContext) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        for (index, segment) in segments.enumerated() {
            let rect = segmentRect(index)
            guard rect.width > 2, rect.height > 2 else { continue }
            let isSelected = index == selectedIndex
            let enabled = segmentEnabled.indices.contains(index) ? segmentEnabled[index] : true
            let tint: NSColor
            if isSelected {
                tint = dark ? NSColor(white: 0.98, alpha: 1) : NSColor(white: 0.08, alpha: 1)
            } else {
                tint = dark ? NSColor(white: 0.70, alpha: 1) : NSColor(white: 0.36, alpha: 1)
            }

            ctx.saveGState()
            ctx.setAlpha(enabled ? 1 : 0.38)

            let font = NSFont.systemFont(ofSize: 11.5, weight: isSelected ? .semibold : .medium)
            let attributed = NSAttributedString(string: segment.title, attributes: [
                .font: font,
                .foregroundColor: tint,
            ])
            let textSize = attributed.size()

            let symbolConfig = NSImage.SymbolConfiguration(pointSize: Self.iconPointSize, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
            let icon = NSImage(systemSymbolName: segment.symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(symbolConfig)
            let iconSize = icon?.size ?? .zero

            let gap: CGFloat = textSize.width > 0 ? Self.iconGap : 0
            let totalWidth = iconSize.width + gap + textSize.width
            var x = rect.midX - totalWidth / 2
            if let icon {
                icon.draw(in: CGRect(
                    x: x,
                    y: rect.midY - iconSize.height / 2,
                    width: iconSize.width,
                    height: iconSize.height
                ))
                x += iconSize.width + gap
            }
            if textSize.width > 0 {
                attributed.draw(at: CGPoint(x: x, y: rect.midY - textSize.height / 2))
            }
            ctx.restoreGState()
        }
    }
}

// MARK: - 动态垂直细分割线

/// 顶栏控件分组之间的极细垂直分隔线（动态响应深浅外观）。
final class OCRVerticalDivider: NSView {
    init(height: CGFloat = 14) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 1),
            heightAnchor.constraint(equalToConstant: height),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.14)).cgColor
    }
}

// MARK: - 语义状态微胶囊

/// 带语义状态圆点的轻量状态指示条，让识别结果、译文进度、警告/错误一目了然。
final class OCRStatusIndicatorView: NSView {

    enum Tone {
        case neutral
        case accent
        case success
        case warning
    }

    private let dotView = StatusDotView()
    private let label = NSTextField(labelWithString: "")

    var text: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            toolTip = newValue.isEmpty ? nil : newValue
            isHidden = newValue.isEmpty
        }
    }

    var tone: Tone = .neutral {
        didSet { applyTone() }
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [dotView, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        applyTone()
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func set(text: String, tone: Tone) {
        self.tone = tone
        self.text = text
    }

    private func applyTone() {
        let dotColor: NSColor
        let textColor: NSColor
        switch tone {
        case .neutral:
            dotColor = .tertiaryLabelColor
            textColor = .secondaryLabelColor
        case .accent:
            dotColor = AnShotTheme.accent
            textColor = .secondaryLabelColor
        case .success:
            dotColor = AnShotTheme.success
            textColor = .secondaryLabelColor
        case .warning:
            dotColor = AnShotTheme.warning
            textColor = AnShotTheme.dynamic(
                light: NSColor(srgbRed: 0.72, green: 0.36, blue: 0.0, alpha: 1),
                dark: NSColor(srgbRed: 1.0, green: 0.75, blue: 0.32, alpha: 1)
            )
        }
        dotView.dotColor = dotColor
        label.textColor = textColor
    }

    private final class StatusDotView: NSView {
        var dotColor: NSColor = .tertiaryLabelColor {
            didSet { needsDisplay = true }
        }

        init() {
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: 6),
                heightAnchor.constraint(equalToConstant: 6),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("不支持从 nib 构造")
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            ctx.setFillColor(dotColor.cgColor)
            ctx.fillEllipse(in: bounds)
        }
    }
}

// MARK: - 动态柔色图标托盘

/// 用于二维码卡片图标底色的动态响应小圆角底块（绝不在构造期冻结 `.cgColor`）。
final class OCRTintedIconTileView: NSView {

    private let tintColor: NSColor
    private let symbolView = NSImageView()

    init(symbolName: String, tintColor: NSColor, size: CGFloat = 28, symbolPointSize: CGFloat = 13) {
        self.tintColor = tintColor
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        let cfg = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tintColor]))
        symbolView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        symbolView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(symbolView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            symbolView.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        layer?.cornerRadius = 7.5
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = tintColor.withAlphaComponent(isDark ? 0.22 : 0.13).cgColor
        layer?.borderWidth = 0.75
        layer?.borderColor = tintColor.withAlphaComponent(isDark ? 0.30 : 0.18).cgColor
    }
}
