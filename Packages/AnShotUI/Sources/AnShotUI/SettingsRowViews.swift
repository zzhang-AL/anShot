//
//  SettingsRowViews.swift
//  AnShotUI
//
//  设置窗口的现代统一行规范：
//  - 页头：40×40 彩色微光泽渐变圆角徽章 + 大标题 + 优雅说明；
//  - 全部行组件严格遵守「左对齐标题/副标题 + 右对齐控件」的 macOS 原生分组秩序，
//    彻底消除旧版「右对齐标签 + 框套框」导致的视觉断裂。
//
import AppKit

/// 卡片外的分组标题：11pt 半粗、低饱和中性灰，克制地居于卡片群上方。
final class SettingsSectionHeader: NSTextField {
    init(_ text: String) {
        super.init(frame: .zero)
        stringValue = text
        font = .systemFont(ofSize: 11, weight: .semibold)
        textColor = SettingsTheme.sectionLabel
        isEditable = false
        isBordered = false
        drawsBackground = false
        isSelectable = false
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }
}

// MARK: - 现代克制的线性符号页头

/// 页面顶部：34×34 中性线性符号圆角徽章 + 标题 + 说明（告别高饱和彩色方块）。
final class SettingsHeaderView: NSView {

    init(
        symbolName: String,
        title: String,
        subtitle: String,
        badgeColor: NSColor = SettingsTheme.accent
    ) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let tile = HeaderIconTile(symbolName: symbolName, badgeColor: badgeColor)
        tile.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 18, weight: .semibold)
        titleLabel.textColor = .labelColor

        let subtitleLabel = NSTextField(labelWithString: subtitle)
        subtitleLabel.font = .systemFont(ofSize: 11.5)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.maximumNumberOfLines = 2

        let text = NSStackView(views: [titleLabel, subtitleLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2

        let row = NSStackView(views: [tile, text])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 11
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: 34),
            tile.heightAnchor.constraint(equalToConstant: 34),

            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }
}

/// 页头左侧的克制的线性符号徽章：中性圆角底 + 极细描边 + 低饱和分类色符号。
private final class HeaderIconTile: NSView {

    private let symbolName: String
    private let badgeColor: NSColor

    init(symbolName: String, badgeColor: NSColor) {
        self.symbolName = symbolName
        self.badgeColor = badgeColor
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        SettingsTheme.drawNeutralGlyphTile(
            in: bounds,
            radius: 9,
            fillColor: SettingsTheme.insetBackground,
            borderColor: SettingsTheme.cardBorder,
            symbolName: symbolName,
            symbolPointSize: 15,
            symbolWeight: .medium,
            symbolTint: SettingsTheme.subduedAccent(badgeColor, amount: 0.42),
            in: ctx
        )
    }
}

// MARK: - `?` 渐进式帮助气泡按钮

/// 15×15pt 极浅灰圆形 `?` 按钮：悬停高亮，点击弹出轻量 `NSPopover` 显示设置项详细说明。
///
/// 把原本铺满页面、造成视觉焦虑的长段灰色副标题折叠到按需查看的气泡里；
/// 说明正文同时登记在 `SettingsHelpCatalog`，所以跨分类搜索仍能命中全部关键词。
final class SettingsHelpHintButton: NSButton {

    /// 统一尺寸（15×15pt，恰好与 13pt 正文行高居中对齐）。
    static let side: CGFloat = 15

    /// 气泡正文。测试与无障碍均以此为准。
    let detailText: String
    /// 气泡标题（同时作为无障碍标签）。
    let hintTitle: String

    /// 悬停圆底的 120ms 柔和过渡：`?` 不再「啪」地亮起。
    private lazy var hoverFade = AnShotHoverFade(host: self)
    private var popover: NSPopover?

    init(detail: String, title: String = "详细说明") {
        self.detailText = detail
        self.hintTitle = title
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        target = self
        action = #selector(toggleHelpPopover)
        // 保留常驻 toolTip：不点击也能获得完整说明，且不依赖气泡是否可见。
        toolTip = detail
        setAccessibilityLabel(title)
        setAccessibilityHelp(detail)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.side),
            heightAnchor.constraint(equalToConstant: Self.side),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.side, height: Self.side)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(ovalIn: bounds).fill()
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

    override func mouseEntered(with event: NSEvent) { hoverFade.setTarget(1) }
    override func mouseExited(with event: NSEvent) { hoverFade.setTarget(0) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override var isHighlighted: Bool {
        didSet {
            if oldValue != isHighlighted {
                needsDisplay = true
                AnShotMotion.animateMicroPress(layer, pressed: isHighlighted)
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 悬停 / 按下共用一条进度：圆底、描边与问号颜色同步过渡，
        // 不会出现「底色到了、字色还没到」的割裂感。
        let emphasis = max(hoverFade.value, isHighlighted ? 1 : 0)
        let circle = bounds.insetBy(dx: 0.5, dy: 0.5)
        ctx.saveGState()
        ctx.setFillColor(AnShotMotion.blend(
            SettingsTheme.helpHintBackground,
            SettingsTheme.hoverSurface,
            progress: emphasis,
            appearance: effectiveAppearance
        ).cgColor)
        ctx.fillEllipse(in: circle)
        ctx.setStrokeColor(AnShotMotion.blend(
            SettingsTheme.cardBorder,
            SettingsTheme.secondaryIcon,
            progress: emphasis,
            appearance: effectiveAppearance
        ).cgColor)
        ctx.setLineWidth(1)
        ctx.strokeEllipse(in: circle)
        ctx.restoreGState()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: AnShotMotion.blend(
                SettingsTheme.secondaryIcon,
                NSColor.labelColor,
                progress: emphasis,
                appearance: effectiveAppearance
            ),
        ]
        let glyph = NSAttributedString(string: "?", attributes: attributes)
        let size = glyph.size()
        glyph.draw(at: NSPoint(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2
        ))
    }

    @objc private func toggleHelpPopover() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }

        let content = makeHelpContentView()
        let controller = NSViewController()
        controller.view = content

        let tip = NSPopover()
        tip.behavior = .transient
        tip.animates = true
        tip.contentViewController = controller
        tip.contentSize = content.fittingSize
        tip.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        popover = tip
    }

    /// 构建气泡内容视图。
    ///
    /// 单独抽出来便于单元测试在不真正弹出窗口的前提下验证文案完整性。
    func makeHelpContentView() -> NSView {
        let width: CGFloat = 300
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 80))

        let titleLabel = NSTextField(labelWithString: hintTitle)
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let detailLabel = NSTextField(wrappingLabelWithString: detailText)
        detailLabel.font = .systemFont(ofSize: 11.5)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 0
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(titleLabel)
        container.addSubview(detailLabel)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: width),
            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),

            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            detailLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            detailLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            detailLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
        ])
        container.layoutSubtreeIfNeeded()
        return container
    }

    /// 测试辅助：气泡内容的建议尺寸（避免在单测里真正弹窗）。
    var helpContentSizeForTesting: NSSize {
        makeHelpContentView().fittingSize
    }
}

// MARK: - 文本与密钥输入行

/// 文本 / 密钥输入行：左侧整齐左对齐标签 + 右侧精致圆角输入外壳。
final class SettingsFieldRow: NSView {

    let field: NSTextField
    private(set) var revealButton: SettingsAccessoryButton?
    private(set) var isContentVisible = true
    var isSecret: Bool { revealButton != nil }

    private static let labelWidth: CGFloat = 96

    init(label: String, placeholder: String = "", isSecure: Bool = false) {
        let textField: NSTextField = isSecure ? NSSecureTextField() : NSTextField()
        textField.placeholderString = placeholder
        textField.font = .systemFont(ofSize: 13)
        textField.textColor = .labelColor
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        field = textField

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let labelField = NSTextField(labelWithString: label)
        labelField.font = .systemFont(ofSize: 13, weight: .medium)
        labelField.textColor = .labelColor
        labelField.alignment = .left
        labelField.translatesAutoresizingMaskIntoConstraints = false

        let shell: SettingsFieldShell
        if isSecure {
            let button = SettingsAccessoryButton(symbolName: "eye.slash", target: nil, action: nil)
            button.target = self
            button.action = #selector(toggleSecretVisibility)
            revealButton = button
            shell = SettingsFieldShell(control: textField, accessory: button)
            setContentVisible(false)
        } else {
            shell = SettingsFieldShell(control: textField)
        }

        addSubview(labelField)
        addSubview(shell)

        NSLayoutConstraint.activate([
            labelField.leadingAnchor.constraint(equalTo: leadingAnchor),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
            labelField.widthAnchor.constraint(equalToConstant: Self.labelWidth),

            shell.leadingAnchor.constraint(equalTo: labelField.trailingAnchor, constant: 12),
            shell.trailingAnchor.constraint(equalTo: trailingAnchor),
            shell.topAnchor.constraint(equalTo: topAnchor),
            shell.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    func setContentVisible(_ visible: Bool) {
        isContentVisible = visible

        if isSecret {
            if let window = field.window, window.firstResponder is NSTextView {
                window.makeFirstResponder(nil)
            }

            let value = field.stringValue
            field.cell = visible ? Self.makePlainCell() : Self.makeSecureCell()
            field.stringValue = value
            field.needsDisplay = true
        }

        revealButton?.symbolName = visible ? "eye" : "eye.slash"
        revealButton?.toolTip = visible ? "隐藏密钥" : "显示密钥"
    }

    private static func configure<T: NSTextFieldCell>(_ cell: T) -> T {
        cell.font = .systemFont(ofSize: 13)
        cell.textColor = .labelColor
        cell.isBezeled = false
        cell.drawsBackground = false
        cell.focusRingType = .none
        cell.isScrollable = true
        cell.isEditable = true
        cell.isSelectable = true
        cell.wraps = false
        cell.usesSingleLineMode = true
        cell.lineBreakMode = .byClipping
        return cell
    }

    private static func makeSecureCell() -> NSSecureTextFieldCell {
        configure(NSSecureTextFieldCell())
    }

    private static func makePlainCell() -> NSTextFieldCell {
        configure(NSTextFieldCell())
    }

    @objc private func toggleSecretVisibility() {
        setContentVisible(!isContentVisible)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }
}

// MARK: - 现代左文右控设置行（彻底告别框套框与左右错位）

/// 统一「左对齐标题/副标题 + 右对齐原生控件」行：
/// 不再用多余外壳包裹原生 `NSPopUpButton` / `NSSlider` / `NSStepper`，视觉清爽且与开关行严格共线。
final class SettingsControlRow: NSView {

    let control: NSView
    /// 折叠进 `?` 气泡的渐进帮助按钮（无帮助说明时为 `nil`）。
    let helpButton: SettingsHelpHintButton?

    init(label: String, subtitle: String? = nil, control: NSView, help: String? = nil) {
        self.control = control
        let hint = help.map { SettingsHelpHintButton(detail: $0) }
        self.helpButton = hint
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        // 若传入的是原生下拉框，统一升级为干净原生风格（告别 `.inline` 配灰框的双层套娃）。
        if let popUp = control as? NSPopUpButton {
            popUp.isBordered = true
            popUp.bezelStyle = .rounded
            popUp.controlSize = .regular
            popUp.font = .systemFont(ofSize: 13)
        }

        let titleLabel = NSTextField(labelWithString: label)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 5
        titleRow.addArrangedSubview(titleLabel)
        if let hint { titleRow.addArrangedSubview(hint) }

        let textStack = NSStackView(views: [titleRow])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        if let subtitle, !subtitle.isEmpty {
            let subLabel = NSTextField(wrappingLabelWithString: subtitle)
            subLabel.font = .systemFont(ofSize: 11.5)
            subLabel.textColor = .secondaryLabelColor
            subLabel.maximumNumberOfLines = 2
            textStack.addArrangedSubview(subLabel)
        }

        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [textStack, spacer, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }
}

// MARK: - 开关行

/// 统一「左对齐主标题 + 说明 + 右侧系统开关」行，与 `SettingsControlRow` 严格对齐。
final class SettingsToggleRow: NSView {

    let toggle = NSSwitch()
    /// 折叠进 `?` 气泡的渐进帮助按钮（无帮助说明时为 `nil`）。
    let helpButton: SettingsHelpHintButton?

    private let titleLabel: NSTextField
    private let subtitleLabel: NSTextField
    private let noticeLabel: NSTextField

    var title: String {
        get { titleLabel.stringValue }
        set { titleLabel.stringValue = newValue }
    }

    var isOn: Bool {
        get { toggle.state == .on }
        set { toggle.state = newValue ? .on : .off }
    }

    init(title: String, subtitle: String? = nil, help: String? = nil) {
        titleLabel = NSTextField(labelWithString: title)
        subtitleLabel = NSTextField(labelWithString: subtitle ?? "")
        subtitleLabel.font = .systemFont(ofSize: 11.5)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.isHidden = subtitle == nil

        noticeLabel = NSTextField(labelWithString: "")
        noticeLabel.font = .systemFont(ofSize: 11)
        noticeLabel.textColor = AnShotTheme.warning
        noticeLabel.lineBreakMode = .byWordWrapping
        noticeLabel.maximumNumberOfLines = 3
        noticeLabel.isHidden = true

        let hint = help.map { SettingsHelpHintButton(detail: $0) }
        helpButton = hint

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        // 双列胶囊里优先保证开关完整可见，标题允许优雅省略而不是把行撑破。
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 5
        titleRow.addArrangedSubview(titleLabel)
        if let hint { titleRow.addArrangedSubview(hint) }

        let leftStack = NSStackView(views: [titleRow, subtitleLabel, noticeLabel])
        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 2.5
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        leftStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        leftStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        toggle.translatesAutoresizingMaskIntoConstraints = false
        toggle.controlSize = .small
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        toggle.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [leftStack, spacer, toggle])
        row.orientation = .horizontal
        row.alignment = .centerY
        // 双列胶囊里空间金贵：标题与开关之间收窄到 10pt，保证常见标题完整可读。
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func setNotice(_ text: String?) {
        noticeLabel.stringValue = text ?? ""
        noticeLabel.isHidden = text == nil
    }

    var noticeTextForDiagnostics: String { noticeLabel.stringValue }
}
