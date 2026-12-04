//
//  SettingsDetailSheetPanel.swift
//  AnShotUI
//
//  与设置窗口 100% 同源美学的原生 Sheet 抽屉面板（用于展示 MCP 接入说明、
//  Skill 原文预览等详情内容），替代视觉割裂的系统大图标 NSAlert。
//
//  生命周期纪律：
//  - 仅在用户点击「查看」时按需创建，关闭 Sheet 后调用方立即释放，保持空闲零窗口。
//  - 所有图层颜色均在 `updateLayer()` 中动态解析，深浅色外观实时无缝适配。
//
import AppKit

/// 同源动态表面底板视图：自动跟随深浅色模式实时解析背景色与描边色。
private final class SheetDynamicSurfaceView: NSView {

    private let fillProvider: () -> NSColor
    private let borderProvider: (() -> NSColor)?
    private let cornerRadius: CGFloat

    init(
        cornerRadius: CGFloat = 0,
        fill: @escaping () -> NSColor,
        border: (() -> NSColor)? = nil
    ) {
        self.cornerRadius = cornerRadius
        self.fillProvider = fill
        self.borderProvider = border
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = fillProvider().cgColor
            layer.cornerRadius = cornerRadius
            if cornerRadius > 0 {
                layer.cornerCurve = .continuous
            }
            if let borderProvider {
                layer.borderWidth = 1
                layer.borderColor = borderProvider().cgColor
            } else {
                layer.borderWidth = 0
                layer.borderColor = nil
            }
        }
    }
}

/// 顶置圆角翻转视图：确保滚动区内容始终从顶部开始自然排布。
private final class SheetFlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// 等宽工具名小胶囊，用于 MCP 能力清单的左列对齐。
private final class SheetCodeBadgeView: NSView {

    private let label = NSTextField(labelWithString: "")

    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        label.stringValue = text
        label.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = SettingsTheme.insetBackground.cgColor
            layer.cornerRadius = 5.5
            layer.cornerCurve = .continuous
        }
    }
}

/// 设置窗口同源原生 Sheet 详情面板（支持 `Esc` 关闭、深浅外观自适应与零悬停闪烁按钮）。
@MainActor
final class SettingsDetailSheetPanel: NSPanel {

    private var onCloseAction: (() -> Void)?
    private var buttonHandlers: [ObjectIdentifier: () -> Void] = [:]

    init(
        size: NSSize,
        symbolName: String,
        title: String,
        subtitle: String,
        bodyView: NSView,
        leftFooterButtons: [(title: String, emphasis: SettingsPushButton.Emphasis, action: () -> Void)] = [],
        rightFooterButtons: [(title: String, emphasis: SettingsPushButton.Emphasis, action: () -> Void)],
        onClose: @escaping () -> Void
    ) {
        self.onCloseAction = onClose
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        backgroundColor = SettingsTheme.windowBackground
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true

        let root = SheetDynamicSurfaceView(fill: { SettingsTheme.windowBackground })
        root.translatesAutoresizingMaskIntoConstraints = true
        root.frame = NSRect(origin: .zero, size: size)
        root.autoresizingMask = [.width, .height]
        contentView = root

        // ── 顶部标题区
        let headerView = buildHeaderView(symbolName: symbolName, title: title, subtitle: subtitle)
        let topDivider = SheetDynamicSurfaceView(fill: { SettingsTheme.rowSeparator })
        let bottomDivider = SheetDynamicSurfaceView(fill: { SettingsTheme.rowSeparator })
        let footerView = buildFooterView(leftButtons: leftFooterButtons, rightButtons: rightFooterButtons)

        bodyView.translatesAutoresizingMaskIntoConstraints = false

        for sub in [headerView, topDivider, bodyView, bottomDivider, footerView] {
            root.addSubview(sub)
        }

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            headerView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            headerView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            topDivider.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 14),
            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            bodyView.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 16),
            bodyView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            bodyView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            bodyView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -16),

            bottomDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),
            bottomDivider.bottomAnchor.constraint(equalTo: footerView.topAnchor, constant: -12),

            footerView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footerView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footerView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
        ])
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCloseAction?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCloseAction?()
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - 布局组装

    private func buildHeaderView(symbolName: String, title: String, subtitle: String) -> NSView {
        let badge = SheetDynamicSurfaceView(
            cornerRadius: 8.5,
            fill: { SettingsTheme.accentSoft }
        )
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        iconView.contentTintColor = SettingsTheme.accent
        badge.addSubview(iconView)
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 32),
            badge.heightAnchor.constraint(equalToConstant: 32),
            iconView.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
        ])

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor

        let subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 2

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let closeButton = SettingsIconButton(
            symbolName: "xmark",
            toolTip: "关闭（Esc）",
            target: self,
            action: #selector(handleCloseButton)
        )

        let row = NSStackView(views: [badge, textStack, closeButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func buildFooterView(
        leftButtons: [(title: String, emphasis: SettingsPushButton.Emphasis, action: () -> Void)],
        rightButtons: [(title: String, emphasis: SettingsPushButton.Emphasis, action: () -> Void)]
    ) -> NSView {
        var views: [NSView] = []
        for spec in leftButtons {
            views.append(makeActionButton(spec.title, emphasis: spec.emphasis, action: spec.action))
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        views.append(spacer)
        for spec in rightButtons {
            views.append(makeActionButton(spec.title, emphasis: spec.emphasis, action: spec.action))
        }
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func makeActionButton(
        _ title: String,
        emphasis: SettingsPushButton.Emphasis,
        action: @escaping () -> Void
    ) -> SettingsPushButton {
        let button = SettingsPushButton(
            title: title,
            emphasis: emphasis,
            target: self,
            action: #selector(handleDynamicActionButton(_:))
        )
        buttonHandlers[ObjectIdentifier(button)] = action
        return button
    }

    @objc private func handleCloseButton() {
        onCloseAction?()
    }

    @objc private func handleDynamicActionButton(_ sender: NSButton) {
        buttonHandlers[ObjectIdentifier(sender)]?()
    }

    // MARK: - 业务工厂

    /// 构造「anShot MCP 接入说明」同源 Sheet。
    static func makeMCPGuideSheet(
        onCopyConfig: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) -> SettingsDetailSheetPanel {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let doc = SheetFlippedDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false

        let stepCard = makeSectionCard(
            title: "接入方式",
            rows: [
                makeBulletRow(index: "1", text: "点击右下角「复制 MCP JSON 配置」，手动粘贴到 Claude Code、Cursor、Codex 或 Antigravity 等客户端的 mcpServers 配置中。"),
                makeBulletRow(index: "2", text: "anShot 不会自动扫描或修改你本机的任何外部客户端配置文件；如需访问令牌鉴权，可在通用设置中随时开启或重置。"),
            ]
        )

        let tools: [(name: String, desc: String)] = [
            ("capture_screenshot", "截取屏幕、逻辑点区域或后台被遮挡窗口，支持坐标网格与静默落盘"),
            ("ocr_screenshot", "本地 Apple Vision 离线识别屏幕或本地图片文字与逐行坐标框"),
            ("inspect_window_elements", "读取目标窗口的 AX 控件树（角色、标题、状态与逻辑点坐标）"),
            ("record_screen", "有界 1–15 秒录制屏幕或窗口，输出 GIF / MP4 路径"),
            ("list_windows", "枚举各桌面窗口 ID、应用名、标题与所在屏幕"),
            ("list_displays", "枚举显示器 ID、逻辑尺寸、像素尺寸与缩放系数"),
            ("list_desktops", "枚举各显示器桌面与全屏空间（切换桌面须用户同意）"),
        ]
        let toolCard = makeSectionCard(
            title: "内置能力（7 项）",
            rows: tools.map { makeToolRow(name: $0.name, desc: $0.desc) }
        )

        let securityCard = makeSectionCard(
            title: "权限与运行方式",
            rows: [
                makeBulletRow(index: "•", text: "屏幕录制与辅助功能权限归属 anShot.app 自身，无需给终端或 AI 客户端单独授权。"),
                makeBulletRow(index: "•", text: "常驻运行时通过私有 Socket 无感直连，不抢前台焦点、不擅自切换桌面。"),
            ]
        )

        let stack = NSStackView(views: [stepCard, toolCard, securityCard])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc

        NSLayoutConstraint.activate([
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -2),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            stepCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            toolCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            securityCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        return SettingsDetailSheetPanel(
            size: NSSize(width: 580, height: 472),
            symbolName: "sparkles.rectangle.stack",
            title: "anShot MCP 接入说明",
            subtitle: "支持 Claude Code、Cursor、Codex、Antigravity 等兼容客户端",
            bodyView: scroll,
            rightFooterButtons: [
                (title: "完成", emphasis: .secondary, action: onClose),
                (title: "复制 MCP JSON 配置", emphasis: .primary, action: onCopyConfig),
            ],
            onClose: onClose
        )
    }

    /// 构造「anshot-screenshot Skill 预览」同源 Sheet。
    static func makeSkillPreviewSheet(
        skillMarkdown: String,
        onCopyAll: @escaping () -> Void,
        onInstallToFolder: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) -> SettingsDetailSheetPanel {
        let card = SheetDynamicSurfaceView(
            cornerRadius: SettingsTheme.cardRadius,
            fill: { SettingsTheme.cardBackground },
            border: { SettingsTheme.cardBorder }
        )

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = false
        textView.textContainerInset = NSSize(width: 14, height: 14)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.42
        let attributed = NSAttributedString(
            string: skillMarkdown,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )
        textView.textStorage?.setAttributedString(attributed)
        scroll.documentView = textView

        card.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: card.topAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -2),
            scroll.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -2),
        ])

        return SettingsDetailSheetPanel(
            size: NSSize(width: 620, height: 500),
            symbolName: "doc.text.fill",
            title: "anshot-screenshot Skill 预览",
            subtitle: "放入 AI 客户端 skills 目录（anshot-screenshot/SKILL.md）后生效，支持自由选中复制",
            bodyView: card,
            leftFooterButtons: [
                (title: "选择目录确认安装…", emphasis: .secondary, action: onInstallToFolder),
            ],
            rightFooterButtons: [
                (title: "完成", emphasis: .secondary, action: onClose),
                (title: "复制全文", emphasis: .primary, action: onCopyAll),
            ],
            onClose: onClose
        )
    }

    /// 构造「配对二维码高清放大」同源 Sheet（大尺寸纯白静区 + 锐利整数倍像素缩放，暗黑模式同样秒扫）。
    static func makeQRCodePreviewSheet(
        title: String,
        subtitle: String,
        qrPayload: String,
        addressLines: [String],
        primaryButtonTitle: String = "复制配对码",
        secondaryButtonTitle: String? = "复制网页引导链接",
        onCopyPrimary: @escaping () -> Void,
        onCopySecondary: (() -> Void)? = nil,
        onClose: @escaping () -> Void
    ) -> SettingsDetailSheetPanel {
        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false

        // 纯白高对比静区卡片（深色模式下保持纯白底确保手机相机快速稳定对焦）
        let qrCard = NSView()
        qrCard.wantsLayer = true
        qrCard.layer?.backgroundColor = NSColor.white.cgColor
        qrCard.layer?.cornerRadius = 16
        qrCard.layer?.cornerCurve = .continuous
        qrCard.layer?.borderWidth = 1
        qrCard.layer?.borderColor = NSColor.black.withAlphaComponent(0.08).cgColor
        qrCard.translatesAutoresizingMaskIntoConstraints = false

        let qrImageView = NSImageView()
        qrImageView.imageScaling = .scaleProportionallyUpOrDown
        qrImageView.image = ShelfSyncCrypto.generateQRCodeImage(for: qrPayload, size: 300)
        qrImageView.translatesAutoresizingMaskIntoConstraints = false
        qrCard.addSubview(qrImageView)

        let infoStack = NSStackView()
        infoStack.orientation = .vertical
        infoStack.alignment = .centerX
        infoStack.spacing = 4
        infoStack.translatesAutoresizingMaskIntoConstraints = false

        for (index, line) in addressLines.enumerated() where !line.isEmpty {
            let label = NSTextField(labelWithString: line)
            label.font = .monospacedSystemFont(ofSize: index == 0 ? 11.5 : 11, weight: index == 0 ? .medium : .regular)
            label.textColor = index == 0 ? .labelColor : .secondaryLabelColor
            label.lineBreakMode = .byTruncatingMiddle
            label.alignment = .center
            label.isSelectable = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            infoStack.addArrangedSubview(label)
        }

        let tipLabel = NSTextField(labelWithString: "Android 客户端 / 手机系统相机 / iPhone 均可直接扫码连接")
        tipLabel.font = .systemFont(ofSize: 11.5)
        tipLabel.textColor = .tertiaryLabelColor
        tipLabel.alignment = .center
        infoStack.addArrangedSubview(tipLabel)

        let centerStack = NSStackView(views: [qrCard, infoStack])
        centerStack.orientation = .vertical
        centerStack.alignment = .centerX
        centerStack.spacing = 14
        centerStack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(centerStack)

        NSLayoutConstraint.activate([
            qrCard.widthAnchor.constraint(equalToConstant: 320),
            qrCard.heightAnchor.constraint(equalToConstant: 320),
            qrImageView.topAnchor.constraint(equalTo: qrCard.topAnchor, constant: 10),
            qrImageView.bottomAnchor.constraint(equalTo: qrCard.bottomAnchor, constant: -10),
            qrImageView.leadingAnchor.constraint(equalTo: qrCard.leadingAnchor, constant: 10),
            qrImageView.trailingAnchor.constraint(equalTo: qrCard.trailingAnchor, constant: -10),

            infoStack.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor),
            centerStack.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            centerStack.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            centerStack.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor),
        ])

        var leftButtons: [(title: String, emphasis: SettingsPushButton.Emphasis, action: () -> Void)] = []
        if let secondaryButtonTitle, let onCopySecondary {
            leftButtons.append((title: secondaryButtonTitle, emphasis: .secondary, action: onCopySecondary))
        }

        return SettingsDetailSheetPanel(
            size: NSSize(width: 460, height: 526),
            symbolName: "qrcode",
            title: title,
            subtitle: subtitle,
            bodyView: body,
            leftFooterButtons: leftButtons,
            rightFooterButtons: [
                (title: "完成", emphasis: .secondary, action: onClose),
                (title: primaryButtonTitle, emphasis: .primary, action: onCopyPrimary),
            ],
            onClose: onClose
        )
    }

    /// 构造「导入其他设备配对码」同源 Sheet（支持手机端建房后反向接入 Mac）。
    static func makeImportPairingSheet(
        initialValue: String = "",
        onImport: @escaping (String) -> Void,
        onClose: @escaping () -> Void
    ) -> SettingsDetailSheetPanel {
        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false

        let hintLabel = NSTextField(wrappingLabelWithString: "粘贴手机端或其他设备复制的配对码（anshot-sync://pair?s=...）或网页引导链接（.../pair#s=...），自动写入服务器地址与端到端加密口令。")
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        let inputCard = SheetDynamicSurfaceView(
            cornerRadius: SettingsTheme.cardRadius,
            fill: { SettingsTheme.cardBackground },
            border: { SettingsTheme.cardBorder }
        )
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView()
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = initialValue
        scroll.documentView = textView
        inputCard.addSubview(scroll)

        body.addSubview(hintLabel)
        body.addSubview(inputCard)

        NSLayoutConstraint.activate([
            hintLabel.topAnchor.constraint(equalTo: body.topAnchor),
            hintLabel.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            hintLabel.trailingAnchor.constraint(equalTo: body.trailingAnchor),

            inputCard.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 10),
            inputCard.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            inputCard.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            inputCard.bottomAnchor.constraint(equalTo: body.bottomAnchor),

            scroll.topAnchor.constraint(equalTo: inputCard.topAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: inputCard.leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor, constant: -2),
            scroll.bottomAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: -2),
        ])

        return SettingsDetailSheetPanel(
            size: NSSize(width: 500, height: 280),
            symbolName: "qrcode.viewfinder",
            title: "导入同步配对码",
            subtitle: "手机端或自部署房间建好后，可一键将 Mac 加入同一剪贴板同步组",
            bodyView: body,
            leftFooterButtons: [
                (title: "从剪贴板粘贴", emphasis: .secondary, action: {
                    if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !clip.isEmpty
                    {
                        textView.string = clip
                    }
                }),
            ],
            rightFooterButtons: [
                (title: "取消", emphasis: .secondary, action: onClose),
                (title: "导入并连接", emphasis: .primary, action: {
                    onImport(textView.string)
                }),
            ],
            onClose: onClose
        )
    }

    // MARK: - 卡片行构建辅助

    private static func makeSectionCard(title: String, rows: [NSView]) -> NSView {
        let card = SheetDynamicSurfaceView(
            cornerRadius: SettingsTheme.cardRadius,
            fill: { SettingsTheme.cardBackground },
            border: { SettingsTheme.cardBorder }
        )

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor

        let stack = NSStackView(views: [titleLabel] + rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        var constraints = [
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 13),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -13),
        ]
        for row in rows {
            constraints.append(row.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        return card
    }

    private static func makeBulletRow(index: String, text: String) -> NSView {
        let idxLabel = NSTextField(labelWithString: index)
        idxLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .semibold)
        idxLabel.textColor = SettingsTheme.accent
        idxLabel.alignment = .center
        idxLabel.translatesAutoresizingMaskIntoConstraints = false
        idxLabel.widthAnchor.constraint(equalToConstant: 14).isActive = true

        let bodyLabel = NSTextField(wrappingLabelWithString: text)
        bodyLabel.font = .systemFont(ofSize: 12)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [idxLabel, bodyLabel])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private static func makeToolRow(name: String, desc: String) -> NSView {
        let badge = SheetCodeBadgeView(text: name)
        badge.widthAnchor.constraint(equalToConstant: 176).isActive = true

        let descLabel = NSTextField(wrappingLabelWithString: desc)
        descLabel.font = .systemFont(ofSize: 12)
        descLabel.textColor = .secondaryLabelColor
        descLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [badge, descLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }
}

/// 可点击放大的二维码承载容器：悬停切换手型光标并展示右下角精致放大角标，点击触发高清预览。
@MainActor
final class SyncQRInteractiveContainerView: NSView {

    var isInteractive: Bool = false {
        didSet {
            zoomBadge.isHidden = !isInteractive
            toolTip = isInteractive ? "点击放大二维码" : nil
            window?.invalidateCursorRects(for: self)
        }
    }

    var onClick: (() -> Void)?

    private let zoomBadge = NSView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateZoomBadgeAppearance() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        translatesAutoresizingMaskIntoConstraints = false

        zoomBadge.wantsLayer = true
        zoomBadge.layer?.cornerRadius = 6
        zoomBadge.layer?.cornerCurve = .continuous
        zoomBadge.translatesAutoresizingMaskIntoConstraints = false
        zoomBadge.isHidden = true

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "放大二维码")?
            .withSymbolConfiguration(cfg)
        iconView.contentTintColor = .white
        zoomBadge.addSubview(iconView)

        NSLayoutConstraint.activate([
            zoomBadge.widthAnchor.constraint(equalToConstant: 22),
            zoomBadge.heightAnchor.constraint(equalToConstant: 22),
            iconView.centerXAnchor.constraint(equalTo: zoomBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: zoomBadge.centerYAnchor),
        ])
        updateZoomBadgeAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    /// 将放大角标固定置顶于二维码容器右下角（在添加二维码图像与遮罩后调用）。
    func attachZoomBadgeOnTop() {
        if zoomBadge.superview == nil {
            addSubview(zoomBadge)
            NSLayoutConstraint.activate([
                zoomBadge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
                zoomBadge.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            ])
        } else {
            addSubview(zoomBadge, positioned: .above, relativeTo: nil)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isInteractive {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isInteractive {
            isHovered = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        let localPoint = convert(event.locationInWindow, from: nil)
        guard bounds.contains(localPoint) else { return }
        onClick?()
    }

    private func updateZoomBadgeAppearance() {
        let alpha: CGFloat = isHovered ? 0.84 : 0.62
        zoomBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(alpha).cgColor
    }
}
