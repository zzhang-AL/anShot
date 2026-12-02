//
//  StudioControls.swift
//  AnShotUI
//
//  录屏准备浮岛与演播室工作台统一的原生自绘精工控件库：
//  彻底替代突兀的系统老式复选框、灰底 NSPopUpButton、厚重 NSSegmentedControl、
//  传统 NSSlider 与双框 NSColorWell，保持浅/深色自适应、首击直触与微交互阻尼手感。
//

import AnShotCore
import AppKit
import Foundation

// MARK: - 1. 滑动胶囊分段控制器（替代原生 NSSegmentedControl）

@MainActor
final class StudioSegmentedControl: NSView {

    struct Item {
        let title: String
        let symbol: String?

        init(_ title: String, symbol: String? = nil) {
            self.title = title
            self.symbol = symbol
        }
    }

    var onSelectionChanged: ((Int) -> Void)?

    private(set) var items: [Item] = []
    private(set) var selectedIndex: Int = 0
    private var hoveredIndex: Int? {
        didSet {
            if oldValue != hoveredIndex {
                labelsOverlay.needsDisplay = true
            }
        }
    }
    private let thumbLayer = CALayer()
    private let labelsOverlay = SegmentLabelsOverlayView()
    private let useGlassStyle: Bool
    private let fontSize: CGFloat

    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.45
            labelsOverlay.needsDisplay = true
        }
    }

    init(items: [Item], selectedIndex: Int = 0, height: CGFloat = 28, fontSize: CGFloat = 11.5, useGlassStyle: Bool = false) {
        self.items = items
        self.selectedIndex = max(0, min(max(0, items.count - 1), selectedIndex))
        self.useGlassStyle = useGlassStyle
        self.fontSize = fontSize
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: height))
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.cornerRadius = height * 0.28 + 2

        thumbLayer.masksToBounds = false
        thumbLayer.zPosition = 1
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.14
        thumbLayer.shadowRadius = 2.5
        thumbLayer.shadowOffset = CGSize(width: 0, height: -0.8)
        layer?.addSublayer(thumbLayer)

        // 独立前景文字/图标层叠加在 thumbLayer 之上（显式 layer + zPosition 双保险），
        // 彻底避免 Core Animation 子层遮盖宿主 NSView.draw() 导致选中项变成空白白块。
        labelsOverlay.wantsLayer = true
        labelsOverlay.layer?.zPosition = 10
        labelsOverlay.translatesAutoresizingMaskIntoConstraints = false
        labelsOverlay.drawHandler = { [weak self] ctx, rect in
            self?.drawSegmentLabels(in: ctx, bounds: rect)
        }
        addSubview(labelsOverlay)
        NSLayoutConstraint.activate([
            labelsOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            labelsOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            labelsOverlay.topAnchor.constraint(equalTo: topAnchor),
            labelsOverlay.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setSelectedIndex(_ index: Int, animated: Bool = true) {
        guard !items.isEmpty else { return }
        let clamped = max(0, min(items.count - 1, index))
        guard clamped != selectedIndex else {
            layoutThumb(animated: false)
            labelsOverlay.needsDisplay = true
            return
        }
        selectedIndex = clamped
        layoutThumb(animated: animated)
        labelsOverlay.needsDisplay = true
    }

    override func layout() {
        super.layout()
        layoutThumb(animated: false)
        labelsOverlay.needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        guard isEnabled else { return }
        let idx = segmentIndex(at: convert(event.locationInWindow, from: nil))
        if idx != hoveredIndex {
            hoveredIndex = idx
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil {
            hoveredIndex = nil
        }
    }

    override func resetCursorRects() {
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        guard let idx = segmentIndex(at: pt), idx != selectedIndex else { return }
        selectedIndex = idx
        layoutThumb(animated: true)
        labelsOverlay.needsDisplay = true
        onSelectionChanged?(idx)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        labelsOverlay.needsDisplay = true
    }

    private func segmentIndex(at point: CGPoint) -> Int? {
        guard !items.isEmpty, bounds.width > 4, bounds.contains(point) else { return nil }
        let segW = bounds.width / CGFloat(items.count)
        return max(0, min(items.count - 1, Int(floor(point.x / segW))))
    }

    private func thumbFrame(for index: Int) -> CGRect {
        guard !items.isEmpty else { return .zero }
        let inset: CGFloat = 2.5
        let segW = (bounds.width - inset * 2) / CGFloat(items.count)
        return CGRect(
            x: inset + CGFloat(index) * segW,
            y: inset,
            width: max(4, segW),
            height: max(4, bounds.height - inset * 2)
        )
    }

    private func updateColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if useGlassStyle {
                let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
                layer?.backgroundColor = palette.controlFill.withAlphaComponent(isDark ? 0.24 : 0.14).cgColor
                thumbLayer.backgroundColor = isDark
                    ? NSColor(white: 1.0, alpha: 0.22).cgColor
                    : NSColor.white.withAlphaComponent(0.94).cgColor
                thumbLayer.borderWidth = 0.5
                thumbLayer.borderColor = NSColor.white.withAlphaComponent(isDark ? 0.18 : 0.70).cgColor
            } else {
                layer?.backgroundColor = AnShotTheme.insetBackground.cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = AnShotTheme.cardBorder.cgColor
                thumbLayer.backgroundColor = isDark
                    ? NSColor(white: 0.26, alpha: 1.0).cgColor
                    : NSColor.white.cgColor
                thumbLayer.borderWidth = 0.5
                thumbLayer.borderColor = (isDark ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.08)).cgColor
            }
            thumbLayer.shadowOpacity = isDark ? 0.28 : 0.12
        }
    }

    private func layoutThumb(animated: Bool) {
        updateColors()
        let target = thumbFrame(for: selectedIndex)
        let radius = max(5, target.height * 0.28)
        layer?.cornerRadius = radius + 2
        thumbLayer.cornerRadius = radius

        if animated && !AnShotMotion.prefersReducedMotion && bounds.width > 10 {
            let spring = CASpringAnimation(keyPath: "position")
            spring.fromValue = thumbLayer.position
            spring.toValue = CGPoint(x: target.midX, y: target.midY)
            spring.stiffness = 380
            spring.damping = 34
            spring.mass = 0.9
            spring.duration = spring.settlingDuration

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbLayer.frame = target
            CATransaction.commit()
            thumbLayer.add(spring, forKey: "studioSegmentSlide")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbLayer.frame = target
            CATransaction.commit()
        }
    }

    private func drawSegmentLabels(in ctx: CGContext, bounds: NSRect) {
        guard !items.isEmpty else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let inset: CGFloat = 2.5
        let segW = (bounds.width - inset * 2) / CGFloat(items.count)

        for (i, item) in items.enumerated() {
            let rect = CGRect(x: inset + CGFloat(i) * segW, y: inset, width: segW, height: bounds.height - inset * 2)
            let isSelected = (i == selectedIndex)
            let isHovered = (i == hoveredIndex && !isSelected)

            if isHovered {
                let hoverColor = isDark ? NSColor(white: 1, alpha: 0.06) : NSColor(white: 0, alpha: 0.04)
                AnShotTheme.fillRoundedRect(rect.insetBy(dx: 1, dy: 0.5), radius: max(4, rect.height * 0.26), color: hoverColor, in: ctx)
            }

            let fg: NSColor
            if isSelected {
                fg = isDark ? .white : NSColor(white: 0.10, alpha: 1.0)
            } else if isHovered {
                fg = .labelColor
            } else {
                fg = .secondaryLabelColor
            }

            let attr = NSAttributedString(string: item.title, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: isSelected ? .semibold : .medium),
                .foregroundColor: fg
            ])
            let textSize = attr.size()

            if let sym = item.symbol,
               let img = NSImage(systemSymbolName: sym, accessibilityDescription: item.title)?
                .withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: fontSize, weight: isSelected ? .semibold : .medium)
                        .applying(.init(paletteColors: [fg]))
                ) {
                let iconSize = img.size
                let gap: CGFloat = 4
                let totalW = iconSize.width + gap + textSize.width
                let startX = rect.midX - totalW * 0.5
                img.draw(in: CGRect(
                    x: startX,
                    y: rect.midY - iconSize.height * 0.5,
                    width: iconSize.width,
                    height: iconSize.height
                ))
                attr.draw(at: CGPoint(
                    x: startX + iconSize.width + gap,
                    y: rect.midY - textSize.height * 0.5
                ))
            } else {
                attr.draw(at: CGPoint(
                    x: rect.midX - textSize.width * 0.5,
                    y: rect.midY - textSize.height * 0.5
                ))
            }
        }
    }

    private final class SegmentLabelsOverlayView: NSView {
        var drawHandler: ((CGContext, NSRect) -> Void)?
        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            drawHandler?(ctx, bounds)
        }
    }
}

// MARK: - 2. 现代圆润拨动开关（替代所有原生 Checkbox）

@MainActor
final class StudioToggleSwitch: NSControl {

    var isOn: Bool = false {
        didSet {
            if oldValue != isOn {
                updateAppearance(animated: window != nil)
            }
        }
    }

    var onToggle: ((Bool) -> Void)?

    private let trackLayer = CALayer()
    private let knobLayer = CALayer()
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

    private static let switchSize = CGSize(width: 32, height: 18)

    init(isOn: Bool = false) {
        self.isOn = isOn
        super.init(frame: NSRect(origin: .zero, size: Self.switchSize))
        wantsLayer = true
        layer?.masksToBounds = false

        trackLayer.cornerRadius = Self.switchSize.height * 0.5
        trackLayer.frame = CGRect(origin: .zero, size: Self.switchSize)
        layer?.addSublayer(trackLayer)

        knobLayer.backgroundColor = NSColor.white.cgColor
        knobLayer.cornerRadius = 7
        knobLayer.shadowColor = NSColor.black.cgColor
        knobLayer.shadowOpacity = 0.22
        knobLayer.shadowRadius = 2.0
        knobLayer.shadowOffset = CGSize(width: 0, height: -0.8)
        layer?.addSublayer(knobLayer)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.switchSize.width),
            heightAnchor.constraint(equalToConstant: Self.switchSize.height)
        ])
        updateAppearance(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var intrinsicContentSize: NSSize { Self.switchSize }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        toggle()
    }

    func toggle() {
        guard isEnabled else { return }
        isOn.toggle()
        onToggle?(isOn)
        if let action {
            sendAction(action, to: target)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance(animated: false)
    }

    private func updateAppearance(animated: Bool) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let knobDiameter: CGFloat = 14
        let pad: CGFloat = 2
        let knobX: CGFloat = isOn ? (Self.switchSize.width - knobDiameter - pad) : pad
        let targetKnob = CGRect(x: knobX, y: pad, width: knobDiameter, height: knobDiameter)

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let trackColor: NSColor
            if isOn {
                trackColor = AnShotTheme.accent
            } else {
                trackColor = isDark
                    ? NSColor(white: 1.0, alpha: 0.18)
                    : NSColor(white: 0.0, alpha: 0.16)
            }
            if animated && !AnShotMotion.prefersReducedMotion {
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.18)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
                trackLayer.backgroundColor = trackColor.cgColor
                knobLayer.frame = targetKnob
                CATransaction.commit()
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                trackLayer.backgroundColor = trackColor.cgColor
                knobLayer.frame = targetKnob
                CATransaction.commit()
            }
        }
        alphaValue = isEnabled ? 1.0 : 0.45
    }
}

/// 整行可点击的拨动开关行（左标题 + 右现代拨动开关）。
@MainActor
final class StudioToggleRow: NSView {

    let toggleSwitch: StudioToggleSwitch
    private let titleLabel: NSTextField
    private let subtitleLabel: NSTextField?
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

    var onToggle: ((Bool) -> Void)?

    var isOn: Bool {
        get { toggleSwitch.isOn }
        set { toggleSwitch.isOn = newValue }
    }

    var isEnabled: Bool {
        get { toggleSwitch.isEnabled }
        set {
            toggleSwitch.isEnabled = newValue
            titleLabel.alphaValue = newValue ? 1.0 : 0.48
            subtitleLabel?.alphaValue = newValue ? 0.85 : 0.38
        }
    }

    init(title: String, subtitle: String? = nil, isOn: Bool = false, fontSize: CGFloat = 12) {
        self.toggleSwitch = StudioToggleSwitch(isOn: isOn)
        self.titleLabel = NSTextField(labelWithString: title)
        self.subtitleLabel = subtitle.map { NSTextField(labelWithString: $0) }
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: fontSize, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1.5
        textStack.addArrangedSubview(titleLabel)
        if let sub = subtitleLabel {
            sub.font = .systemFont(ofSize: 10.5)
            sub.textColor = .secondaryLabelColor
            sub.lineBreakMode = .byTruncatingTail
            textStack.addArrangedSubview(sub)
        }
        textStack.translatesAutoresizingMaskIntoConstraints = false

        toggleSwitch.onToggle = { [weak self] value in
            self?.onToggle?(value)
        }

        addSubview(textStack)
        addSubview(toggleSwitch)

        let minH: CGFloat = subtitle == nil ? 26 : 36
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: minH),
            textStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: toggleSwitch.leadingAnchor, constant: -10),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            toggleSwitch.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            toggleSwitch.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        toggleSwitch.toggle()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered && isEnabled, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let bg = isDark ? NSColor(white: 1, alpha: 0.055) : NSColor(white: 0, alpha: 0.04)
        AnShotTheme.fillRoundedRect(bounds, radius: 7, color: bg, in: ctx)
    }
}

// MARK: - 3. 极简细轨滑块（替代原生 NSSlider，支持双击复位）

@MainActor
final class StudioSlider: NSView {

    var minValue: Double
    var maxValue: Double
    var defaultValue: Double?

    var doubleValue: Double {
        didSet {
            let clamped = min(maxValue, max(minValue, doubleValue))
            if clamped != doubleValue { doubleValue = clamped }
            if oldValue != doubleValue { needsDisplay = true }
        }
    }

    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.42
            needsDisplay = true
        }
    }

    var onBeginDrag: (() -> Void)?
    var onValueChanged: ((Double) -> Void)?
    var onEndDrag: (() -> Void)?

    private var isDragging = false { didSet { if oldValue != isDragging { needsDisplay = true } } }
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

    init(minValue: Double, maxValue: Double, value: Double, defaultValue: Double? = nil) {
        self.minValue = minValue
        self.maxValue = max(minValue + 1e-6, maxValue)
        self.doubleValue = min(max(minValue, value), maxValue)
        self.defaultValue = defaultValue
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 20).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        if event.clickCount == 2, let def = defaultValue {
            onBeginDrag?()
            doubleValue = def
            onValueChanged?(doubleValue)
            onEndDrag?()
            return
        }
        onBeginDrag?()
        isDragging = true
        updateValue(for: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, isDragging else { return }
        updateValue(for: event)
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = isDragging
        isDragging = false
        if wasDragging {
            onEndDrag?()
        }
    }

    private func updateValue(for event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let pad: CGFloat = 7
        let usable = max(1, bounds.width - pad * 2)
        let ratio = Double(min(1, max(0, (pt.x - pad) / usable)))
        let next = minValue + (maxValue - minValue) * ratio
        if abs(next - doubleValue) > 1e-6 {
            doubleValue = next
            onValueChanged?(doubleValue)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let pad: CGFloat = 7
        let trackH: CGFloat = 4
        let trackY = bounds.midY - trackH * 0.5
        let trackW = max(4, bounds.width - pad * 2)

        let fraction = CGFloat((doubleValue - minValue) / max(1e-6, maxValue - minValue))
        let fillW = max(trackH, trackW * fraction)

        // 底轨
        let trackRect = CGRect(x: pad, y: trackY, width: trackW, height: trackH)
        let bgColor = isDark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.11)
        AnShotTheme.fillRoundedRect(trackRect, radius: trackH * 0.5, color: bgColor, in: ctx)

        // 填充段
        if fraction > 0.001 {
            let fillRect = CGRect(x: pad, y: trackY, width: min(trackW, fillW), height: trackH)
            AnShotTheme.fillRoundedRect(fillRect, radius: trackH * 0.5, color: AnShotTheme.accent, in: ctx)
        }

        // 圆润纯白滑钮
        let knobD: CGFloat = (isDragging || isHovered) ? 14 : 12.5
        let knobX = pad + trackW * fraction - knobD * 0.5
        let knobRect = CGRect(x: knobX, y: bounds.midY - knobD * 0.5, width: knobD, height: knobD)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -1),
            blur: isDragging ? 4.5 : 3.0,
            color: NSColor.black.withAlphaComponent(isDark ? 0.45 : 0.25).cgColor
        )
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fillEllipse(in: knobRect)
        ctx.restoreGState()

        ctx.setStrokeColor(NSColor(white: 0, alpha: isDark ? 0.15 : 0.10).cgColor)
        ctx.setLineWidth(0.5)
        ctx.strokeEllipse(in: knobRect)
    }
}

/// 标题 + 等宽数值徽章 + 细轨滑块的组合行。
@MainActor
final class StudioSliderRow: NSView {

    let slider: StudioSlider
    let valueLabel = NSTextField(labelWithString: "")
    private let titleLabel: NSTextField

    var isEnabled: Bool {
        get { slider.isEnabled }
        set {
            slider.isEnabled = newValue
            titleLabel.alphaValue = newValue ? 1.0 : 0.48
            valueLabel.alphaValue = newValue ? 1.0 : 0.45
        }
    }

    init(
        title: String,
        minValue: Double,
        maxValue: Double,
        value: Double,
        defaultValue: Double? = nil
    ) {
        self.titleLabel = NSTextField(labelWithString: title)
        self.slider = StudioSlider(minValue: minValue, maxValue: maxValue, value: value, defaultValue: defaultValue)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        if defaultValue != nil {
            slider.toolTip = "拖动调节「\(title)」，双击还原默认值"
        }

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.alignment = .right

        let header = NSStackView(views: [titleLabel, valueLabel])
        header.orientation = .horizontal
        header.distribution = .equalSpacing
        header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false

        addSubview(header)
        addSubview(slider)

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: topAnchor),

            slider.leadingAnchor.constraint(equalTo: leadingAnchor),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor),
            slider.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            slider.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }
}

// MARK: - 4. 现代胶囊按钮（替代所有原生 bezelStyle = .rounded）

@MainActor
final class StudioPillButton: NSButton {

    enum Style {
        case primary
        case secondary
        case ghost
        case destructive
    }

    private let buttonStyle: Style
    private let symbolName: String?
    private let pillHeight: CGFloat
    private let horizontalPad: CGFloat
    private let cornerRadius: CGFloat
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

    /// 当该按钮作为可选模式/壁纸入口且处于激活态时，显示主题蓝高光边框与浅蓝底色。
    var isSelectedAccent = false {
        didSet { if oldValue != isSelectedAccent { needsDisplay = true } }
    }

    var onClick: (() -> Void)?

    var displayTitle: String {
        didSet {
            if oldValue != displayTitle {
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
        }
    }

    var displaySymbol: String? {
        didSet {
            if oldValue != displaySymbol {
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
        }
    }

    override var isEnabled: Bool {
        didSet { if oldValue != isEnabled { needsDisplay = true } }
    }

    init(
        title: String,
        symbol: String? = nil,
        style: Style = .secondary,
        height: CGFloat = 28,
        horizontalPad: CGFloat = 11,
        cornerRadius: CGFloat? = nil
    ) {
        self.displayTitle = title
        self.displaySymbol = symbol
        self.symbolName = symbol
        self.buttonStyle = style
        self.pillHeight = height
        self.horizontalPad = horizontalPad
        self.cornerRadius = cornerRadius ?? (height >= 34 ? 9.5 : 7.5)
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        self.target = self
        self.action = #selector(handleClick)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    @objc private func handleClick() {
        onClick?()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        let fontSize: CGFloat = pillHeight >= 34 ? 13 : 11.5
        let weight: NSFont.Weight = (buttonStyle == .primary) ? .semibold : .medium
        let titleW: CGFloat = displayTitle.isEmpty
            ? 0
            : ceil((displayTitle as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: fontSize, weight: weight)]).width)
        let iconW: CGFloat = displaySymbol == nil ? 0 : (pillHeight >= 34 ? 15 : 13)
        let gap: CGFloat = (displaySymbol != nil && !displayTitle.isEmpty) ? 5 : 0
        let total = horizontalPad * 2 + iconW + gap + titleW
        return NSSize(width: max(pillHeight, total), height: pillHeight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let alpha: CGFloat = isEnabled ? (isHighlighted ? 0.78 : 1.0) : 0.40

        let bg: NSColor
        let border: NSColor?
        let fg: NSColor

        switch buttonStyle {
        case .primary:
            let base = AnShotTheme.accent
            bg = (isHovered && isEnabled)
                ? base.blended(withFraction: 0.12, of: .white) ?? base
                : base
            border = NSColor.white.withAlphaComponent(0.18)
            fg = .white
        case .secondary:
            if isSelectedAccent {
                bg = AnShotTheme.accent.withAlphaComponent((isHovered && isEnabled) ? 0.20 : 0.14)
                border = AnShotTheme.accent.withAlphaComponent(0.85)
                fg = AnShotTheme.accent
            } else {
                bg = (isHovered && isEnabled)
                    ? AnShotTheme.insetHoverBackground
                    : AnShotTheme.insetBackground
                border = AnShotTheme.cardBorder
                fg = .labelColor
            }
        case .ghost:
            bg = (isHovered && isEnabled)
                ? (isDark ? NSColor(white: 1, alpha: 0.10) : NSColor(white: 0, alpha: 0.065))
                : .clear
            border = nil
            fg = (isHovered && isEnabled) ? .labelColor : .secondaryLabelColor
        case .destructive:
            bg = NSColor.systemRed.withAlphaComponent((isHovered && isEnabled) ? 0.22 : 0.12)
            border = NSColor.systemRed.withAlphaComponent(0.24)
            fg = .systemRed
        }

        if bg.alphaComponent > 0.001 {
            AnShotTheme.fillRoundedRect(bounds, radius: cornerRadius, color: bg.withAlphaComponent(bg.alphaComponent * alpha), in: ctx)
        }
        if let border {
            let path = ContinuousCornerClip.continuousRoundedPath(in: bounds.insetBy(dx: 0.5, dy: 0.5), cornerRadius: cornerRadius)
            ctx.addPath(path)
            ctx.setStrokeColor(border.withAlphaComponent(border.alphaComponent * alpha).cgColor)
            ctx.setLineWidth(0.75)
            ctx.strokePath()
        }

        let fontSize: CGFloat = pillHeight >= 34 ? 13 : 11.5
        let weight: NSFont.Weight = (buttonStyle == .primary) ? .semibold : .medium
        let ink = fg.withAlphaComponent(alpha)

        let titleAttr = NSAttributedString(string: displayTitle, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: weight),
            .foregroundColor: ink
        ])
        let ts = displayTitle.isEmpty ? .zero : titleAttr.size()

        if let sym = displaySymbol,
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: displayTitle)?
            .withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: fontSize, weight: .semibold)
                    .applying(.init(paletteColors: [ink]))
            ) {
            let isize = img.size
            let gap: CGFloat = displayTitle.isEmpty ? 0 : 5
            let totalW = isize.width + gap + ts.width
            let sx = bounds.midX - totalW * 0.5
            img.draw(in: CGRect(x: sx, y: bounds.midY - isize.height * 0.5, width: isize.width, height: isize.height))
            if !displayTitle.isEmpty {
                titleAttr.draw(at: CGPoint(x: sx + isize.width + gap, y: bounds.midY - ts.height * 0.5))
            }
        } else if !displayTitle.isEmpty {
            titleAttr.draw(at: CGPoint(x: bounds.midX - ts.width * 0.5, y: bounds.midY - ts.height * 0.5))
        }
    }
}

// MARK: - 5. 优雅胶囊下拉选择器（替代原生灰盒 NSPopUpButton）

@MainActor
final class StudioDropdownPill: NSButton {

    var items: [String] {
        didSet {
            selectedIndex = min(max(0, selectedIndex), max(0, items.count - 1))
            needsDisplay = true
        }
    }

    var selectedIndex: Int = 0 {
        didSet {
            if oldValue != selectedIndex { needsDisplay = true }
        }
    }

    var onSelectionChanged: ((Int) -> Void)?

    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

    override var isEnabled: Bool {
        didSet { if oldValue != isEnabled { needsDisplay = true } }
    }

    init(items: [String], selectedIndex: Int = 0, height: CGFloat = 28) {
        self.items = items
        self.selectedIndex = min(max(0, selectedIndex), max(0, items.count - 1))
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        target = self
        action = #selector(openMenu)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    @objc private func openMenu() {
        guard isEnabled, !items.isEmpty else { return }
        let menu = NSMenu()
        for (i, title) in items.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(itemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = (i == selectedIndex) ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: menu.items[safe: selectedIndex], at: NSPoint(x: 0, y: -4), in: self)
    }

    @objc private func itemChosen(_ sender: NSMenuItem) {
        guard items.indices.contains(sender.tag) else { return }
        selectedIndex = sender.tag
        onSelectionChanged?(sender.tag)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let alpha: CGFloat = isEnabled ? 1.0 : 0.42
        let bg = (isHovered && isEnabled) ? AnShotTheme.insetHoverBackground : AnShotTheme.insetBackground
        AnShotTheme.fillRoundedRect(bounds, radius: 7.5, color: bg.withAlphaComponent(bg.alphaComponent * alpha), in: ctx)

        let path = ContinuousCornerClip.continuousRoundedPath(in: bounds.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 7.5)
        ctx.addPath(path)
        ctx.setStrokeColor(AnShotTheme.cardBorder.cgColor)
        ctx.setLineWidth(0.75)
        ctx.strokePath()

        let currentTitle = items.indices.contains(selectedIndex) ? items[selectedIndex] : ""
        let attr = NSAttributedString(string: currentTitle, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(alpha)
        ])
        let ts = attr.size()
        attr.draw(at: CGPoint(x: 10, y: bounds.midY - ts.height * 0.5))

        let chevronCfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
            .applying(.init(paletteColors: [NSColor.secondaryLabelColor.withAlphaComponent(alpha)]))
        if let chev = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(chevronCfg) {
            let cs = chev.size
            chev.draw(in: CGRect(x: bounds.maxX - cs.width - 8, y: bounds.midY - cs.height * 0.5, width: cs.width, height: cs.height))
        }
    }
}

// MARK: - 6. 精致色环取色按钮（替代默认厚边框方框 NSColorWell）

@MainActor
final class StudioColorRingButton: NSButton {

    var color: NSColor {
        didSet { needsDisplay = true }
    }
    var isSelectedSwatch = false {
        didSet { if oldValue != isSelectedSwatch { needsDisplay = true } }
    }
    var onBeginPick: (() -> Void)?
    var onColorChanged: ((NSColor) -> Void)?

    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

    init(color: NSColor = NSColor(srgbRed: 0.14, green: 0.16, blue: 0.22, alpha: 1)) {
        self.color = color
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
        toolTip = "自定义纯色背景"
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 32).isActive = true
        target = self
        action = #selector(openColorPicker)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    @objc private func openColorPicker() {
        onBeginPick?()
        onColorChanged?(color)
        let panel = NSColorPanel.shared
        panel.color = color
        panel.setTarget(self)
        panel.setAction(#selector(colorPanelChanged(_:)))
        panel.orderFront(self)
    }

    @objc private func colorPanelChanged(_ sender: NSColorPanel) {
        color = sender.color
        onColorChanged?(color)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: 2, dy: 2)
        let path = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 7.5)

        // 柔和彩色边框表达「自定义纯色」入口
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        color.setFill()
        ctx.fill(rect)

        // 底部极细彩虹提示带，一眼区分纯色取色器与固定预设
        let stripe = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 4)
        let colors = [
            NSColor.systemPink.cgColor,
            NSColor.systemOrange.cgColor,
            NSColor.systemYellow.cgColor,
            NSColor.systemGreen.cgColor,
            NSColor.systemBlue.cgColor,
            NSColor.systemPurple.cgColor
        ] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: nil) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: stripe.minX, y: stripe.midY),
                end: CGPoint(x: stripe.maxX, y: stripe.midY),
                options: []
            )
        }
        ctx.restoreGState()

        // 外轮廓或选中光环
        let strokePath = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 7.5)
        ctx.addPath(strokePath)
        if isSelectedSwatch {
            ctx.setStrokeColor(AnShotTheme.accent.cgColor)
            ctx.setLineWidth(2.2)
        } else {
            ctx.setStrokeColor((isHovered ? NSColor.labelColor.withAlphaComponent(0.35) : AnShotTheme.cardBorder).cgColor)
            ctx.setLineWidth(1.0)
        }
        ctx.strokePath()
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
