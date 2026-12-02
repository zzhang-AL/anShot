//
//  ScrollshotResultController.swift
//  AnShotUI
//
//  长截图完成后的结果窗口：
//    - 现代通透浮窗（支持自由拖拽缩放），弹出即主动成为 key window——
//      它是用户明确结束长截图后的操作终点，快捷键必须立刻生效，
//      绝不能把 ⌘S / ⌘C 透传给背后的浏览器或文档；
//    - 顶部集成彩色微光泽徽章、尺寸信息、已复制状态胶囊、检视模式切换
//      （竖图「适应宽度/全览」、横图「适应高度/全览」）与**常驻**的诊断日志入口；
//    - 视口分片高质量抗锯齿绘制，绕开单纹理 16384px 限制并消除滚动条裁切；
//    - 语义化琥珀告警卡片：自动去重计数、限高封顶并支持内嵌滚动，绝不撑爆窗口或挤出底栏；
//    - 底部现代分级操作栏（编辑 / 识别文字 / 钉住 / 关闭 / 复制带原地反馈 / 主高亮保存）与全套快捷键。
//

import AppKit

@MainActor
final class ScrollshotResultController: NSObject, NSWindowDelegate {

    /// 长截图预览区的展示模式。
    enum PreviewMode: Int {
        /// 竖向长图适应宽度纵向滚览，横向长图适应高度横向滚览。
        case fitWidth = 0
        /// 整幅等比缩进视口全览。
        case fitAll = 1
    }

    /// 长图的主滚动检视方向。
    enum ScrollOrientation {
        case none
        case vertical
        case horizontal
    }

    /// 结果窗口上的出口。
    ///
    /// 每个回调都带 `CGImage`：控制器不复用调用方的图，调用方不必再去别处取。
    struct Actions {
        var onSave: (CGImage) -> Void
        var onCopy: (CGImage) -> Void
        var onPin: (CGImage) -> Void
        var onEdit: ((CGImage) -> Void)?
        var onOCR: ((CGImage, CGRect) -> Void)?
        var onOpenLog: (() -> Void)?
        var onClose: () -> Void

        init(
            onSave: @escaping (CGImage) -> Void,
            onCopy: @escaping (CGImage) -> Void,
            onPin: @escaping (CGImage) -> Void,
            onEdit: ((CGImage) -> Void)? = nil,
            onOCR: ((CGImage, CGRect) -> Void)? = nil,
            onOpenLog: (() -> Void)? = nil,
            onClose: @escaping () -> Void
        ) {
            self.onSave = onSave
            self.onCopy = onCopy
            self.onPin = onPin
            self.onEdit = onEdit
            self.onOCR = onOCR
            self.onOpenLog = onOpenLog
            self.onClose = onClose
        }
    }

    /// 尺寸与比例常量集中在此，避免散落魔数。
    /// 与 `OCRResultPanel`、`AnShotTheme` 全域浮窗规范严格保持同一套视觉令牌。
    private enum Layout {
        static let margin: CGFloat = 16
        static let headerHeight: CGFloat = 46
        static let topBarControlHeight: CGFloat = 26
        static let minimumWindowWidth: CGFloat = 560
        static let minimumWindowHeight: CGFloat = 340
        static let minimumPreviewHeight: CGFloat = 180
        static let preferredMaxPreviewWidth: CGFloat = 720
        static let preferredMaxPreviewHeight: CGFloat = 540
        /// 与全应用卡片容器圆角 `AnShotTheme.cardRadius`（12pt）保持完全一致。
        static let previewCornerRadius: CGFloat = AnShotTheme.cardRadius
        static let previewInnerPadding: CGFloat = 8
        static let warningMaxHeight: CGFloat = 72
        static let sectionSpacing: CGFloat = 12
        static let footerHeight: CGFloat = 32
        static let buttonSpacing: CGFloat = 8
    }

    /// 当前持有的整幅长图。关闭时置空释放。
    private var image: CGImage?
    /// 置空后按钮不会再回调，避免窗口已关还在触发保存。
    private var actions: Actions?
    private var panel: NSPanel?
    private let previewContainer = ThemedSurfaceView(
        kind: .previewCanvas,
        cornerRadius: Layout.previewCornerRadius
    )
    private let previewScrollView = NSScrollView()
    private let previewDocumentView = FlippedDocumentView()
    private let previewCanvasView = ScrollshotResultCanvasView()
    private var previewModeControl: ScrollshotSegmentedToggle?
    private var warningBannerView: ScrollshotWarningBannerView?
    private var footerBarView: NSView?
    private var copyButton: ScrollshotResultActionButton?
    private var copyFeedbackTask: Task<Void, Never>?
    /// 顶栏常驻的「日志」入口：无告警、没有告警卡片时也能找到诊断日志。
    private var logButton: ScrollshotResultActionButton?
    /// 顶栏右上角统一关闭按钮（与 `OCRResultPanel` 共用 `SettingsIconButton`）。
    private var closeHeaderButton: SettingsIconButton?
    /// 顶栏与其左右控件组，供测试探针做“不重叠”断言。
    private var headerBarView: NSView?
    private var headerLeftStackView: NSStackView?
    private var headerRightStackView: NSStackView?
    /// 是否已为结果窗申请前台激活策略（菜单栏 app 需要临时切成 regular
    /// 才能稳定接收菜单级快捷键与键盘焦点）。
    private var didAcquireForeground = false

    private var previewMode: PreviewMode = .fitWidth
    private var scrollOrientation: ScrollOrientation = .none
    private let summarizedWarnings: [String]
    private let copiedToPasteboard: Bool
    private var didNotifyClose = false

    /// 窗口是否仍在屏幕上（诊断与调用方去重用）。
    var isVisible: Bool { panel?.isVisible ?? false }

    init(
        image: CGImage,
        warnings: [String],
        copiedToPasteboard: Bool = false,
        actions: Actions
    ) {
        self.image = image
        self.summarizedWarnings = Self.summarizeWarnings(warnings)
        self.copiedToPasteboard = copiedToPasteboard
        self.actions = actions
        super.init()
        configurePanel(image: image)
    }

    // MARK: - 告警去重与归一化

    /// 对上游传入的告警列表做防御性清洗与去重合并计数，保持首次出现顺序。
    static func summarizeWarnings(_ rawWarnings: [String]) -> [String] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for raw in rawWarnings {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if counts[trimmed] == nil {
                order.append(trimmed)
            }
            counts[trimmed, default: 0] += 1
        }
        return order.map { message in
            let count = counts[message] ?? 1
            return count > 1 ? "\(message)（共 \(count) 次）" : message
        }
    }

    /// 计算在指定屏幕可见区域内的合理初始窗口尺寸，保证整窗永不超出可见区。
    static func initialWindowSize(
        for pixelSize: CGSize,
        warningCount: Int,
        visibleFrame: CGRect
    ) -> CGSize {
        let maxWindowWidth = max(Layout.minimumWindowWidth, (visibleFrame.width * 0.84).rounded(.down))
        let maxWindowHeight = max(Layout.minimumWindowHeight, (visibleFrame.height * 0.86).rounded(.down))

        let maxPreviewWidth = min(
            Layout.preferredMaxPreviewWidth,
            max(340, maxWindowWidth - Layout.margin * 2)
        )
        let warningBudget: CGFloat = warningCount > 0 ? (Layout.warningMaxHeight + Layout.sectionSpacing) : 0
        let chromeHeight = Layout.headerHeight
            + Layout.sectionSpacing
            + warningBudget
            + Layout.sectionSpacing
            + Layout.footerHeight
            + Layout.margin
        let maxPreviewHeight = min(
            Layout.preferredMaxPreviewHeight,
            max(Layout.minimumPreviewHeight, maxWindowHeight - chromeHeight)
        )

        let viewport = initialPreviewViewportSize(
            for: pixelSize,
            maxWidth: maxPreviewWidth,
            maxHeight: maxPreviewHeight
        )
        let width = min(
            maxWindowWidth,
            max(Layout.minimumWindowWidth, viewport.width + Layout.margin * 2)
        )
        let height = min(
            maxWindowHeight,
            max(Layout.minimumWindowHeight, viewport.height + chromeHeight)
        )
        return CGSize(width: width.rounded(.up), height: height.rounded(.up))
    }

    private static func initialPreviewViewportSize(
        for pixelSize: CGSize,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> CGSize {
        let w = pixelSize.width
        let h = pixelSize.height
        guard w > 0, h > 0 else { return CGSize(width: 360, height: 240) }

        // 按逻辑点折算（默认 2x 屏比例折半作为舒适参考，避免 1:1 物理像素把普通小图撑大 2 倍）
        let preferredWidth = min(maxWidth, max(360, (w / 2).rounded(.up)))
        let heightAtPreferredWidth = (preferredWidth * h / w).rounded(.down)
        if heightAtPreferredWidth > maxHeight {
            // 竖向长图：给足舒适阅读宽度与最大预览高度
            let tallWidth = min(maxWidth, max(440, preferredWidth))
            return CGSize(width: tallWidth, height: maxHeight)
        }

        let preferredHeight = min(maxHeight, max(240, (h / 2).rounded(.up)))
        let widthAtPreferredHeight = (preferredHeight * w / h).rounded(.down)
        if widthAtPreferredHeight > maxWidth {
            // 横向超宽长图：铺满可用宽度，给舒适纵向高度
            let wideHeight = min(maxHeight, max(240, preferredHeight))
            return CGSize(width: maxWidth, height: wideHeight)
        }

        // 常规比例图：完整展示在舒适框内
        let scale = min(1, min(maxWidth / max(1, w / 2), maxHeight / max(1, h / 2)))
        return CGSize(
            width: max(360, (w / 2 * scale).rounded(.up)),
            height: max(220, (h / 2 * scale).rounded(.up))
        )
    }

    // MARK: - 显示 / 关闭

    /// 在指定屏幕居中显示；`screen` 为 nil 时用鼠标所在屏（多显示器下最不意外）。
    func show(on screen: NSScreen?) {
        guard let image, !didNotifyClose, let panel else { return }
        let targetScreen = screen ?? Self.screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens.first
        if let visibleFrame = targetScreen?.visibleFrame {
            let clamped = Self.initialWindowSize(
                for: CGSize(width: image.width, height: image.height),
                warningCount: summarizedWarnings.count,
                visibleFrame: visibleFrame
            )
            let finalWidth = max(Layout.minimumWindowWidth, min(clamped.width, (visibleFrame.width * 0.9).rounded(.down)))
            let finalHeight = max(Layout.minimumWindowHeight, min(clamped.height, (visibleFrame.height * 0.9).rounded(.down)))
            let origin = CGPoint(
                x: (visibleFrame.midX - finalWidth / 2).rounded(),
                y: (visibleFrame.midY - finalHeight / 2).rounded()
            )
            panel.setFrame(CGRect(origin: origin, size: CGSize(width: finalWidth, height: finalHeight)), display: true)
            panel.contentView?.layoutSubtreeIfNeeded()
            applyPreviewLayout(for: image, preserveScrollFraction: false)
        }
        // ── 弹出即成为 key window ──────────────────────────
        //
        // 结果窗是长截图的操作终点，`⌘C / ⌘S / ⇧⌘S / ⌘P / ⌘E / T / Esc / ⌘W`
        // 都必须立刻作用于它。若只 `orderFrontRegardless()`，窗口不是 key，
        // 这些组合键会被透传给背后的浏览器或文档——用户以为在保存长图，
        // 实际却触发了下层应用的快捷键。
        //
        // 本 app 是菜单栏 app，先经 `ForegroundPolicyCoordinator` 临时切到
        // regular（与日志/设置窗口同一套策略），再激活并取 key。
        if !didAcquireForeground {
            didAcquireForeground = true
            ForegroundPolicyCoordinator.acquire("scrollshotResult")
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    /// 关闭并释放图像。重复调用安全，`onClose` 最多触发一次。
    func close() {
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        if let panel {
            self.panel = nil
            panel.delegate = nil
            panel.close()
        }
        releaseImage()
        notifyCloseOnce()
    }

    /// 用户点了标题栏红叉。
    func windowWillClose(_ notification: Notification) {
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        panel = nil
        releaseImage()
        notifyCloseOnce()
    }

    func windowDidResize(_ notification: Notification) {
        guard let image else { return }
        applyPreviewLayout(for: image, preserveScrollFraction: true)
    }

    // MARK: - 窗口搭建

    private func configurePanel(image: CGImage) {
        let initialScreen = Self.screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = initialScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let windowSize = Self.initialWindowSize(
            for: CGSize(width: image.width, height: image.height),
            warningCount: summarizedWarnings.count,
            visibleFrame: visibleFrame
        )

        // 不再使用 `.nonactivatingPanel`：结果窗需要主动成为 key window 接收快捷键，
        // 而“不激活本应用”正是快捷键会漏给下层应用的根因。
        let panel = ScrollshotResultPanel(
            contentRect: CGRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.onShortcut = { [weak self] shortcut in
            switch shortcut {
            case .copy: self?.handleCopy()
            case .save: self?.handleSave()
            case .pin: self?.handlePin()
            case .edit: self?.handleEdit()
            case .ocr: self?.handleOCR()
            case .close: self?.handleClose()
            }
        }
        self.panel = panel
        panel.title = "长截图结果"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        // 必须为 false：true 时面板只在点中需要键盘的控件后才成为 key，
        // 弹出瞬间的 ⌘S / ⌘C 会漏给前台应用。
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.minSize = CGSize(width: Layout.minimumWindowWidth, height: Layout.minimumWindowHeight)
        panel.backgroundColor = AnShotTheme.windowBackground
        panel.delegate = self
        // 与 `OCRResultPanel` 保持一致的场景化结果浮窗规范：隐藏系统红绿灯，
        // 顶栏满幅对齐内容左右边距，并在右上角提供统一的 `SettingsIconButton("xmark")` 关闭入口。
        for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(buttonType)?.isHidden = true
        }

        let content = ThemedSurfaceView(kind: .windowBackground, frame: CGRect(origin: .zero, size: windowSize))
        content.autoresizingMask = [.width, .height]
        panel.contentView = content

        // ── 1. 顶部通透标题栏 ────────────────────────────────
        let headerView = buildHeaderView(for: image)
        content.addSubview(headerView)

        // ── 2. 中央弹性长图预览区 ────────────────────────────
        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(previewContainer)

        previewScrollView.scrollerStyle = .overlay
        previewScrollView.hasVerticalScroller = true
        previewScrollView.hasHorizontalScroller = false
        previewScrollView.autohidesScrollers = true
        previewScrollView.drawsBackground = false
        previewScrollView.borderType = .noBorder
        previewScrollView.automaticallyAdjustsContentInsets = false
        previewScrollView.contentInsets = NSEdgeInsetsZero
        previewScrollView.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.addSubview(previewScrollView)

        previewDocumentView.addSubview(previewCanvasView)
        previewScrollView.documentView = previewDocumentView

        // ── 3. 语义告警卡片（有告警才挂载，限高封顶防撑爆）────
        let banner: ScrollshotWarningBannerView?
        if !summarizedWarnings.isEmpty {
            let warningCard = ScrollshotWarningBannerView(
                warnings: summarizedWarnings,
                maxHeight: Layout.warningMaxHeight
            )
            warningCard.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(warningCard)
            banner = warningCard
        } else {
            banner = nil
        }
        warningBannerView = banner

        // ── 4. 底部现代操作栏（永远锚定在底边可见）─────────────
        let footer = buildFooterView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(footer)
        footerBarView = footer

        var constraints: [NSLayoutConstraint] = [
            headerView.topAnchor.constraint(equalTo: content.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Layout.margin),
            headerView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Layout.margin),
            headerView.heightAnchor.constraint(equalToConstant: Layout.headerHeight),

            previewContainer.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 2),
            previewContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Layout.margin),
            previewContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Layout.margin),
            previewContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: Layout.minimumPreviewHeight),

            previewScrollView.topAnchor.constraint(equalTo: previewContainer.topAnchor, constant: Layout.previewInnerPadding),
            previewScrollView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: Layout.previewInnerPadding),
            previewScrollView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -Layout.previewInnerPadding),
            previewScrollView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -Layout.previewInnerPadding),

            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Layout.margin),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Layout.margin),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Layout.margin),
            footer.heightAnchor.constraint(equalToConstant: Layout.footerHeight),
        ]

        if let banner {
            constraints += [
                banner.topAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: Layout.sectionSpacing),
                banner.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Layout.margin),
                banner.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Layout.margin),
                footer.topAnchor.constraint(equalTo: banner.bottomAnchor, constant: Layout.sectionSpacing),
            ]
        } else {
            constraints += [
                footer.topAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: Layout.sectionSpacing),
            ]
        }

        NSLayoutConstraint.activate(constraints)
        content.layoutSubtreeIfNeeded()

        configurePreviewOrientationAndMode(for: image)
        applyPreviewLayout(for: image, preserveScrollFraction: false)
    }

    private func buildHeaderView(for image: CGImage) -> NSView {
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false

        let badge = ScrollshotHeaderBadgeView(
            symbolName: "arrow.up.and.down.text.horizontal",
            badgeColor: AnShotTheme.accent
        )

        let titleLabel = NSTextField(labelWithString: "长截图结果")
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        let dimensionLabel = NSTextField(labelWithString: "\(image.width) × \(image.height) px")
        dimensionLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        dimensionLabel.textColor = .secondaryLabelColor
        dimensionLabel.setContentHuggingPriority(.required, for: .horizontal)

        var leftViews: [NSView] = [badge, titleLabel, dimensionLabel]
        if copiedToPasteboard {
            leftViews.append(ScrollshotStatusChipView(text: "✓ 已复制", tintColor: AnShotTheme.success))
        }

        let leftStack = NSStackView(views: leftViews)
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 8
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        // 使用与 `AnShotTheme` 完全同源的自绘分段切换器，替代突兀的系统灰块分段控件。
        let modeControl = ScrollshotSegmentedToggle(
            titles: ["适应宽度", "全览"],
            selectedIndex: PreviewMode.fitWidth.rawValue,
            height: Layout.topBarControlHeight
        )
        modeControl.onSelectionChanged = { [weak self] index in
            self?.handlePreviewModeIndexChanged(index)
        }
        previewModeControl = modeControl

        // 右侧：检视模式切换 + 常驻紧凑日志入口 + 统一关闭图标按钮，三者等高 26pt。
        var rightViews: [NSView] = [modeControl]
        if actions?.onOpenLog != nil {
            let logBtn = ScrollshotResultActionButton(
                title: "日志",
                symbolName: "doc.plaintext",
                emphasis: .secondary,
                size: .compact,
                toolTip: "查看长截图诊断日志",
                target: self,
                action: #selector(handleOpenLog)
            )
            logBtn.setAccessibilityLabel("查看长截图诊断日志")
            logButton = logBtn
            rightViews.append(logBtn)
        }
        let closeBtn = SettingsIconButton(
            symbolName: "xmark",
            toolTip: "关闭结果窗口（Esc / ⌘W）",
            target: self,
            action: #selector(handleClose)
        )
        closeBtn.setAccessibilityLabel("关闭结果窗口")
        closeHeaderButton = closeBtn
        rightViews.append(closeBtn)

        let rightStack = NSStackView(views: rightViews)
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 7
        // 检视控件在「无需滚动」的图上是隐藏的；hidden 时折叠，不留空槽。
        rightStack.detachesHiddenViews = true
        rightStack.setContentHuggingPriority(.required, for: .horizontal)
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(leftStack)
        header.addSubview(rightStack)
        headerBarView = header
        headerLeftStackView = leftStack
        headerRightStackView = rightStack

        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            leftStack.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            // 硬约束保证左右两组永不重叠：最小窗口宽度下宁可压缩左侧文字，
            // 也不让日志按钮盖住标题或尺寸信息。
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -10),

            rightStack.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            rightStack.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
        return header
    }

    private func buildFooterView() -> NSView {
        let footer = NSView()

        // 左侧辅助功能组
        var secondaryButtons: [NSView] = []
        if actions?.onEdit != nil {
            let editBtn = ScrollshotResultActionButton(
                title: "编辑",
                symbolName: "pencil.tip",
                emphasis: .secondary,
                toolTip: "在标注编辑器中打开（⌘E）",
                target: self,
                action: #selector(handleEdit)
            )
            secondaryButtons.append(editBtn)
        }
        if actions?.onOCR != nil {
            let ocrBtn = ScrollshotResultActionButton(
                title: "识别文字",
                symbolName: "text.viewfinder",
                emphasis: .secondary,
                toolTip: "识别长图文字与二维码（T）",
                target: self,
                action: #selector(handleOCR)
            )
            secondaryButtons.append(ocrBtn)
        }
        let pinBtn = ScrollshotResultActionButton(
            title: "钉住",
            symbolName: "pin",
            emphasis: .secondary,
            toolTip: "固定贴图在屏幕上（⌘P）",
            target: self,
            action: #selector(handlePin)
        )
        secondaryButtons.append(pinBtn)

        let leftGroup = NSStackView(views: secondaryButtons)
        leftGroup.orientation = .horizontal
        leftGroup.alignment = .centerY
        leftGroup.spacing = Layout.buttonSpacing
        leftGroup.translatesAutoresizingMaskIntoConstraints = false

        // 右侧主交付组（关闭入口已统一收至顶栏右上角，底栏保持与 OCRResultPanel 一致的纯净主次交付区）
        let copyBtn = ScrollshotResultActionButton(
            title: "复制",
            symbolName: "doc.on.doc",
            emphasis: .secondary,
            toolTip: "复制到剪贴板（⌘C）",
            target: self,
            action: #selector(handleCopy)
        )
        copyButton = copyBtn

        let saveBtn = ScrollshotResultActionButton(
            title: "保存",
            symbolName: "square.and.arrow.down",
            emphasis: .primary,
            toolTip: "保存长截图（⌘S 快速保存 · ⇧⌘S 另存为）",
            target: self,
            action: #selector(handleSave)
        )

        let rightGroup = NSStackView(views: [copyBtn, saveBtn])
        rightGroup.orientation = .horizontal
        rightGroup.alignment = .centerY
        rightGroup.spacing = Layout.buttonSpacing
        rightGroup.translatesAutoresizingMaskIntoConstraints = false

        footer.addSubview(leftGroup)
        footer.addSubview(rightGroup)

        NSLayoutConstraint.activate([
            leftGroup.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            leftGroup.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            leftGroup.trailingAnchor.constraint(lessThanOrEqualTo: rightGroup.leadingAnchor, constant: -12),

            rightGroup.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            rightGroup.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])
        return footer
    }

    // MARK: - 预览方向与自适应排版

    private func configurePreviewOrientationAndMode(for image: CGImage) {
        let viewport = currentPreviewViewportSize()
        let orientation = Self.scrollOrientation(for: image, viewport: viewport)
        scrollOrientation = orientation

        switch orientation {
        case .vertical:
            previewMode = .fitWidth
            previewModeControl?.setTitles(["适应宽度", "全览"])
            previewModeControl?.selectedIndex = PreviewMode.fitWidth.rawValue
            previewModeControl?.isHidden = false
        case .horizontal:
            previewMode = .fitWidth
            previewModeControl?.setTitles(["适应高度", "全览"])
            previewModeControl?.selectedIndex = PreviewMode.fitWidth.rawValue
            previewModeControl?.isHidden = false
        case .none:
            previewMode = .fitAll
            previewModeControl?.selectedIndex = PreviewMode.fitAll.rawValue
            previewModeControl?.isHidden = true
        }
    }

    static func scrollOrientation(for image: CGImage, viewport: CGSize) -> ScrollOrientation {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        guard w > 0, h > 0, viewport.width > 0, viewport.height > 0 else { return .none }
        let aspect = h / w
        let viewportAspect = viewport.height / viewport.width
        if aspect > viewportAspect * 1.25 {
            let fitWidthHeight = min(viewport.width, w) * h / w
            if fitWidthHeight > viewport.height + 1 {
                return .vertical
            }
        }
        if (w / h) > (viewport.width / viewport.height) * 1.25 {
            let fitHeightWidth = min(viewport.height, h) * w / h
            if fitHeightWidth > viewport.width + 1 {
                return .horizontal
            }
        }
        return .none
    }

    private func currentPreviewViewportSize() -> CGSize {
        let size = previewScrollView.contentView.bounds.size
        if size.width > 10, size.height > 10 {
            return size
        }
        let fallback = previewScrollView.bounds.size
        return CGSize(width: max(200, fallback.width), height: max(140, fallback.height))
    }

    /// 根据当前视口尺寸与模式更新可滚动文档视图与分片高清画布，自动避免滚动条裁切。
    private func applyPreviewLayout(for image: CGImage, preserveScrollFraction: Bool) {
        let viewport = currentPreviewViewportSize()

        // 记录当前滚动进度（缩放窗口时保持当前阅读位置不跳回顶部）
        let oldDocSize = previewDocumentView.frame.size
        let oldOrigin = previewScrollView.contentView.bounds.origin
        let verticalFraction: CGFloat = oldDocSize.height > viewport.height
            ? min(1, max(0, oldOrigin.y / max(1, oldDocSize.height - viewport.height)))
            : 0
        let horizontalFraction: CGFloat = oldDocSize.width > viewport.width
            ? min(1, max(0, oldOrigin.x / max(1, oldDocSize.width - viewport.width)))
            : 0

        let orientation = Self.scrollOrientation(for: image, viewport: viewport)
        if orientation != .none {
            scrollOrientation = orientation
            previewModeControl?.setTitles([
                orientation == .horizontal ? "适应高度" : "适应宽度",
                "全览",
            ])
            previewModeControl?.isHidden = false
        }

        let displaySize: CGSize
        switch previewMode {
        case .fitWidth:
            if scrollOrientation == .horizontal {
                displaySize = Self.fitHeightDisplaySize(for: image, viewportHeight: viewport.height)
            } else {
                displaySize = Self.fitWidthDisplaySize(for: image, viewportWidth: viewport.width)
            }
        case .fitAll:
            displaySize = Self.fitAllDisplaySize(for: image, viewport: viewport)
        }

        previewScrollView.hasVerticalScroller = displaySize.height > viewport.height + 1
        previewScrollView.hasHorizontalScroller = displaySize.width > viewport.width + 1

        let docWidth = max(viewport.width, displaySize.width)
        let docHeight = max(viewport.height, displaySize.height)
        previewDocumentView.frame = CGRect(x: 0, y: 0, width: docWidth, height: docHeight)
        previewCanvasView.frame = CGRect(
            x: ((docWidth - displaySize.width) / 2).rounded(.down),
            y: displaySize.height > viewport.height ? 0 : ((docHeight - displaySize.height) / 2).rounded(.down),
            width: displaySize.width,
            height: displaySize.height
        )
        previewCanvasView.cgImage = image

        let targetOrigin: CGPoint
        if preserveScrollFraction {
            let maxX = max(0, docWidth - viewport.width)
            let maxY = max(0, docHeight - viewport.height)
            targetOrigin = CGPoint(x: maxX * horizontalFraction, y: maxY * verticalFraction)
        } else {
            targetOrigin = .zero
        }
        previewScrollView.contentView.scroll(to: targetOrigin)
        previewScrollView.reflectScrolledClipView(previewScrollView.contentView)
    }

    private func handlePreviewModeIndexChanged(_ index: Int) {
        guard let image, let mode = PreviewMode(rawValue: index) else { return }
        previewMode = mode
        applyPreviewLayout(for: image, preserveScrollFraction: false)
    }

    private static func fitWidthDisplaySize(for image: CGImage, viewportWidth: CGFloat) -> CGSize {
        let pixelWidth = CGFloat(image.width)
        let pixelHeight = CGFloat(image.height)
        guard pixelWidth > 0, pixelHeight > 0 else { return CGSize(width: 1, height: 1) }
        let width = min(viewportWidth, pixelWidth)
        let height = (width * pixelHeight / pixelWidth).rounded(.down)
        return CGSize(width: max(1, width), height: max(1, height))
    }

    private static func fitHeightDisplaySize(for image: CGImage, viewportHeight: CGFloat) -> CGSize {
        let pixelWidth = CGFloat(image.width)
        let pixelHeight = CGFloat(image.height)
        guard pixelWidth > 0, pixelHeight > 0 else { return CGSize(width: 1, height: 1) }
        let height = min(viewportHeight, pixelHeight)
        let width = (height * pixelWidth / pixelHeight).rounded(.down)
        return CGSize(width: max(1, width), height: max(1, height))
    }

    private static func fitAllDisplaySize(for image: CGImage, viewport: CGSize) -> CGSize {
        let pixelWidth = CGFloat(image.width)
        let pixelHeight = CGFloat(image.height)
        guard pixelWidth > 0, pixelHeight > 0 else { return CGSize(width: 1, height: 1) }
        let fit = min(viewport.width / pixelWidth, viewport.height / pixelHeight)
        let scale = min(1, fit)
        return CGSize(
            width: max(1, (pixelWidth * scale).rounded(.down)),
            height: max(1, (pixelHeight * scale).rounded(.down))
        )
    }

    private static func screenUnderMouse() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(location) }
    }

    // MARK: - 释放与幂等回调

    private func releaseImage() {
        image = nil
        previewCanvasView.cgImage = nil
        previewScrollView.documentView = nil
    }

    private func notifyCloseOnce() {
        guard !didNotifyClose else { return }
        didNotifyClose = true
        // 结果窗关闭后归还前台策略，菜单栏 app 回到 accessory（无 Dock 图标）。
        if didAcquireForeground {
            didAcquireForeground = false
            ForegroundPolicyCoordinator.release("scrollshotResult")
        }
        let callback = actions?.onClose
        actions = nil
        callback?()
    }

    // MARK: - 按钮动作

    @objc private func handleSave() {
        guard let image, let actions else { return }
        actions.onSave(image)
    }

    @objc private func handleCopy() {
        guard let image, let actions else { return }
        actions.onCopy(image)
        showTransientCopyFeedback()
    }

    @objc private func handlePin() {
        guard let image, let actions else { return }
        actions.onPin(image)
    }

    @objc private func handleEdit() {
        guard let image, let actions, let onEdit = actions.onEdit else { return }
        onEdit(image)
    }

    @objc private func handleOCR() {
        guard let image, let actions, let onOCR = actions.onOCR else { return }
        let frame = panel?.frame ?? CGRect(x: 200, y: 200, width: 400, height: 300)
        onOCR(image, frame)
    }

    @objc private func handleOpenLog() {
        actions?.onOpenLog?()
    }

    @objc private func handleClose() {
        close()
    }

    private func showTransientCopyFeedback() {
        copyFeedbackTask?.cancel()
        copyButton?.setFeedbackState(title: "已复制", symbolName: "checkmark")
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1300))
            guard !Task.isCancelled else { return }
            self?.copyButton?.resetFeedbackState()
        }
    }

    // MARK: - 测试探针

    var windowFrameForTesting: CGRect { panel?.frame ?? .zero }
    var previewModeForTesting: PreviewMode { previewMode }
    var scrollOrientationForTesting: ScrollOrientation { scrollOrientation }
    var summarizedWarningsForTesting: [String] { summarizedWarnings }
    var warningBannerHeightForTesting: CGFloat { warningBannerView?.frame.height ?? 0 }
    /// 顶栏常驻日志入口（无告警时也必须存在）。
    var logButtonForTesting: NSButton? { logButton }
    /// 顶栏检视模式切换控件（供单测验证与日志按钮、关闭按钮严格等高）。
    var previewModeControlViewForTesting: NSView? { previewModeControl }
    /// 顶栏关闭按钮（与 OCRResultPanel 一致的 `SettingsIconButton`）。
    var closeHeaderButtonForTesting: NSButton? { closeHeaderButton }
    /// 系统三颗交通灯是否已按浮窗统一规范隐藏。
    var areTrafficLightsHiddenForTesting: Bool {
        guard let panel else { return false }
        return [.closeButton, .miniaturizeButton, .zoomButton].allSatisfy {
            panel.standardWindowButton($0)?.isHidden == true
        }
    }
    /// 顶栏左边界相对窗口内容区的偏移（应与主预览卡片外边距对齐）。
    var headerLeadingInsetForTesting: CGFloat { headerBarView?.frame.minX ?? 0 }
    #if DEBUG
    var contentViewForDiagnostics: NSView? { panel?.contentView }
    var panelForDiagnostics: NSPanel? { panel }
    #endif
    /// 结果窗必须能成为 key window，快捷键才不会漏给前台应用。
    var canBecomeKeyForTesting: Bool { panel?.canBecomeKey ?? false }
    /// 为 false 才表示「弹出即取 key」，而不是等用户点到需要键盘的控件。
    var becomesKeyOnlyIfNeededForTesting: Bool { panel?.becomesKeyOnlyIfNeeded ?? true }
    /// 顶栏左右控件组互不重叠，且顶栏完整留在窗口内。
    var isHeaderControlsInsideContentBoundsForTesting: Bool {
        guard let content = panel?.contentView,
              let header = headerBarView,
              let left = headerLeftStackView,
              let right = headerRightStackView else { return false }
        return header.frame.minX >= -0.5
            && header.frame.maxX <= content.bounds.width + 0.5
            && left.frame.maxX <= right.frame.minX + 0.5
    }
    var isFooterInsideContentBoundsForTesting: Bool {
        guard let content = panel?.contentView, let footer = footerBarView else { return false }
        return content.bounds.contains(footer.frame) && footer.frame.height >= 24
    }
    var isPreviewCanvasInsideScrollWidthForTesting: Bool {
        let viewportW = currentPreviewViewportSize().width
        if previewMode == .fitWidth, scrollOrientation == .horizontal {
            return previewCanvasView.frame.height <= currentPreviewViewportSize().height + 1
        }
        return previewCanvasView.frame.width <= viewportW + 1
    }

    func selectPreviewModeForTesting(_ mode: PreviewMode) {
        guard let image else { return }
        previewMode = mode
        previewModeControl?.selectedIndex = mode.rawValue
        applyPreviewLayout(for: image, preserveScrollFraction: false)
    }
}

// MARK: - 面板快捷键子类

/// 支持长截图结果窗口常用快捷键（`⌘C`/`⌘S`/`⇧⌘S`/`⌘P`/`⌘E`/`T`/`Esc`/`⌘W`）的面板子类。
@MainActor
private final class ScrollshotResultPanel: NSPanel {
    enum ShortcutAction {
        case copy
        case save
        case pin
        case edit
        case ocr
        case close
    }

    var onShortcut: ((ShortcutAction) -> Void)?

    /// 结果窗弹出后必须立刻能接收键盘快捷键，显式声明可成为 key window。
    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onShortcut?(.close)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command {
            switch key {
            case "c": onShortcut?(.copy); return true
            case "s": onShortcut?(.save); return true
            case "p": onShortcut?(.pin); return true
            case "e": onShortcut?(.edit); return true
            case "w": onShortcut?(.close); return true
            default: break
            }
        } else if flags == [.command, .shift], key == "s" {
            onShortcut?(.save)
            return true
        } else if flags.isEmpty {
            if event.keyCode == 53 {
                onShortcut?(.close)
                return true
            }
            if key == "t" {
                onShortcut?(.ocr)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - 视口分片高清长图画布

/// 按 `dirtyRect` 零拷贝裁切源图局部区域并以 `.high` 插值绘制，
/// 既绕开 Metal/CoreAnimation 单纹理 16384px 硬限制，又保证数万像素超长图滚动丝滑锐利。
private final class ScrollshotResultCanvasView: NSView {
    var cgImage: CGImage? {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let cgImage,
              cgImage.width > 0,
              cgImage.height > 0,
              bounds.width > 0,
              bounds.height > 0,
              let context = NSGraphicsContext.current else { return }

        let visible = dirtyRect.intersection(bounds)
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return }

        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        let scaleX = imgW / bounds.width
        let scaleY = imgH / bounds.height

        // 适当外扩 1px 像素余量防插值边缘发灰，并钳回图像边界。
        let srcMinX = max(0, Int(floor(visible.minX * scaleX)) - 1)
        let srcMinY = max(0, Int(floor(visible.minY * scaleY)) - 1)
        let srcMaxX = min(cgImage.width, Int(ceil(visible.maxX * scaleX)) + 1)
        let srcMaxY = min(cgImage.height, Int(ceil(visible.maxY * scaleY)) + 1)
        let srcW = srcMaxX - srcMinX
        let srcH = srcMaxY - srcMinY
        guard srcW > 0, srcH > 0 else { return }

        let cropRect = CGRect(x: srcMinX, y: srcMinY, width: srcW, height: srcH)
        guard let cropped = cgImage.cropping(to: cropRect) else { return }

        let drawRect = CGRect(
            x: CGFloat(srcMinX) / scaleX,
            y: CGFloat(srcMinY) / scaleY,
            width: CGFloat(srcW) / scaleX,
            height: CGFloat(srcH) / scaleY
        )

        let cg = context.cgContext
        cg.saveGState()
        context.imageInterpolation = .high
        cg.interpolationQuality = .high
        // 在 isFlipped=true 的坐标系中翻转局部绘制矩阵，保证 CGImage 正向呈现。
        cg.translateBy(x: 0, y: drawRect.minY + drawRect.maxY)
        cg.scaleBy(x: 1, y: -1)
        cg.draw(cropped, in: drawRect)
        cg.restoreGState()
    }
}

/// 顶边对齐的滚动文档容器，保证长图从顶部开始往下滚。
private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 顶栏徽章与状态微胶囊

private final class ScrollshotHeaderBadgeView: NSView {
    private let symbolName: String
    private let badgeColor: NSColor

    init(symbolName: String, badgeColor: NSColor) {
        self.symbolName = symbolName
        self.badgeColor = badgeColor
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // 与 `OCRResultPanel` 顶栏徽章同为 24×24。
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        AnShotTheme.drawBadgeTile(
            in: bounds,
            radius: 6.5,
            baseColor: badgeColor,
            symbolName: symbolName,
            symbolPointSize: 12,
            symbolWeight: .semibold,
            in: ctx
        )
    }
}

/// 与 `AnShotTheme` 完全同源的自绘轻量分段切换胶囊（取代突兀的系统灰块 `NSSegmentedControl`）。
@MainActor
private final class ScrollshotSegmentedToggle: NSView {

    var onSelectionChanged: ((Int) -> Void)?

    var selectedIndex: Int {
        didSet {
            if oldValue != selectedIndex {
                needsDisplay = true
            }
        }
    }

    private var titles: [String]
    private let controlHeight: CGFloat
    private var hoveredIndex: Int? {
        didSet {
            if oldValue != hoveredIndex {
                needsDisplay = true
            }
        }
    }

    private static let outerRadius: CGFloat = 7.5
    private static let innerInset: CGFloat = 2
    private static let segmentHorizontalPadding: CGFloat = 10

    init(titles: [String], selectedIndex: Int = 0, height: CGFloat = 26) {
        self.titles = titles
        self.selectedIndex = selectedIndex
        self.controlHeight = height
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    func setTitles(_ newTitles: [String]) {
        guard titles != newTitles else { return }
        titles = newTitles
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private func segmentWidths() -> [CGFloat] {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        return titles.map { title in
            let w = (title as NSString).size(withAttributes: [.font: font]).width
            return ceil(w) + Self.segmentHorizontalPadding * 2
        }
    }

    private func segmentRects() -> [CGRect] {
        let widths = segmentWidths()
        let totalPreferred = widths.reduce(0, +)
        let innerRect = bounds.insetBy(dx: Self.innerInset, dy: Self.innerInset)
        guard totalPreferred > 0, innerRect.width > 0 else { return [] }
        let scale = innerRect.width / totalPreferred
        var cursorX = innerRect.minX
        var rects: [CGRect] = []
        for (idx, w) in widths.enumerated() {
            let segW = (idx == widths.count - 1) ? (innerRect.maxX - cursorX) : (w * scale).rounded()
            rects.append(CGRect(x: cursorX, y: innerRect.minY, width: segW, height: innerRect.height))
            cursorX += segW
        }
        return rects
    }

    override var intrinsicContentSize: NSSize {
        let contentW = segmentWidths().reduce(0, +) + Self.innerInset * 2
        return NSSize(width: ceil(contentW), height: controlHeight)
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
        let point = convert(event.locationInWindow, from: nil)
        hoveredIndex = segmentRects().firstIndex { $0.contains(point) }
    }

    override func mouseExited(with event: NSEvent) {
        hoveredIndex = nil
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = segmentRects().firstIndex(where: { $0.contains(point) }),
              index != selectedIndex else { return }
        selectedIndex = index
        onSelectionChanged?(index)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // 槽底：与 `AnShotTheme` 内嵌表面一致
        AnShotTheme.fillRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.insetBackground,
            in: ctx
        )
        AnShotTheme.strokeRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.cardBorder,
            lineWidth: 1,
            in: ctx
        )

        let rects = segmentRects()
        let activeFill = AnShotTheme.dynamic(
            light: AnShotTheme.cardBackground,
            dark: NSColor(srgbRed: 0.255, green: 0.266, blue: 0.292, alpha: 1)
        )
        let innerRadius = max(4, Self.outerRadius - Self.innerInset)

        for (index, rect) in rects.enumerated() where index < titles.count {
            let isSelected = index == selectedIndex
            if isSelected {
                AnShotTheme.fillRoundedRect(rect, radius: innerRadius, color: activeFill, in: ctx)
                AnShotTheme.strokeRoundedRect(
                    rect,
                    radius: innerRadius,
                    color: AnShotTheme.cardBorder,
                    lineWidth: 0.8,
                    in: ctx
                )
            } else if hoveredIndex == index {
                AnShotTheme.fillRoundedRect(
                    rect,
                    radius: innerRadius,
                    color: AnShotTheme.hoverSurface,
                    in: ctx
                )
            }

            let font = NSFont.systemFont(ofSize: 11.5, weight: isSelected ? .semibold : .medium)
            let color: NSColor = isSelected ? .labelColor : .secondaryLabelColor
            let attr = NSAttributedString(string: titles[index], attributes: [
                .font: font,
                .foregroundColor: color,
            ])
            let textSize = attr.size()
            attr.draw(at: CGPoint(
                x: rect.midX - textSize.width / 2,
                y: rect.midY - textSize.height / 2
            ))
        }
    }
}

private final class ScrollshotStatusChipView: NSView {
    private let tintColor: NSColor
    private let label: NSTextField

    init(text: String, tintColor: NSColor) {
        self.tintColor = tintColor
        self.label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = tintColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2.5),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = tintColor.withAlphaComponent(0.13).cgColor
        layer?.borderColor = tintColor.withAlphaComponent(0.28).cgColor
        layer?.borderWidth = 0.8
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
    }
}

// MARK: - 限高语义告警横幅卡片

/// 柔和琥珀橙告警卡片：带语义图标、高对比度动态文字与自动限高滚动。
///
/// 日志入口统一由顶栏常驻按钮提供，卡片本身保持纯信息展示，避免同一窗口重复出现入口。
private final class ScrollshotWarningBannerView: NSView {
    private let textView = NSTextView()
    private let scrollView = NSScrollView()
    private let maxHeight: CGFloat
    private var scrollHeightConstraint: NSLayoutConstraint?

    private static var bannerBackground: NSColor {
        AnShotTheme.dynamic(
            light: NSColor.systemOrange.withAlphaComponent(0.09),
            dark: NSColor.systemOrange.withAlphaComponent(0.16)
        )
    }

    private static var bannerBorder: NSColor {
        AnShotTheme.dynamic(
            light: NSColor.systemOrange.withAlphaComponent(0.28),
            dark: NSColor.systemOrange.withAlphaComponent(0.36)
        )
    }

    private static var bannerTextColor: NSColor {
        AnShotTheme.dynamic(
            light: NSColor(srgbRed: 0.62, green: 0.32, blue: 0.0, alpha: 1),
            dark: NSColor(srgbRed: 1.0, green: 0.74, blue: 0.32, alpha: 1)
        )
    }

    init(warnings: [String], maxHeight: CGFloat) {
        self.maxHeight = maxHeight
        super.init(frame: .zero)
        wantsLayer = true

        let iconView = NSImageView()
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [AnShotTheme.warning]))
        iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "提醒")?
            .withSymbolConfiguration(symbolConfig)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        let bodyText: String
        if warnings.count == 1 {
            bodyText = warnings[0]
        } else {
            bodyText = warnings.map { "• \($0)" }.joined(separator: "\n")
        }

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 11.5, weight: .regular)
        textView.textColor = Self.bannerTextColor
        textView.textContainerInset = NSSize(width: 0, height: 1)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.string = bodyText

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = textView

        addSubview(iconView)
        addSubview(scrollView)

        var constraints: [NSLayoutConstraint] = [
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            scrollView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            scrollView.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ]

        let initialHeight = max(20, min(maxHeight - 16, CGFloat(warnings.count) * 18))
        let heightConstraint = scrollView.heightAnchor.constraint(equalToConstant: initialHeight)
        scrollHeightConstraint = heightConstraint
        constraints.append(heightConstraint)
        constraints.append(heightAnchor.constraint(greaterThanOrEqualToConstant: 40))
        constraints.append(heightAnchor.constraint(lessThanOrEqualToConstant: maxHeight))

        NSLayoutConstraint.activate(constraints)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = Self.bannerBackground.cgColor
        layer?.borderColor = Self.bannerBorder.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = AnShotTheme.surfaceRadius
        layer?.cornerCurve = .continuous
        textView.textColor = Self.bannerTextColor
    }

    override func layout() {
        super.layout()
        guard let textContainer = textView.textContainer,
              let layoutManager = textView.layoutManager else { return }
        let availableWidth = max(120, scrollView.bounds.width)
        if abs(textView.frame.width - availableWidth) > 0.5 {
            textView.frame.size.width = availableWidth
            textContainer.containerSize = NSSize(width: availableWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        let usedHeight = ceil(layoutManager.usedRect(for: textContainer).height) + 4
        let clampedHeight = max(18, min(maxHeight - 16, usedHeight))
        if let scrollHeightConstraint, abs(scrollHeightConstraint.constant - clampedHeight) > 0.5 {
            scrollHeightConstraint.constant = clampedHeight
        }
    }
}

// MARK: - 高对比现代动作按钮

/// 与 `SettingsPushButton` 视觉同源，但补齐图标支持、原地反馈切换及 `.activeAlways` 悬停追踪
/// （窗口短暂失焦时仍具备清晰饱满的强调色与悬停交互）。
private final class ScrollshotResultActionButton: NSButton {

    enum Emphasis {
        case primary
        case secondary
        case subtle
    }

    enum Size {
        /// 底栏标准操作按钮（30pt 高，与 `OCRFooterButton` 保持一致）
        case regular
        /// 顶栏紧凑工具按钮（26pt 高，与顶栏分段切换器、`SettingsIconButton` 严格等高）
        case compact

        var height: CGFloat {
            switch self {
            case .regular: return 30
            case .compact: return 26
            }
        }

        var horizontalPadding: CGFloat {
            switch self {
            case .regular: return 12
            case .compact: return 9
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .regular: return 12.5
            case .compact: return 11.5
            }
        }

        var symbolPointSize: CGFloat {
            switch self {
            case .regular: return 11.5
            case .compact: return 11
            }
        }

        var cornerRadius: CGFloat {
            switch self {
            case .regular: return 8
            case .compact: return 7
            }
        }
    }

    private let emphasis: Emphasis
    private let buttonSize: Size
    private let baseTitle: String
    private let baseSymbolName: String?
    private var currentTitle: String
    private var currentSymbolName: String?
    private var isFeedbackActive = false

    private static let iconGap: CGFloat = 5

    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    init(
        title: String,
        symbolName: String?,
        emphasis: Emphasis,
        size: Size = .regular,
        toolTip: String,
        target: AnyObject?,
        action: Selector?
    ) {
        self.emphasis = emphasis
        self.buttonSize = size
        self.baseTitle = title
        self.baseSymbolName = symbolName
        self.currentTitle = title
        self.currentSymbolName = symbolName
        super.init(frame: .zero)
        self.title = title
        self.toolTip = toolTip
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightAnchor.constraint(equalToConstant: size.height).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func setFeedbackState(title: String, symbolName: String?) {
        isFeedbackActive = true
        currentTitle = title
        currentSymbolName = symbolName
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    func resetFeedbackState() {
        isFeedbackActive = false
        currentTitle = baseTitle
        currentSymbolName = baseSymbolName
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: buttonSize.cornerRadius, yRadius: buttonSize.cornerRadius).fill()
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

    override var isHighlighted: Bool {
        didSet { if oldValue != isHighlighted { needsDisplay = true } }
    }

    private var foregroundColor: NSColor {
        if isFeedbackActive {
            return .white
        }
        switch emphasis {
        case .primary: return AnShotTheme.onAccent
        case .secondary: return .labelColor
        case .subtle: return isHovered ? .labelColor : .secondaryLabelColor
        }
    }

    private var titleAttributes: [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: buttonSize.fontSize, weight: emphasis == .primary ? .semibold : .medium),
            .foregroundColor: foregroundColor,
        ]
    }

    override var intrinsicContentSize: NSSize {
        let textWidth = (currentTitle as NSString).size(withAttributes: titleAttributes).width
        let symbolWidth: CGFloat = currentSymbolName != nil ? (buttonSize.symbolPointSize + 1.5) + Self.iconGap : 0
        return NSSize(
            width: ceil(textWidth + symbolWidth) + buttonSize.horizontalPadding * 2,
            height: buttonSize.height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let pressAlpha: CGFloat = isHighlighted ? 0.76 : 1.0

        let bg: NSColor
        let border: NSColor?
        if isFeedbackActive {
            // 与 `OCRFooterButton` 复制反馈保持同一套实心成功绿 + 纯白文字风格。
            bg = AnShotTheme.success
            border = nil
        } else {
            switch emphasis {
            case .primary:
                bg = AnShotTheme.accent.withAlphaComponent(isHovered ? 0.90 : 1.0)
                border = nil
            case .secondary:
                bg = isHovered ? AnShotTheme.hoverSurface : AnShotTheme.cardBackground
                border = AnShotTheme.cardBorder
            case .subtle:
                bg = isHovered ? AnShotTheme.hoverSurface : .clear
                border = isHovered ? AnShotTheme.cardBorder : nil
            }
        }

        if bg.alphaComponent > 0 {
            AnShotTheme.fillRoundedRect(
                bounds,
                radius: buttonSize.cornerRadius,
                color: bg.withAlphaComponent(bg.alphaComponent * pressAlpha),
                in: ctx
            )
        }
        if let border {
            AnShotTheme.strokeRoundedRect(
                bounds,
                radius: buttonSize.cornerRadius,
                color: border,
                lineWidth: 1,
                in: ctx
            )
        }

        let attributed = NSAttributedString(string: currentTitle, attributes: titleAttributes)
        let textSize = attributed.size()

        var symbolImage: NSImage?
        if let symbolName = currentSymbolName {
            let config = NSImage.SymbolConfiguration(pointSize: buttonSize.symbolPointSize, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [foregroundColor]))
            symbolImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }

        let iconW = symbolImage?.size.width ?? 0
        let totalW = (iconW > 0 ? iconW + Self.iconGap : 0) + textSize.width
        var cursorX = bounds.midX - totalW / 2

        if let symbolImage {
            let s = symbolImage.size
            symbolImage.draw(in: CGRect(
                x: cursorX,
                y: bounds.midY - s.height / 2,
                width: s.width,
                height: s.height
            ))
            cursorX += s.width + Self.iconGap
        }

        attributed.draw(at: CGPoint(
            x: cursorX,
            y: bounds.midY - textSize.height / 2
        ))
    }
}
