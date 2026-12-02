//
//  HistoryPanel.swift
//  AnShotUI
//
//  历史记录窗口（契约 §5：与设置/欢迎页同一套视觉语言）。
//
//  ── 这次重做改了什么 ──────────────────────────────────────
//
//  旧实现是一个独立深色浮层：强制 `darkAqua`、系统蓝选中行、系统小按钮。
//  它和设置窗口并排时像两个不同应用的界面。这里换成设置窗口的组件体系：
//
//      * 窗口是标准可缩放窗口，隐藏标题、透明标题栏、内容铺满整窗；
//      * 背景用 `SettingsTheme.windowBackground`，内容边距 24；
//      * 页头复用 `SettingsHeaderView`，工具条与每个条目都是圆角卡片；
//      * 选中态只用 `accentSoft` 底 + `accent` 细描边，不再出现系统蓝。
//
//  ── 它不是什么 ────────────────────────────────────────────
//
//  它不是相册：历史记录只**引用**用户保存过的文件（契约 §1），所以这里
//  只显示缩略图、来源、时间、尺寸，以及源文件是否还在。源文件被移走时
//  条目照常列出、只是标注「文件已移走」——用户整理自己的文件夹是正常
//  操作，不该表现为列表报错。
//
//  ── 为什么用 NSTableView 虚拟化复用 ──────────────────────────
//
//  条目上限 200 条，使用 NSTableView 仅实例化屏上可见单元格并按需异步
//  解码缩略图，避免 200 个视图树一次创建；文件存在性检查也在后台并发
//  缓存，彻底消除逐键搜索时主线程同步调用 200 次 fileExists 的卡顿。
//

import AnShotCore
import AppKit

/// 缩略图生成。
enum HistoryThumbnail {

    /// 把全尺寸图缩成小尺寸 PNG（等比填满后居中裁切）。
    ///
    /// - Parameters:
    ///   - image: 全尺寸图。
    ///   - maxWidth: 缩略图的逻辑宽度，默认与行内 96×64 的框一致。
    ///   - maxHeight: 缩略图的逻辑高度。
    ///   - scale: 屏幕缩放，用于在该尺寸下仍然清晰。
    /// - Returns: PNG 数据；失败返回 nil（调用方退化为占位图标）。
    ///
    /// 输出恒为 `maxWidth*scale × maxHeight*scale` 像素。行内本来就按
    /// 「填满再裁切」绘制，若保留原始比例，2940×32768 的长截图会得到
    /// 约 360×4013 的缩略图（每张数 MB），而屏幕上只看得到 96×64 的那一块。
    static func makePNG(
        from image: CGImage,
        maxWidth: CGFloat = 96,
        maxHeight: CGFloat = 64,
        scale: CGFloat = 2
    ) -> Data? {
        guard image.width > 0, image.height > 0,
              maxWidth > 0, maxHeight > 0, scale > 0 else { return nil }
        let width = max(1, Int((maxWidth * scale).rounded()))
        let height = max(1, Int((maxHeight * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        // 按「长边贴满、短边溢出」求比例，再居中绘制；画布就是目标尺寸，
        // 溢出部分自然被裁掉 —— 与行内 `HistoryThumbnailView` 的
        // aspect-fill 一致，缩略图里看到的正是行里会画出来的那一块。
        let fill = max(
            CGFloat(width) / CGFloat(image.width),
            CGFloat(height) / CGFloat(image.height)
        )
        let drawWidth = CGFloat(image.width) * fill
        let drawHeight = CGFloat(image.height) * fill
        context.draw(image, in: CGRect(
            x: (CGFloat(width) - drawWidth) / 2,
            y: (CGFloat(height) - drawHeight) / 2,
            width: drawWidth,
            height: drawHeight
        ))
        guard let scaled = context.makeImage() else { return nil }
        return Exporter.pngData(from: scaled)
    }
}

// MARK: - 共享视觉层

/// 窗口底色。
///
/// 与设置窗口的 `SettingsBackgroundView` 同一做法：`updateLayer()` 在每次
/// 外观变化后重新解析动态色，避免把浅色模式的白固定进 layer。
final class HistoryWindowBackgroundView: NSView {

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // `wantsUpdateLayer` 只在 layer-backed 时生效；少了这一行，
        // `updateLayer()` 里对背景的赋值会被静默丢弃。
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = SettingsTheme.windowBackground.cgColor
    }
}

/// 纯色圆角表面：历史页与预览页共用的卡片底。
///
/// `.card` 是设置页的卡片（cardBackground + 极细描边）；
/// `.inset` 是「卡片里面的内嵌面」（图片预览的衬底），与
/// `SettingsFolderSurface` 同一层明度。
final class HistorySurfaceView: NSView {

    enum Style {
        case card
        case inset
    }

    private let style: Style
    private let radius: CGFloat

    init(style: Style = .card, radius: CGFloat = SettingsTheme.cardRadius) {
        self.style = style
        self.radius = radius
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        switch style {
        case .card:
            layer?.backgroundColor = SettingsTheme.cardBackground.cgColor
            layer?.borderWidth = 1
            layer?.borderColor = SettingsTheme.cardBorder.cgColor
        case .inset:
            layer?.backgroundColor = SettingsTheme.insetBackground.cgColor
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
    }
}

// MARK: - 行内组件

/// 行内的缩略图。
///
/// 不用 `NSImageView`：它的 `.scaleProportionallyUpOrDown` 会留黑边（等比
/// 缩放但不裁切），96×64 的框里出现两条空白会把整行的节奏打断。这里按
/// 「等比放大到填满、再裁掉溢出」绘制，缩略图永远是完整的一块画面。
private final class HistoryThumbnailView: NSView {

    var image: NSImage? {
        didSet { needsDisplay = true }
    }

    /// 没有缩略图时的占位符号（按条目类型区分）。
    var fallbackSymbolName: String = "photo" {
        didSet { needsDisplay = true }
    }

    private static let radius: CGFloat = 8

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        // 底：即使图片带透明通道，也能看出缩略图的边界。
        SettingsTheme.fillRoundedRect(
            bounds,
            radius: Self.radius,
            color: SettingsTheme.insetBackground,
            in: context
        )

        context.saveGState()
        context.addPath(CGPath(
            roundedRect: bounds,
            cornerWidth: Self.radius,
            cornerHeight: Self.radius,
            transform: nil
        ))
        context.clip()

        if let image, image.size.width > 0, image.size.height > 0 {
            let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
            let size = NSSize(
                width: image.size.width * scale,
                height: image.size.height * scale
            )
            let rect = NSRect(
                x: bounds.midX - size.width / 2,
                y: bounds.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        } else if let symbol = Self.symbol(named: fallbackSymbolName) {
            let size = symbol.size
            symbol.draw(in: NSRect(
                x: bounds.midX - size.width / 2,
                y: bounds.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
        }

        context.restoreGState()
    }

    private static func symbol(named name: String) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 22, weight: .regular)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: NSColor.tertiaryLabelColor))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }
}

/// 类型徽标。
///
/// 刻意不用彩色：设置窗口的层次全靠明度，一枚蓝/紫/红的胶囊会立刻变成
/// 整页唯一的色块，比旧版的系统蓝选中行好不了多少。类型靠图标与文字区分。
private final class HistoryKindBadge: NSView {

    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init(kind: HistoryEntryKind) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setContentHuggingPriority(.required, for: .horizontal)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.contentTintColor = .secondaryLabelColor
        iconView.imageScaling = .scaleProportionallyDown

        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 18),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 10),
            iconView.heightAnchor.constraint(equalToConstant: 10),

            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        render(kind: kind)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = SettingsTheme.insetBackground.cgColor
    }

    /// 行被复用时只换内容，不重建视图。
    func render(kind: HistoryEntryKind) {
        label.stringValue = kind.displayName
        let configuration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: NSColor.secondaryLabelColor))
        iconView.image = NSImage(
            systemSymbolName: Self.symbolName(for: kind),
            accessibilityDescription: nil
        )?.withSymbolConfiguration(configuration)
    }

    private static func symbolName(for kind: HistoryEntryKind) -> String {
        switch kind {
        case .screenshot: return "camera"
        case .longScreenshot: return "scroll"
        case .recording: return "video"
        }
    }
}

/// 行内的操作图标。
///
/// 不复用 `SettingsAccessoryButton`：那个按钮固定用次要文字色，而收藏需要
/// 「已收藏 = 强调色实心星」。这里保持同一套形制（无边框、悬停浮出淡底、
/// 按下加深），只把着色暴露出来。
private final class HistoryActionButton: NSButton {

    let actionKind: HistoryRowAction

    var symbolName: String {
        didSet {
            if oldValue != symbolName { needsDisplay = true }
        }
    }

    /// 图标颜色。收藏状态变化时由行更新。
    var tint: NSColor = .secondaryLabelColor {
        didSet { needsDisplay = true }
    }

    private var isHovered = false {
        didSet {
            if oldValue != isHovered { needsDisplay = true }
        }
    }

    private static let side: CGFloat = 24
    private static let radius: CGFloat = 5

    init(action: HistoryRowAction, symbolName: String) {
        self.actionKind = action
        self.symbolName = symbolName
        super.init(frame: .zero)

        title = ""
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.side),
            heightAnchor.constraint(equalToConstant: Self.side),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isEnabled: Bool {
        didSet {
            if oldValue != isEnabled { needsDisplay = true }
        }
    }

    override var isHighlighted: Bool {
        didSet {
            if oldValue != isHighlighted { needsDisplay = true }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if isEnabled, isHovered || isHighlighted {
            SettingsTheme.fillRoundedRect(
                bounds,
                radius: Self.radius,
                color: NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.14 : 0.07),
                in: context
            )
        }

        // 禁用的操作仍然占位：图标消失会让右边缘的按钮列左右跳动。
        let color = isEnabled ? tint : tint.withAlphaComponent(0.32)
        let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: color))
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else {
            return
        }
        let size = symbol.size
        symbol.draw(in: NSRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        ))
    }
}

/// 行内与右键菜单共用的操作。行通过一个闭包转发给面板，避免每行挂六个回调。
///
/// 显式声明 `Int` 原始值：右键菜单项用 `tag` 承载操作，菜单与行内按钮因此
/// 共用同一个 `perform(_:rowIndex:)` 入口，删除的确认门禁只维护一处。
private enum HistoryRowAction: Int, Hashable {
    case copy
    case edit
    case pin
    case reveal
    case ocr
    case favorite
    case delete
}

/// 一行历史记录单元格：保持卡片圆角视觉，配合 `NSTableView` 虚拟化复用。
private final class HistoryRowView: NSTableCellView {

    /// 面板的闭包是否接上了。行只负责显示，不判断业务是否可用。
    struct Availability {
        var copy = false
        var edit = false
        var pin = false
        var reveal = false
        var delete = false
        var favorite = false
    }

    private(set) var entryID: UUID = UUID()
    private(set) var rowIndex: Int = 0

    var availability = Availability() {
        didSet { updateActionAvailability() }
    }

    var onClick: ((Int) -> Void)?
    var onDoubleClick: ((Int) -> Void)?
    var onAction: ((HistoryRowAction, Int) -> Void)?

    private(set) var isSelected = false
    private var isPresent = true
    private var isRecordingEntry = false
    private var isHovered = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    private let thumbView = HistoryThumbnailView()
    private let badge = HistoryKindBadge(kind: .screenshot)
    private let sourceLabel = NSTextField(labelWithString: "")
    private let fileLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private var actionButtons: [HistoryRowAction: HistoryActionButton] = [:]

    /// 卡片外侧留 5pt 垂直间距（整体表行高 102pt，卡片本身高 92pt）。
    static let tableRowHeight: CGFloat = 102
    private static let cardVerticalInset: CGFloat = 5

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        thumbView.translatesAutoresizingMaskIntoConstraints = false

        configureLabels()
        let actions = buildActions()
        for view in [thumbView, badge, sourceLabel, fileLabel, detailLabel, timeLabel, actions] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        NSLayoutConstraint.activate([
            thumbView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            thumbView.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumbView.widthAnchor.constraint(equalToConstant: 96),
            thumbView.heightAnchor.constraint(equalToConstant: 64),

            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            actions.centerYAnchor.constraint(equalTo: centerYAnchor),

            badge.leadingAnchor.constraint(equalTo: thumbView.trailingAnchor, constant: 12),
            badge.topAnchor.constraint(equalTo: topAnchor, constant: Self.cardVerticalInset + 15),

            sourceLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 8),
            sourceLabel.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            sourceLabel.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -12),

            fileLabel.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
            fileLabel.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 6),
            fileLabel.trailingAnchor.constraint(lessThanOrEqualTo: timeLabel.leadingAnchor, constant: -12),

            timeLabel.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -12),
            timeLabel.centerYAnchor.constraint(equalTo: fileLabel.centerYAnchor),

            detailLabel.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: fileLabel.bottomAnchor, constant: 4),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    private func configureLabels() {
        sourceLabel.font = .systemFont(ofSize: 12, weight: .medium)
        sourceLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        fileLabel.font = .systemFont(ofSize: 11)
        fileLabel.textColor = .secondaryLabelColor
        fileLabel.lineBreakMode = .byTruncatingTail
        fileLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        timeLabel.font = .systemFont(ofSize: 11)
        timeLabel.textColor = .tertiaryLabelColor
        timeLabel.alignment = .right
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    }

    private func buildActions() -> NSStackView {
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 2
        actions.setContentHuggingPriority(.required, for: .horizontal)

        // 4 个次级操作居左、2 个高频常驻操作（复制 / 收藏）贴最右，
        // 这样非选中行隐藏次级按钮后右侧紧贴边缘只留 [复制][收藏]，零中段空沟且 4 行时间戳严格垂直对齐。
        let descriptors: [(HistoryRowAction, String)] = [
            (.edit, "pencil"),
            (.pin, "pin"),
            (.reveal, "folder"),
            (.delete, "trash"),
            (.copy, "doc.on.doc"),
            (.favorite, "star"),
        ]
        for (action, symbol) in descriptors {
            let button = HistoryActionButton(action: action, symbolName: symbol)
            button.target = self
            button.action = #selector(actionTapped(_:))
            actionButtons[action] = button
            actions.addArrangedSubview(button)
        }
        return actions
    }

    /// 把一条记录写进行里的控件。
    ///
    /// 参数都由面板算好：行不做磁盘查询，也不读 store。这样刷新时面板能
    /// 保证「同一份存在性结论」被摘要、行禁用状态与预览共同使用。
    func configure(
        entry: HistoryEntry,
        rowIndex: Int,
        isPresent: Bool,
        thumbnail: NSImage?,
        isSelected: Bool
    ) {
        self.entryID = entry.id
        self.rowIndex = rowIndex
        self.isPresent = isPresent
        self.isRecordingEntry = (entry.kind == .recording)
        self.isSelected = isSelected

        badge.render(kind: entry.kind)
        thumbView.fallbackSymbolName = Self.thumbnailSymbol(for: entry.kind)
        thumbView.image = thumbnail

        let fileName = HistoryText.fileName(for: entry)
        let explicitSource = HistoryText.explicitSource(for: entry)
        if let explicitSource {
            sourceLabel.stringValue = explicitSource
            sourceLabel.textColor = .labelColor
            fileLabel.stringValue = fileName
        } else {
            // 无来源应用信息时直接把文件名提为主标题，去掉暗淡无意义的「本地文件」占位。
            sourceLabel.stringValue = fileName
            sourceLabel.textColor = .labelColor
            fileLabel.stringValue = entry.isCached ? "历史缓存副本" : "本地保存文件"
        }

        detailLabel.stringValue = HistoryText.detail(for: entry, isPresent: isPresent)
        detailLabel.textColor = isPresent ? .secondaryLabelColor : .systemOrange
        timeLabel.stringValue = HistoryText.time(for: entry)

        setFavorite(entry.isFavorite)
        updateActionAvailability()
        updateToolTips(for: entry)
        setAccessibilityLabel(
            "\(entry.kind.displayName)，\(explicitSource ?? fileName)，\(fileName)"
        )
        needsDisplay = true
    }

    func updateThumbnail(_ thumbnail: NSImage?) {
        thumbView.image = thumbnail
    }

    func updatePresence(_ isPresent: Bool, for entry: HistoryEntry) {
        self.isPresent = isPresent
        detailLabel.stringValue = HistoryText.detail(for: entry, isPresent: isPresent)
        detailLabel.textColor = isPresent ? .secondaryLabelColor : .systemOrange
        updateActionAvailability()
        updateToolTips(for: entry)
    }

    private var isFavoriteEntry = false

    func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        refreshActionTints()
        updateSecondaryActionsVisibility()
        needsDisplay = true
    }

    func setFavorite(_ favorite: Bool) {
        isFavoriteEntry = favorite
        guard let button = actionButtons[.favorite] else { return }
        button.symbolName = favorite ? "star.fill" : "star"
        let tip = favorite ? "取消收藏" : "收藏"
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
        refreshActionTints()
    }

    /// 统一刷新行尾按钮图标着色：收藏星标用高对比暖琥珀金（在深蓝选中底与深灰底上均清晰锐利）；
    /// 选中行其余操作图标提亮至近白主色，消除蓝底灰图标低对比问题。
    private func refreshActionTints() {
        let starGold = AnShotTheme.dynamic(
            light: NSColor(srgbRed: 0.90, green: 0.62, blue: 0.04, alpha: 1.0),
            dark: NSColor(srgbRed: 1.0, green: 0.80, blue: 0.28, alpha: 1.0)
        )
        let baseIconTint: NSColor = isSelected
            ? NSColor.labelColor.withAlphaComponent(0.88)
            : .secondaryLabelColor
        for (action, button) in actionButtons {
            if action == .favorite {
                button.tint = isFavoriteEntry ? starGold : baseIconTint
            } else {
                button.tint = baseIconTint
            }
        }
    }

    private func updateActionAvailability() {
        actionButtons[.copy]?.isEnabled = isPresent && availability.copy
        actionButtons[.edit]?.isEnabled = isPresent && availability.edit
        // 保持 .pin 在 NSStackView 中恒定占位（不设 isHidden），避免录屏行导致整列时间戳右偏错位。
        actionButtons[.pin]?.isHidden = false
        actionButtons[.pin]?.isEnabled = !isRecordingEntry && isPresent && availability.pin
        actionButtons[.reveal]?.isEnabled = isPresent && availability.reveal
        actionButtons[.delete]?.isEnabled = availability.delete
        actionButtons[.favorite]?.isEnabled = availability.favorite
        refreshActionTints()
        updateSecondaryActionsVisibility()
    }

    /// 视觉瘦身：未悬停且未选中时仅保留右侧 [复制][收藏]，悬停或选中行时显现左侧次级操作（录屏行 .pin 保持透明占位）。
    private func updateSecondaryActionsVisibility() {
        let showSecondary = isHovered || isSelected
        for action in [HistoryRowAction.edit, .reveal, .delete] {
            actionButtons[action]?.alphaValue = showSecondary ? 1.0 : 0.0
        }
        actionButtons[.pin]?.alphaValue = (showSecondary && !isRecordingEntry) ? 1.0 : 0.0
    }

    private func updateToolTips(for entry: HistoryEntry) {
        let isRecording = entry.kind == .recording
        let copyTip = isPresent
            ? (isRecording ? "复制录屏文件" : "复制图片")
            : "源文件已不在原位置，无法复制"
        let editTip = isPresent
            ? (isRecording ? "在录屏演播室中打开剪辑（支持二次美化导出）" : "在标注编辑器中重新打开")
            : "源文件已不在原位置，无法打开"
        let pinTip = isRecording
            ? "录屏条目暂不支持固定在屏幕上"
            : (isPresent ? "把这张图固定在屏幕上" : "源文件已不在原位置，无法固定")
        let revealTip = isPresent
            ? "在访达中显示"
            : "源文件已不在原位置，无法显示"
        let deleteTip = entry.isCached
            ? "移除并清理历史缓存副本"
            : "从历史中移除（不会删除已经保存的文件）"

        actionButtons[.copy]?.toolTip = copyTip
        actionButtons[.copy]?.setAccessibilityLabel(copyTip)
        actionButtons[.edit]?.toolTip = editTip
        actionButtons[.edit]?.setAccessibilityLabel(editTip)
        actionButtons[.pin]?.toolTip = pinTip
        actionButtons[.pin]?.setAccessibilityLabel(pinTip)
        actionButtons[.reveal]?.toolTip = revealTip
        actionButtons[.reveal]?.setAccessibilityLabel(revealTip)
        actionButtons[.delete]?.toolTip = deleteTip
        actionButtons[.delete]?.setAccessibilityLabel(deleteTip)
    }

    private static func thumbnailSymbol(for kind: HistoryEntryKind) -> String {
        switch kind {
        case .screenshot: return "photo"
        case .longScreenshot: return "doc.plaintext"
        case .recording: return "video"
        }
    }

    // MARK: 绘制

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let cardRect = bounds.insetBy(dx: 0, dy: Self.cardVerticalInset)

        // 选中态是契约指定的 accentSoft + accent 描边：整页不出现系统蓝，
        // 与设置窗口的「无彩色」体系一致。
        if isSelected {
            SettingsTheme.fillRoundedRect(
                cardRect,
                radius: SettingsTheme.cardRadius,
                color: SettingsTheme.accentSoft,
                in: context
            )
            // 选中行也接受悬停/按下的反馈：底不变，叠一层极淡的前景色。
            if isHovered || isPressed {
                SettingsTheme.fillRoundedRect(
                    cardRect,
                    radius: SettingsTheme.cardRadius,
                    color: NSColor.labelColor.withAlphaComponent(isPressed ? 0.06 : 0.03),
                    in: context
                )
            }
        } else if isPressed {
            SettingsTheme.fillRoundedRect(
                cardRect,
                radius: SettingsTheme.cardRadius,
                color: NSColor.labelColor.withAlphaComponent(0.10),
                in: context
            )
        } else if isHovered {
            SettingsTheme.fillRoundedRect(
                cardRect,
                radius: SettingsTheme.cardRadius,
                color: NSColor.labelColor.withAlphaComponent(0.045),
                in: context
            )
        } else {
            SettingsTheme.fillRoundedRect(
                cardRect,
                radius: SettingsTheme.cardRadius,
                color: SettingsTheme.cardBackground,
                in: context
            )
        }

        SettingsTheme.strokeRoundedRect(
            cardRect,
            radius: SettingsTheme.cardRadius,
            color: isSelected ? SettingsTheme.accent : SettingsTheme.cardBorder,
            lineWidth: 1,
            in: context
        )
    }

    // MARK: 交互

    // 按钮自己处理点击；标签、缩略图与空白都交回整行，否则点文字选不中行，
    // 双击标签也不会触发行编辑。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is NSButton ? hit : self
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateSecondaryActionsVisibility()
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateSecondaryActionsVisibility()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(window)
        isPressed = true
        needsDisplay = true
        onClick?(rowIndex)
        if event.clickCount == 2 {
            onDoubleClick?(rowIndex)
        }
    }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    @objc private func actionTapped(_ sender: NSButton) {
        guard let button = sender as? HistoryActionButton else { return }
        onAction?(button.actionKind, rowIndex)
    }
}

/// 透明表行视图：禁用系统蓝选中底色，由内嵌卡片视图自绘选中框。
private final class HistoryPlainTableRowView: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawBackground(in dirtyRect: NSRect) {}
    override func drawSelection(in dirtyRect: NSRect) {}
}

/// 历史窗口：在窗口层统一拦截列表键盘导航与快捷键操作。
private final class HistoryPanelWindow: NSWindow {

    var onSpace: (() -> Void)?
    var onEscape: (() -> Void)?
    var onReturn: (() -> Void)?
    var onMoveSelection: ((Int) -> Void)?
    var onCopy: (() -> Void)?
    var onDelete: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command {
            if key == "c", !(firstResponder is NSTextView) {
                onCopy?()
                return true
            }
            if key == "w" {
                onEscape?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: onSpace?()
        case 53: onEscape?()
        case 36, 76: onReturn?()
        case 126: onMoveSelection?(-1)
        case 125: onMoveSelection?(1)
        case 51, 117: onDelete?()
        default: super.keyDown(with: event)
        }
    }
}

// MARK: - 文案

/// 行与搜索共用的文案生成。
///
/// 集中在一处：搜索串与行内显示如果各拼一套，用户会看到「屏幕上写着
/// 文件名，但搜文件名搜不到」这类不一致。
///
/// 刻意不加 `@MainActor`：这是一个纯函数集合，输入 `HistoryEntry`
/// （`Sendable`），输出字符串。加隔离只会让调用方（行视图）多一层
/// actor 假设，而不带来任何保护。
private enum HistoryText {

    /// 缓存实例：`DateFormatter` 的构造代价远高于一次 `string(from:)`，
    /// 而整表重建时每行都要格式化一次。
    ///
    /// 只在主线程访问；`DateFormatter` 的读取本身也是线程安全的。
    ///
    /// 实测 Xcode 16 与 27 都已把它标成 `Sendable`，因此不需要
    /// `nonisolated(unsafe)`；加了反而会在严格并发检查下报「不必要」。
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    static func time(for entry: HistoryEntry) -> String {
        dateFormatter.string(from: entry.createdAt)
    }

    static func explicitSource(for entry: HistoryEntry) -> String? {
        var parts: [String] = []
        if let app = entry.source?.appName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !app.isEmpty {
            parts.append(app)
        }
        if let title = entry.source?.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            parts.append(title)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func source(for entry: HistoryEntry) -> String {
        if let explicit = explicitSource(for: entry) {
            return explicit
        }
        return entry.kind == .recording ? "录屏文件" : "本地文件"
    }

    /// 行内文件名：缓存副本不暴露 UUID。
    static func fileName(for entry: HistoryEntry) -> String {
        entry.isCached ? "缓存副本" : entry.fileURL.lastPathComponent
    }

    static func detail(for entry: HistoryEntry, isPresent: Bool) -> String {
        var parts = ["\(entry.pixelWidth) × \(entry.pixelHeight)"]
        if entry.kind == .recording {
            let ext = entry.fileURL.pathExtension.uppercased()
            parts.append(ext.isEmpty ? "录屏" : ext)
        }
        if !isPresent {
            parts.append("文件已移走")
        }
        return parts.joined(separator: " · ")
    }

    static func search(for entry: HistoryEntry) -> String {
        var parts: [String] = [
            entry.kind.displayName,
            entry.kind.rawValue,
            fileName(for: entry),
        ]
        if let app = entry.source?.appName { parts.append(app) }
        if let title = entry.source?.windowTitle { parts.append(title) }
        return parts.joined(separator: "\n").lowercased()
    }
}

// MARK: - 面板

/// 历史记录筛选条件。
private enum HistoryFilter: Equatable {
    case all
    case favorites
    case kind(HistoryEntryKind)
}

// MARK: - 极性反色分段胶囊

/// 历史类型筛选的极性反色分段胶囊。
///
/// - 轨道：柔和控件面 + 极细中性描边，像一条嵌进工具条卡片的凹槽；
/// - 选中段：浅色模式深炭底 + 纯白字，深色模式柔白底 + 深炭字，一眼聚焦；
/// - 选中块不再是「重绘一次」的静态色块，而是一条独立的 `CALayer`：
///   切换「全部 / 已收藏 / 截图 / 长截图 / 录屏」时，实心反色胶囊沿轨道
///   平滑滑行到目标段（连续快速点击会从当前视觉位置接续，不跳闪）；
/// - 未选中段只用克制的中性辅助色，悬停时给一层极浅的提示底。
final class HistoryFilterSegmentedCapsule: NSControl {

    /// 与 `HistoryFilter` 一一对应的分段标题。
    static let defaultTitles = ["全部", "已收藏"]
        + HistoryEntryKind.allCases.map(\.displayName)

    private let titles: [String]
    private var isHoveredIndex: Int? {
        didSet {
            if oldValue != isHoveredIndex { labelsView.hoveredIndex = isHoveredIndex }
        }
    }
    private var trackingArea: NSTrackingArea?

    /// 选中块的独立图层：与文字分层，滑行时才不会盖住标题。
    private let pillLayer = CALayer()
    /// 标题与悬停提示层：压在选中胶囊之上，只负责文字与极浅悬停底。
    private let labelsView = HistoryFilterLabelsView(frame: .zero)

    /// 当前选中的分段下标。
    var selectedIndex: Int = 0 {
        didSet {
            guard oldValue != selectedIndex else { return }
            labelsView.selectedIndex = selectedIndex
            movePill(animated: true)
        }
    }

    /// 用户点击切换分段后回调（参数是新的下标）。
    var onChange: ((Int) -> Void)?

    private static let height: CGFloat = 26
    private static let segmentInset: CGFloat = 2

    private static var titleFont: NSFont { .systemFont(ofSize: 11.5, weight: .medium) }

    private static var segmentMinWidth: CGFloat {
        let widest = defaultTitles
            .map { ($0 as NSString).size(withAttributes: [.font: titleFont]).width }
            .max() ?? 40
        return max(48, ceil(widest) + 20)
    }

    init(titles: [String] = HistoryFilterSegmentedCapsule.defaultTitles) {
        self.titles = titles
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        setAccessibilityLabel("历史类型筛选")

        // 轨道画在控件自身的 backing layer 里；选中胶囊是它下面的子图层，
        // 文字层再压在胶囊之上。三层各司其职，滑行动画因此只碰胶囊。
        wantsLayer = true
        pillLayer.cornerCurve = .continuous
        pillLayer.zPosition = 0

        labelsView.titles = titles
        labelsView.segmentInset = Self.segmentInset
        labelsView.selectedIndex = selectedIndex
        addSubview(labelsView)

        updatePillAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(
            width: Self.segmentMinWidth * CGFloat(titles.count) + Self.segmentInset * 2,
            height: Self.height
        )
    }

    override var acceptsFirstResponder: Bool { true }

    // MARK: - 图层布局

    override func layout() {
        super.layout()
        synchronizeLayers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        synchronizeLayers()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // 轨道底色 / 描边是动态色，外观切换后必须重新解析。
        needsDisplay = true
        updatePillAppearance()
        labelsView.needsDisplay = true
    }

    /// 把轨道、胶囊与文字层同步到当前 bounds。
    ///
    /// 幂等：初始化、布局、外观切换、无窗口测试都会调用它；胶囊只在
    /// 没有进行中的滑行动画时才硬落位，避免 resize 打断正在播放的弹簧。
    private func synchronizeLayers() {
        attachPillLayerIfNeeded()
        labelsView.frame = bounds
        updateTrackGeometry()
        updatePillAppearance()

        let isPillAnimating = pillLayer.animation(forKey: AnShotMotion.AnimationKey.pillPosition) != nil
            || pillLayer.animation(forKey: AnShotMotion.AnimationKey.pillBounds) != nil
        guard !isPillAnimating else { return }
        AnShotMotion.animateSlidingPill(pillLayer, to: pillRect(at: selectedIndex), animated: false)
    }

    /// 把胶囊插到宿主图层最底层（轨道之上、文字层之下）。
    private func attachPillLayerIfNeeded() {
        guard let hostLayer = layer, pillLayer.superlayer !== hostLayer else { return }
        hostLayer.insertSublayer(pillLayer, at: 0)
    }

    private func movePill(animated: Bool) {
        // 还没拿到有效宽度（首次布局前）时先记账，`synchronizeLayers` 会补上。
        guard bounds.width > 0 else { return }
        AnShotMotion.animateSlidingPill(
            pillLayer,
            to: pillRect(at: selectedIndex),
            animated: animated
        )
    }

    private func updatePillAppearance() {
        let dark = SettingsTheme.isDark(for: effectiveAppearance)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if dark {
            pillLayer.backgroundColor = NSColor(white: 1, alpha: 0.16).cgColor
            pillLayer.borderWidth = 0.6
            pillLayer.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        } else {
            pillLayer.backgroundColor = NSColor(white: 1, alpha: 0.96).cgColor
            pillLayer.borderWidth = 0.5
            pillLayer.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
        }
        // 与旧版选中块一致：轨道内缩 2pt 后再横向收 1pt，圆角取高度一半。
        pillLayer.cornerRadius = max(0, (bounds.height - Self.segmentInset * 2) / 2)
        CATransaction.commit()
    }

    /// 分段选中块的精确 frame（与旧版绘制路径逐像素一致）。
    private func pillRect(at index: Int) -> CGRect {
        segmentRect(at: index).insetBy(dx: 1, dy: 0)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseMoved(with event: NSEvent) {
        // 悬停只影响文字层的提示底，`isHoveredIndex` 的 didSet 会驱动重绘。
        isHoveredIndex = segmentIndex(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        isHoveredIndex = nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let index = segmentIndex(at: convert(event.locationInWindow, from: nil)),
              titles.indices.contains(index),
              index != selectedIndex else { return }
        selectedIndex = index
        onChange?(index)
    }

    /// 测试辅助：走与点击完全一致的选择路径。
    func selectSegmentForTesting(_ index: Int) {
        guard titles.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        onChange?(index)
    }

    private func segmentIndex(at point: NSPoint) -> Int? {
        guard bounds.contains(point), !titles.isEmpty else { return nil }
        let track = bounds.insetBy(dx: Self.segmentInset, dy: Self.segmentInset)
        guard track.width > 0 else { return nil }
        let width = track.width / CGFloat(titles.count)
        let raw = Int((point.x - track.minX) / width)
        return min(max(raw, 0), titles.count - 1)
    }

    private func segmentRect(at index: Int) -> CGRect {
        let track = bounds.insetBy(dx: Self.segmentInset, dy: Self.segmentInset)
        let width = track.width / CGFloat(max(1, titles.count))
        return CGRect(
            x: track.minX + width * CGFloat(index),
            y: track.minY,
            width: width,
            height: track.height
        )
    }

    // MARK: - 轨道绘制

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        // 轨道凹槽：控件自身图层只画底与描边，选中块交给 `pillLayer`。
        updateTrackGeometry()
        layer?.backgroundColor = SettingsTheme.polarTrackBackground.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = SettingsTheme.cardBorder.cgColor
    }

    /// 轨道几何（圆角）随 bounds 更新，与动态色解耦：
    /// 布局阶段不必强制重绘，外观切换时再由 `updateLayer` 解析颜色。
    private func updateTrackGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = bounds.height / 2
        layer?.cornerCurve = .continuous
        CATransaction.commit()
    }

    // MARK: - 测试辅助

    /// 分段标题（测试辅助）。
    var titlesForTesting: [String] { titles }

    /// 不依赖窗口布局时机，按当前 bounds 立即完成一次内部布局（测试辅助）。
    func layoutForTesting() {
        needsLayout = true
        layoutSubtreeIfNeeded()
        synchronizeLayers()
        labelsView.needsDisplay = true
        labelsView.displayIfNeeded()
    }

    /// 滑块图层当前的模型 frame（测试辅助）。
    var pillFrameForTesting: CGRect { pillLayer.frame }

    /// 滑块是否正在播放滑行动画（测试辅助）。
    var isPillAnimatingForTesting: Bool {
        !(pillLayer.animationKeys() ?? []).isEmpty
    }

    /// 滑块图层是否被正确压在文字层之下（测试辅助）：滑行时文字必须保持可读。
    var isPillBelowLabelsForTesting: Bool {
        guard let sublayers = layer?.sublayers,
              let pillIndex = sublayers.firstIndex(where: { $0 === pillLayer }),
              let labelsLayer = labelsView.layer,
              let labelsIndex = sublayers.firstIndex(where: { $0 === labelsLayer })
        else { return false }
        return pillIndex < labelsIndex
    }

    /// 指定分段的滑块目标 frame（测试辅助）。
    func pillTargetFrameForTesting(at index: Int) -> CGRect { pillRect(at: index) }
}

// MARK: - 分段胶囊的文字层

/// 分段胶囊的标题与悬停提示层。
///
/// 单独成层的原因：`CALayer` 的子图层永远画在宿主图层内容之上，若把文字
/// 继续画在控件里、把选中块做成子图层，滑行时实心色块会盖住标题。这里
/// 把文字抬到胶囊之上，事件则完全穿透回父级 `NSControl`。
private final class HistoryFilterLabelsView: NSView {

    var titles: [String] = [] {
        didSet {
            if oldValue != titles { needsDisplay = true }
        }
    }

    var selectedIndex: Int = 0 {
        didSet {
            if oldValue != selectedIndex { needsDisplay = true }
        }
    }

    var hoveredIndex: Int? {
        didSet {
            if oldValue != hoveredIndex { needsDisplay = true }
        }
    }

    var segmentInset: CGFloat = 2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // 必须显式成层：非 layer-backed 的子视图会被画进父层内容里，
        // 也就是落在选中胶囊「下面」，滑行时会被实心色块整个盖住。
        wantsLayer = true
        // 自绘文字层只接受绘制，不接受点击：所有鼠标事件都交给父级 NSControl。
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    /// 命中测试直接放弃自己，事件因此落到下方的分段胶囊控件上。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var isOpaque: Bool { false }

    private func segmentRect(at index: Int) -> CGRect {
        let track = bounds.insetBy(dx: segmentInset, dy: segmentInset)
        let width = track.width / CGFloat(max(1, titles.count))
        return CGRect(
            x: track.minX + width * CGFloat(index),
            y: track.minY,
            width: width,
            height: track.height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !titles.isEmpty else { return }

        for (index, title) in titles.enumerated() {
            let rect = segmentRect(at: index).insetBy(dx: 1, dy: 0)
            let selected = index == selectedIndex
            if !selected, hoveredIndex == index {
                SettingsTheme.fillRoundedRect(
                    rect,
                    radius: rect.height / 2,
                    color: SettingsTheme.hoverSurface,
                    in: ctx
                )
            }

            let dark = SettingsTheme.isDark(for: effectiveAppearance)
            let textInk: NSColor
            if selected {
                textInk = dark ? NSColor(white: 0.98, alpha: 1) : NSColor(white: 0.10, alpha: 1)
            } else {
                textInk = dark ? NSColor(white: 0.68, alpha: 1) : NSColor(white: 0.40, alpha: 1)
            }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: selected
                    ? NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                    : NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: textInk,
            ]
            let attributed = NSAttributedString(string: title, attributes: attributes)
            let size = attributed.size()
            attributed.draw(at: NSPoint(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2
            ))
        }
    }
}

/// 历史记录窗口。
@MainActor
final class HistoryPanel: NSObject, NSSearchFieldDelegate, NSWindowDelegate, NSTableViewDataSource,
    NSTableViewDelegate, NSMenuDelegate {

    // MARK: - 对外回调

    /// 用户在访达中显示某个条目。
    var onReveal: ((HistoryEntry) -> Void)?

    /// 用户要求把某个条目重新钉到屏幕上。
    ///
    /// 历史只存路径，重钉意味着**重新读盘**（见 `AppDelegate.pinFromHistory`），
    /// 因此这里只转发意图，不关心能不能读出来。
    var onPin: ((HistoryEntry) -> Void)?

    /// 用户要求一键清空。
    var onClear: (() -> Void)?

    /// 用户要求清理所有源文件已移走（打不开）的条目。
    ///
    /// 面板只负责确认与转发，真正从索引里移除由集成方调 `HistoryStore`。
    /// 为 `nil` 时「清理失效」按钮不会出现。
    var onCleanupMissingFiles: (() -> Void)?

    /// 复制条目对应的图片/录屏文件。
    var onCopy: ((HistoryEntry) -> Void)?

    /// 在标注编辑器中重新打开。
    ///
    /// 面板只转发：能不能重建图像、录屏怎么处理，都由集成方决定。
    var onEdit: ((HistoryEntry) -> Void)?

    /// 从历史列表中移除这一条。
    ///
    /// 面板不自己改 `entries`：列表的真源是 store，删除后由集成方 refresh。
    var onDelete: ((HistoryEntry) -> Void)?

    /// 切换收藏。第二个参数是**切换后**的状态，避免集成方再去查 store。
    var onFavorite: ((HistoryEntry, Bool) -> Void)?

    /// 对条目重新做一次文字识别（右键菜单入口，仅图片类条目可用）。
    var onOCR: ((HistoryEntry) -> Void)?

    /// 面板关闭（红点、⌘W 或 ESC 收起）时通知集成方。
    ///
    /// 历史面板是**按需创建**的：关闭后由 `AppDelegate` 丢掉最后的引用，
    /// 让窗口、列表与缩略图缓存一起销毁，而不是永久驻留一个隐藏窗口。
    /// 回调在窗口关闭后异步执行，集成方必须自行确认窗口确实已不可见。
    var onClose: (() -> Void)?

    // MARK: - 窗口与布局

    /// 标准窗口尺寸（契约 §5）。
    private static let defaultSize = CGSize(width: 720, height: 640)

    /// 内容顶部留出的交通灯空间。
    ///
    /// 隐藏标题后内容铺满整窗，交通灯仍然画在原来的位置。28 是标准标题栏
    /// 高度，再加 24 的页边距，页头才不会被红绿灯压住。
    private static let topInset: CGFloat = 28 + SettingsTheme.margin

    private let window: HistoryPanelWindow
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let countLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let emptyCard = HistorySurfaceView()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptySubtitleLabel = NSTextField(labelWithString: "")
    private let clearButton = SettingsPushButton(title: "清空历史", target: nil, action: nil)
    /// 「清理 N 条失效」紧凑微按钮：与「清空」同一视觉家族但高度对齐 11pt 汇总行，无失效条目时整块隐藏。
    private let cleanupButton = SettingsPushButton(
        title: "清理失效",
        emphasis: .secondary,
        size: .compact,
        target: nil,
        action: nil
    )
    private let searchField = NSSearchField()
    /// 类型筛选：极性反色分段胶囊（替代笨重的原生下拉）。
    private let filterCapsule = HistoryFilterSegmentedCapsule()

    /// 列表右键菜单（懒建一次，之后每次弹出前按落点行刷新状态）。
    private let contextMenu = NSMenu()
    /// 右键落点所在的行；菜单动作在弹出后仍按这一行执行。
    private var contextMenuRowIndex: Int?

    /// 空格预览窗口。懒开懒关，预览关闭时释放图像。
    private let preview = HistoryPreviewPanel()

    // MARK: - 数据

    private var entries: [HistoryEntry] = []

    /// 过滤后的行 → `entries` 下标。行操作靠它 O(1) 取条目。
    private var visibleEntryIndices: [Int] = []

    /// 上一次应用的搜索词（已 trim + 小写）。
    ///
    /// 只在「清空搜索」这类明确的整体切换上做交叉淡化：逐键输入时每帧
    /// 淡入淡出反而像闪烁，安静地即时过滤才是搜索框该有的手感。
    private var lastSearchQuery = ""

    /// 文件存在性后台缓存（避免逐键搜索在主线程同步调用 200 次 fileExists）。
    private var presenceCache: [UUID: Bool] = [:]
    private var hasCompletedInitialPresenceRefresh = false
    private var presenceGeneration = 0
    private var presenceTask: Task<Void, Never>?

    /// 正在异步解码中的缩略图条目集合，防止滚动快速触发重复读取。
    private var loadingThumbnailIDs: Set<UUID> = []

    /// 用 id 而不是下标记住选中项：过滤/刷新会改变下标，id 不会。
    private var selectedEntryID: UUID?

    /// 窗口正在关闭。
    ///
    /// 关窗时我们也会关掉预览，而预览的 `onClose` 会尝试把焦点还给历史窗口。
    /// 若不拦住，`makeKeyAndOrderFront` 会在 `windowWillClose` 期间把窗口
    /// 重新拉回前台——表现为「点了红点，窗口又闪回来」。
    private var isClosing = false
    private var hasPersistedWindowFrame = false

    /// 缩略图只用于屏上几十点，系统内存吃紧时允许回收。
    private let thumbnailCache = NSCache<NSString, NSImage>()

    /// 缩略图缓存上限：24 MiB，按行内 192×128 的像素体积约可容纳 256 张。
    ///
    /// 只设 `countLimit` 不够：长截图时代的缩略图每张可达数 MB，
    /// 200 张的上限意味着上百 MB 常驻。成本按单张 192×128×4 像素字节计，
    /// 与实际缓存条目一一对应（`HistoryThumbnail` 默认输出即该尺寸）。
    private static let thumbnailPixelWidth = 192
    private static let thumbnailPixelHeight = 128
    private static let thumbnailCacheCostLimit = 24 * 1024 * 1024
    private static let thumbnailCacheItemCost =
        thumbnailPixelWidth * thumbnailPixelHeight * 4

    /// 缩略图由 store 定位：面板不该自己拼目录（那会把存储布局复制成两处真相）。
    private let store: HistoryStore

    init(store: HistoryStore) {
        self.store = store
        window = HistoryPanelWindow(
            contentRect: CGRect(
                origin: .zero,
                size: Self.defaultSize
            ),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()

        window.isReleasedWhenClosed = false
        window.title = "历史记录"
        // 与设置窗口一致：标题栏透明、标题隐藏、内容铺满整窗。
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = SettingsTheme.windowBackground
        // 不指定 appearance：跟随系统深浅模式。旧版强制 darkAqua 是它
        // 与设置窗口始终不像的直接原因之一。
        window.isMovableByWindowBackground = true
        window.minSize = CGSize(width: 560, height: 460)
        window.onSpace = { [weak self] in self?.togglePreview() }
        window.onEscape = { [weak self] in self?.escapePressed() }
        window.onReturn = { [weak self] in self?.editSelected() }
        window.onMoveSelection = { [weak self] delta in self?.moveSelection(by: delta) }
        window.onCopy = { [weak self] in self?.copySelected() }
        window.onDelete = { [weak self] in self?.deleteSelected() }
        window.delegate = self

        thumbnailCache.countLimit = 200
        thumbnailCache.totalCostLimit = Self.thumbnailCacheCostLimit

        configureSearchField()
        configureFilterCapsule()
        window.contentView = makeContentView()

        // 记忆历史窗口位置与尺寸（先恢复上次 frame，再绑定 autosaveName）。
        if window.setFrameUsingName("anShotHistoryWindow") {
            hasPersistedWindowFrame = true
        } else {
            repositionIfNeeded()
        }
        window.setFrameAutosaveName("anShotHistoryWindow")

        preview.onClose = { [weak self] in self?.restoreFocusAfterPreview() }
        preview.onCopy = { [weak self] entry in self?.onCopy?(entry) }
        preview.onEdit = { [weak self] entry in self?.onEdit?(entry) }
        preview.onReveal = { [weak self] entry in self?.onReveal?(entry) }
        // 预览窗里的 ↑ / ↓ 直接驱动列表选中并原地换图：预览窗始终保持 key，
        // 用户可以一条接一条翻看，不必先回到历史窗口重新选行。
        preview.onMoveSelection = { [weak self] delta in self?.moveSelectionFromPreview(by: delta) }
    }

    var isVisible: Bool { window.isVisible }

    // MARK: - 诊断

    var debugRowCountForDiagnostics: Int { visibleEntryIndices.count }
    var debugPresentCountForDiagnostics: Int {
        entries.filter { presenceCache[$0.id] ?? $0.isFilePresent }.count
    }
    var debugMissingCountForDiagnostics: Int {
        entries.filter { !(presenceCache[$0.id] ?? $0.isFilePresent) }.count
    }
    var debugSummaryForDiagnostics: String { countLabel.stringValue }

    // MARK: - 测试辅助

    /// 测试注入：缓存条目删除确认的替身；返回 `true` 表示用户点了「删除」。
    /// 默认 `nil` 时走真实 `NSAlert`，生产路径不受影响。
    var confirmCachedDeleteOverride: ((HistoryEntry) -> Bool)?

    /// 测试注入：清理失效记录的二次确认替身；返回 `true` 表示用户点了「清理」。
    /// 默认 `nil` 时走真实 `NSAlert`，生产路径不受影响。
    var confirmCleanupMissingOverride: ((Int) -> Bool)?

    /// 走与窗口层 `Delete` 键完全一致的键盘删除路径。
    func triggerKeyboardDeleteForTesting() {
        deleteSelected()
    }

    /// 走与「清理 N 条失效」按钮完全一致的点击路径。
    func triggerCleanupMissingForTesting() {
        cleanupMissingTapped()
    }

    /// 「清理失效」按钮当前是否可见（隐藏时在汇总行里不占任何宽度）。
    var isCleanupMissingButtonVisibleForTesting: Bool { !cleanupButton.isHidden }

    /// 「清理失效」按钮当前标题。
    var cleanupMissingButtonTitleForTesting: String { cleanupButton.title }

    /// 等待当前一轮后台存在性检查落地（含汇总行与按钮状态刷新）。
    func awaitPresenceRefreshForTesting() async {
        guard let presenceTask else { return }
        await presenceTask.value
    }

    /// 走与空格键完全一致的预览开关路径。
    func togglePreviewForTesting() {
        togglePreview()
    }

    /// 把按键事件交给当前预览窗口，验证 `↑` / `↓` 切条链路。
    func handlePreviewKeyEventForTesting(_ event: NSEvent) {
        preview.handleKeyEventForTesting(event)
    }

    /// 预览窗当前展示的条目 id（`nil` 表示预览没有内容）。
    var previewEntryIDForTesting: UUID? { preview.currentEntryIDForTesting }

    /// 列表当前选中的条目 id。
    var selectedEntryIDForTesting: UUID? { selectedEntryID }

    /// 测试辅助：走与点击极性反色分段胶囊完全一致的筛选切换路径。
    func selectFilterForTesting(index: Int) {
        filterCapsule.selectSegmentForTesting(index)
    }

    /// 在不激活应用的前提下把窗口置为可见并完成布局（测试专用）。
    ///
    /// 与 `show(_:)` 的差别只有前台策略与焦点：数据路径完全一致，
    /// 这样单元测试验证 `refresh(_:)` 的滚动保持时不必抢用户焦点。
    func showForTesting(_ entries: [HistoryEntry]) {
        self.entries = entries
        selectedEntryID = nil
        searchField.stringValue = ""
        filterCapsule.selectedIndex = 0
        schedulePresenceRefresh()
        rebuildRows()
        window.orderFrontRegardless()
        layoutForTesting()
    }

    /// 收尾：把窗口与预览一并移出屏幕，不触碰前台策略（测试专用）。
    func hideForTesting() {
        window.orderOut(nil)
        preview.close()
    }

    /// 供 UI 门禁离线截图审计读取窗口视图树（测试专用）。
    var windowForTesting: NSWindow { window }

    /// 让窗口与列表立即完成一次同步布局（测试专用）。
    func layoutForTesting() {
        window.layoutIfNeeded()
        scrollView.layoutSubtreeIfNeeded()
        tableView.layoutSubtreeIfNeeded()
    }

    /// 当前列表的垂直滚动偏移（测试专用）。
    var scrollOffsetYForTesting: CGFloat {
        scrollView.contentView.bounds.origin.y
    }

    /// 把列表滚动到指定垂直偏移，越界时钳制到合法范围（测试专用）。
    func scrollListForTesting(toOffsetY offsetY: CGFloat) {
        let clipView = scrollView.contentView
        let maxOffsetY = max(0, tableViewDocumentHeight - clipView.bounds.height)
        let origin = NSPoint(
            x: clipView.bounds.origin.x,
            y: min(max(0, offsetY), maxOffsetY)
        )
        clipView.scroll(to: origin)
        scrollView.reflectScrolledClipView(clipView)
    }

    // MARK: - 显示

    /// 显示窗口。
    ///
    /// 每次打开都回到干净状态（无搜索、无筛选、选中第一行）：
    /// 上次关窗口前的过滤条件若留着，用户会以为历史丢了一半。
    func show(_ entries: [HistoryEntry]) {
        let wasVisible = window.isVisible
        self.entries = entries
        selectedEntryID = nil
        searchField.stringValue = ""
        filterCapsule.selectedIndex = 0
        schedulePresenceRefresh()
        rebuildRows()

        if !hasPersistedWindowFrame {
            repositionIfNeeded()
            hasPersistedWindowFrame = true
        }
        ForegroundPolicyCoordinator.acquire("history")
        // 标准窗口要成为 key 才能接收搜索输入与空格预览；菜单栏程序在被
        // 打开窗口时需要显式激活一次，否则窗口只是「浮上来」但没有焦点。
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // 面板每次都从下方 6pt 轻轻托起并淡入；已经可见时（焦点回流）
        // 不重复播放，避免整窗闪一下。减弱动态下直接完全可见。
        if !wasVisible {
            AnShotMotion.animatePanelPresent(window)
        }
        window.makeFirstResponder(window)
    }

    /// 刷新内容（条目变化后调用；窗口未打开时只更新数据）。
    ///
    /// 刷新多为后台增删（例如刚保存了一张截图、或删掉一条）：此时用户
    /// 很可能正在浏览列表中段，重建后必须保持滚动位置，绝不能强制跳回顶部。
    func refresh(_ entries: [HistoryEntry]) {
        self.entries = entries
        guard window.isVisible else { return }
        schedulePresenceRefresh()
        rebuildRows(scrollToTop: false)
        updateFirstResponderAfterRebuild()
    }

    func hide() {
        // 先藏历史窗口再关预览：预览关闭会尝试把焦点还给历史窗口，
        // 那时窗口已经不可见，回调自然变成空操作。
        window.orderOut(nil)
        preview.close()
        ForegroundPolicyCoordinator.release("history")
        // ESC / ⌘W 只 orderOut 不 close，集成方靠这条回调释放整个面板。
        onClose?()
    }

    /// 释放窗口与视图树前的收尾。
    ///
    /// 与 `windowWillClose` 的区别：那里只做「看得见的状态复位」，
    /// 这里还要解除全部回调、停止异步任务并关闭窗口本身，确保面板
    /// 不再被任何闭包或通知 retained，可以正常 deinit。
    func discard() {
        presenceTask?.cancel()
        presenceTask = nil
        loadingThumbnailIDs.removeAll()
        thumbnailCache.removeAllObjects()
        onClose = nil
        onReveal = nil
        onClear = nil
        onPin = nil
        onCopy = nil
        onEdit = nil
        onDelete = nil
        onFavorite = nil
        onCleanupMissingFiles = nil
        onOCR = nil
        // 预览窗的回调会反向驱动本面板，必须先断开再关窗。
        preview.onClose = nil
        preview.onCopy = nil
        preview.onEdit = nil
        preview.onReveal = nil
        preview.onMoveSelection = nil
        preview.close()
        window.delegate = nil
        window.onSpace = nil
        window.onEscape = nil
        window.onReturn = nil
        window.onMoveSelection = nil
        window.onCopy = nil
        window.onDelete = nil
        window.orderOut(nil)
        window.close()
    }

    // MARK: - 页头与工具条

    private func configureSearchField() {
        searchField.placeholderString = "搜索应用、窗口标题、文件名或类型"
        searchField.font = .systemFont(ofSize: 12)
        // 系统外观全部关掉：背景、圆角、描边与聚焦反馈由 `SettingsFieldShell`
        // 统一提供，否则搜索框会带着系统蓝聚焦环成为整页唯一的高饱和处。
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        // 无边框搜索框的内置放大镜不会为文本预留位置，会和占位符叠在一起；
        // 改用外壳里的自绘放大镜作为视觉入口，内置按钮隐藏。
        (searchField.cell as? NSSearchFieldCell)?.searchButtonCell = nil
        // 用 delegate 而不是 target/action：逐键过滤与 NSSearchField 的
        // 「取消按钮清空」「ESC 清空」都走同一条文本变化路径，不会漏刷新。
        searchField.delegate = self
    }

    /// 类型筛选胶囊的初始化：标题顺序与 `HistoryFilter` 的映射严格一一对应。
    private func configureFilterCapsule() {
        filterCapsule.onChange = { [weak self] _ in
            self?.filterChanged()
        }
        filterCapsule.setContentHuggingPriority(.required, for: .horizontal)
        filterCapsule.setContentCompressionResistancePriority(.required, for: .horizontal)
        filterCapsule.toolTip = "按类型或收藏状态筛选历史记录"
    }

    private var selectedFilter: HistoryFilter {
        let index = filterCapsule.selectedIndex
        switch index {
        case 0: return .all
        case 1: return .favorites
        default:
            let offset = index - 2
            guard HistoryEntryKind.allCases.indices.contains(offset) else { return .all }
            return .kind(HistoryEntryKind.allCases[offset])
        }
    }

    private func makeContentView() -> NSView {
        let content = HistoryWindowBackgroundView(frame: CGRect(origin: .zero, size: Self.defaultSize))
        content.autoresizingMask = [.width, .height]

        let header = SettingsHeaderView(
            symbolName: "clock",
            title: "历史记录",
            subtitle: "最近的截图、长截图与录屏记录"
        )

        clearButton.target = self
        clearButton.action = #selector(clearTapped)
        clearButton.toolTip = "清空历史列表、缩略图与历史缓存；不会删除你已经保存的文件"
        clearButton.setContentHuggingPriority(.required, for: .horizontal)
        clearButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let headerBar = NSStackView(views: [header, clearButton])
        headerBar.orientation = .horizontal
        headerBar.alignment = .centerY
        headerBar.spacing = 12
        header.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let toolbar = makeToolbarCard()

        // 采用虚拟化 NSTableView，仅渲染当前可见行，支持千百条记录流畅滚动。
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowHeight = HistoryRowView.tableRowHeight
        tableView.intercellSpacing = .zero
        tableView.selectionHighlightStyle = .none
        tableView.style = .plain
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.gridStyleMask = []
        tableView.dataSource = self
        tableView.delegate = self
        // 右键菜单与行尾图标按钮共用同一套动作语义（含删除确认门禁）。
        configureContextMenu()
        // 支持把历史条目直接拖出到访达、微信、编辑器等外部应用（Phase 5.3）。
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("history"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        configureEmptyCard()

        for view in [headerBar, toolbar, scrollView, emptyCard] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }

        let margin = SettingsTheme.margin

        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.topInset - 6),
            headerBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            headerBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),

            toolbar.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: 12),
            toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            toolbar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),

            scrollView.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            scrollView.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -margin),

            emptyCard.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyCard.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyCard.widthAnchor.constraint(equalToConstant: 360),
            emptyCard.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.leadingAnchor, constant: 24),
            emptyCard.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.trailingAnchor, constant: -24),
        ])
        return content
    }

    /// 工具条卡片：将「清空历史」移出搜索行至页头后，卡片更紧凑且把垂直高度还给列表（首屏完整展示 4 条）。
    private func makeToolbarCard() -> HistorySurfaceView {
        let card = HistorySurfaceView(style: .card)

        // 「清理失效」与「清空历史」同属 `SettingsPushButton` 家族：默认隐藏，
        // 只有真的存在打不开的条目时才以「清理 N 条失效」出现在汇总行里。
        cleanupButton.target = self
        cleanupButton.action = #selector(cleanupMissingTapped)
        cleanupButton.toolTip = "把源文件已移走、已经打不开的条目从历史列表中清理掉"
        cleanupButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        cleanupButton.isHidden = true

        let magnifier = NSImageView()
        magnifier.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        magnifier.contentTintColor = SettingsTheme.secondaryIcon
        magnifier.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        magnifier.translatesAutoresizingMaskIntoConstraints = false
        let searchShell = SettingsFieldShell(control: searchField, leadingAccessory: magnifier)

        countLabel.font = .systemFont(ofSize: 11)
        countLabel.textColor = .secondaryLabelColor
        countLabel.lineBreakMode = .byTruncatingTail
        countLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.alignment = .right
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let summaryRow = NSStackView(views: [countLabel, cleanupButton])
        summaryRow.orientation = .horizontal
        summaryRow.alignment = .centerY
        summaryRow.spacing = 8

        for view in [searchShell, filterCapsule, summaryRow, hintLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(view)
        }

        let pad = SettingsTheme.cardPadding
        NSLayoutConstraint.activate([
            // 第一行：整行宽搜索框，避免右侧误触破坏性「清空」按钮。
            searchShell.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            searchShell.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: pad),
            searchShell.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -pad),

            // 第二行：极性反色分段胶囊。
            filterCapsule.topAnchor.constraint(equalTo: searchShell.bottomAnchor, constant: 8),
            filterCapsule.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: pad),
            filterCapsule.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -pad),

            // 第三行：左放汇总与清理按钮，右放克制快捷键提示。
            summaryRow.topAnchor.constraint(equalTo: filterCapsule.bottomAnchor, constant: 7),
            summaryRow.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: pad),
            summaryRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
            summaryRow.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            summaryRow.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -12),

            hintLabel.centerYAnchor.constraint(equalTo: summaryRow.centerYAnchor),
            hintLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -pad),
        ])
        return card
    }

    private func configureEmptyCard() {
        emptyCard.isHidden = true

        emptyTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        emptyTitleLabel.textColor = .labelColor
        emptyTitleLabel.alignment = .center

        emptySubtitleLabel.font = .systemFont(ofSize: 11)
        emptySubtitleLabel.textColor = .secondaryLabelColor
        emptySubtitleLabel.alignment = .center
        emptySubtitleLabel.lineBreakMode = .byWordWrapping
        emptySubtitleLabel.maximumNumberOfLines = 2

        for view in [emptyTitleLabel, emptySubtitleLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            emptyCard.addSubview(view)
        }

        NSLayoutConstraint.activate([
            emptyTitleLabel.topAnchor.constraint(equalTo: emptyCard.topAnchor, constant: 22),
            emptyTitleLabel.leadingAnchor.constraint(equalTo: emptyCard.leadingAnchor, constant: 24),
            emptyTitleLabel.trailingAnchor.constraint(equalTo: emptyCard.trailingAnchor, constant: -24),

            emptySubtitleLabel.topAnchor.constraint(equalTo: emptyTitleLabel.bottomAnchor, constant: 6),
            emptySubtitleLabel.leadingAnchor.constraint(equalTo: emptyCard.leadingAnchor, constant: 24),
            emptySubtitleLabel.trailingAnchor.constraint(equalTo: emptyCard.trailingAnchor, constant: -24),
            emptySubtitleLabel.bottomAnchor.constraint(equalTo: emptyCard.bottomAnchor, constant: -22),
        ])
    }

    // MARK: - 列表刷新

    // MARK: - 列表刷新与后台存在性缓存

    /// 在后台并发线程批量校验历史条目源文件存在性，彻底消除主线程搜索卡顿。
    private func schedulePresenceRefresh() {
        presenceGeneration += 1
        let generation = presenceGeneration
        presenceTask?.cancel()
        let items = entries.map { ($0.id, $0.filePath) }
        guard !items.isEmpty else {
            presenceCache.removeAll()
            hasCompletedInitialPresenceRefresh = true
            return
        }
        hasCompletedInitialPresenceRefresh = false

        presenceTask = Task { @MainActor [weak self] in
            let computed = await Task.detached(priority: .utility) {
                var map: [UUID: Bool] = [:]
                map.reserveCapacity(items.count)
                let fm = FileManager.default
                for (id, path) in items {
                    if Task.isCancelled { break }
                    map[id] = fm.fileExists(atPath: path)
                }
                return map
            }.value

            guard let self, self.presenceGeneration == generation, !Task.isCancelled else { return }
            self.presenceCache = computed
            self.hasCompletedInitialPresenceRefresh = true
            self.applyPresenceUpdatesToVisibleRows()
            self.updateSummary()
        }
    }

    private func isEntryPresent(_ entry: HistoryEntry) -> Bool {
        presenceCache[entry.id] ?? true
    }

    private func applyPresenceUpdatesToVisibleRows() {
        let visibleRange = tableView.rows(in: tableView.visibleRect)
        let start = max(0, visibleRange.location)
        let end = min(visibleEntryIndices.count, visibleRange.location + visibleRange.length)
        for rowIndex in start..<end {
            guard let rowView = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? HistoryRowView else {
                continue
            }
            let entry = entries[visibleEntryIndices[rowIndex]]
            rowView.updatePresence(isEntryPresent(entry), for: entry)
        }
    }

    /// 重建可见行。
    ///
    /// - Parameters:
    ///   - scrollToTop: 是否回到顶部；后台增删的回填要传 `false` 以保住滚动位置。
    ///   - crossDissolve: 是否给列表区域挂一次轻量交叉淡化（筛选切换 / 清空搜索）。
    private func rebuildRows(scrollToTop: Bool = true, crossDissolve: Bool = false) {
        let query = searchField.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        lastSearchQuery = query
        let filter = selectedFilter

        visibleEntryIndices.removeAll(keepingCapacity: true)
        for (index, entry) in entries.enumerated() {
            switch filter {
            case .all:
                break
            case .favorites:
                guard entry.isFavorite else { continue }
            case .kind(let targetKind):
                guard entry.kind == targetKind else { continue }
            }
            guard query.isEmpty || HistoryText.search(for: entry).contains(query) else { continue }
            visibleEntryIndices.append(index)
        }

        // 过滤后原选中项可能消失；下落第一行，保证空格总有预览目标。
        if let selectedEntryID,
           !visibleEntryIndices.contains(where: { entries[$0].id == selectedEntryID }) {
            self.selectedEntryID = nil
        }
        if selectedEntryID == nil, let first = visibleEntryIndices.first {
            selectedEntryID = entries[first].id
        }

        // 非「回到顶部」的刷新（后台增删）先记下当前滚动偏移：`reloadData()`
        // 会把 clipView 拽回原点，之后要把它按新内容高度钳制着放回去。
        let clipView = scrollView.contentView
        let savedOrigin = scrollToTop ? nil : clipView.bounds.origin

        tableView.reloadData()

        // 只挂一次 0.18s 的 `.fade` 过渡：不改布局、不拦滚轮，内容整体换一批
        // 时眼睛有「换页」的落点，而不是硬闪一下。减弱动态下它是空操作。
        if crossDissolve {
            AnShotMotion.animateLayerCrossDissolve(scrollView.layer)
        }

        if let savedOrigin {
            // 行数变化后内容高度随之变化：旧偏移可能超过新的最大滚动量，
            // 钳制到 `[0, 内容高度 - 视口高度]` 再写回，避免出现越界空白。
            // 列表已空（例如删掉最后一条）时唯一合法的位置就是顶部。
            let maxOffsetY = visibleEntryIndices.isEmpty
                ? 0
                : max(0, tableViewDocumentHeight - clipView.bounds.height)
            let restoredOrigin = NSPoint(
                x: savedOrigin.x,
                y: min(max(0, savedOrigin.y), maxOffsetY)
            )
            clipView.scroll(to: restoredOrigin)
            scrollView.reflectScrolledClipView(clipView)
        } else if !visibleEntryIndices.isEmpty {
            tableView.scrollRowToVisible(0)
        }

        updateSummary()
        updateHint()
        updateEmptyState()
        // 禁用态外观由 SettingsPushButton.draw 统一绘制。
        clearButton.isEnabled = !entries.isEmpty
    }

    /// 表格文档的精确内容高度（按最新可见行数与固定行高计算，避免删行后误读尚未收缩的旧 frame 高度）。
    private var tableViewDocumentHeight: CGFloat {
        CGFloat(visibleEntryIndices.count) * (tableView.rowHeight + tableView.intercellSpacing.height)
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        visibleEntryIndices.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < visibleEntryIndices.count else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("HistoryRowCell")
        let rowView: HistoryRowView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? HistoryRowView {
            rowView = reused
        } else {
            rowView = HistoryRowView(frame: .zero)
            rowView.identifier = identifier
        }

        let entry = entries[visibleEntryIndices[row]]
        var availability = HistoryRowView.Availability()
        availability.copy = onCopy != nil
        availability.edit = onEdit != nil
        availability.pin = onPin != nil
        availability.reveal = onReveal != nil
        availability.delete = onDelete != nil
        availability.favorite = onFavorite != nil
        rowView.availability = availability

        rowView.configure(
            entry: entry,
            rowIndex: row,
            isPresent: isEntryPresent(entry),
            thumbnail: cachedOrLoadThumbnailAsync(for: entry, rowIndex: row),
            isSelected: entry.id == selectedEntryID
        )
        rowView.onClick = { [weak self] index in self?.selectRow(index) }
        rowView.onDoubleClick = { [weak self] index in self?.editRow(index) }
        rowView.onAction = { [weak self] action, index in self?.perform(action, rowIndex: index) }
        return rowView
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        HistoryPlainTableRowView()
    }

    /// 支持将历史列表中的截图/录屏直接拖拽出窗口投递到访达、微信、Slack 或编辑器。
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard row >= 0, row < visibleEntryIndices.count else { return nil }
        let entry = entries[visibleEntryIndices[row]]
        guard isEntryPresent(entry) else { return nil }
        return entry.fileURL as NSURL
    }

    private func updateSummary() {
        updateCleanupButton()
        guard !entries.isEmpty else {
            countLabel.stringValue = "共 0 条"
            return
        }
        let total = entries.count
        let shown = visibleEntryIndices.count
        var text = shown == total ? "共 \(total) 条" : "显示 \(shown) / 共 \(total) 条"
        // 首次异步盘检完成前避免虚报「可打开 N 条」，盘检完成后如实呈现可用与失效计数。
        if hasCompletedInitialPresenceRefresh {
            let present = entries.lazy.filter { self.isEntryPresent($0) }.count
            let missing = total - present
            if missing > 0 {
                text += " · 可打开 \(present) 条 · 其余 \(missing) 条文件已移走"
            }
        }
        countLabel.stringValue = text
    }

    /// 缺失文件条目数：以后台存在性缓存为准，与行内橙色标注是同一份结论。
    private var missingEntryCount: Int {
        entries.reduce(0) { partial, entry in
            partial + (isEntryPresent(entry) ? 0 : 1)
        }
    }

    /// 「清理 N 条失效」按钮只在「确实有失效条目」且「集成方接了清理回调」时出现；
    /// 其余情况直接隐藏，栈视图会自动把它从汇总行里摘掉、不占宽度。
    private func updateCleanupButton() {
        let missing = missingEntryCount
        let isAvailable = missing > 0 && onCleanupMissingFiles != nil
        cleanupButton.isHidden = !isAvailable
        guard isAvailable else { return }
        cleanupButton.title = "清理 \(missing) 条失效"
        cleanupButton.invalidateIntrinsicContentSize()
    }

    private func updateHint() {
        var parts = ["空格预览"]
        if onEdit != nil {
            parts.append("双击编辑")
        }
        parts.append("⌘C 复制")
        hintLabel.stringValue = parts.joined(separator: " · ")
    }

    private func updateEmptyState() {
        let isEmpty = visibleEntryIndices.isEmpty
        emptyCard.isHidden = !isEmpty
        guard isEmpty else { return }

        if entries.isEmpty {
            emptyTitleLabel.stringValue = "还没有历史记录"
            emptySubtitleLabel.stringValue = "截图、长截图或录屏完成后会自动出现在这里。"
        } else {
            emptyTitleLabel.stringValue = "没有匹配的记录"
            emptySubtitleLabel.stringValue = "换个关键词，或把筛选条件切回「全部」。"
        }
    }

    /// 优先从内存缓存取缩略图；未命中时异步从磁盘解码并自动迁移旧版大图缩略图。
    private func cachedOrLoadThumbnailAsync(for entry: HistoryEntry, rowIndex: Int) -> NSImage? {
        let key = entry.id.uuidString as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }
        guard !loadingThumbnailIDs.contains(entry.id),
              let url = store.thumbnailURL(for: entry) else {
            return nil
        }

        let entryID = entry.id
        let maxW = Self.thumbnailPixelWidth
        let maxH = Self.thumbnailPixelHeight
        let itemCost = Self.thumbnailCacheItemCost
        loadingThumbnailIDs.insert(entryID)

        Task { @MainActor [weak self] in
            // 后台仅返回 Sendable 的 CGImage 与像素成本，再回到主线程封装 NSImage，兼容 macOS 13 并发检查。
            let loaded: (cgImage: CGImage, cost: Int)? = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    return nil
                }
                let pixelWidth = cgImage.width
                let pixelHeight = cgImage.height

                // 旧版本长截图缩略图体积过大时，在后台一次性降采样并写回。
                if pixelWidth > maxW || pixelHeight > maxH {
                    if let data = HistoryThumbnail.makePNG(from: cgImage),
                       let migratedSource = CGImageSourceCreateWithData(data as CFData, nil),
                       let migratedCG = CGImageSourceCreateImageAtIndex(migratedSource, 0, nil) {
                        try? data.write(to: url, options: .atomic)
                        return (migratedCG, itemCost)
                    }
                }
                let cost = max(pixelWidth * pixelHeight * 4, itemCost)
                return (cgImage, cost)
            }.value

            guard let self else { return }
            self.loadingThumbnailIDs.remove(entryID)
            guard let loaded else { return }

            let image = NSImage(
                cgImage: loaded.cgImage,
                size: NSSize(width: loaded.cgImage.width, height: loaded.cgImage.height)
            )
            self.thumbnailCache.setObject(image, forKey: key, cost: loaded.cost)
            if let currentVisibleIndex = self.visibleEntryIndices.firstIndex(where: { self.entries[$0].id == entryID }),
               let cell = self.tableView.view(atColumn: 0, row: currentVisibleIndex, makeIfNecessary: false) as? HistoryRowView {
                cell.updateThumbnail(image)
            }
        }
        return nil
    }

    // MARK: - 选择与定位

    private func entry(forRow rowIndex: Int) -> HistoryEntry? {
        guard rowIndex >= 0, rowIndex < visibleEntryIndices.count else { return nil }
        return entries[visibleEntryIndices[rowIndex]]
    }

    private var selectedEntry: HistoryEntry? {
        guard let selectedEntryID else { return nil }
        return entries.first { $0.id == selectedEntryID }
    }

    private var firstVisibleEntry: HistoryEntry? {
        guard let index = visibleEntryIndices.first else { return nil }
        return entries[index]
    }

    private func selectRow(_ rowIndex: Int) {
        guard let entry = entry(forRow: rowIndex) else { return }
        selectedEntryID = entry.id
        updateSelectionHighlight()
        if preview.isVisible {
            showPreview(for: entry, makeKey: false)
        }
    }

    private func updateSelectionHighlight() {
        let visibleRange = tableView.rows(in: tableView.visibleRect)
        let start = max(0, visibleRange.location)
        let end = min(visibleEntryIndices.count, visibleRange.location + visibleRange.length)
        for rowIndex in start..<end {
            if let rowView = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? HistoryRowView {
                rowView.setSelected(rowView.entryID == selectedEntryID)
            }
        }
    }

    /// 预览窗内按 `↑` / `↓`：复用列表的选中移动逻辑，并以 `makeKey: false`
    /// 原地刷新预览内容 —— 预览窗始终保持 key，用户可以连续按键丝滑翻看多条记录。
    private func moveSelectionFromPreview(by delta: Int) {
        guard preview.isVisible else { return }
        moveSelection(by: delta)
    }

    private func moveSelection(by delta: Int) {
        guard !visibleEntryIndices.isEmpty else { return }
        let currentVisibleIndex = selectedEntryID.flatMap { id in
            visibleEntryIndices.firstIndex { entries[$0].id == id }
        }
        let targetIndex: Int
        if let current = currentVisibleIndex {
            targetIndex = min(max(0, current + delta), visibleEntryIndices.count - 1)
        } else {
            targetIndex = delta >= 0 ? 0 : visibleEntryIndices.count - 1
        }
        guard targetIndex != currentVisibleIndex || selectedEntryID == nil else { return }
        let entry = entries[visibleEntryIndices[targetIndex]]
        selectedEntryID = entry.id
        tableView.scrollRowToVisible(targetIndex)
        updateSelectionHighlight()
        if preview.isVisible {
            showPreview(for: entry, makeKey: false)
        }
    }

    private func focusSelectedRow() {
        guard window.isVisible, window.isKeyWindow else { return }
        window.makeFirstResponder(window)
    }

    private func makeSelectedRowFirstResponder() {
        guard window.isVisible else { return }
        window.makeFirstResponder(window)
    }

    /// 预览关闭后把键盘交回历史窗口。
    ///
    /// 只有这里与 `show()` 会主动抢 key：后台刷新（例如又保存了一张截图）
    /// 不应把焦点从用户当前的应用里拽走。
    private func restoreFocusAfterPreview() {
        guard window.isVisible, !isClosing else { return }
        window.makeKeyAndOrderFront(nil)
        makeSelectedRowFirstResponder()
    }

    /// 重建后如果焦点原本不在搜索框，保持窗口层接收方向键/空格快捷键。
    private func updateFirstResponderAfterRebuild() {
        let responder = window.firstResponder
        guard !(responder is NSTextView) else { return }
        focusSelectedRow()
    }

    // MARK: - 键盘

    private func copySelected() {
        guard let entry = selectedEntry, isEntryPresent(entry) else { return }
        onCopy?(entry)
    }

    private func deleteSelected() {
        guard let entry = selectedEntry else { return }
        // 键盘 Delete 与行内垃圾桶共用 `requestDelete`：缓存副本必须先确认。
        // 取消确认时选中行保持不动，连续按键不会把选择「吃掉」。
        requestDelete(entry, movingSelectionToNeighbor: true)
    }

    /// 删除条目的唯一入口：行内垃圾桶与键盘 `Delete` 都走这里。
    ///
    /// 缓存副本是历史目录里的唯一一份数据，删除前必须二次确认；用户取消时
    /// 整个操作静默中止（不移动选中行、不关预览、不回调 `onDelete`）。
    /// 用户保存过的源文件条目只移出历史列表，源文件不会被触碰。
    private func requestDelete(_ entry: HistoryEntry, movingSelectionToNeighbor: Bool = false) {
        // 没有删除回调说明集成方不支持删除，此时连确认弹窗都不该出现。
        guard onDelete != nil else { return }
        guard confirmDeletionIfNeeded(for: entry) else { return }

        if movingSelectionToNeighbor,
           let currentVisible = visibleEntryIndices.firstIndex(where: { entries[$0].id == entry.id }) {
            // 先选定相邻行再通知删除，保证连续按 Delete 时焦点平滑顺延。
            let nextVisible = currentVisible + 1 < visibleEntryIndices.count
                ? currentVisible + 1
                : (currentVisible - 1 >= 0 ? currentVisible - 1 : nil)
            selectedEntryID = nextVisible.map { entries[visibleEntryIndices[$0]].id }
        }

        onDelete?(entry)
        if preview.isVisible {
            if let next = selectedEntry {
                showPreview(for: next, makeKey: false)
            } else {
                preview.close()
            }
        }
    }

    /// 缓存副本的删除确认门禁；非缓存条目直接放行。
    ///
    /// `confirmCachedDeleteOverride` 是单元测试注入点：测试里不能弹真实
    /// `NSAlert`，通过它直接给出「确认 / 取消」结果，生产路径默认走弹窗。
    private func confirmDeletionIfNeeded(for entry: HistoryEntry) -> Bool {
        guard entry.isCached else { return true }
        if let confirmCachedDeleteOverride {
            return confirmCachedDeleteOverride(entry)
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除该历史缓存副本？"
        alert.informativeText = "这是仅保存在历史缓存中的唯一副本，删除后无法恢复。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func editSelected() {
        guard let entry = selectedEntry else { return }
        guard onEdit != nil, isEntryPresent(entry) else { return }
        onEdit?(entry)
    }

    private func editRow(_ rowIndex: Int) {
        guard let entry = entry(forRow: rowIndex) else { return }
        selectRow(rowIndex)
        guard onEdit != nil, isEntryPresent(entry) else { return }
        onEdit?(entry)
    }

    private func togglePreview() {
        if preview.isVisible {
            preview.close()
            return
        }
        // 没有选中项时（例如刚过滤完）把预览目标落到第一行，而不是沉默。
        if selectedEntry == nil, let first = firstVisibleEntry {
            selectedEntryID = first.id
            updateSelectionHighlight()
        }
        guard let entry = selectedEntry else { return }
        showPreview(for: entry, makeKey: true)
    }

    private func showPreview(for entry: HistoryEntry, makeKey: Bool) {
        let thumbnail = thumbnailCache.object(forKey: entry.id.uuidString as NSString)
        preview.show(entry, thumbnail: thumbnail, relativeTo: window, makeKey: makeKey)
    }

    private func escapePressed() {
        if preview.isVisible {
            preview.close()
            return
        }
        if !searchField.stringValue.isEmpty {
            searchField.stringValue = ""
            rebuildRows()
            focusSelectedRow()
            return
        }
        hide()
    }

    private func repositionIfNeeded() {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = window.frame.size
        // 贴右边缘、垂直居中；窗口比可视区还大时（例如小屏 + 放大 UI），
        // 至少保证左上角在屏幕内，而不是整块跑到屏幕外。
        let x = max(
            visible.minX + SettingsTheme.margin,
            visible.maxX - size.width - SettingsTheme.margin
        )
        let y = min(
            max(visible.minY + SettingsTheme.margin, visible.midY - size.height / 2),
            visible.maxY - size.height - SettingsTheme.margin
        )
        window.setFrameOrigin(CGPoint(x: x, y: y))
    }

    // MARK: - 右键菜单

    /// 列表右键菜单：与行尾图标按钮同一套动作语义。
    ///
    /// 菜单项的可用性在 `menuNeedsUpdate(_:)` 里按右键落点那一行实时计算；
    /// 删除与行内垃圾桶、键盘 Delete 收敛到 `requestDelete`，确认门禁只维护一处。
    private func configureContextMenu() {
        contextMenu.delegate = self
        contextMenu.autoenablesItems = false

        let descriptors: [(HistoryRowAction, String)?] = [
            (.copy, "复制"),
            (.edit, "编辑"),
            (.pin, "钉在屏幕上"),
            (.reveal, "在访达中显示"),
            (.ocr, "识别文字"),
            nil,
            (.favorite, "收藏"),
            nil,
            (.delete, "删除"),
        ]
        for descriptor in descriptors {
            guard let (action, title) = descriptor else {
                contextMenu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(
                title: title,
                action: #selector(contextMenuActionTapped(_:)),
                keyEquivalent: ""
            )
            item.target = self
            // 用原始值承载动作：菜单与行内按钮共用 `perform` 的同一个分派。
            item.tag = action.rawValue
            contextMenu.addItem(item)
        }
        tableView.menu = contextMenu
    }

    /// 右键菜单每次弹出前，按 `clickedRow` 定位条目并刷新标题与可用性。
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === contextMenu else { return }
        let row = tableView.clickedRow
        guard validRowIndex(row), let entry = entry(forRow: row) else {
            // 右键落在空白处：菜单不提供任何可执行动作（全部置灰）。
            contextMenuRowIndex = nil
            for item in menu.items where !item.isSeparatorItem {
                item.isEnabled = false
            }
            return
        }
        contextMenuRowIndex = row
        // 右键先把该行选中：菜单动作与列表选中态保持一致，删除后相邻行的
        // 选中顺延也符合直觉（与访达的右键行为一致）。
        selectRow(row)

        let isPresent = isEntryPresent(entry)
        let isRecording = entry.kind == .recording
        for item in menu.items where !item.isSeparatorItem {
            guard let action = HistoryRowAction(rawValue: item.tag) else { continue }
            switch action {
            case .copy:
                item.isEnabled = isPresent && onCopy != nil
            case .edit:
                // 与行尾铅笔按钮同一判据：录屏的「编辑」由集成方决定打开方式。
                item.isEnabled = isPresent && onEdit != nil
            case .pin:
                // 录屏条目不支持固定在屏幕上，与行尾图钉按钮提示语义保持一致。
                item.isEnabled = isPresent && !isRecording && onPin != nil
            case .reveal:
                item.isEnabled = isPresent && onReveal != nil
            case .ocr:
                item.isEnabled = isPresent && !isRecording && onOCR != nil
            case .favorite:
                item.title = entry.isFavorite ? "取消收藏" : "收藏"
                item.isEnabled = onFavorite != nil
            case .delete:
                item.isEnabled = onDelete != nil
            }
        }
    }

    @objc private func contextMenuActionTapped(_ sender: NSMenuItem) {
        guard let action = HistoryRowAction(rawValue: sender.tag),
              let row = contextMenuRowIndex,
              validRowIndex(row) else {
            return
        }
        perform(action, rowIndex: row)
    }

    // MARK: - 动作

    private func perform(_ action: HistoryRowAction, rowIndex: Int) {
        guard let entry = entry(forRow: rowIndex) else { return }
        switch action {
        case .copy:
            onCopy?(entry)
        case .edit:
            editRow(rowIndex)
        case .pin:
            onPin?(entry)
        case .reveal:
            onReveal?(entry)
        case .ocr:
            onOCR?(entry)
        case .delete:
            // 与键盘 Delete 收敛到同一入口，确认门禁只维护一处。
            requestDelete(entry)
        case .favorite:
            toggleFavorite(rowIndex: rowIndex, entry: entry)
        }
    }

    private func toggleFavorite(rowIndex: Int, entry: HistoryEntry) {
        guard validRowIndex(rowIndex) else { return }
        var updated = entry
        updated.isFavorite.toggle()
        // 本地数组先改：收藏是即时反馈，不该等集成方 refresh 回填。
        entries[visibleEntryIndices[rowIndex]] = updated
        if let rowView = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? HistoryRowView {
            rowView.setFavorite(updated.isFavorite)
        }
        onFavorite?(updated, updated.isFavorite)
    }

    private func validRowIndex(_ rowIndex: Int) -> Bool {
        rowIndex >= 0 && rowIndex < visibleEntryIndices.count
    }

    /// 搜索框文本变化（含取消按钮与 ESC 清空）。
    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSSearchField,
              field === searchField else { return }
        let currentQuery = searchField.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        // 只有「原本有词 → 被清空」才做交叉淡化；逐键输入保持即时安静。
        let didClearSearch = !lastSearchQuery.isEmpty && currentQuery.isEmpty
        rebuildRows(crossDissolve: didClearSearch)
        updateFirstResponderAfterRebuild()
    }

    /// 搜索框获得焦点时仍允许使用 `↑ / ↓` 在列表里切行与联动预览。
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === searchField else { return false }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            moveSelection(by: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            moveSelection(by: 1)
            return true
        }
        return false
    }

    @objc private func filterChanged() {
        rebuildRows(crossDissolve: true)
        updateFirstResponderAfterRebuild()
    }

    @objc private func clearTapped() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "清空历史记录？"
        alert.informativeText = "只清除历史列表、缩略图与历史缓存副本，不会删除你已经保存的截图文件。"
        let confirmButton = alert.addButton(withTitle: "清空历史")
        confirmButton.hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        preview.close()
        onClear?()
    }

    /// 「清理 N 条失效」：与「清空」一样先二次确认，确认后只转发意图，
    /// 真正的索引变更由集成方执行（面板的条目始终以 store 为唯一真源）。
    @objc private func cleanupMissingTapped() {
        let missing = missingEntryCount
        guard missing > 0, onCleanupMissingFiles != nil else { return }
        guard confirmCleanupMissing(missingCount: missing) else { return }
        onCleanupMissingFiles?()
    }

    /// 清理失效记录的确认门禁。
    ///
    /// `confirmCleanupMissingOverride` 是单元测试注入点：测试里不能弹真实
    /// `NSAlert`，通过它直接给出「确认 / 取消」结果，生产路径默认走弹窗。
    private func confirmCleanupMissing(missingCount: Int) -> Bool {
        if let confirmCleanupMissingOverride {
            return confirmCleanupMissingOverride(missingCount)
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "清理 \(missingCount) 条失效记录？"
        alert.informativeText = """
            这些条目的源文件已经不在原位置，清理只是把它们从历史列表中移除，\
            不会删除任何已经保存的文件。
            """
        alert.addButton(withTitle: "清理")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - NSWindowDelegate

    /// 用户点标题栏红点时不会走 `hide()`；这里补齐预览窗口的收尾。
    func windowWillClose(_ notification: Notification) {
        isClosing = true
        // 预览的 `onClose` 会尝试归还焦点；`isClosing` 让那次回交成为空操作。
        preview.close()
        isClosing = false
        presenceTask?.cancel()
        presenceTask = nil
        loadingThumbnailIDs.removeAll()

        visibleEntryIndices.removeAll()
        tableView.reloadData()
        thumbnailCache.removeAllObjects()
        ForegroundPolicyCoordinator.release("history")
        // 红点 / performClose 走的是这里：通知集成方释放面板引用。
        onClose?()
    }
}
