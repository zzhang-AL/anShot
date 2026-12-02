//
//  InPlaceOCROverlayWindow.swift
//  AnShotUI
//
//  原位 OCR / 翻译覆盖浮窗：支持原图直接划词与译文原位覆盖。
//
//  ── 它解决什么问题 ─────────────────────────────────────────
//
//  经典结果卡片把「原文 / 译文」搬离了截图：用户读译文时无法确认它对应
//  图上的哪一句，想划词还得回卡片里翻。原位浮窗把截图本身当画布：
//    · 原文模式：每个 OCR 行都有极淡定位描边，鼠标直接在图上拖拽划词，
//      系统强调蓝半透明高亮，松手后 ⌘C / 顶栏按钮复制所选片段；
//    · 翻译模式：用 `InPlaceOCRLayoutEngine` 从原图环带采样出的底色
//      盖掉原文，按 WCAG 自动选出的高对比文字色把译文画回**原位置**，
//      支持多行重排与竖排逐字；按住或点击「对比原图」瞬间透视原文。
//
//  ── 为什么绘制全部收在一个 `NSView` 里 ──────────────────────
//
//  一块位图 + 若干文本块 + 一层选区，坐标换算只有「像素 → 视图」一处。
//  若拆成每块一个子视图，缩放窗口时每个子视图都要各自换算，字体度量
//  又会因为约束重排抖动。单视图绘制让「缩放 = 重算一个 scale」，
//  选区、悬停、译文覆盖共用同一套几何，永远不会错位。
//
//  ── P0 内存零驻留纪律 ───────────────────────────────────────
//
//  浮窗只在识别/翻译出现时按需创建，`discard()` 会解绑全部闭包、
//  清空源图与结果引用、停止动画、`orderOut` + `close()`；
//  控制器随即将 storage 置 nil 并触发 `IdleMemoryReclaimer`。
//  所有反向回调一律 weak 捕获，避免「窗口 → 回调 → 控制器 → 窗口」环。
//

import AnShotCore
import AppKit

// MARK: - 文件内动效助手

/// 本文件专属的极简 Apple 贝塞尔 / 交叉淡化助手。
///
/// 刻意不与任何跨文件动效组件耦合：所有动画只服务这一扇浮窗，
/// 并统一尊重系统「减弱动态效果」开关（开启时一律降级为瞬时呈现）。
/// 动画全部落在 `CALayer` 上而不是 `NSWindow.animator()`：
/// 图层动画不持有窗口，`discard()` 之后不会有迟到的动画回调。
@MainActor
private enum InPlaceOCRMotion {

    /// Apple snappy ease-out 曲线 `(0.22, 1.0, 0.36, 1.0)`。
    static var snappyTiming: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }

    /// 内容交叉淡化的柔和快出曲线。
    static var softTiming: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.25, 0.6, 0.3, 1.0)
    }

    /// 系统是否要求减弱动态效果。
    static var prefersReducedMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// 给视图层加一次 `.fade` 交叉淡化（模式切换 / 对比原图）。
    ///
    /// 只在视图已经挂进窗口时生效：首次 `show()` 由入场动画负责，
    /// 避免「入场 + 内容淡化」两套动画叠在一起。
    static func addContentFade(to view: NSView, duration: CFTimeInterval = 0.16) {
        guard !prefersReducedMotion, view.window != nil, let layer = view.layer else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = duration
        transition.timingFunction = softTiming
        layer.add(transition, forKey: "inPlaceOCRContentFade")
    }

    /// 弹性滑动指示层到目标矩形。
    ///
    /// 起始值读取 `presentation()`：快速连续点击时指示块从「此刻真正画在哪」
    /// 继续滑行，而不是从模型值跳回重放，因此绝不跳闪。
    static func slideIndicator(_ indicator: CALayer, to target: CGRect, animated: Bool) {
        let targetPosition = CGPoint(x: target.midX, y: target.midY)
        let fromPosition = indicator.presentation()?.position ?? indicator.position
        let fromBounds = indicator.presentation()?.bounds ?? indicator.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        indicator.bounds = target
        indicator.position = targetPosition
        CATransaction.commit()

        indicator.removeAnimation(forKey: "inPlaceOCRSlide")
        indicator.removeAnimation(forKey: "inPlaceOCRSlideBounds")
        guard animated, !prefersReducedMotion else { return }

        let position = CASpringAnimation(keyPath: "position")
        position.fromValue = NSValue(point: fromPosition)
        position.toValue = NSValue(point: targetPosition)
        position.mass = 1
        position.stiffness = 340
        position.damping = 26
        position.initialVelocity = 0
        position.duration = min(position.settlingDuration, 0.42)
        indicator.add(position, forKey: "inPlaceOCRSlide")

        // 等宽分段通常只有位移；出现宽度差（例如动态文案）时也一并柔和过渡。
        if abs(fromBounds.width - target.width) > 0.5
            || abs(fromBounds.height - target.height) > 0.5 {
            let bounds = CABasicAnimation(keyPath: "bounds")
            bounds.fromValue = NSValue(rect: fromBounds)
            bounds.toValue = NSValue(rect: target)
            bounds.duration = 0.22
            bounds.timingFunction = snappyTiming
            indicator.add(bounds, forKey: "inPlaceOCRSlideBounds")
        }
    }

    /// 首次呈现：`0.20s` 微上浮 `6pt` + 淡入。
    ///
    /// 直接给内容图层加 `CAAnimationGroup`：动画由图层持有，
    /// 窗口随即被 `discard()` 也不会留下悬空动画或延长窗口寿命。
    static func playEntrance(
        on view: NSView,
        offsetY: CGFloat = 6,
        duration: CFTimeInterval = 0.20
    ) {
        guard !prefersReducedMotion, let layer = view.layer else { return }
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0
        opacity.toValue = 1
        let rise = CABasicAnimation(keyPath: "transform.translation.y")
        rise.fromValue = -offsetY
        rise.toValue = 0

        let group = CAAnimationGroup()
        group.animations = [opacity, rise]
        group.duration = duration
        group.timingFunction = snappyTiming

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 1
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
        layer.add(group, forKey: "inPlaceOCREntrance")
    }
}

// MARK: - 独立面板窗口

/// 无红绿灯的原位浮窗：Esc / ⌘W 关闭、⌘C / Enter 复制。
@MainActor
private final class InPlaceOCRPanel: NSPanel {

    var onCloseShortcut: (() -> Void)?
    var onCopyShortcut: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCloseShortcut?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()

        // ⌘W 关闭
        if flags == .command, key == "w" {
            onCloseShortcut?()
            return true
        }
        // ⌘C 复制选中片段 / 全文
        if flags == .command, key == "c" {
            onCopyShortcut?()
            return true
        }
        // Esc 关闭（不修饰键）
        if flags.isEmpty, event.keyCode == 53 {
            onCloseShortcut?()
            return true
        }
        // Enter / 小键盘 Enter 复制。
        // 下拉框等控件获得焦点时让它们自己处理 Enter（确认选项），不抢键。
        if flags.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
            if let responder = firstResponder,
               responder is NSControl,
               !(responder is InPlaceOCRCanvasView) {
                return super.performKeyEquivalent(with: event)
            }
            onCopyShortcut?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - 顶栏微控件

/// 顶栏胶囊动作按钮：支持图标 + 文字、激活态强调底、原地「已复制」反馈。
private final class InPlaceOCRToolbarButton: NSButton {

    private(set) var defaultTitle: String
    private var symbolName: String?
    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    /// 激活态（模式选中 / 置顶中 / 对比中）。
    var isActiveState = false {
        didSet { if oldValue != isActiveState { needsDisplay = true } }
    }

    private var isShowingSuccess = false {
        didSet { if oldValue != isShowingSuccess { needsDisplay = true } }
    }

    /// 「已复制」反馈的淡入淡出进度（0 = 常态，1 = 绿底反馈胶囊）。
    ///
    /// 通过 `animator()` 自定义可动画属性平滑过渡；`discard()` 时会在
    /// `resetFeedback()` 里以零时长动画立刻收束，不留悬空动画。
    @objc dynamic var feedbackFraction: CGFloat = 0 {
        didSet { if abs(oldValue - feedbackFraction) > 0.0005 { needsDisplay = true } }
    }

    private var resetTask: Task<Void, Never>?

    /// 测试用：当前是否处于「已复制」反馈窗口期。
    var isShowingSuccessForTesting: Bool { isShowingSuccess }

    static let height: CGFloat = 28
    private static let radius: CGFloat = 7

    init(
        title: String,
        symbolName: String?,
        target: AnyObject?,
        action: Selector?
    ) {
        self.defaultTitle = title
        self.symbolName = symbolName
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    func setSymbolName(_ symbol: String?) {
        guard symbolName != symbol else { return }
        symbolName = symbol
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    /// 让 `feedbackFraction` 走 `NSAnimationContext` 平滑插值。
    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        if key == "feedbackFraction" {
            let animation = CABasicAnimation()
            animation.timingFunction = InPlaceOCRMotion.snappyTiming
            return animation
        }
        return super.defaultAnimation(forKey: key)
    }

    /// 触发原地「已复制」反馈：柔和绿底淡入，1.2 秒后丝滑恢复。
    func flashCopiedFeedback() {
        resetTask?.cancel()
        guard !isShowingSuccess else {
            // 连点延长反馈：不重放入场，只顺延恢复计时。
            scheduleFeedbackReset()
            return
        }
        isShowingSuccess = true
        invalidateIntrinsicContentSize()
        animateFeedback(to: 1, duration: 0.16)
        scheduleFeedbackReset()
    }

    private func scheduleFeedbackReset() {
        resetTask?.cancel()
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            self.isShowingSuccess = false
            self.invalidateIntrinsicContentSize()
            self.animateFeedback(to: 0, duration: 0.20)
        }
    }

    private func animateFeedback(to value: CGFloat, duration: CFTimeInterval) {
        guard window != nil, !InPlaceOCRMotion.prefersReducedMotion else {
            feedbackFraction = value
            needsDisplay = true
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = InPlaceOCRMotion.snappyTiming
            animator().feedbackFraction = value
        }
    }

    /// 收束反馈：取消恢复计时并把淡入淡出立刻归零（不播放动画）。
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

    private var activeTitle: String {
        isShowingSuccess ? "已复制" : defaultTitle
    }

    private var activeSymbol: String? {
        isShowingSuccess ? "checkmark" : symbolName
    }

    override var intrinsicContentSize: NSSize {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let shownTitle = activeTitle
        let textWidth = shownTitle.isEmpty
            ? 0
            : ceil((shownTitle as NSString).size(withAttributes: [.font: font]).width)
        let iconWidth: CGFloat = activeSymbol == nil ? 0 : 14
        let gap: CGFloat = (textWidth > 0 && iconWidth > 0) ? 4 : 0
        let contentWidth = textWidth + iconWidth + gap
        return NSSize(width: max(26, ceil(contentWidth) + 14), height: Self.height)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: Self.radius, yRadius: Self.radius).fill()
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

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let enabled = isEnabled
        let successMix = min(max(feedbackFraction, 0), 1)
        let active = isActiveState || successMix > 0.5

        let background: NSColor?
        if isActiveState {
            background = isHovered && enabled
                ? AnShotTheme.accent.withAlphaComponent(0.22)
                : AnShotTheme.accentSoft
        } else if (isHovered || isHighlighted) && enabled {
            background = AnShotTheme.hoverSurface
        } else {
            background = nil
        }
        if let background {
            AnShotTheme.fillRoundedRect(bounds, radius: Self.radius, color: background, in: ctx)
        }
        if successMix > 0.004 {
            // 柔和绿底随进度淡入，叠在常态悬停底之上，不会蹭亮整条工具条。
            AnShotTheme.fillRoundedRect(
                bounds,
                radius: Self.radius,
                color: AnShotTheme.success.withAlphaComponent(0.15 * successMix),
                in: ctx
            )
        }

        let baseForeground: NSColor
        if isActiveState {
            baseForeground = AnShotTheme.accent
        } else {
            let dark = AnShotTheme.isDark(for: effectiveAppearance)
            baseForeground = (isHovered || isHighlighted)
                ? NSColor.labelColor
                : (dark ? NSColor(white: 0.84, alpha: 1) : NSColor(white: 0.24, alpha: 1))
        }
        let successForeground = AnShotTheme.dynamic(
            light: NSColor(srgbRed: 0.07, green: 0.47, blue: 0.26, alpha: 1),
            dark: NSColor(srgbRed: 0.38, green: 0.89, blue: 0.58, alpha: 1)
        )
        let blendedForeground = Self.blend(baseForeground, successForeground, fraction: successMix)
        let foreground = enabled ? blendedForeground : blendedForeground.withAlphaComponent(0.42)

        let font = NSFont.systemFont(ofSize: 11.5, weight: active ? .semibold : .medium)
        let title = activeTitle
        let textAttr = NSAttributedString(string: title, attributes: [
            .font: font,
            .foregroundColor: foreground,
        ])
        let textSize = textAttr.size()

        var icon: NSImage?
        if let symbol = activeSymbol {
            let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [foreground]))
            icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }

        let iconWidth = icon?.size.width ?? 0
        let gap: CGFloat = (textSize.width > 0 && icon != nil) ? 4 : 0
        let totalWidth = iconWidth + gap + (title.isEmpty ? 0 : textSize.width)
        var x = bounds.midX - totalWidth / 2

        if let icon {
            let size = icon.size
            icon.draw(in: CGRect(
                x: x,
                y: bounds.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
            x += size.width + gap
        }
        if !title.isEmpty {
            textAttr.draw(at: CGPoint(x: x, y: bounds.midY - textSize.height / 2))
        }
    }

    /// 在 sRGB 空间按进度混合两个动态色（深浅外观各自解析后混合，绝不冻结外观）。
    private static func blend(_ from: NSColor, _ to: NSColor, fraction: CGFloat) -> NSColor {
        guard fraction > 0.001 else { return from }
        guard fraction < 0.999 else { return to }
        guard let lhs = from.usingColorSpace(.sRGB),
              let rhs = to.usingColorSpace(.sRGB) else {
            return fraction > 0.5 ? to : from
        }
        return NSColor(
            srgbRed: lhs.redComponent + (rhs.redComponent - lhs.redComponent) * fraction,
            green: lhs.greenComponent + (rhs.greenComponent - lhs.greenComponent) * fraction,
            blue: lhs.blueComponent + (rhs.blueComponent - lhs.blueComponent) * fraction,
            alpha: lhs.alphaComponent + (rhs.alphaComponent - lhs.alphaComponent) * fraction
        )
    }
}

/// 「对比原图」按钮：按住即透视，快速点击则保持切换。
///
/// 交互契约：
/// - 按下期间始终展示原图（临时透视）；
/// - 在按钮内松开且按住时间很短（普通点击）时，切换保持态；
/// - 长按松开不改变保持态——用户只是想偷看一眼，不应该留下状态。
private final class InPlaceOCRCompareButton: NSButton {

    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }
    private var isHolding = false
    private var pressStartedAt: Date?
    var isLatched = false {
        didSet { if oldValue != isLatched { needsDisplay = true } }
    }

    /// 实际「是否正在对比」= 按住或保持。
    private(set) var isComparing = false

    /// 对比状态变化回调（窗口据此刷新画布）。
    var onComparingChanged: ((Bool) -> Void)?

    static let height: CGFloat = 26

    init() {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        toolTip = "按住查看原图，点击保持对比（再点恢复）"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 30, height: Self.height)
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

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isHolding = true
        pressStartedAt = Date()
        refreshComparingState()
    }

    override func mouseDragged(with event: NSEvent) {
        // 拖出按钮仍保持透视，符合「按住看原图」的直觉。
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let heldDuration = pressStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        isHolding = false
        pressStartedAt = nil
        if inside, heldDuration < 0.35 {
            isLatched.toggle()
        }
        refreshComparingState()
    }

    private func refreshComparingState() {
        let next = isHolding || isLatched
        guard next != isComparing else { return }
        isComparing = next
        needsDisplay = true
        onComparingChanged?(next)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if isComparing {
            AnShotTheme.fillRoundedRect(bounds, radius: 6.5, color: AnShotTheme.accentSoft, in: ctx)
        } else if (isHovered || isHolding) && isEnabled {
            AnShotTheme.fillRoundedRect(bounds, radius: 6.5, color: AnShotTheme.hoverSurface, in: ctx)
        }

        let baseTint: NSColor = isComparing
            ? AnShotTheme.accent
            : (isHovered ? .labelColor : .secondaryLabelColor)
        let tint = isEnabled ? baseTint : baseTint.withAlphaComponent(0.42)
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        guard let image = NSImage(
            systemSymbolName: "rectangle.on.rectangle",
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

/// 语种下拉的胶囊外壳（无边框 `NSPopUpButton` + 内嵌浅底）。
private final class InPlaceOCRPopUpContainer: NSView {

    let popUp: NSPopUpButton

    init(popUp: NSPopUpButton, leadingSymbol: String? = nil, minWidth: CGFloat = 80) {
        self.popUp = popUp
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        popUp.isBordered = false
        popUp.bezelStyle = .inline
        popUp.controlSize = .small
        popUp.font = .systemFont(ofSize: 11.5, weight: .medium)
        popUp.setContentHuggingPriority(.required, for: .horizontal)
        popUp.translatesAutoresizingMaskIntoConstraints = false

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let leadingSymbol {
            let icon = NSImageView()
            let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor]))
            icon.image = NSImage(systemSymbolName: leadingSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            icon.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(icon)
        }
        stack.addArrangedSubview(popUp)
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingSymbol == nil ? 6 : 7),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.insetBackground.cgColor
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = AnShotTheme.cardBorder.cgColor
    }
}

/// 分段文字层：悬浮在滑动指示块之上，只负责绘制图标与标题。
///
/// 子视图永远渲染在父视图的 `sublayers` 之上，因此把文字放进这一层，
/// 指示块就能作为独立 `CALayer` 在文字下方自由滑行。
private final class InPlaceOCRModeLabelOverlay: NSView {

    var drawLabels: ((CGContext) -> Void)?

    override var isFlipped: Bool { true }

    /// 让所有鼠标事件穿透到分段控件本身。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawLabels?(ctx)
    }
}

/// 顶栏「原文 / 译文」极性反色分段胶囊。
///
/// - 轨道：`polarTrackBackground` + 1px 细边（与工具栏同一凹槽语言）；
/// - 选中块：独立 `CALayer`，弹簧曲线滑行；快速连点从 presentation
///   位置续接，绝不回跳；
/// - 文字：`polarSelectedForeground` / `polarIdleForeground`，选中半粗。
private final class InPlaceOCRModeSegmentedControl: NSView {

    struct Segment {
        let title: String
        let symbolName: String
    }

    var onSelectionChanged: ((Int) -> Void)?

    private(set) var selectedIndex: Int = 0

    private let segments: [Segment]
    private let indicator = CALayer()
    private let labelOverlay = InPlaceOCRModeLabelOverlay()
    private var segmentEnabled: [Bool]
    private var hoveredIndex: Int?
    private var hasLaidOutIndicator = false

    private static let height: CGFloat = 28
    private static let outerRadius: CGFloat = 9
    private static let innerInset: CGFloat = 2
    private static let iconPointSize: CGFloat = 10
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
        indicator.masksToBounds = true
        layer?.addSublayer(indicator)
        refreshIndicatorColor()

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

    // MARK: 状态

    /// 程序化同步选中段（`notify` 只在需要回传用户意图时为真）。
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
        needsDisplay = true
        labelOverlay.needsDisplay = true
    }

    var selectedIndexForTesting: Int { selectedIndex }

    func isSegmentEnabledForTesting(at index: Int) -> Bool {
        segmentEnabled.indices.contains(index) ? segmentEnabled[index] : false
    }

    // MARK: 几何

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
        return Self.segmentPadding * 2 + 14 + Self.iconGap + textWidth
    }

    override var intrinsicContentSize: NSSize {
        // 等宽分段：宽度取「最宽文案 × 段数」，任何一段都不会被挤到。
        let widest = segments.map(segmentContentWidth).max() ?? 0
        let width = widest * CGFloat(max(1, segments.count))
        return NSSize(width: max(48, ceil(width)), height: Self.height)
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        labelOverlay.frame = bounds
        refreshIndicatorColor()
        updateIndicatorFrame(animated: hasLaidOutIndicator)
        hasLaidOutIndicator = true
    }

    private func updateIndicatorFrame(animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        InPlaceOCRMotion.slideIndicator(
            indicator,
            to: segmentRect(selectedIndex),
            animated: animated && hasLaidOutIndicator
        )
    }

    private func refreshIndicatorColor() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if dark {
            indicator.backgroundColor = NSColor(white: 1, alpha: 0.18).cgColor
            indicator.borderWidth = 0.6
            indicator.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
        } else {
            indicator.backgroundColor = NSColor(white: 1, alpha: 0.98).cgColor
            indicator.borderWidth = 0.5
            indicator.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
        }
        CATransaction.commit()
    }

    // MARK: 外观

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshIndicatorColor()
        needsDisplay = true
        labelOverlay.needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshIndicatorColor()
    }

    // MARK: 交互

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
        let index = segmentIndex(at: convert(event.locationInWindow, from: nil))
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
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let index = segmentIndex(at: convert(event.locationInWindow, from: nil)),
              segmentEnabled.indices.contains(index), segmentEnabled[index],
              index != selectedIndex else { return }
        setSelectedIndex(index, notify: true, animated: true)
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        AnShotTheme.fillRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.polarTrackBackground,
            in: ctx
        )
        AnShotTheme.strokeRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.cardBorder,
            lineWidth: 0.8,
            in: ctx
        )

        // 悬停微底（选中块的滑行由上面的 `indicator` 负责）。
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
        for (index, segment) in segments.enumerated() {
            let rect = segmentRect(index)
            guard rect.width > 2, rect.height > 2 else { continue }
            let isSelected = index == selectedIndex
            let enabled = segmentEnabled.indices.contains(index) ? segmentEnabled[index] : true
            let dark = AnShotTheme.isDark(for: effectiveAppearance)
            let tint: NSColor
            if isSelected {
                tint = dark ? NSColor(white: 0.98, alpha: 1) : NSColor(white: 0.10, alpha: 1)
            } else {
                tint = dark ? NSColor(white: 0.72, alpha: 1) : NSColor(white: 0.36, alpha: 1)
            }

            ctx.saveGState()
            ctx.setAlpha(enabled ? 1 : 0.42)

            let font = NSFont.systemFont(
                ofSize: 11.5,
                weight: isSelected ? .semibold : .medium
            )
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: tint,
            ]
            let attributed = NSAttributedString(string: segment.title, attributes: attributes)
            let textSize = attributed.size()

            let symbolConfig = NSImage.SymbolConfiguration(
                pointSize: Self.iconPointSize,
                weight: .semibold
            ).applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
            let icon = NSImage(
                systemSymbolName: segment.symbolName,
                accessibilityDescription: nil
            )?.withSymbolConfiguration(symbolConfig)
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
                attributed.draw(at: CGPoint(
                    x: x,
                    y: rect.midY - textSize.height / 2
                ))
            }
            ctx.restoreGState()
        }
    }
}

// MARK: - 原图画布

/// 原图画布：等比显示截图、绘制定位描边 / 译文覆盖 / 划词高亮。
///
/// 坐标契约：`pixelSize` 与 `InPlaceTextOverlayBlock.pixelRect` 完全一致
/// （像素、原点左上）。画笔只在 `imageRect` 内换算，窗口留白不参与。
final class InPlaceOCRCanvasView: NSView {

    private var displayImage: NSImage?
    private var pixelSize = PixelSize.zero
    private var blocks: [InPlaceTextOverlayBlock] = []
    private var hoveredBlockIndex: Int?
    private var dragOriginViewPoint: CGPoint?
    private var isDragging = false

    /// 当前展示模式（原文 / 译文）。译文模式决定复制与划词是否优先取译文。
    var mode: InPlaceOCROverlayWindow.Mode = .original {
        didSet {
            guard oldValue != mode else { return }
            applySoftContentTransition()
            needsDisplay = true
        }
    }

    /// 是否透视原图（按住 / 保持「对比原图」）。
    var isComparingOriginal = false {
        didSet {
            guard oldValue != isComparingOriginal else { return }
            applySoftContentTransition()
            needsDisplay = true
        }
    }

    /// 原位原文 ↔ 原位译文、按住 / 松开「对比原图」时，用 0.16s 淡入淡出
    /// 做「薄雾揭开 / 覆回」的丝绸过渡，彻底取代生硬硬切。
    private func applySoftContentTransition() {
        InPlaceOCRMotion.addContentFade(to: self, duration: 0.16)
    }

    private(set) var selectionStart: PixelPoint?
    private(set) var selectionEnd: PixelPoint?

    /// 划词状态变化（窗口可用于刷新复制按钮可用性等）。
    var onSelectionChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = AnShotTheme.surfaceRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    // MARK: 数据更新

    func update(image: CGImage?, blocks: [InPlaceTextOverlayBlock], pixelSize: PixelSize) {
        displayImage = image.map {
            NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
        }
        self.blocks = blocks
        self.pixelSize = pixelSize
        if let hoveredBlockIndex, hoveredBlockIndex >= blocks.count {
            self.hoveredBlockIndex = nil
        }
        if selectionStart != nil || selectionEnd != nil {
            // 结果换了（重新识别 / 重新翻译），旧选区已经没有意义。
            selectionStart = nil
            selectionEnd = nil
            onSelectionChanged?()
        }
        needsDisplay = true
    }

    /// 关闭前释放全部图像与文本块引用。
    func releaseResources() {
        layer?.removeAllAnimations()
        displayImage = nil
        blocks = []
        pixelSize = .zero
        hoveredBlockIndex = nil
        selectionStart = nil
        selectionEnd = nil
        needsDisplay = true
    }

    // MARK: 只读状态

    var blocksForTesting: [InPlaceTextOverlayBlock] { blocks }

    var selectedText: String {
        guard let start = selectionStart, let end = selectionEnd else { return "" }
        return InPlaceOCRLayoutEngine.selectedText(
            from: start,
            to: end,
            in: blocks,
            preferTranslation: mode == .translation
        )
    }

    // MARK: 坐标换算

    /// 图像在视图内的等比绘制矩形（居中、留白在四周）。
    var imageRect: CGRect {
        guard pixelSize.width > 0, pixelSize.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        let scale = min(bounds.width / pixelSize.width, bounds.height / pixelSize.height)
        let width = pixelSize.width * scale
        let height = pixelSize.height * scale
        return CGRect(
            x: bounds.midX - width / 2,
            y: bounds.midY - height / 2,
            width: width,
            height: height
        )
    }

    private var displayScale: CGFloat {
        guard pixelSize.width > 0 else { return 1 }
        return imageRect.width / pixelSize.width
    }

    private func viewRect(for pixelRect: PixelRect) -> CGRect {
        let rect = imageRect
        let scale = displayScale
        return CGRect(
            x: rect.minX + pixelRect.origin.x * scale,
            y: rect.minY + pixelRect.origin.y * scale,
            width: pixelRect.size.width * scale,
            height: pixelRect.size.height * scale
        )
    }

    private func pixelPoint(forViewPoint point: CGPoint) -> PixelPoint {
        let rect = imageRect
        let scale = max(displayScale, 0.0001)
        return PixelPoint(
            x: (point.x - rect.minX) / scale,
            y: (point.y - rect.minY) / scale
        )
    }

    private func viewPoint(forPixelPoint point: PixelPoint) -> CGPoint {
        let rect = imageRect
        let scale = displayScale
        return CGPoint(
            x: rect.minX + point.x * scale,
            y: rect.minY + point.y * scale
        )
    }

    // MARK: 划词入口

    func setSelection(startPixel: PixelPoint, endPixel: PixelPoint) {
        selectionStart = startPixel
        selectionEnd = endPixel
        needsDisplay = true
        onSelectionChanged?()
    }

    func clearSelection() {
        guard selectionStart != nil || selectionEnd != nil else { return }
        selectionStart = nil
        selectionEnd = nil
        needsDisplay = true
        onSelectionChanged?()
    }

    @discardableResult
    func hitTestBlock(at pixelPoint: PixelPoint) -> Int? {
        InPlaceOCRLayoutEngine.hitTest(pixelPoint: pixelPoint, in: blocks)
    }

    // MARK: 鼠标

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        guard imageRect.contains(point) else { return }
        dragOriginViewPoint = point
        isDragging = true
        clearSelection()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, let origin = dragOriginViewPoint else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - origin.x, point.y - origin.y) >= 2 else { return }
        setSelection(
            startPixel: pixelPoint(forViewPoint: origin),
            endPixel: pixelPoint(forViewPoint: point)
        )
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        dragOriginViewPoint = nil
        onSelectionChanged?()
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isDragging else { return }
        let point = convert(event.locationInWindow, from: nil)
        let index: Int?
        if imageRect.contains(point) {
            index = hitTestBlock(at: pixelPoint(forViewPoint: point))
        } else {
            index = nil
        }
        guard index != hoveredBlockIndex else { return }
        hoveredBlockIndex = index
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        guard hoveredBlockIndex != nil else { return }
        hoveredBlockIndex = nil
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func resetCursorRects() {
        addCursorRect(imageRect, cursor: .iBeam)
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 画布留白：中性预览衬底，深浅外观自动切换。
        AnShotTheme.previewCanvasBackground.setFill()
        bounds.fill()
        // 舞台收边：克制 0.8px 轮廓，与 9pt 连续曲率圆角同心收口。
        AnShotTheme.strokeRoundedRect(
            bounds,
            radius: AnShotTheme.surfaceRadius,
            color: AnShotTheme.cardBorder,
            lineWidth: 0.8,
            in: ctx
        )

        let rect = imageRect
        if rect.width > 1, rect.height > 1, let displayImage {
            ctx.saveGState()
            ctx.addPath(CGPath(
                roundedRect: rect,
                cornerWidth: 6,
                cornerHeight: 6,
                transform: nil
            ))
            ctx.clip()
            // `respectFlipped: true` 是翻转视图里绘制 NSImage 的关键：
            // 缺省路径按未翻转 CTM 解释图像，会让截图整体上下颠倒。
            displayImage.draw(
                in: rect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: [.interpolation: NSImageInterpolation.high]
            )
            ctx.restoreGState()
        }

        if isComparingOriginal {
            // 透视原图：不画任何覆盖层，只留一个角标提示当前状态。
            drawCompareBadge(in: rect, in: ctx)
            return
        }

        switch mode {
        case .original:
            drawBlockOutlines(in: ctx)
        case .translation:
            drawTranslationBlocks(in: ctx)
        }
        drawSelection(in: ctx)
    }

    /// 原文模式：极淡柔和描边 + 悬停轻高亮，提示「这里可以划」。
    private func drawBlockOutlines(in ctx: CGContext) {
        for (index, block) in blocks.enumerated() {
            let rect = viewRect(for: block.pixelRect)
            guard rect.width > 1, rect.height > 1 else { continue }
            let isHovered = index == hoveredBlockIndex
            let radius = min(4, max(1.5, min(rect.width, rect.height) * 0.14))

            if isHovered {
                AnShotTheme.fillRoundedRect(
                    rect,
                    radius: radius,
                    color: AnShotTheme.accent.withAlphaComponent(0.10),
                    in: ctx
                )
            }
            AnShotTheme.strokeRoundedRect(
                rect,
                radius: radius,
                color: AnShotTheme.accent.withAlphaComponent(isHovered ? 0.55 : 0.16),
                lineWidth: isHovered ? 1.2 : 1,
                in: ctx
            )
        }
    }

    /// 译文模式：采样底色柔和盖住原文，高对比文字画回原位置。
    private func drawTranslationBlocks(in ctx: CGContext) {
        for block in blocks {
            let rect = viewRect(for: block.pixelRect).insetBy(dx: -0.75, dy: -0.75)
            guard rect.width > 1.5, rect.height > 1.5 else { continue }
            let radius = min(5, max(1.5, min(rect.width, rect.height) * 0.16))

            // 圆角铺底：比原文字框略外扩不到 1pt，既盖住描边毛边又不留下补丁感。
            AnShotTheme.fillRoundedRect(
                rect,
                radius: radius,
                color: Self.nsColor(block.backgroundColor),
                in: ctx
            )

            let text = block.displayText(preferTranslation: true)
            let inset = max(1, min(3, rect.height * 0.07))
            drawText(
                text,
                in: rect.insetBy(dx: inset, dy: inset * 0.6),
                color: Self.nsColor(block.foregroundColor),
                pixelFontSize: block.fontSize,
                vertical: block.orientation == .vertical && !block.needsReflow && text.count <= 8
            )
        }
    }

    /// 自适应字号绘制：先按推荐字号，放不下再逐档缩小，绝不溢出色块。
    private func drawText(
        _ text: String,
        in rect: CGRect,
        color: NSColor,
        pixelFontSize: Double,
        vertical: Bool
    ) {
        guard !text.isEmpty, rect.width > 1, rect.height > 1 else { return }
        let scale = displayScale
        let baseSize = max(6, CGFloat(pixelFontSize) * scale)

        if vertical, text.count > 1, !text.contains("\n") {
            drawVerticalText(text, in: rect, color: color, baseSize: baseSize)
            return
        }

        var fontSize = baseSize
        let minimumSize = max(5, baseSize * 0.48)
        var attributed = Self.attributedText(text, fontSize: fontSize, color: color)
        var measured = attributed.boundingRect(
            with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        while (measured.height > rect.height || measured.width > rect.width + 0.5),
              fontSize > minimumSize {
            fontSize = max(minimumSize, fontSize * 0.93)
            attributed = Self.attributedText(text, fontSize: fontSize, color: color)
            measured = attributed.boundingRect(
                with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
        }

        let drawHeight = min(max(measured.height, fontSize), rect.height)
        let drawRect = CGRect(
            x: rect.minX,
            y: rect.midY - drawHeight / 2,
            width: rect.width,
            height: drawHeight
        )
        attributed.draw(
            with: drawRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        )
    }

    /// 竖排文字：逐字沿纵向堆叠，列宽即字号上限。
    private func drawVerticalText(_ text: String, in rect: CGRect, color: NSColor, baseSize: CGFloat) {
        let characters = Array(text)
        guard !characters.isEmpty else { return }
        let cellHeight = rect.height / CGFloat(characters.count)
        let fontSize = min(baseSize, rect.width * 0.92, cellHeight * 0.92)
        guard fontSize >= 4 else { return }

        for (index, character) in characters.enumerated() {
            let attributed = Self.attributedText(String(character), fontSize: fontSize, color: color)
            let size = attributed.size()
            attributed.draw(at: CGPoint(
                x: rect.midX - size.width / 2,
                y: rect.minY + cellHeight * CGFloat(index) + (cellHeight - size.height) / 2
            ))
        }
    }

    /// 系统强调蓝半透明划词高亮：3.5pt 圆角 + 极细柔边，克制的 26% 透明度。
    private func drawSelection(in ctx: CGContext) {
        for rect in selectionHighlightRects {
            guard rect.width > 0.5, rect.height > 0.5 else { continue }
            AnShotTheme.fillRoundedRect(
                rect,
                radius: 3.5,
                color: NSColor.controlAccentColor.withAlphaComponent(0.26),
                in: ctx
            )
            AnShotTheme.strokeRoundedRect(
                rect,
                radius: 3.5,
                color: NSColor.controlAccentColor.withAlphaComponent(0.18),
                lineWidth: 0.5,
                in: ctx
            )
        }
    }

    private func drawCompareBadge(in imageRect: CGRect, in ctx: CGContext) {
        guard imageRect.width > 80, imageRect.height > 40 else { return }
        let text = "原图"
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ])
        let size = attributed.size()
        let capsuleWidth = ceil(size.width) + 18
        let capsuleHeight: CGFloat = 22
        let capsule = CGRect(
            x: imageRect.maxX - capsuleWidth - 14,
            y: imageRect.minY + 14,
            width: capsuleWidth,
            height: capsuleHeight
        )
        AnShotTheme.fillRoundedRect(
            capsule,
            radius: capsuleHeight / 2,
            color: NSColor.black.withAlphaComponent(0.64),
            in: ctx
        )
        attributed.draw(with: CGRect(
            x: capsule.minX,
            y: capsule.midY - size.height / 2,
            width: capsule.width,
            height: size.height
        ), options: [.usesLineFragmentOrigin])
    }

    // MARK: 选区几何

    private struct SelectionAnchor {
        let order: Int
        let blockIndex: Int
        let fraction: Double
    }

    /// 选区高亮矩形：端点块按字符比例裁剪，中间块整段高亮。
    private var selectionHighlightRects: [CGRect] {
        guard let start = selectionStart, let end = selectionEnd, !blocks.isEmpty else { return [] }
        let order = readingOrder()
        guard !order.isEmpty,
              let startAnchor = resolveAnchor(point: start, order: order),
              let endAnchor = resolveAnchor(point: end, order: order) else {
            return []
        }

        let forward: Bool
        if startAnchor.order != endAnchor.order {
            forward = startAnchor.order < endAnchor.order
        } else {
            forward = startAnchor.fraction <= endAnchor.fraction
        }
        let first = forward ? startAnchor : endAnchor
        let last = forward ? endAnchor : startAnchor

        if first.blockIndex == last.blockIndex {
            return [partialRect(
                for: blocks[first.blockIndex],
                fromFraction: min(first.fraction, last.fraction),
                toFraction: max(first.fraction, last.fraction)
            )]
        }

        var rects: [CGRect] = []
        rects.append(partialRect(
            for: blocks[first.blockIndex],
            fromFraction: first.fraction,
            toFraction: 1
        ))
        if last.order - first.order > 1 {
            for position in (first.order + 1) ..< last.order {
                let block = blocks[order[position]]
                rects.append(viewRect(for: block.pixelRect))
            }
        }
        rects.append(partialRect(
            for: blocks[last.blockIndex],
            fromFraction: 0,
            toFraction: last.fraction
        ))
        return rects
    }

    private func partialRect(
        for block: InPlaceTextOverlayBlock,
        fromFraction: Double,
        toFraction: Double
    ) -> CGRect {
        let rect = viewRect(for: block.pixelRect)
        let start = CGFloat(min(max(fromFraction, 0), 1))
        let end = CGFloat(min(max(toFraction, 0), 1))
        switch block.orientation {
        case .horizontal:
            return CGRect(
                x: rect.minX + rect.width * start,
                y: rect.minY,
                width: rect.width * max(0, end - start),
                height: rect.height
            )
        case .vertical:
            return CGRect(
                x: rect.minX,
                y: rect.minY + rect.height * start,
                width: rect.width,
                height: rect.height * max(0, end - start)
            )
        }
    }

    /// 与布局引擎同构的阅读顺序（先上后下、同行先左后右）。
    private func readingOrder() -> [Int] {
        guard blocks.count > 1 else { return Array(blocks.indices) }
        let sorted = blocks.indices.sorted { lhs, rhs in
            let left = blocks[lhs].pixelRect
            let right = blocks[rhs].pixelRect
            let leftMidY = left.origin.y + left.size.height * 0.5
            let rightMidY = right.origin.y + right.size.height * 0.5
            if leftMidY != rightMidY { return leftMidY < rightMidY }
            if left.origin.x != right.origin.x { return left.origin.x < right.origin.x }
            return lhs < rhs
        }

        struct RowBand {
            let anchor: PixelRect
            var indices: [Int]
        }
        var bands: [RowBand] = []
        for index in sorted {
            let rect = blocks[index].pixelRect
            if let last = bands.indices.last, overlapsVertically(bands[last].anchor, rect) {
                bands[last].indices.append(index)
            } else {
                bands.append(RowBand(anchor: rect, indices: [index]))
            }
        }

        var ordered: [Int] = []
        for band in bands {
            if band.indices.count == 1 {
                ordered.append(band.indices[0])
            } else {
                ordered.append(contentsOf: band.indices.sorted { lhs, rhs in
                    let left = blocks[lhs].pixelRect
                    let right = blocks[rhs].pixelRect
                    if left.origin.x != right.origin.x { return left.origin.x < right.origin.x }
                    if left.origin.y != right.origin.y { return left.origin.y < right.origin.y }
                    return lhs < rhs
                })
            }
        }
        return ordered
    }

    private func overlapsVertically(_ a: PixelRect, _ b: PixelRect) -> Bool {
        let overlap = min(a.origin.y + a.size.height, b.origin.y + b.size.height)
            - max(a.origin.y, b.origin.y)
        return overlap > min(a.size.height, b.size.height) * 0.5
    }

    private func resolveAnchor(point: PixelPoint, order: [Int]) -> SelectionAnchor? {
        guard !order.isEmpty else { return nil }
        var bestPosition = 0
        var bestBlockIndex = order[0]
        var bestDistance = Double.infinity

        for (position, blockIndex) in order.enumerated() {
            let rect = blocks[blockIndex].pixelRect
            let distance = squaredDistance(from: point, to: rect)
            if distance < bestDistance {
                bestDistance = distance
                bestPosition = position
                bestBlockIndex = blockIndex
            }
            if distance == 0 { break }
        }

        let block = blocks[bestBlockIndex]
        let fraction: Double
        switch block.orientation {
        case .horizontal:
            fraction = block.pixelRect.size.width > 0
                ? (point.x - block.pixelRect.origin.x) / block.pixelRect.size.width
                : 0
        case .vertical:
            fraction = block.pixelRect.size.height > 0
                ? (point.y - block.pixelRect.origin.y) / block.pixelRect.size.height
                : 0
        }
        return SelectionAnchor(
            order: bestPosition,
            blockIndex: bestBlockIndex,
            fraction: fraction.isFinite ? min(max(fraction, 0), 1) : 0
        )
    }

    private func squaredDistance(from point: PixelPoint, to rect: PixelRect) -> Double {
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

    // MARK: 文本与颜色工具

    private static func attributedText(
        _ text: String,
        fontSize: CGFloat,
        color: NSColor
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .left
        paragraph.lineSpacing = 0
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }

    private static func nsColor(_ color: RGBAColor) -> NSColor {
        NSColor(
            srgbRed: min(max(color.r, 0), 1),
            green: min(max(color.g, 0), 1),
            blue: min(max(color.b, 0), 1),
            alpha: min(max(color.a, 0), 1)
        )
    }
}

// MARK: - 原位浮窗控制器

/// 原位 OCR / 翻译浮窗。
///
/// 生命周期由 `OverlayController` 持有：识别出现时懒建，用户关闭后
/// 解绑回调并销毁；本类型自身不缓存任何图像。
@MainActor
final class InPlaceOCROverlayWindow: NSObject, NSWindowDelegate {

    /// 原位浮窗的展示模式。
    enum Mode: Int {
        /// 原图 + 淡淡定位框，支持划词复制。
        case original = 0
        /// 译文覆盖原文字位置，支持透视原图。
        case translation = 1
    }

    // MARK: - 回调

    /// 用户关闭浮窗（Esc / ⌘W / 右上角）。控制器据此销毁本窗口。
    var onClose: (() -> Void)?
    /// 复制请求（选中片段优先，否则全文）。
    var onCopyText: ((String) -> Void)?
    /// 请求翻译：`(源语言覆盖 nil=自动, 目标语言 BCP-47)`。
    var onRequestTranslation: ((String?, String) -> Void)?
    /// 顶栏切换目标语种（由控制器持久化并重新翻译）。
    var onTargetLanguageChanged: ((String) -> Void)?
    /// 点击「文本卡片」：无缝切换到经典 `OCRResultPanel`。
    var onSwitchToTextCard: (() -> Void)?

    // MARK: - 静态常量

    /// 目标语种选项（与 OCR 卡片共用 7 语种定义）。
    static let targetLanguages: [(id: String, name: String)] = TranslationLanguage.commonTargetLanguages

    /// 浮窗最小尺寸（三枚模式按钮 + 语种 + 动作按钮在 520pt 内可舒适排布）。
    static let minimumSize = CGSize(width: 520, height: 340)

    /// 工具条与内边距占用的固定高度（标题条隐藏后由内容自己撑起）。
    private static let chromeHeight: CGFloat = 60

    private static let defaultSize = CGSize(width: 760, height: 560)

    // MARK: - 窗口与视图

    private let panel: InPlaceOCRPanel
    private let canvas = InPlaceOCRCanvasView()
    private let contentSurface = AnShotGlassSurfaceView(
        cornerRadius: AnShotTheme.floatingRadius,
        isSecondaryPanel: true
    )

    private var modeControl: InPlaceOCRModeSegmentedControl!
    private var textCardButton: InPlaceOCRToolbarButton!
    private var languagePopUp: NSPopUpButton!
    private var languageContainer: InPlaceOCRPopUpContainer!
    private var copyButton: InPlaceOCRToolbarButton!
    private var compareButton: InPlaceOCRCompareButton!
    private var pinButton: InPlaceOCRToolbarButton!
    private var closeButton: InPlaceOCRToolbarButton!
    private var statusLabel: NSTextField!

    private let loadingOverlay = ThemedSurfaceView(kind: .inset, cornerRadius: AnShotTheme.optionRadius)
    private let loadingSpinner = NSProgressIndicator()
    private let loadingLabel = NSTextField(labelWithString: "")

    // MARK: - 状态

    private var sourceImage: CGImage?
    private var ocrResult: OCRResult?
    private var translationResult: TranslationResult?

    private var isLoading = false
    private var isTranslating = false
    private var loadingMessage = ""
    private var statusText = ""
    private(set) var mode: Mode = .original
    private(set) var isAlwaysOnTop = true

    // MARK: - 初始化

    override init() {
        panel = InPlaceOCRPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: true
        )
        super.init()

        // 通透无红绿灯浮窗：隐藏标题栏与系统按钮，保留原生阴影与自由缩放。
        panel.title = "原位识别"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.minSize = Self.minimumSize
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.appearance = nil
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.delegate = self

        for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(buttonType)?.isHidden = true
        }

        panel.onCloseShortcut = { [weak self] in self?.hide() }
        panel.onCopyShortcut = { [weak self] in self?.copyCurrentText() }

        buildInterface()
        refreshToolbar()
        updateLoadingOverlay()
    }

    // MARK: - 界面构建

    private func buildInterface() {
        contentSurface.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = contentSurface

        // ── 模式分段胶囊 ──────────────────────────────────────
        modeControl = InPlaceOCRModeSegmentedControl(segments: [
            .init(title: "原文", symbolName: "doc.plaintext"),
            .init(title: "译文", symbolName: "character.book.closed"),
        ])
        modeControl.toolTip = "原文：在图上拖拽划词；译文：原位覆盖并可对比原图"
        modeControl.onSelectionChanged = { [weak self] index in
            guard let self else { return }
            if index == 0 {
                self.handleOriginalMode()
            } else {
                self.handleTranslationMode()
            }
        }

        textCardButton = InPlaceOCRToolbarButton(
            title: "文本卡片",
            symbolName: "rectangle.grid.1x2",
            target: self,
            action: #selector(handleShowTextCard)
        )
        textCardButton.toolTip = "切换到可编辑的文本卡片窗"

        // ── 语种 / 动作按钮 ───────────────────────────────────
        languagePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        languagePopUp.addItems(withTitles: Self.targetLanguages.map(\.name))
        languagePopUp.target = self
        languagePopUp.action = #selector(handleTargetLanguageChanged)
        languagePopUp.toolTip = "翻译目标语言"
        languageContainer = InPlaceOCRPopUpContainer(
            popUp: languagePopUp,
            leadingSymbol: "globe",
            minWidth: 84
        )

        copyButton = InPlaceOCRToolbarButton(
            title: "",
            symbolName: "doc.on.doc",
            target: self,
            action: #selector(handleCopy)
        )
        copyButton.toolTip = "复制选中片段；未划词时复制全文（⌘C / ↩）"
        copyButton.setAccessibilityLabel("复制")

        compareButton = InPlaceOCRCompareButton()
        compareButton.setAccessibilityLabel("对比原图")
        compareButton.onComparingChanged = { [weak self] comparing in
            guard let self else { return }
            self.canvas.isComparingOriginal = comparing
            self.refreshToolbar()
        }

        pinButton = InPlaceOCRToolbarButton(
            title: "",
            symbolName: "pin.fill",
            target: self,
            action: #selector(handleTogglePin)
        )
        pinButton.toolTip = "置顶（点击取消置顶）"
        pinButton.setAccessibilityLabel("置顶")

        closeButton = InPlaceOCRToolbarButton(
            title: "",
            symbolName: "xmark",
            target: self,
            action: #selector(handleClose)
        )
        closeButton.toolTip = "关闭（Esc / ⌘W）"
        closeButton.setAccessibilityLabel("关闭")

        statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.isHidden = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let toolbar = NSStackView(views: [
            modeControl,
            textCardButton,
            statusLabel,
            spacer,
            languageContainer,
            copyButton,
            compareButton,
            pinButton,
            closeButton,
        ])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 6
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        // ── 画布 ──────────────────────────────────────────────
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.onSelectionChanged = { [weak self] in
            self?.refreshToolbar()
        }

        // ── 加载 / 翻译中胶囊 ─────────────────────────────────
        loadingOverlay.translatesAutoresizingMaskIntoConstraints = false
        loadingOverlay.isHidden = true

        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .small
        loadingSpinner.isIndeterminate = true
        loadingSpinner.translatesAutoresizingMaskIntoConstraints = false

        loadingLabel.font = .systemFont(ofSize: 12, weight: .medium)
        loadingLabel.textColor = .secondaryLabelColor
        loadingLabel.lineBreakMode = .byTruncatingTail

        let loadingStack = NSStackView(views: [loadingSpinner, loadingLabel])
        loadingStack.orientation = .horizontal
        loadingStack.alignment = .centerY
        loadingStack.spacing = 8
        loadingStack.translatesAutoresizingMaskIntoConstraints = false
        loadingOverlay.addSubview(loadingStack)

        contentSurface.addSubview(toolbar)
        contentSurface.addSubview(canvas)
        contentSurface.addSubview(loadingOverlay)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: contentSurface.topAnchor, constant: 10),
            toolbar.leadingAnchor.constraint(equalTo: contentSurface.leadingAnchor, constant: 14),
            toolbar.trailingAnchor.constraint(equalTo: contentSurface.trailingAnchor, constant: -14),
            toolbar.heightAnchor.constraint(equalToConstant: 34),

            canvas.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 8),
            canvas.leadingAnchor.constraint(equalTo: contentSurface.leadingAnchor, constant: 12),
            canvas.trailingAnchor.constraint(equalTo: contentSurface.trailingAnchor, constant: -12),
            canvas.bottomAnchor.constraint(equalTo: contentSurface.bottomAnchor, constant: -12),

            loadingOverlay.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            loadingOverlay.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),

            loadingStack.topAnchor.constraint(equalTo: loadingOverlay.topAnchor, constant: 8),
            loadingStack.bottomAnchor.constraint(equalTo: loadingOverlay.bottomAnchor, constant: -8),
            loadingStack.leadingAnchor.constraint(equalTo: loadingOverlay.leadingAnchor, constant: 14),
            loadingStack.trailingAnchor.constraint(equalTo: loadingOverlay.trailingAnchor, constant: -16),
        ])
    }

    // MARK: - 只读状态（对外及单测契约）

    var isVisible: Bool { panel.isVisible }

    /// 当前 OCR 结果（切到文本卡片时由控制器取走）。
    var currentOCRResultForTransfer: OCRResult? { ocrResult }

    /// 当前译文（切到文本卡片时随结果一起带走，避免用户再等一次翻译）。
    var currentTranslationResultForTransfer: TranslationResult? { translationResult }

    /// 供控制器翻译任务使用的行数组（顺序与包围盒一一对应）。
    func linesForTranslation() -> [OCRTextLine] {
        ocrResult?.lines ?? []
    }

    /// 当前目标语种。
    var selectedTargetLanguage: String {
        let index = languagePopUp.indexOfSelectedItem
        guard index >= 0, index < Self.targetLanguages.count else {
            return Self.targetLanguages[0].id
        }
        return Self.targetLanguages[index].id
    }

    /// 同步外部持久化的目标语种（不触发翻译）。
    func applyTargetLanguage(_ identifier: String) {
        guard let index = Self.targetLanguages.firstIndex(where: {
            $0.id.caseInsensitiveCompare(identifier) == .orderedSame
                || TranslationLanguage.isSameLanguage($0.id, identifier)
        }) else { return }
        languagePopUp.selectItem(at: index)
    }

    /// 切换置顶状态。
    func setAlwaysOnTop(_ alwaysOnTop: Bool) {
        isAlwaysOnTop = alwaysOnTop
        panel.level = alwaysOnTop ? .floating : .normal
        refreshToolbar()
    }

    // MARK: - 展示入口

    /// 识别中：立即展示原图与加载态（不阻塞用户先看清截了什么）。
    func showLoading(
        sourceImage: CGImage,
        near anchorScreenRect: CGRect,
        message: String = "正在识别文字…"
    ) {
        self.sourceImage = sourceImage
        ocrResult = nil
        translationResult = nil
        isLoading = true
        isTranslating = false
        loadingMessage = message
        statusText = ""
        mode = .original
        compareButton.isLatched = false
        canvas.isComparingOriginal = false
        canvas.mode = .original
        canvas.update(
            image: sourceImage,
            blocks: [],
            pixelSize: Self.pixelSize(of: sourceImage)
        )
        refreshToolbar()
        updateLoadingOverlay()
        present(near: anchorScreenRect)
    }

    /// 识别完成：渲染精简定位框与原图。
    func show(result: OCRResult, sourceImage: CGImage?, near anchorScreenRect: CGRect) {
        self.sourceImage = sourceImage
        self.ocrResult = result
        translationResult = nil
        isLoading = false
        isTranslating = false
        mode = .original
        statusText = Self.summary(for: result)
        compareButton.isLatched = false
        canvas.isComparingOriginal = false
        canvas.mode = .original
        rebuildBlocks()
        refreshToolbar()
        updateLoadingOverlay()
        present(near: anchorScreenRect)
    }

    /// 翻译完成：原位刷新译文块并切到译文模式。
    func showTranslation(_ result: TranslationResult, diagnosticMessage: String? = nil) {
        translationResult = result
        isLoading = false
        isTranslating = false

        let detail = diagnosticMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEntirelyUntranslated {
            mode = .original
            if let detail, !detail.isEmpty {
                statusText = "翻译失败：\(detail)"
            } else {
                statusText = "翻译不可用，已保留原文"
            }
        } else {
            mode = .translation
            if result.isPartiallyTranslated {
                statusText = "已译 \(result.translatedCount)/\(result.segments.count) 行 · 部分保留原文"
            } else {
                statusText = "已译 \(result.translatedCount) 行"
            }
        }

        canvas.mode = mode
        rebuildBlocks()
        refreshToolbar()
        updateLoadingOverlay()
    }

    /// 翻译不可用：回到原文模式并给出可读原因，绝不留空白覆盖块。
    func showTranslationUnavailable(_ availability: TranslationAvailability) {
        translationResult = nil
        isTranslating = false
        isLoading = false
        mode = .original
        statusText = availability.explanation
        canvas.mode = .original
        rebuildBlocks()
        refreshToolbar()
        updateLoadingOverlay()
    }

    /// 翻译开关：展示转圈并把状态写进工具条。
    func setTranslating(_ translating: Bool) {
        isTranslating = translating
        if translating {
            isLoading = false
            statusText = "正在翻译…"
            mode = .original
            canvas.mode = .original
        }
        refreshToolbar()
        updateLoadingOverlay()
    }

    // MARK: - 复制

    /// 当前应复制的文本：划词片段优先，否则全文（译文模式取译文）。
    var currentCopyText: String {
        let selected = canvas.selectedText
        if !selected.isEmpty { return selected }
        return fullDisplayText
    }

    /// 执行复制（⌘C / Enter / 顶栏按钮共用）。
    @discardableResult
    func copyCurrentText() -> String {
        let text = currentCopyText
        guard !text.isEmpty else {
            NSSound.beep()
            return ""
        }
        onCopyText?(text)
        copyButton.flashCopiedFeedback()
        return text
    }

    private var fullDisplayText: String {
        if mode == .translation,
           let translation = translationResult,
           !translation.isEntirelyUntranslated {
            return translation.segments.map(\.displayText).joined(separator: "\n")
        }
        return ocrResult?.plainText ?? ""
    }

    // MARK: - 展示定位

    /// 计算不越出屏幕安全区的浮窗落点（纯函数，便于单测断言）。
    static func preferredFrame(
        near anchorScreenRect: CGRect,
        imagePixelSize: PixelSize,
        visibleFrame: CGRect
    ) -> CGRect {
        let padding: CGFloat = 20
        let maxWidth = max(360, visibleFrame.width - padding * 2)
        let maxHeight = max(260, visibleFrame.height - padding * 2)

        let pixelWidth = imagePixelSize.width > 0 ? imagePixelSize.width : 760
        let pixelHeight = imagePixelSize.height > 0 ? imagePixelSize.height : 480
        let canvasMaxWidth = max(320, maxWidth - 24)
        let canvasMaxHeight = max(200, maxHeight - chromeHeight)
        let fitScale = min(canvasMaxWidth / pixelWidth, canvasMaxHeight / pixelHeight)
        // 小图允许适度放大（最多 2×），避免出现巴掌大的浮窗；大图只缩不放。
        let scale = max(0.05, min(fitScale, 2))

        let canvasWidth = min(canvasMaxWidth, max(360, pixelWidth * scale))
        let canvasHeight = min(canvasMaxHeight, max(220, pixelHeight * scale))
        // 宽度两侧各 12pt、高度 10 + 30 + 8 + 12 = 60pt，都已计入 `chromeHeight`。
        let width = min(maxWidth, max(minimumSize.width, canvasWidth + 24))
        let height = min(maxHeight, max(minimumSize.height, canvasHeight + chromeHeight))

        var originX = anchorScreenRect.midX - width / 2
        var originY = anchorScreenRect.midY - height / 2
        originX = min(max(originX, visibleFrame.minX + padding), max(visibleFrame.minX + padding, visibleFrame.maxX - width - padding))
        originY = min(max(originY, visibleFrame.minY + padding), max(visibleFrame.minY + padding, visibleFrame.maxY - height - padding))
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    private func present(near anchorScreenRect: CGRect) {
        guard !panel.isVisible else {
            // 已经可见时只是刷新内容：绝不重放入场动画，避免闪一下。
            panel.orderFrontRegardless()
            panel.makeKey()
            return
        }

        let screen = NSScreen.screens.first { $0.frame.intersects(anchorScreenRect) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = Self.preferredFrame(
            near: anchorScreenRect,
            imagePixelSize: effectivePixelSize,
            visibleFrame: visible
        )
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        panel.makeKey()

        // 首次呈现：0.20s Apple snappy 微上浮 6pt + 淡入。
        // 动画落在内容图层上，不持有窗口；减弱动态效果时瞬时呈现。
        InPlaceOCRMotion.playEntrance(on: contentSurface, offsetY: 6, duration: 0.20)
    }

    // MARK: - 关闭与销毁

    /// 用户主动关闭：收束入场动画、收起窗口并通知控制器销毁。
    func hide() {
        resetEntranceAnimation()
        panel.orderOut(nil)
        onClose?()
    }

    /// 立刻撤掉入场动画（`discard()` / `hide()` 时调用，绝不留悬空动画）。
    private func resetEntranceAnimation() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentSurface.layer?.removeAnimation(forKey: "inPlaceOCREntrance")
        contentSurface.layer?.opacity = 1
        contentSurface.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    func windowWillClose(_ notification: Notification) {
        hide()
    }

    /// 彻底销毁：解绑闭包、清空图像与结果、关闭窗口。
    func discard() {
        onClose = nil
        onCopyText = nil
        onRequestTranslation = nil
        onTargetLanguageChanged = nil
        onSwitchToTextCard = nil
        panel.onCloseShortcut = nil
        panel.onCopyShortcut = nil
        panel.delegate = nil

        resetEntranceAnimation()
        compareButton.resetFeedbackForDiscard()
        copyButton.resetFeedback()
        loadingSpinner.stopAnimation(nil)

        canvas.onSelectionChanged = nil
        canvas.releaseResources()
        sourceImage = nil
        ocrResult = nil
        translationResult = nil
        loadingLabel.stringValue = ""

        panel.orderOut(nil)
        panel.close()
    }

    // MARK: - 内部刷新

    private var effectivePixelSize: PixelSize {
        if let result = ocrResult,
           result.imagePixelSize.width > 0,
           result.imagePixelSize.height > 0 {
            return result.imagePixelSize
        }
        if let image = sourceImage {
            return Self.pixelSize(of: image)
        }
        return .zero
    }

    private static func pixelSize(of image: CGImage?) -> PixelSize {
        guard let image else { return .zero }
        return PixelSize(width: Double(image.width), height: Double(image.height))
    }

    private func rebuildBlocks() {
        guard let result = ocrResult else {
            canvas.update(image: sourceImage, blocks: [], pixelSize: effectivePixelSize)
            return
        }
        let translations: [String?]? = translationResult.map { translation in
            result.lines.indices.map { index in
                index < translation.segments.count
                    ? translation.segments[index].translatedText
                    : nil
            }
        }
        let blocks = InPlaceOCRLayoutEngine.buildBlocks(
            from: result.lines,
            translations: translations,
            image: sourceImage,
            imagePixelSize: effectivePixelSize
        )
        canvas.update(image: sourceImage, blocks: blocks, pixelSize: effectivePixelSize)
    }

    private func refreshToolbar() {
        modeControl.setSelectedIndex(mode == .translation ? 1 : 0, animated: true)
        modeControl.setSegmentEnabled(true, at: 0)
        modeControl.setSegmentEnabled(!isTranslating, at: 1)
        textCardButton.isEnabled = (ocrResult != nil)

        languageContainer.isHidden = (ocrResult == nil)
        languagePopUp.isEnabled = (ocrResult != nil)

        copyButton.isEnabled = !currentCopyText.isEmpty
        // 「对比原图」只在译文覆盖时才有意义：原文模式下原图本就完整可见。
        compareButton.isEnabled = (mode == .translation)
        compareButton.toolTip = mode == .translation
            ? "按住查看原图，点击保持对比（再点恢复）"
            : "切换到译文模式后可对比原图"

        pinButton.isActiveState = isAlwaysOnTop
        pinButton.setSymbolName(isAlwaysOnTop ? "pin.fill" : "pin")
        pinButton.toolTip = isAlwaysOnTop ? "已置顶（点击取消置顶）" : "未置顶（点击置顶）"

        statusLabel.stringValue = statusText
        statusLabel.isHidden = statusText.isEmpty
    }

    private func updateLoadingOverlay() {
        let active = isLoading || isTranslating
        loadingOverlay.isHidden = !active
        guard active else {
            loadingSpinner.stopAnimation(nil)
            return
        }
        loadingLabel.stringValue = isLoading ? loadingMessage : "正在翻译…"
        loadingSpinner.startAnimation(nil)
    }

    private static func summary(for result: OCRResult) -> String {
        let lineCount = result.lines.count
        let barcodeCount = result.barcodes.count
        if lineCount == 0 && barcodeCount == 0 {
            return "未识别到文字或二维码"
        }
        var parts: [String] = []
        if lineCount > 0 { parts.append("\(lineCount) 行文字") }
        if barcodeCount > 0 { parts.append("\(barcodeCount) 个码") }
        return parts.joined(separator: " · ")
    }

    // MARK: - 动作

    @objc private func handleOriginalMode() {
        guard ocrResult != nil else {
            refreshToolbar()
            return
        }
        mode = .original
        canvas.mode = .original
        compareButton.isLatched = false
        canvas.isComparingOriginal = false
        refreshToolbar()
    }

    @objc private func handleTranslationMode() {
        guard let result = ocrResult, !result.lines.isEmpty else {
            NSSound.beep()
            // 没有可译内容：让指示块滑回真实模式，不留「选中却无译文」的假象。
            refreshToolbar()
            return
        }
        if let translation = translationResult, !translation.isEntirelyUntranslated {
            mode = .translation
            canvas.mode = .translation
            refreshToolbar()
            return
        }
        guard !isTranslating else {
            refreshToolbar()
            return
        }
        // 没有可展示的译文：保持原文模式，以加载态等待控制器返回。
        statusText = "正在翻译…"
        mode = .original
        canvas.mode = .original
        refreshToolbar()
        onRequestTranslation?(nil, selectedTargetLanguage)
    }

    @objc private func handleShowTextCard() {
        guard ocrResult != nil else {
            NSSound.beep()
            return
        }
        onSwitchToTextCard?()
    }

    @objc private func handleTargetLanguageChanged() {
        let target = selectedTargetLanguage
        // 语言对已变：旧译文与旧覆盖块立即作废，绝不出现「下拉是日语、画布还是旧译文」。
        translationResult = nil
        mode = .original
        statusText = "正在翻译…"
        canvas.mode = .original
        rebuildBlocks()
        refreshToolbar()
        onTargetLanguageChanged?(target)
    }

    @objc private func handleCopy() {
        copyCurrentText()
    }

    @objc private func handleTogglePin() {
        setAlwaysOnTop(!isAlwaysOnTop)
    }

    @objc private func handleClose() {
        hide()
    }

    // MARK: - 诊断与单测契约

    var windowForDiagnostics: NSWindow { panel }

    var debugModeForTesting: Mode { mode }
    var debugBlocksForTesting: [InPlaceTextOverlayBlock] { canvas.blocksForTesting }
    var debugSelectedTextForTesting: String { canvas.selectedText }
    var debugCurrentCopyTextForTesting: String { currentCopyText }
    var debugHasTranslationForTesting: Bool { translationResult != nil }
    var debugIsComparingOriginalForTesting: Bool { canvas.isComparingOriginal }
    var debugStatusTextForTesting: String { statusText }
    var debugIsAlwaysOnTopForTesting: Bool { isAlwaysOnTop }
    var debugModeSegmentIndexForTesting: Int { modeControl.selectedIndexForTesting }
    var debugCopyFeedbackActiveForTesting: Bool { copyButton.isShowingSuccessForTesting }
    var debugTranslationSegmentEnabledForTesting: Bool {
        modeControl.isSegmentEnabledForTesting(at: 1)
    }

    /// 测试入口：按像素坐标模拟一次划词（与鼠标拖拽走同一套引擎）。
    func setSelectionForTesting(fromPixels start: PixelPoint, toPixels end: PixelPoint) {
        canvas.setSelection(startPixel: start, endPixel: end)
    }

    /// 测试入口：清除划词。
    func clearSelectionForTesting() {
        canvas.clearSelection()
    }

    /// 测试入口：直接切换「对比原图」保持态。
    func setComparingOriginalForTesting(_ comparing: Bool) {
        canvas.isComparingOriginal = comparing
        compareButton.setLatchedForTesting(comparing)
        refreshToolbar()
    }
}

// MARK: - 对比按钮的测试辅助

private extension InPlaceOCRCompareButton {
    /// 测试辅助：同步保持态与高亮显示态。
    func setLatchedForTesting(_ latched: Bool) {
        isLatched = latched
        if isComparing != latched {
            isComparing = latched
        }
        needsDisplay = true
    }

    /// `discard()` 时复位按压 / 保持状态；按钮本身随后随窗口释放。
    func resetFeedbackForDiscard() {
        onComparingChanged = nil
        if isComparing {
            isComparing = false
        }
        isLatched = false
        needsDisplay = true
    }
}
