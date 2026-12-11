//
//  OCRResultPanel.swift
//  AnShotUI
//
//  独立的现代 OCR 与翻译悬浮卡片：
//    - 底层采用全域统一 `AnShotGlassSurfaceView` 原生真毛玻璃，无红绿灯圆角浮窗，
//      支持自由缩放、背景拖拽、浅/深语义外观实时响应与置顶图钉；
//    - 场景化清爽顶栏（「文字识别」/「截图翻译」/「划词翻译」），390pt 窄窗绝不挤压；
//    - 单卡自适应上下对照：纯 OCR 单区大字舒展排版；翻译态展开「原文 → 可拖拽语种桥梁 → 译文」，
//      支持拖拽中腰调整上下高度比例、一键互换语种、一键收起译文与 `⌘F` 文本内搜索；
//    - 编辑原文后无损支持「合并换行」并实时提示重译、二维码可滚动操作卡、`⇧⌘C` 智能复制与原地反馈。
//

import AnShotCore
import AppKit

// MARK: - 独立悬浮面板窗口

/// 支持 `Esc` / `⌘W` / `⌘Enter` / `⇧⌘C` 快捷键且隐藏系统红绿灯的现代独立悬浮面板。
@MainActor
private final class OCRFloatingPanel: NSPanel {

    var onCloseShortcut: (() -> Void)?
    var onRetranslateShortcut: (() -> Void)?
    var onSmartCopyShortcut: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onCloseShortcut?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()

        // ⌘W 关闭面板
        if flags == .command, key == "w" {
            onCloseShortcut?()
            return true
        }
        // ⌘Enter 立即翻译 / 重新翻译
        if flags == .command, (event.keyCode == 36 || event.keyCode == 76) {
            onRetranslateShortcut?()
            return true
        }
        // ⇧⌘C 智能复制（译文优先，否则原文）
        if flags == [.command, .shift], key == "c" {
            onSmartCopyShortcut?()
            return true
        }
        // Esc 关闭面板
        if flags.isEmpty, event.keyCode == 53 {
            onCloseShortcut?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - 可拖拽调节高度的中腰语种桥梁表面

/// 软着陆中腰语种桥梁表面：
/// - 跟随浅/深外观动态解析柔和底色；
/// - 鼠标按住空白区上下拖拽时可实时调整原文区与译文区的高度比例，并绘制极克制的居中微握把。
private final class OCRDraggableBridgeView: NSView {

    var onDragDeltaY: ((CGFloat) -> Void)?
    private var lastDragScreenY: CGFloat?
    private var isDraggingDivider = false

    override var isFlipped: Bool { true }
    /// 中腰语种桥梁条用于上下拖拽调节原文/译文比例，不能触发整窗拖动。
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let bg = AnShotTheme.insetBackground.withAlphaComponent(isDark ? 0.56 : 0.62)
        ctx.setFillColor(bg.cgColor)
        ctx.fill(bounds)

        // 顶部居中极克制横向微握把，低干扰暗示可上下拖拽调比例。
        let gripWidth: CGFloat = 28
        let gripHeight: CGFloat = 2.5
        let gripRect = CGRect(
            x: bounds.midX - gripWidth / 2,
            y: 4.5,
            width: gripWidth,
            height: gripHeight
        )
        let gripColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDraggingDivider ? 0.36 : 0.16)
        AnShotTheme.fillRoundedRect(gripRect, radius: gripHeight / 2, color: gripColor, in: ctx)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeUpDown)
    }

    override func mouseDown(with event: NSEvent) {
        isDraggingDivider = true
        lastDragScreenY = NSEvent.mouseLocation.y
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingDivider, let lastY = lastDragScreenY else { return }
        let currentY = NSEvent.mouseLocation.y
        // 屏幕 Y 向上为正；向下拖（currentY 变小）意味着原文区变高（delta > 0）。
        let delta = lastY - currentY
        lastDragScreenY = currentY
        if abs(delta) > 0.25 {
            onDragDeltaY?(delta)
        }
    }

    override func mouseUp(with event: NSEvent) {
        isDraggingDivider = false
        lastDragScreenY = nil
        needsDisplay = true
    }
}

// MARK: - OCR / 翻译悬浮卡片控制器

/// 独立的现代 OCR 识别与翻译浮窗。
@MainActor
final class OCRResultPanel: NSObject, NSWindowDelegate, NSTextViewDelegate {

    /// 文本展示模式（兼容诊断与单元测试契约）。
    enum DisplayMode: Int, CaseIterable {
        case original = 0
        case translation = 1
        case bilingual = 2
    }

    /// 浮窗默认初始尺寸（纯 OCR 态清爽紧凑，翻译展开态自动适度拉高）。
    static let defaultSize = CGSize(width: 492, height: 404)
    /// 浮窗允许缩放的最小尺寸。
    static let minimumSize = CGSize(width: 390, height: 270)
    private static let margin: CGFloat = 14
    private static let defaultSourceHeightRatio: CGFloat = 0.40

    /// 语义徽章配色：OCR 青碧、翻译珊瑚粉（与设置页导航语义色严格一致）。
    private static let ocrBadgeColor = NSColor(srgbRed: 0.08, green: 0.64, blue: 0.60, alpha: 1)
    private static let translationBadgeColor = NSColor(srgbRed: 0.94, green: 0.34, blue: 0.42, alpha: 1)

    /// 源语言选项：`id == nil` 表示自动检测。
    static let sourceLanguages: [(id: String?, name: String)] =
        [(nil, "自动检测")] + TranslationLanguage.commonTargetLanguages.map { ($0.id, $0.name) }

    /// 目标语言选项（7 语种，由 `TranslationLanguage.commonTargetLanguages` 统一维护）。
    static let targetLanguages: [(id: String, name: String)] = TranslationLanguage.commonTargetLanguages

    // MARK: - 回调

    var onCopyAll: ((String) -> Void)?
    /// 请求翻译：`(源语言覆盖 nil=自动, 目标语言 BCP-47)`。
    var onTranslate: ((String?, String) -> Void)?
    /// 源或目标语种变化：`(源语言覆盖 nil=自动, 目标语言 BCP-47)`。
    var onTargetLanguageChanged: ((String?, String) -> Void)?
    /// OCR 识别语言偏好切换（仅在持有原图时由调用方触发重识别）。
    var onOCRLanguageChanged: ((OCRLanguagePreference) -> Void)?
    /// 「合并换行」切换通知（用于持久化偏好）。
    var onMergeLineBreaksChanged: ((Bool) -> Void)?
    /// 失败操作卡「重试」：按当前配置重新识别同一张原图。
    var onRetryOCR: (() -> Void)?
    /// 失败操作卡「改用本机识别」：仅本次改用 Apple Vision，不修改用户长期偏好。
    var onFallbackToSystemOCR: (() -> Void)?
    /// 失败操作卡「打开 OCR 设置」：跳转偏好设置的「文字识别」分页。
    var onOpenOCRSettings: (() -> Void)?
    /// 加载态「取消」：中止本次识别并收起面板。
    var onCancelOCR: (() -> Void)?
    /// 「原位查看」：切回原位覆盖浮窗（仅持有源图且结果具备精确坐标时展示入口）。
    var onShowInPlaceOverlay: (() -> Void)?
    var onClose: (() -> Void)?

    // MARK: - 视图与控件

    private let panel: OCRFloatingPanel
    private let glassContent = AnShotGlassSurfaceView(
        cornerRadius: AnShotTheme.floatingRadius,
        isSecondaryPanel: true,
        drawsTopHighlight: false
    )

    // 顶栏
    private let headerBadgeView = OCRHeaderBadgeView(symbolName: "text.viewfinder", badgeColor: ocrBadgeColor)
    private let headerTitleLabel = NSTextField(labelWithString: "文字识别")
    private let headerDivider = OCRVerticalDivider(height: 14)
    private var showInPlaceOverlayButton: OCRPillButton!
    private var pinOnTopButton: OCRPillButton!
    private var closeHeaderButton: SettingsIconButton!

    // 二维码卡片容器（带限高滚动，避免多码挤扁正文区）
    private let barcodeScrollView = NSScrollView()
    private let barcodeStackView = NSStackView()
    private var barcodeHeightConstraint: NSLayoutConstraint!

    // 主统一卡片内部
    private let mainCard = ThemedSurfaceView(kind: .card, cornerRadius: AnShotTheme.cardRadius)

    // 原文区（上半区）
    private let sourceHeaderLabel = NSTextField(labelWithString: "原文")
    private let ocrLanguagePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private var ocrLanguageContainer: OCRCompactPopUpContainer!
    private var mergeLineBreaksButton: OCRPillButton!
    private var copyOriginalButton: OCRPillButton!
    private let sourceScrollView = NSScrollView()
    private let sourceTextView = NSTextView()
    private var sourceSectionHeightConstraint: NSLayoutConstraint!
    private var sourceScrollMinHeightConstraint: NSLayoutConstraint!

    // 中腰语种桥梁条（仅翻译展开态可见，支持上下拖拽调比例）
    private let bridgeTopDivider = SettingsRowDivider()
    private let translationBridgeView = OCRDraggableBridgeView()
    private let bridgeBottomDivider = SettingsRowDivider()
    private let bridgeLanguageStack = NSStackView()
    private let sourceLanguagePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private var sourceLanguageContainer: OCRCompactPopUpContainer!
    private var swapLanguagesButton: OCRPillButton!
    private let languagePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private var targetLanguageContainer: OCRCompactPopUpContainer!
    private let bridgeStatusIndicator = OCRStatusIndicatorView()

    // 译文区（下半区，翻译展开态主角）
    private let translationSectionView = NSView()
    private let translationHeaderLabel = NSTextField(labelWithString: "译文")
    private let translationSpinner = NSProgressIndicator()
    private var copyBilingualButton: OCRPillButton!
    private var collapseTranslationButton: OCRPillButton!
    private let translationScrollView = NSScrollView()
    private let translationTextView = NSTextView()

    // 识别中 / 失败遮罩（覆盖主卡片）
    private let statusOverlay = ThemedSurfaceView(kind: .card, cornerRadius: AnShotTheme.cardRadius)
    private let statusStack = NSStackView()
    private let statusIconView = NSImageView()
    private let progressIndicator = NSProgressIndicator()
    private let overlayLabel = NSTextField(wrappingLabelWithString: "")
    private let statusDetailLabel = NSTextField(wrappingLabelWithString: "")
    private let statusActionRow = NSStackView()
    private var cancelOCRButton: OCRPillButton!
    private var retryOCRButton: OCRPillButton!
    private var fallbackOCRButton: OCRPillButton!
    private var openOCRSettingsButton: OCRPillButton!

    // 底部动作条
    private let footerRow = NSStackView()
    private var copyButton: OCRPillButton!
    private let footerRightStack = NSStackView()
    private var translateButton: OCRPillButton!

    // MARK: - 状态模型

    private var lastOCRResult: OCRResult?
    private var rawOriginalText = ""
    private var editedOriginalText: String?
    /// 编辑态下点击「合并换行」前的备份，确保编辑过原文后依然能无损开关合并换行。
    private var unmergedEditedOriginalText: String?
    private var translationResult: TranslationResult?
    private var displayMode: DisplayMode = .original
    private var displayedBarcodes: [BarcodeItem] = []
    private var isProgrammaticallyUpdatingText = false
    private var isTextOnlyMode = false
    private var isTranslationSectionExpanded = false
    private var translationErrorMessage: String?
    private var isSourceEditedSinceTranslation = false
    /// 翻译展开态原文区高度比例（支持拖拽中腰动态微调，限制在 0.24...0.68）。
    private var sourceHeightRatio: CGFloat = OCRResultPanel.defaultSourceHeightRatio

    private var translationAvailability: TranslationAvailability = .unknown
    private var isTranslating = false

    /// 语言流向变化后是否等待自动重译（可用性确认后防抖触发一次）。
    private var pendingAutoRetranslation = false
    /// 自动重译防抖任务：连续切换语言只打最后一次请求。
    private var autoRetranslationTask: Task<Void, Never>?
    /// 译文区当前展示的是否为「语言已切换但不可用」提示。
    private var isShowingLanguageSwitchHint = false

    /// 浮窗是否处于置顶模式（默认置顶，可随时切换）。
    private(set) var isAlwaysOnTop = true

    // MARK: - 只读状态属性（对外及单测契约）

    var isVisible: Bool { panel.isVisible }

    /// 窗口当前屏幕 frame（切换到原位浮窗时用于原地衔接，避免窗口乱飞）。
    var currentFrameForTransfer: CGRect? {
        panel.isVisible ? panel.frame : nil
    }

    /// 当前逻辑展示文本（严格兼容 `.original` / `.translation` / `.bilingual` 三态契约）。
    var text: String {
        switch displayMode {
        case .original:
            return currentEditableOriginalText
        case .translation:
            guard let result = translationResult else {
                return currentEditableOriginalText
            }
            return result.segments.map(\.displayText).joined(separator: "\n")
        case .bilingual:
            guard let result = translationResult else {
                return currentEditableOriginalText
            }
            return Self.bilingualText(for: result)
        }
    }

    var isLoadingForDiagnostics: Bool { !statusOverlay.isHidden }
    var isMergeLineBreaksEnabled: Bool { mergeLineBreaksButton.isActiveState }
    var currentBarcodes: [BarcodeItem] { displayedBarcodes }

    // MARK: - 初始化

    override init() {
        panel = OCRFloatingPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: true
        )
        super.init()

        panel.title = "文字识别"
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
        panel.onRetranslateShortcut = { [weak self] in self?.triggerRetranslateShortcut() }
        panel.onSmartCopyShortcut = { [weak self] in self?.triggerSmartCopy() }

        buildUI()
    }

    // MARK: - 构建界面

    private func buildUI() {
        glassContent.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = glassContent

        // ── 1. 场景化清爽顶栏 ──────────────────────────────────
        headerTitleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        headerTitleLabel.textColor = .labelColor
        headerTitleLabel.setContentHuggingPriority(.required, for: .horizontal)

        showInPlaceOverlayButton = OCRPillButton(
            title: "原位查看",
            symbolName: "rectangle.on.rectangle",
            style: .subtle,
            size: .compact,
            target: self,
            action: #selector(handleShowInPlaceOverlay)
        )
        showInPlaceOverlayButton.toolTip = "在截图上原位划词并叠放译文"
        showInPlaceOverlayButton.isHidden = true
        headerDivider.isHidden = true

        pinOnTopButton = OCRPillButton(
            title: "",
            symbolName: "pin.fill",
            style: .ghost,
            size: .toolbar,
            target: self,
            action: #selector(handleToggleAlwaysOnTop)
        )
        pinOnTopButton.setAccessibilityLabel("置顶")
        refreshPinOnTopButton()

        closeHeaderButton = SettingsIconButton(
            symbolName: "xmark",
            toolTip: "关闭（Esc / ⌘W）",
            target: self,
            action: #selector(handleCloseButton)
        )

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let topBar = NSStackView(views: [
            headerBadgeView,
            headerTitleLabel,
            headerSpacer,
            showInPlaceOverlayButton,
            headerDivider,
            pinOnTopButton,
            closeHeaderButton,
        ])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 6
        topBar.setCustomSpacing(8, after: headerBadgeView)
        topBar.translatesAutoresizingMaskIntoConstraints = false

        // ── 2. 二维码 / 条码内嵌卡片栈（限高滚动，绝不压扁正文） ──
        barcodeStackView.orientation = .vertical
        barcodeStackView.alignment = .leading
        barcodeStackView.spacing = 6
        barcodeStackView.translatesAutoresizingMaskIntoConstraints = false

        let barcodeClipContainer = FlippedDocumentView()
        barcodeClipContainer.translatesAutoresizingMaskIntoConstraints = false
        barcodeClipContainer.addSubview(barcodeStackView)
        NSLayoutConstraint.activate([
            barcodeStackView.topAnchor.constraint(equalTo: barcodeClipContainer.topAnchor),
            barcodeStackView.leadingAnchor.constraint(equalTo: barcodeClipContainer.leadingAnchor),
            barcodeStackView.trailingAnchor.constraint(equalTo: barcodeClipContainer.trailingAnchor),
            barcodeStackView.bottomAnchor.constraint(equalTo: barcodeClipContainer.bottomAnchor),
        ])

        barcodeScrollView.hasVerticalScroller = true
        barcodeScrollView.autohidesScrollers = true
        barcodeScrollView.drawsBackground = false
        barcodeScrollView.borderType = .noBorder
        barcodeScrollView.documentView = barcodeClipContainer
        barcodeScrollView.isHidden = true
        barcodeScrollView.translatesAutoresizingMaskIntoConstraints = false
        barcodeHeightConstraint = barcodeScrollView.heightAnchor.constraint(equalToConstant: 0)
        barcodeHeightConstraint.isActive = true

        barcodeClipContainer.widthAnchor.constraint(equalTo: barcodeScrollView.contentView.widthAnchor).isActive = true

        // ── 3. 主统一卡片（单卡上下对照容器，严格按圆角裁剪子层防毛刺） ──
        mainCard.translatesAutoresizingMaskIntoConstraints = false
        mainCard.layer?.masksToBounds = true
        mainCard.setContentHuggingPriority(.defaultLow, for: .vertical)
        mainCard.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        // 3a. 原文区（上半区）
        sourceHeaderLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        sourceHeaderLabel.textColor = .secondaryLabelColor
        sourceHeaderLabel.lineBreakMode = .byTruncatingTail
        sourceHeaderLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        sourceHeaderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for lang in OCRLanguagePreference.allCases {
            ocrLanguagePopUp.addItem(withTitle: lang.displayName)
        }
        ocrLanguagePopUp.target = self
        ocrLanguagePopUp.action = #selector(handleOCRLanguageChanged)
        ocrLanguagePopUp.toolTip = "切换本机 OCR 识别语言（持有原图时立即重新识别）"
        ocrLanguageContainer = OCRCompactPopUpContainer(
            popUp: ocrLanguagePopUp,
            leadingSymbol: "globe",
            minWidth: 74,
            height: 24
        )

        mergeLineBreaksButton = OCRPillButton(
            title: "合并换行",
            symbolName: "text.alignleft",
            style: .subtle,
            size: .compact,
            target: self,
            action: #selector(handleMergeLineBreaksToggled)
        )
        mergeLineBreaksButton.toolTip = "无损合并段内硬换行，保留空行与原文结构"

        copyOriginalButton = OCRPillButton(
            title: "复制原文",
            symbolName: "doc.on.doc",
            style: .ghost,
            size: .compact,
            target: self,
            action: #selector(handleCopyOriginal)
        )
        copyOriginalButton.toolTip = "复制原文内容"
        copyOriginalButton.isHidden = true

        let sourceHeaderSpacer = NSView()
        sourceHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let sourceHeaderRow = NSStackView(views: [
            sourceHeaderLabel,
            sourceHeaderSpacer,
            ocrLanguageContainer,
            mergeLineBreaksButton,
            copyOriginalButton,
        ])
        sourceHeaderRow.orientation = .horizontal
        sourceHeaderRow.alignment = .centerY
        sourceHeaderRow.spacing = 6
        sourceHeaderRow.translatesAutoresizingMaskIntoConstraints = false

        configureTextView(sourceTextView, editable: true, fontSize: 14, lineHeightMultiple: 1.46)
        sourceTextView.delegate = self

        sourceScrollView.hasVerticalScroller = true
        sourceScrollView.autohidesScrollers = true
        sourceScrollView.drawsBackground = false
        sourceScrollView.borderType = .noBorder
        sourceScrollView.documentView = sourceTextView
        sourceScrollView.automaticallyAdjustsContentInsets = false
        sourceScrollView.contentInsets = NSEdgeInsetsZero
        sourceScrollView.translatesAutoresizingMaskIntoConstraints = false

        let sourceSection = NSView()
        sourceSection.translatesAutoresizingMaskIntoConstraints = false
        sourceSection.addSubview(sourceHeaderRow)
        sourceSection.addSubview(sourceScrollView)

        sourceScrollMinHeightConstraint = sourceScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 120)
        sourceSectionHeightConstraint = sourceSection.heightAnchor.constraint(equalToConstant: 148)
        sourceSectionHeightConstraint.priority = NSLayoutConstraint.Priority(740)
        sourceSectionHeightConstraint.isActive = false

        NSLayoutConstraint.activate([
            sourceHeaderRow.topAnchor.constraint(equalTo: sourceSection.topAnchor, constant: 9),
            sourceHeaderRow.leadingAnchor.constraint(equalTo: sourceSection.leadingAnchor, constant: 12),
            sourceHeaderRow.trailingAnchor.constraint(equalTo: sourceSection.trailingAnchor, constant: -10),

            sourceScrollView.topAnchor.constraint(equalTo: sourceHeaderRow.bottomAnchor, constant: 4),
            sourceScrollView.leadingAnchor.constraint(equalTo: sourceSection.leadingAnchor, constant: 6),
            sourceScrollView.trailingAnchor.constraint(equalTo: sourceSection.trailingAnchor, constant: -6),
            sourceScrollView.bottomAnchor.constraint(equalTo: sourceSection.bottomAnchor, constant: -8),
            sourceScrollMinHeightConstraint,
        ])

        // 3b. 中腰语种流向桥梁条（自动检测 ⇄ 简体中文 + 状态，支持拖拽调比例）
        sourceLanguagePopUp.addItems(withTitles: Self.sourceLanguages.map(\.name))
        sourceLanguagePopUp.target = self
        sourceLanguagePopUp.action = #selector(handleTranslationLanguageChanged)
        sourceLanguagePopUp.toolTip = "源语言（默认自动检测）"
        sourceLanguageContainer = OCRCompactPopUpContainer(popUp: sourceLanguagePopUp, minWidth: 74, height: 24)

        swapLanguagesButton = OCRPillButton(
            title: "",
            symbolName: "arrow.right",
            style: .ghost,
            size: .compact,
            target: self,
            action: #selector(handleSwapLanguages)
        )
        swapLanguagesButton.toolTip = "互换源语言与目标语言"
        swapLanguagesButton.setAccessibilityLabel("互换语言")

        languagePopUp.addItems(withTitles: Self.targetLanguages.map(\.name))
        languagePopUp.target = self
        languagePopUp.action = #selector(handleTranslationLanguageChanged)
        languagePopUp.toolTip = "目标语言"
        targetLanguageContainer = OCRCompactPopUpContainer(popUp: languagePopUp, minWidth: 78, height: 24)

        bridgeLanguageStack.orientation = .horizontal
        bridgeLanguageStack.alignment = .centerY
        bridgeLanguageStack.spacing = 4
        bridgeLanguageStack.setContentHuggingPriority(.required, for: .horizontal)
        bridgeLanguageStack.translatesAutoresizingMaskIntoConstraints = false
        bridgeLanguageStack.addArrangedSubview(sourceLanguageContainer)
        bridgeLanguageStack.addArrangedSubview(swapLanguagesButton)

        let bridgeSpacer = NSView()
        bridgeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bridgeSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let bridgeRow = NSStackView(views: [bridgeLanguageStack, bridgeSpacer, bridgeStatusIndicator])
        bridgeRow.orientation = .horizontal
        bridgeRow.alignment = .centerY
        bridgeRow.spacing = 8
        bridgeRow.translatesAutoresizingMaskIntoConstraints = false

        translationBridgeView.translatesAutoresizingMaskIntoConstraints = false
        translationBridgeView.wantsLayer = true
        translationBridgeView.onDragDeltaY = { [weak self] delta in
            self?.adjustSplitByDragging(deltaY: delta)
        }
        translationBridgeView.addSubview(bridgeRow)
        NSLayoutConstraint.activate([
            translationBridgeView.heightAnchor.constraint(equalToConstant: 44),
            bridgeRow.leadingAnchor.constraint(equalTo: translationBridgeView.leadingAnchor, constant: 12),
            bridgeRow.trailingAnchor.constraint(equalTo: translationBridgeView.trailingAnchor, constant: -12),
            bridgeRow.centerYAnchor.constraint(equalTo: translationBridgeView.centerYAnchor, constant: 3.5),
        ])

        // 3c. 译文区（下半区，视觉主角）
        translationHeaderLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        translationHeaderLabel.textColor = AnShotTheme.accent
        translationHeaderLabel.setContentHuggingPriority(.required, for: .horizontal)

        translationSpinner.style = .spinning
        translationSpinner.controlSize = .mini
        translationSpinner.isIndeterminate = true
        translationSpinner.isHidden = true
        translationSpinner.translatesAutoresizingMaskIntoConstraints = false

        copyBilingualButton = OCRPillButton(
            title: "复制双语",
            symbolName: "rectangle.split.1x2",
            style: .ghost,
            size: .compact,
            target: self,
            action: #selector(handleCopyBilingual)
        )
        copyBilingualButton.toolTip = "复制逐段原文与译文对照"
        copyBilingualButton.isHidden = true

        collapseTranslationButton = OCRPillButton(
            title: "",
            symbolName: "chevron.up",
            style: .subtle,
            size: .compact,
            target: self,
            action: #selector(handleCollapseTranslation)
        )
        collapseTranslationButton.toolTip = "收起译文区，回到纯原文视图"
        collapseTranslationButton.setAccessibilityLabel("收起译文")
        collapseTranslationButton.isHidden = true

        let transHeaderSpacer = NSView()
        transHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let transHeaderRow = NSStackView(views: [
            translationHeaderLabel,
            translationSpinner,
            transHeaderSpacer,
            copyBilingualButton,
            collapseTranslationButton,
        ])
        transHeaderRow.orientation = .horizontal
        transHeaderRow.alignment = .centerY
        transHeaderRow.spacing = 6
        transHeaderRow.translatesAutoresizingMaskIntoConstraints = false

        configureTextView(translationTextView, editable: false, fontSize: 15, lineHeightMultiple: 1.50)

        translationScrollView.hasVerticalScroller = true
        translationScrollView.autohidesScrollers = true
        translationScrollView.drawsBackground = false
        translationScrollView.borderType = .noBorder
        translationScrollView.documentView = translationTextView
        translationScrollView.automaticallyAdjustsContentInsets = false
        translationScrollView.contentInsets = NSEdgeInsetsZero
        translationScrollView.translatesAutoresizingMaskIntoConstraints = false

        translationSectionView.translatesAutoresizingMaskIntoConstraints = false
        translationSectionView.setContentHuggingPriority(.defaultLow, for: .vertical)
        translationSectionView.addSubview(transHeaderRow)
        translationSectionView.addSubview(translationScrollView)

        NSLayoutConstraint.activate([
            transHeaderRow.topAnchor.constraint(equalTo: translationSectionView.topAnchor, constant: 9),
            transHeaderRow.leadingAnchor.constraint(equalTo: translationSectionView.leadingAnchor, constant: 12),
            transHeaderRow.trailingAnchor.constraint(equalTo: translationSectionView.trailingAnchor, constant: -10),

            translationScrollView.topAnchor.constraint(equalTo: transHeaderRow.bottomAnchor, constant: 4),
            translationScrollView.leadingAnchor.constraint(equalTo: translationSectionView.leadingAnchor, constant: 6),
            translationScrollView.trailingAnchor.constraint(equalTo: translationSectionView.trailingAnchor, constant: -6),
            translationScrollView.bottomAnchor.constraint(equalTo: translationSectionView.bottomAnchor, constant: -10),
            translationScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 96),
        ])

        // 主卡片内部纵栈
        let cardStack = NSStackView(views: [
            sourceSection,
            bridgeTopDivider,
            translationBridgeView,
            bridgeBottomDivider,
            translationSectionView,
        ])
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 0
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        mainCard.addSubview(cardStack)

        NSLayoutConstraint.activate([
            cardStack.topAnchor.constraint(equalTo: mainCard.topAnchor, constant: 1),
            cardStack.leadingAnchor.constraint(equalTo: mainCard.leadingAnchor, constant: 1),
            cardStack.trailingAnchor.constraint(equalTo: mainCard.trailingAnchor, constant: -1),
            cardStack.bottomAnchor.constraint(equalTo: mainCard.bottomAnchor, constant: -1),

            sourceSection.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            bridgeTopDivider.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            translationBridgeView.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            bridgeBottomDivider.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            translationSectionView.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
        ])

        // 加载 / 失败遮罩覆盖整个主卡片
        statusOverlay.isHidden = true
        statusOverlay.translatesAutoresizingMaskIntoConstraints = false
        mainCard.addSubview(statusOverlay)

        statusIconView.isHidden = true
        statusIconView.imageScaling = .scaleProportionallyUpOrDown
        statusIconView.translatesAutoresizingMaskIntoConstraints = false

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isIndeterminate = true
        progressIndicator.translatesAutoresizingMaskIntoConstraints = false

        overlayLabel.alignment = .center
        overlayLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        overlayLabel.textColor = .secondaryLabelColor
        overlayLabel.lineBreakMode = .byWordWrapping
        overlayLabel.maximumNumberOfLines = 2
        overlayLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        overlayLabel.translatesAutoresizingMaskIntoConstraints = false

        statusDetailLabel.isHidden = true
        statusDetailLabel.alignment = .center
        statusDetailLabel.font = .systemFont(ofSize: 11.5)
        statusDetailLabel.textColor = .secondaryLabelColor
        statusDetailLabel.lineBreakMode = .byWordWrapping
        statusDetailLabel.maximumNumberOfLines = 3
        statusDetailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusDetailLabel.translatesAutoresizingMaskIntoConstraints = false

        cancelOCRButton = OCRPillButton(
            title: "取消",
            symbolName: "xmark",
            style: .subtle,
            size: .compact,
            target: self,
            action: #selector(handleCancelOCR)
        )
        cancelOCRButton.toolTip = "取消本次文字识别"
        cancelOCRButton.isHidden = true

        retryOCRButton = OCRPillButton(
            title: "重试",
            symbolName: "arrow.clockwise",
            style: .primary,
            size: .toolbar,
            target: self,
            action: #selector(handleRetryOCR)
        )
        retryOCRButton.toolTip = "按当前设置重新识别这张原图"
        retryOCRButton.isHidden = true

        fallbackOCRButton = OCRPillButton(
            title: "改用本机识别",
            symbolName: "desktopcomputer",
            style: .subtle,
            size: .toolbar,
            target: self,
            action: #selector(handleFallbackToSystemOCR)
        )
        fallbackOCRButton.toolTip = "本次改用本机 Apple Vision 识别，不修改长期偏好"
        fallbackOCRButton.isHidden = true

        openOCRSettingsButton = OCRPillButton(
            title: "打开 OCR 设置",
            symbolName: "gearshape",
            style: .subtle,
            size: .toolbar,
            target: self,
            action: #selector(handleOpenOCRSettings)
        )
        openOCRSettingsButton.toolTip = "打开偏好设置中的「文字识别」分页"
        openOCRSettingsButton.isHidden = true

        statusActionRow.orientation = .horizontal
        statusActionRow.alignment = .centerY
        statusActionRow.spacing = 8
        statusActionRow.detachesHiddenViews = true
        statusActionRow.translatesAutoresizingMaskIntoConstraints = false
        statusActionRow.addArrangedSubview(retryOCRButton)
        statusActionRow.addArrangedSubview(fallbackOCRButton)
        statusActionRow.addArrangedSubview(openOCRSettingsButton)
        statusActionRow.isHidden = true

        statusStack.orientation = .vertical
        statusStack.alignment = .centerX
        statusStack.spacing = 9
        statusStack.detachesHiddenViews = true
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        for view in [
            statusIconView,
            progressIndicator,
            overlayLabel,
            statusDetailLabel,
            cancelOCRButton,
            statusActionRow,
        ] as [NSView] {
            statusStack.addArrangedSubview(view)
        }
        statusOverlay.addSubview(statusStack)

        let maxStatusWidth = statusStack.widthAnchor.constraint(lessThanOrEqualToConstant: 420)
        maxStatusWidth.priority = .defaultHigh
        let topLimit = statusStack.topAnchor.constraint(greaterThanOrEqualTo: statusOverlay.topAnchor, constant: 12)
        topLimit.priority = .defaultHigh
        let bottomLimit = statusStack.bottomAnchor.constraint(lessThanOrEqualTo: statusOverlay.bottomAnchor, constant: -12)
        bottomLimit.priority = .defaultHigh

        NSLayoutConstraint.activate([
            statusOverlay.topAnchor.constraint(equalTo: mainCard.topAnchor),
            statusOverlay.leadingAnchor.constraint(equalTo: mainCard.leadingAnchor),
            statusOverlay.trailingAnchor.constraint(equalTo: mainCard.trailingAnchor),
            statusOverlay.bottomAnchor.constraint(equalTo: mainCard.bottomAnchor),

            statusIconView.widthAnchor.constraint(equalToConstant: 26),
            statusIconView.heightAnchor.constraint(equalToConstant: 26),

            overlayLabel.widthAnchor.constraint(lessThanOrEqualTo: statusOverlay.widthAnchor, constant: -40),
            statusDetailLabel.widthAnchor.constraint(lessThanOrEqualTo: statusOverlay.widthAnchor, constant: -40),

            statusStack.centerXAnchor.constraint(equalTo: statusOverlay.centerXAnchor),
            statusStack.centerYAnchor.constraint(equalTo: statusOverlay.centerYAnchor),
            statusStack.leadingAnchor.constraint(greaterThanOrEqualTo: statusOverlay.leadingAnchor, constant: 16),
            statusStack.trailingAnchor.constraint(lessThanOrEqualTo: statusOverlay.trailingAnchor, constant: -16),
            maxStatusWidth,
            topLimit,
            bottomLimit,
        ])

        // ── 4. 聚焦底栏 ────────────────────────────────────────
        copyButton = OCRPillButton(
            title: "复制原文",
            symbolName: "doc.on.doc",
            style: .primary,
            size: .footer,
            target: self,
            action: #selector(handleCopy)
        )
        copyButton.toolTip = "智能复制（⇧⌘C，翻译后优先复制译文）"

        translateButton = OCRPillButton(
            title: "翻译",
            symbolName: "character.book.closed",
            style: .subtle,
            size: .footer,
            target: self,
            action: #selector(handleTranslate)
        )
        translateButton.toolTip = "翻译当前文本（⌘↩）"

        footerRightStack.orientation = .horizontal
        footerRightStack.alignment = .centerY
        footerRightStack.spacing = 8
        footerRightStack.translatesAutoresizingMaskIntoConstraints = false
        footerRightStack.addArrangedSubview(translateButton)

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8
        footerRow.translatesAutoresizingMaskIntoConstraints = false
        footerRow.addArrangedSubview(copyButton)
        footerRow.addArrangedSubview(footerSpacer)
        footerRow.addArrangedSubview(footerRightStack)

        // ── 5. 顶层主纵栈 ──────────────────────────────────────
        let mainStack = NSStackView(views: [
            topBar,
            barcodeScrollView,
            mainCard,
            footerRow,
        ])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 10
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        glassContent.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: glassContent.topAnchor, constant: 12),
            mainStack.leadingAnchor.constraint(equalTo: glassContent.leadingAnchor, constant: Self.margin),
            mainStack.trailingAnchor.constraint(equalTo: glassContent.trailingAnchor, constant: -Self.margin),
            mainStack.bottomAnchor.constraint(equalTo: glassContent.bottomAnchor, constant: -Self.margin),

            topBar.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            barcodeScrollView.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            mainCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])

        setTranslationSectionExpanded(false)
    }

    private func configureTextView(
        _ textView: NSTextView,
        editable: Bool,
        fontSize: CGFloat,
        lineHeightMultiple: CGFloat
    ) {
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = editable
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 7, height: 4)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: Self.defaultSize.width - Self.margin * 2 - 28,
            height: .greatestFiniteMagnitude
        )

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = lineHeightMultiple
        paragraph.paragraphSpacing = 3
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        textView.font = .systemFont(ofSize: fontSize)
        textView.textColor = .labelColor
    }

    // MARK: - 布局形态切换（纯 OCR 单区 ↔ 翻译上下对照）

    private func setTranslationSectionExpanded(_ expanded: Bool) {
        isTranslationSectionExpanded = expanded

        bridgeTopDivider.isHidden = !expanded
        translationBridgeView.isHidden = !expanded
        bridgeBottomDivider.isHidden = !expanded
        translationSectionView.isHidden = !expanded
        copyOriginalButton.isHidden = !expanded
        collapseTranslationButton.isHidden = (!expanded || isTextOnlyMode)

        targetLanguageContainer.removeFromSuperview()
        if expanded {
            targetLanguageContainer.setMetrics(height: 24, cornerRadius: 7, fontSize: 11.5)
            bridgeLanguageStack.addArrangedSubview(targetLanguageContainer)
            sourceScrollMinHeightConstraint.constant = 64
            sourceSectionHeightConstraint.isActive = true
            updateSourceSectionHeightForCurrentCard()
        } else {
            // 位于底栏时与 30pt 主次按钮严丝合缝等高、同圆角。
            targetLanguageContainer.setMetrics(height: 30, cornerRadius: 8, fontSize: 12.5)
            footerRightStack.insertArrangedSubview(targetLanguageContainer, at: 0)
            sourceSectionHeightConstraint.isActive = false
            sourceScrollMinHeightConstraint.constant = 152
        }

        refreshHeaderAppearance()
        refreshFooterAppearance()
        refreshSwapLanguagesButton()
        refreshSourceTypography()
    }

    private func updateSourceSectionHeightForCurrentCard() {
        guard isTranslationSectionExpanded else { return }
        let cardHeight = max(240, mainCard.bounds.height > 10 ? mainCard.bounds.height : (panel.frame.height - 110))
        let availableForSections = max(170, cardHeight - 44)
        let desired = (availableForSections * sourceHeightRatio).rounded()
        let clamped = min(max(desired, 96), max(110, availableForSections - 124))
        sourceSectionHeightConstraint.constant = clamped
    }

    private func adjustSplitByDragging(deltaY: CGFloat) {
        guard isTranslationSectionExpanded else { return }
        let cardHeight = max(240, mainCard.bounds.height)
        let available = max(170, cardHeight - 44)
        let nextHeight = sourceSectionHeightConstraint.constant + deltaY
        let clamped = min(max(nextHeight, 96), max(110, available - 124))
        sourceSectionHeightConstraint.constant = clamped
        sourceHeightRatio = min(max(clamped / available, 0.24), 0.68)
    }

    func windowDidResize(_ notification: Notification) {
        updateSourceSectionHeightForCurrentCard()
    }

    private func refreshHeaderAppearance() {
        if isTextOnlyMode {
            headerBadgeView.symbolName = "character.book.closed.fill"
            headerBadgeView.badgeColor = Self.translationBadgeColor
            headerTitleLabel.stringValue = "划词翻译"
            panel.title = "划词翻译"
        } else if isTranslationSectionExpanded {
            headerBadgeView.symbolName = "character.book.closed.fill"
            headerBadgeView.badgeColor = Self.translationBadgeColor
            headerTitleLabel.stringValue = "截图翻译"
            panel.title = "截图翻译"
        } else {
            headerBadgeView.symbolName = "text.viewfinder"
            headerBadgeView.badgeColor = Self.ocrBadgeColor
            headerTitleLabel.stringValue = "文字识别"
            panel.title = "文字识别"
        }
        ocrLanguageContainer.isHidden = isTextOnlyMode
        mergeLineBreaksButton.isHidden = isTextOnlyMode
        collapseTranslationButton.isHidden = (!isTranslationSectionExpanded || isTextOnlyMode)
    }

    private func refreshFooterAppearance() {
        let hasValidTranslation = (translationResult?.isEntirelyUntranslated == false)
        copyButton.title = hasValidTranslation ? "复制译文" : "复制原文"
        copyButton.setSymbolName("doc.on.doc")

        if isTranslating {
            translateButton.title = "翻译中…"
            translateButton.setSymbolName("hourglass")
            translateButton.buttonStyle = .subtle
        } else if isTranslationSectionExpanded {
            translateButton.title = "重新翻译"
            translateButton.setSymbolName("arrow.clockwise")
            translateButton.buttonStyle = isSourceEditedSinceTranslation ? .accent : .subtle
        } else {
            translateButton.title = "翻译"
            translateButton.setSymbolName("character.book.closed")
            translateButton.buttonStyle = .subtle
        }
    }

    private func refreshSwapLanguagesButton() {
        let canSwap = (selectedSourceLanguage != nil)
            || (translationResult?.sourceLanguage != nil)
        swapLanguagesButton.setSymbolName(canSwap ? "arrow.left.arrow.right" : "arrow.right")
        swapLanguagesButton.isEnabled = canSwap && !isTranslating
        swapLanguagesButton.toolTip = canSwap
            ? "互换源语言与目标语言"
            : "自动检测源语言 → 目标语言"
    }

    private func refreshSourceTypography() {
        let size: CGFloat = isTranslationSectionExpanded ? 13 : 14
        let lineHeight: CGFloat = isTranslationSectionExpanded ? 1.42 : 1.48
        applyStyledText(
            sourceTextView.string,
            to: sourceTextView,
            fontSize: size,
            lineHeightMultiple: lineHeight,
            color: .labelColor
        )
    }

    private func refreshSourceHeaderStats() {
        if isTextOnlyMode {
            let count = currentEditableOriginalText.trimmingCharacters(in: .whitespacesAndNewlines).count
            sourceHeaderLabel.stringValue = count > 0 ? "原文 · \(count) 字 · ⌘↩ 重译" : "原文 · 可编辑后按 ⌘↩ 重译"
            return
        }
        if let result = lastOCRResult {
            sourceHeaderLabel.stringValue = Self.sourceHeaderText(
                for: result,
                activeText: currentEditableOriginalText,
                isEdited: editedOriginalText != nil
            )
        } else {
            sourceHeaderLabel.stringValue = "原文"
        }
    }

    // MARK: - 配置同步

    /// 应用持久化偏好（识别语言、段落合并开关、目标语言）。
    func applyPreferences(
        ocrLanguage: OCRLanguagePreference,
        mergeLineBreaks: Bool,
        targetLanguage: String
    ) {
        if let index = OCRLanguagePreference.allCases.firstIndex(of: ocrLanguage) {
            ocrLanguagePopUp.selectItem(at: index)
        }
        mergeLineBreaksButton.isActiveState = mergeLineBreaks
        selectTargetLanguage(identifier: targetLanguage)
    }

    /// 选中指定目标语种（不存在时保持当前或回退首项）。
    func selectTargetLanguage(identifier: String, notify: Bool = false) {
        if let index = Self.targetLanguages.firstIndex(where: {
            $0.id.caseInsensitiveCompare(identifier) == .orderedSame
                || TranslationLanguage.isSameLanguage($0.id, identifier)
        }) {
            let didChange = languagePopUp.indexOfSelectedItem != index
            languagePopUp.selectItem(at: index)
            refreshSwapLanguagesButton()
            if notify, didChange {
                handleTranslationLanguageChanged()
            }
        }
    }

    /// 选中指定源语言（`nil` = 自动检测）；`notify` 语义同 `selectTargetLanguage`。
    func selectSourceLanguage(identifier: String?, notify: Bool = false) {
        guard let index = Self.sourceLanguages.firstIndex(where: {
            if let lhs = $0.id, let rhs = identifier {
                return lhs.caseInsensitiveCompare(rhs) == .orderedSame
                    || TranslationLanguage.isSameLanguage(lhs, rhs)
            }
            return $0.id == identifier
        }) else { return }
        let didChange = sourceLanguagePopUp.indexOfSelectedItem != index
        sourceLanguagePopUp.selectItem(at: index)
        refreshSwapLanguagesButton()
        if notify, didChange {
            handleTranslationLanguageChanged()
        }
    }

    /// 设置「原位查看」入口可见性（仅持有源图且结果具备可定位坐标框时开启）。
    func setInPlaceOverlayAvailable(_ available: Bool) {
        showInPlaceOverlayButton.isHidden = !available
        headerDivider.isHidden = !available
    }

    /// 当前是否展示「原位查看」入口（单测/诊断契约）。
    var isInPlaceOverlayEntryVisibleForDiagnostics: Bool {
        !showInPlaceOverlayButton.isHidden
    }

    /// 当前 OCR 结果（切换到原位浮窗时由控制器取走，不重跑识别）。
    var currentOCRResultForTransfer: OCRResult? { lastOCRResult }

    /// 当前译文（切换窗口时一并带走，避免用户再等一次翻译）。
    var currentTranslationResultForTransfer: TranslationResult? { translationResult }

    /// 切换浮窗置顶状态。
    func setAlwaysOnTop(_ alwaysOnTop: Bool) {
        isAlwaysOnTop = alwaysOnTop
        panel.level = alwaysOnTop ? .floating : .normal
        refreshPinOnTopButton()
    }

    private func refreshPinOnTopButton() {
        pinOnTopButton.isActiveState = isAlwaysOnTop
        pinOnTopButton.setSymbolName(isAlwaysOnTop ? "pin.fill" : "pin")
        pinOnTopButton.toolTip = isAlwaysOnTop ? "已置顶（点击取消置顶）" : "未置顶（点击置顶）"
    }

    // MARK: - 展示入口

    /// 识别中：立即弹出独立浮窗并展示加载状态。
    func showLoading(near selectionScreenRect: CGRect, message: String = "正在识别文字…") {
        cancelPendingAutoRetranslation()
        isTextOnlyMode = false
        isTranslating = false
        isSourceEditedSinceTranslation = false
        lastOCRResult = nil
        rawOriginalText = ""
        editedOriginalText = nil
        unmergedEditedOriginalText = nil
        translationResult = nil
        translationErrorMessage = nil
        displayMode = .original
        resetCopyButtonFeedback()
        copyBilingualButton.isHidden = true

        updateBarcodeCards([])
        setTranslationSectionExpanded(false)
        setSourceText("")
        setTranslationPlaceholder("")
        sourceHeaderLabel.stringValue = "原文"
        bridgeStatusIndicator.set(text: "", tone: .neutral)
        showLoadingOverlay(message: message)
        copyButton.isEnabled = false
        refreshTranslationControls(hasLines: false)
        present(near: selectionScreenRect)
    }

    /// 识别失败：浮窗留在原地展示可读原因与可恢复的操作。
    func showFailure(
        title: String,
        detail: String?,
        allowsSystemFallback: Bool,
        near selectionScreenRect: CGRect
    ) {
        cancelPendingAutoRetranslation()
        isTranslating = false
        isSourceEditedSinceTranslation = false
        lastOCRResult = nil
        rawOriginalText = ""
        editedOriginalText = nil
        unmergedEditedOriginalText = nil
        translationResult = nil
        translationErrorMessage = nil
        displayMode = .original
        resetCopyButtonFeedback()
        copyBilingualButton.isHidden = true

        updateBarcodeCards([])
        setTranslationSectionExpanded(false)
        setSourceText("")
        setTranslationPlaceholder("")
        sourceHeaderLabel.stringValue = "原文"
        bridgeStatusIndicator.set(text: "", tone: .neutral)
        showFailureOverlay(
            title: title,
            detail: detail,
            allowsSystemFallback: allowsSystemFallback
        )
        copyButton.isEnabled = false
        refreshTranslationControls(hasLines: false)
        present(near: selectionScreenRect)
    }

    /// 兼容旧入口：只有一段说明文字、不提供本机兜底与操作按钮。
    func showError(_ message: String, near selectionScreenRect: CGRect) {
        showFailure(
            title: "文字识别失败",
            detail: message,
            allowsSystemFallback: false,
            near: selectionScreenRect
        )
    }

    /// 展示完整 OCR 识别结果（含二维码/条码卡片与可编辑原文）。
    func show(result: OCRResult, near selectionScreenRect: CGRect) {
        cancelPendingAutoRetranslation()
        isTextOnlyMode = false
        isSourceEditedSinceTranslation = false
        hideStatusOverlay()
        lastOCRResult = result
        rawOriginalText = result.plainText
        editedOriginalText = nil
        unmergedEditedOriginalText = nil
        translationResult = nil
        translationErrorMessage = nil
        displayMode = .original
        resetCopyButtonFeedback()
        copyBilingualButton.isHidden = true

        updateBarcodeCards(result.barcodes)
        setTranslationSectionExpanded(false)
        refreshSourceTextView()
        refreshSourceHeaderStats()
        bridgeStatusIndicator.set(text: "", tone: .neutral)

        let hasText = !currentEditableOriginalText.isEmpty
        copyButton.isEnabled = hasText
        refreshTranslationControls(hasLines: hasText)
        present(near: selectionScreenRect)
    }

    /// 展示纯文本划词输入（例如 `⌥D` 划词翻译或悬浮胶囊点击），直接展开上下对照准备翻译。
    func showSourceText(_ text: String, near anchorScreenRect: CGRect) {
        cancelPendingAutoRetranslation()
        isTextOnlyMode = true
        isSourceEditedSinceTranslation = false
        hideStatusOverlay()
        lastOCRResult = nil
        rawOriginalText = text
        editedOriginalText = nil
        unmergedEditedOriginalText = nil
        translationResult = nil
        translationErrorMessage = nil
        displayMode = .original
        resetCopyButtonFeedback()
        copyBilingualButton.isHidden = true

        updateBarcodeCards([])
        setTranslationSectionExpanded(true)
        refreshSourceTextView()
        refreshSourceHeaderStats()
        setTranslationPlaceholder("准备翻译…")
        bridgeStatusIndicator.set(text: "", tone: .neutral)

        let hasText = !currentEditableOriginalText.isEmpty
        copyButton.isEnabled = hasText
        refreshTranslationControls(hasLines: hasText)
        present(near: anchorScreenRect)
    }

    /// 构造供翻译提交的行数组（若用户编辑过原文或开启合并换行，按当前正文实时切行）。
    func linesForTranslation() -> [OCRTextLine] {
        let activeText = currentEditableOriginalText
        guard !activeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        if editedOriginalText == nil, !isMergeLineBreaksEnabled, let result = lastOCRResult, !result.lines.isEmpty {
            return OCRParagraphGrouper.groupedLines(from: result.lines)
        }
        let rawLines = activeText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return rawLines.map { text in
            OCRTextLine(text: text, candidates: [text], confidence: 1, boundingBox: .zero)
        }
    }

    /// 当前原文文本（优先人工编辑版；否则根据「合并换行」实时生成无损逐行/合并段落）。
    var currentEditableOriginalText: String {
        if let editedOriginalText {
            return editedOriginalText
        }
        if isMergeLineBreaksEnabled {
            if let result = lastOCRResult {
                return result.paragraphText
            }
            return OCRParagraphMerger.merge(plainText: rawOriginalText)
        }
        return rawOriginalText
    }

    /// 无损切换「合并换行」状态（供单元测试与外部调用；支持编辑后无损切换）。
    func setMergeLineBreaks(_ enabled: Bool, notify: Bool = false) {
        let didChange = mergeLineBreaksButton.isActiveState != enabled
        mergeLineBreaksButton.isActiveState = enabled

        if let edited = editedOriginalText {
            if enabled {
                if unmergedEditedOriginalText == nil {
                    unmergedEditedOriginalText = edited
                }
                let merged = OCRParagraphMerger.merge(plainText: unmergedEditedOriginalText ?? edited)
                editedOriginalText = merged
                refreshSourceTextView()
            } else if let restored = unmergedEditedOriginalText {
                editedOriginalText = restored
                unmergedEditedOriginalText = nil
                refreshSourceTextView()
            }
        } else {
            refreshSourceTextView()
        }
        refreshSourceHeaderStats()

        if notify, didChange {
            onMergeLineBreaksChanged?(enabled)
        }
    }

    /// 智能复制文本：译文存在时优先返回译文，否则返回当前原文。
    var smartCopyText: String {
        if let result = translationResult, !result.isEntirelyUntranslated {
            return result.segments.map(\.displayText).joined(separator: "\n")
        }
        return currentEditableOriginalText
    }

    private static func sourceHeaderText(
        for result: OCRResult,
        activeText: String,
        isEdited: Bool
    ) -> String {
        let lineCount = result.lines.count
        let codeCount = result.barcodes.count
        let charCount = activeText.trimmingCharacters(in: .whitespacesAndNewlines).count
        if lineCount == 0 && codeCount == 0 && charCount == 0 {
            return "未识别到文字或二维码"
        }
        var parts: [String] = []
        if isEdited {
            parts.append("原文（已编辑）")
            if charCount > 0 { parts.append("\(charCount) 字") }
        } else {
            if lineCount > 0 { parts.append("原文 · \(lineCount) 行") }
            if charCount > 0 { parts.append("\(charCount) 字") }
            if codeCount > 0 { parts.append("\(codeCount) 个码") }
        }
        return parts.joined(separator: " · ")
    }

    private static func bilingualText(for result: TranslationResult) -> String {
        result.segments.map { segment in
            if let translated = segment.translatedText,
               !translated.isEmpty,
               translated != segment.sourceText {
                return "\(segment.sourceText)\n\(translated)"
            }
            return segment.sourceText
        }.joined(separator: "\n\n")
    }

    // MARK: - 二维码 / 条码内嵌卡片

    private func updateBarcodeCards(_ barcodes: [BarcodeItem]) {
        displayedBarcodes = barcodes
        for view in barcodeStackView.arrangedSubviews {
            barcodeStackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        guard !barcodes.isEmpty else {
            barcodeScrollView.isHidden = true
            barcodeHeightConstraint.constant = 0
            return
        }
        for (index, item) in barcodes.enumerated() {
            let card = makeBarcodeCard(item, index: index)
            barcodeStackView.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: barcodeStackView.widthAnchor).isActive = true
        }
        // 单张卡片 ~44pt，最多直接展开 2 张（96pt），超过 2 张自动开启滚动不挤扁正文区。
        let estimatedHeight = CGFloat(barcodes.count) * 44 + CGFloat(max(0, barcodes.count - 1)) * 6
        barcodeHeightConstraint.constant = min(estimatedHeight, 100)
        barcodeScrollView.isHidden = false
    }

    private func makeBarcodeCard(_ item: BarcodeItem, index: Int) -> NSView {
        let card = ThemedSurfaceView(kind: .card, cornerRadius: 10)
        card.translatesAutoresizingMaskIntoConstraints = false

        let symName = Self.isQRCodeSymbology(item.symbology) ? "qrcode" : "barcode"
        let iconTile = OCRTintedIconTileView(
            symbolName: symName,
            tintColor: Self.ocrBadgeColor,
            size: 28,
            symbolPointSize: 13
        )

        let kindLabel = NSTextField(labelWithString: Self.symbologyDisplayName(item.symbology))
        kindLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        kindLabel.textColor = Self.ocrBadgeColor
        kindLabel.setContentHuggingPriority(.required, for: .horizontal)

        let payloadLabel = NSTextField(labelWithString: item.payload)
        payloadLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        payloadLabel.textColor = .labelColor
        payloadLabel.lineBreakMode = .byTruncatingMiddle
        payloadLabel.toolTip = item.payload
        payloadLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        payloadLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [kindLabel, payloadLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let copyBtn = OCRPillButton(
            title: "复制",
            symbolName: "doc.on.doc",
            style: .ghost,
            size: .compact,
            target: self,
            action: #selector(handleCopyBarcode(_:))
        )
        copyBtn.tag = index

        var views: [NSView] = [iconTile, textStack, copyBtn]
        if item.isWebURL {
            let openBtn = OCRPillButton(
                title: "打开",
                symbolName: "arrow.up.right",
                style: .accent,
                size: .compact,
                target: self,
                action: #selector(handleOpenBarcodeURL(_:))
            )
            openBtn.tag = index
            views.append(openBtn)
        }

        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(row)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: card.topAnchor, constant: 7),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -7),
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 9),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -9),
        ])
        return card
    }

    private static func isQRCodeSymbology(_ symbology: String) -> Bool {
        let lower = symbology.lowercased()
        return lower.contains("qr") || symbology.contains("二维码")
    }

    private static func symbologyDisplayName(_ symbology: String) -> String {
        if isQRCodeSymbology(symbology) { return "二维码" }
        let lower = symbology.lowercased()
        if lower.contains("aztec") { return "Aztec" }
        if lower.contains("pdf417") { return "PDF417" }
        if lower.contains("datamatrix") { return "DataMatrix" }
        return "条形码"
    }

    @objc private func handleCopyBarcode(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < displayedBarcodes.count else { return }
        onCopyAll?(displayedBarcodes[sender.tag].payload)
        (sender as? OCRPillButton)?.flashCopiedFeedback()
    }

    @objc private func handleOpenBarcodeURL(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < displayedBarcodes.count,
              let url = displayedBarcodes[sender.tag].webURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 选区避让与展示

    /// 计算不遮挡选区且不越出屏幕安全区的最佳落点（纯函数，便于单元测试断言）。
    static func preferredFrame(
        near selectionScreenRect: CGRect,
        panelSize: CGSize,
        visibleFrame: CGRect,
        gap: CGFloat = 12
    ) -> CGRect {
        let width = min(panelSize.width, max(minimumSize.width, visibleFrame.width - gap * 2))
        let height = min(panelSize.height, max(minimumSize.height, visibleFrame.height - gap * 2))
        let size = CGSize(width: width, height: height)

        func clampY(_ y: CGFloat) -> CGFloat {
            let minY = visibleFrame.minY + gap
            let maxY = max(minY, visibleFrame.maxY - size.height - gap)
            return min(max(y, minY), maxY)
        }
        func clampX(_ x: CGFloat) -> CGFloat {
            let minX = visibleFrame.minX + gap
            let maxX = max(minX, visibleFrame.maxX - size.width - gap)
            return min(max(x, minX), maxX)
        }

        let rightX = selectionScreenRect.maxX + gap
        if rightX + size.width <= visibleFrame.maxX - gap {
            return CGRect(origin: CGPoint(x: rightX, y: clampY(selectionScreenRect.maxY - size.height)), size: size)
        }

        let leftX = selectionScreenRect.minX - gap - size.width
        if leftX >= visibleFrame.minX + gap {
            return CGRect(origin: CGPoint(x: leftX, y: clampY(selectionScreenRect.maxY - size.height)), size: size)
        }

        let belowY = selectionScreenRect.minY - gap - size.height
        if belowY >= visibleFrame.minY + gap {
            return CGRect(origin: CGPoint(x: clampX(selectionScreenRect.midX - size.width / 2), y: belowY), size: size)
        }

        let aboveY = selectionScreenRect.maxY + gap
        if aboveY + size.height <= visibleFrame.maxY - gap {
            return CGRect(origin: CGPoint(x: clampX(selectionScreenRect.midX - size.width / 2), y: aboveY), size: size)
        }

        return CGRect(
            origin: CGPoint(x: clampX(visibleFrame.midX - size.width / 2), y: clampY(visibleFrame.midY - size.height / 2)),
            size: size
        )
    }

    private func present(near selectionScreenRect: CGRect) {
        let wasVisible = panel.isVisible
        if !wasVisible {
            let screen = NSScreen.screens.first { $0.frame.intersects(selectionScreenRect) } ?? NSScreen.main
            let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let targetHeight: CGFloat = isTranslationSectionExpanded ? 460 : 372
            let desiredSize = CGSize(
                width: max(Self.defaultSize.width, panel.frame.width),
                height: max(targetHeight, panel.frame.height)
            )
            let frame = Self.preferredFrame(
                near: selectionScreenRect,
                panelSize: desiredSize,
                visibleFrame: visible
            )
            panel.setFrame(frame, display: true)
            updateSourceSectionHeightForCurrentCard()
        }
        panel.orderFrontRegardless()
        if !wasVisible {
            AnShotMotion.animatePanelPresent(panel, offsetY: 6)
        }
        panel.makeKey()
    }

    /// 供切换窗口时直接定位到原窗口中心附近（不跳回屏幕另一侧）。
    func presentCentered(on referenceFrame: CGRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(referenceFrame) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let targetHeight: CGFloat = isTranslationSectionExpanded ? 460 : 380
        let width = min(Self.defaultSize.width, max(Self.minimumSize.width, visible.width - 24))
        let height = min(targetHeight, max(Self.minimumSize.height, visible.height - 24))
        let minX = visible.minX + 12
        let maxX = max(minX, visible.maxX - width - 12)
        let minY = visible.minY + 12
        let maxY = max(minY, visible.maxY - height - 12)
        let x = min(max(referenceFrame.midX - width / 2, minX), maxX)
        let y = min(max(referenceFrame.midY - height / 2, minY), maxY)
        panel.setFrame(CGRect(x: x, y: y, width: width, height: height), display: true)
        updateSourceSectionHeightForCurrentCard()
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func setSourceText(_ text: String) {
        isProgrammaticallyUpdatingText = true
        let size: CGFloat = isTranslationSectionExpanded ? 13 : 14
        let lineHeight: CGFloat = isTranslationSectionExpanded ? 1.42 : 1.48
        applyStyledText(text, to: sourceTextView, fontSize: size, lineHeightMultiple: lineHeight, color: .labelColor)
        isProgrammaticallyUpdatingText = false
        sourceTextView.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func setTranslationText(_ text: String, color: NSColor = .labelColor) {
        if panel.isVisible {
            translationScrollView.wantsLayer = true
            AnShotMotion.animateLayerCrossDissolve(translationScrollView.layer, duration: 0.14)
        }
        applyStyledText(text, to: translationTextView, fontSize: 15, lineHeightMultiple: 1.50, color: color)
        translationTextView.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func setTranslationPlaceholder(_ text: String) {
        applyStyledText(text, to: translationTextView, fontSize: 13.5, lineHeightMultiple: 1.44, color: .secondaryLabelColor)
    }

    private func applyStyledText(
        _ text: String,
        to textView: NSTextView,
        fontSize: CGFloat,
        lineHeightMultiple: CGFloat,
        color: NSColor
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = lineHeightMultiple
        paragraph.paragraphSpacing = 3
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        textView.typingAttributes = attributes
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    private func refreshSourceTextView() {
        setSourceText(currentEditableOriginalText)
    }

    private func resetCopyButtonFeedback() {
        copyButton.resetFeedback()
        copyOriginalButton.resetFeedback()
        copyBilingualButton.resetFeedback()
    }

    /// 加载态：转圈 + 说明 + 克制的「取消」。
    private func showLoadingOverlay(message: String) {
        overlayLabel.stringValue = message
        overlayLabel.font = .systemFont(ofSize: 13, weight: .medium)
        overlayLabel.textColor = .secondaryLabelColor
        statusIconView.isHidden = true
        statusDetailLabel.isHidden = true
        progressIndicator.isHidden = false
        progressIndicator.startAnimation(nil)
        cancelOCRButton.isHidden = (onCancelOCR == nil)
        statusActionRow.isHidden = true
        statusOverlay.isHidden = false
    }

    /// 失败态：语义图标 + 标题/说明 + 横向等高操作按钮行。
    private func showFailureOverlay(title: String, detail: String?, allowsSystemFallback: Bool) {
        overlayLabel.stringValue = title
        overlayLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        overlayLabel.textColor = .labelColor

        let trimmedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        statusDetailLabel.stringValue = trimmedDetail ?? ""
        statusDetailLabel.isHidden = (trimmedDetail?.isEmpty != false)

        progressIndicator.stopAnimation(nil)
        progressIndicator.isHidden = true
        cancelOCRButton.isHidden = true

        // 双层调色板：前景白色感叹号 + 暖橘背景三角，确保感叹号锐利清晰绝不糊成实心三角。
        let iconConfig = NSImage.SymbolConfiguration(pointSize: 24, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white, AnShotTheme.warning]))
        statusIconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        statusIconView.isHidden = false

        let showsRetry = (onRetryOCR != nil)
        let showsFallback = allowsSystemFallback && (onFallbackToSystemOCR != nil)
        let showsSettings = (onOpenOCRSettings != nil)
        retryOCRButton.isHidden = !showsRetry
        fallbackOCRButton.isHidden = !showsFallback
        openOCRSettingsButton.isHidden = !showsSettings
        statusActionRow.isHidden = !(showsRetry || showsFallback || showsSettings)

        statusOverlay.isHidden = false
    }

    private func hideStatusOverlay() {
        progressIndicator.stopAnimation(nil)
        statusOverlay.isHidden = true
    }

    // MARK: - 译文与状态更新

    /// 展示译文（自动展开上下对照单卡，将译文作为视觉主角呈现）。
    func showTranslation(_ result: TranslationResult, diagnosticMessage: String? = nil) {
        isShowingLanguageSwitchHint = false
        isSourceEditedSinceTranslation = false
        translationResult = result
        displayMode = .translation
        translationSpinner.stopAnimation(nil)
        translationSpinner.isHidden = true

        if !isTranslationSectionExpanded {
            setTranslationSectionExpanded(true)
            expandPanelHeightIfNeeded()
        } else {
            refreshHeaderAppearance()
            refreshFooterAppearance()
            refreshSwapLanguagesButton()
        }

        let detail = diagnosticMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEntirelyUntranslated {
            let reason = (detail?.isEmpty == false) ? "翻译失败：\(detail!)" : "翻译不可用，已保留原文"
            translationErrorMessage = reason
            bridgeStatusIndicator.set(text: reason, tone: .warning)
            setTranslationText(reason, color: AnShotTheme.warning)
            copyBilingualButton.isHidden = true
        } else if result.isPartiallyTranslated {
            translationErrorMessage = nil
            let summary = (detail?.isEmpty == false)
                ? "已译 \(result.translatedCount)/\(result.segments.count) 行（\(detail!)）"
                : "已译 \(result.translatedCount)/\(result.segments.count) 行 · 部分保留原文"
            bridgeStatusIndicator.set(text: summary, tone: .warning)
            setTranslationText(result.segments.map(\.displayText).joined(separator: "\n"))
            copyBilingualButton.isHidden = false
        } else {
            translationErrorMessage = nil
            bridgeStatusIndicator.set(text: "已译 \(result.translatedCount) 行", tone: .success)
            setTranslationText(result.segments.map(\.displayText).joined(separator: "\n"))
            copyBilingualButton.isHidden = false
        }

        copyButton.isEnabled = !smartCopyText.isEmpty
        refreshTranslationControls(hasLines: !currentEditableOriginalText.isEmpty)
    }

    private func expandPanelHeightIfNeeded() {
        let minDualHeight: CGFloat = 460
        guard panel.frame.height < minDualHeight else {
            updateSourceSectionHeightForCurrentCard()
            return
        }
        var next = panel.frame
        let delta = minDualHeight - next.height
        next.size.height = minDualHeight
        next.origin.y -= delta
        if let visible = panel.screen?.visibleFrame {
            if next.minY < visible.minY + 12 {
                next.origin.y = visible.minY + 12
            }
            if next.maxY > visible.maxY - 12 {
                next.size.height = min(next.size.height, visible.height - 24)
                next.origin.y = visible.maxY - 12 - next.size.height
            }
        }
        panel.setFrame(next, display: true, animate: panel.isVisible)
        updateSourceSectionHeightForCurrentCard()
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        guard !isProgrammaticallyUpdatingText else { return }
        editedOriginalText = sourceTextView.string
        unmergedEditedOriginalText = nil
        let hasText = !sourceTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        copyButton.isEnabled = hasText || (translationResult?.isEntirelyUntranslated == false)

        if translationResult != nil, isTranslationSectionExpanded, !isTranslating {
            isSourceEditedSinceTranslation = true
            bridgeStatusIndicator.set(text: "原文已修改 · ⌘↩ 重译", tone: .accent)
            refreshFooterAppearance()
        }
        refreshSourceHeaderStats()
        refreshTranslationControls(hasLines: hasText)
    }

    // MARK: - 状态控制

    func showTranslationUnavailable(_ availability: TranslationAvailability) {
        if !isTranslationSectionExpanded {
            setTranslationSectionExpanded(true)
            expandPanelHeightIfNeeded()
        }
        translationSpinner.stopAnimation(nil)
        translationSpinner.isHidden = true
        bridgeStatusIndicator.set(text: availability.explanation, tone: .warning)
        setTranslationText(availability.explanation, color: AnShotTheme.warning)
        applyTranslationAvailability(availability)
    }

    func applyTranslationAvailability(_ availability: TranslationAvailability) {
        translationAvailability = availability
        refreshTranslationControls(hasLines: !currentEditableOriginalText.isEmpty)

        guard pendingAutoRetranslation else { return }
        if availability.isAvailable {
            scheduleAutoRetranslation()
        } else {
            pendingAutoRetranslation = false
            autoRetranslationTask?.cancel()
            autoRetranslationTask = nil
            showLanguageSwitchUnavailableHint(availability)
        }
    }

    // MARK: - 语言切换后的译文失效与自动重译

    private func invalidateTranslationForLanguageFlowChange() {
        autoRetranslationTask?.cancel()
        autoRetranslationTask = nil

        let hadTranslation = (translationResult != nil)
            || (translationErrorMessage != nil)
            || isTranslating
            || isShowingLanguageSwitchHint
        guard hadTranslation else {
            pendingAutoRetranslation = false
            return
        }

        pendingAutoRetranslation = true
        isShowingLanguageSwitchHint = false
        isSourceEditedSinceTranslation = false
        isTranslating = false
        translationResult = nil
        translationErrorMessage = nil
        displayMode = .original
        translationSpinner.stopAnimation(nil)
        translationSpinner.isHidden = true
        copyBilingualButton.isHidden = true
        resetCopyButtonFeedback()

        if linesForTranslation().isEmpty {
            pendingAutoRetranslation = false
            bridgeStatusIndicator.set(text: "没有可翻译的文本", tone: .neutral)
            setTranslationPlaceholder("没有可翻译的文本")
        } else {
            if !translationTextView.string.isEmpty {
                setTranslationPlaceholder("语言已切换，正在准备重新翻译…")
            }
            bridgeStatusIndicator.set(text: "语言已切换，正在准备重新翻译…", tone: .accent)
        }
        refreshFooterAppearance()
        refreshSwapLanguagesButton()
        refreshTranslationControls(hasLines: !currentEditableOriginalText.isEmpty)
    }

    private func showLanguageSwitchUnavailableHint(_ availability: TranslationAvailability) {
        isShowingLanguageSwitchHint = true
        if !isTranslationSectionExpanded {
            setTranslationSectionExpanded(true)
            expandPanelHeightIfNeeded()
        }
        let hint: String
        if case .sameAsTarget = availability {
            hint = "目标语言与原文相同，无需翻译"
        } else {
            hint = "目标语言已切换，暂时无法翻译。\(availability.explanation)"
        }
        bridgeStatusIndicator.set(text: availability.explanation, tone: .warning)
        setTranslationText(hint, color: AnShotTheme.warning)
    }

    private func scheduleAutoRetranslation() {
        autoRetranslationTask?.cancel()
        autoRetranslationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.pendingAutoRetranslation else { return }
            self.pendingAutoRetranslation = false
            self.autoRetranslationTask = nil
            guard !self.isTranslating else { return }
            let text = self.currentEditableOriginalText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            self.onTranslate?(self.selectedSourceLanguage, self.selectedTargetLanguage)
        }
    }

    private func cancelPendingAutoRetranslation() {
        pendingAutoRetranslation = false
        isShowingLanguageSwitchHint = false
        autoRetranslationTask?.cancel()
        autoRetranslationTask = nil
    }

    func setTranslating(_ translating: Bool) {
        if translating {
            cancelPendingAutoRetranslation()
        }
        isTranslating = translating
        if translating {
            if !isTranslationSectionExpanded {
                setTranslationSectionExpanded(true)
                expandPanelHeightIfNeeded()
            }
            translationSpinner.isHidden = false
            translationSpinner.startAnimation(nil)
            bridgeStatusIndicator.set(text: "正在翻译…", tone: .accent)
            if translationResult == nil {
                setTranslationPlaceholder("正在翻译中…")
            }
        } else {
            translationSpinner.stopAnimation(nil)
            translationSpinner.isHidden = true
            if bridgeStatusIndicator.text == "正在翻译…" {
                bridgeStatusIndicator.set(text: "翻译已取消", tone: .neutral)
                if translationResult == nil, translationTextView.string == "正在翻译中…" {
                    setTranslationPlaceholder("点击「重新翻译」或按 ⌘↩ 发起翻译")
                }
            }
        }
        refreshFooterAppearance()
        refreshSwapLanguagesButton()
        refreshTranslationControls(hasLines: !currentEditableOriginalText.isEmpty)
    }

    func hide() {
        cancelPendingAutoRetranslation()
        statusOverlay.isHidden = true
        progressIndicator.stopAnimation(nil)
        translationSpinner.stopAnimation(nil)
        resetCopyButtonFeedback()
        panel.orderOut(nil)
        onClose?()
    }

    func windowWillClose(_ notification: Notification) {
        hide()
    }

    func discard() {
        cancelPendingAutoRetranslation()
        onCopyAll = nil
        onTranslate = nil
        onTargetLanguageChanged = nil
        onOCRLanguageChanged = nil
        onMergeLineBreaksChanged = nil
        onRetryOCR = nil
        onFallbackToSystemOCR = nil
        onOpenOCRSettings = nil
        onCancelOCR = nil
        onShowInPlaceOverlay = nil
        onClose = nil
        panel.onCloseShortcut = nil
        panel.onRetranslateShortcut = nil
        panel.onSmartCopyShortcut = nil
        panel.delegate = nil
        statusOverlay.isHidden = true
        progressIndicator.stopAnimation(nil)
        translationSpinner.stopAnimation(nil)
        resetCopyButtonFeedback()
        panel.orderOut(nil)
        panel.close()
    }

    /// 当前选中的源语言（`nil` 表示自动检测）。
    var selectedSourceLanguage: String? {
        let index = sourceLanguagePopUp.indexOfSelectedItem
        guard index >= 0, index < Self.sourceLanguages.count else { return nil }
        return Self.sourceLanguages[index].id
    }

    /// 当前选中的目标语言。
    var selectedTargetLanguage: String {
        let index = languagePopUp.indexOfSelectedItem
        guard index >= 0, index < Self.targetLanguages.count else {
            return Self.targetLanguages[0].id
        }
        return Self.targetLanguages[index].id
    }

    /// 当前选中的 OCR 识别语言偏好。
    var selectedOCRLanguage: OCRLanguagePreference {
        let index = ocrLanguagePopUp.indexOfSelectedItem
        guard index >= 0, index < OCRLanguagePreference.allCases.count else { return .auto }
        return OCRLanguagePreference.allCases[index]
    }

    // MARK: - 诊断支持

    var debugTranslateEnabledForDiagnostics: Bool { translateButton.isEnabled }
    var debugLanguagePopUpEnabledForDiagnostics: Bool { languagePopUp.isEnabled }
    var debugDisplayModeForDiagnostics: DisplayMode { displayMode }
    var debugIsTranslationExpandedForDiagnostics: Bool { isTranslationSectionExpanded }
    var windowForDiagnostics: NSWindow { panel }
    var debugHasTranslationForDiagnostics: Bool { translationResult != nil }
    var debugTranslationTextForDiagnostics: String { translationTextView.string }
    var debugStatusTextForDiagnostics: String { bridgeStatusIndicator.text }
    var debugCopyBilingualVisibleForDiagnostics: Bool { !copyBilingualButton.isHidden }
    var debugOverlayTextForDiagnostics: String {
        var parts = [overlayLabel.stringValue]
        if !statusDetailLabel.isHidden {
            parts.append(statusDetailLabel.stringValue)
        }
        return parts.joined(separator: "\n")
    }

    func selectDisplayModeForDiagnostics(_ mode: DisplayMode) {
        guard mode == .original || translationResult != nil else { return }
        displayMode = mode
    }

    private func refreshTranslationControls(hasLines: Bool) {
        let availability = translationAvailability
        let enabled = availability.isAvailable && hasLines && !isTranslating
        translateButton.isEnabled = enabled
        languagePopUp.isEnabled = hasLines
        sourceLanguagePopUp.isEnabled = hasLines
        ocrLanguageContainer.needsDisplay = true
        sourceLanguageContainer.needsDisplay = true
        targetLanguageContainer.needsDisplay = true
        translateButton.toolTip = availability.isAvailable
            ? "翻译当前文本（⌘↩）"
            : availability.explanation
    }

    // MARK: - 动作

    @objc private func handleOCRLanguageChanged() {
        onOCRLanguageChanged?(selectedOCRLanguage)
    }

    @objc private func handleMergeLineBreaksToggled() {
        setMergeLineBreaks(!mergeLineBreaksButton.isActiveState, notify: true)
    }

    @objc private func handleToggleAlwaysOnTop() {
        setAlwaysOnTop(!isAlwaysOnTop)
    }

    @objc private func handleCloseButton() {
        hide()
    }

    @objc private func handleTranslate() {
        cancelPendingAutoRetranslation()
        onTranslate?(selectedSourceLanguage, selectedTargetLanguage)
    }

    @objc private func handleTranslationLanguageChanged() {
        refreshSwapLanguagesButton()
        invalidateTranslationForLanguageFlowChange()
        onTargetLanguageChanged?(selectedSourceLanguage, selectedTargetLanguage)
    }

    @objc private func handleSwapLanguages() {
        guard !isTranslating else { return }
        let effectiveSource = selectedSourceLanguage ?? translationResult?.sourceLanguage
        guard let effectiveSource else { return }
        let currentTarget = selectedTargetLanguage

        // 仅当两端都在支持的语种表中时才执行对调。
        guard let newSourceIndex = Self.sourceLanguages.firstIndex(where: {
            guard let id = $0.id else { return false }
            return id.caseInsensitiveCompare(currentTarget) == .orderedSame
                || TranslationLanguage.isSameLanguage(id, currentTarget)
        }),
              let newTargetIndex = Self.targetLanguages.firstIndex(where: {
                  $0.id.caseInsensitiveCompare(effectiveSource) == .orderedSame
                      || TranslationLanguage.isSameLanguage($0.id, effectiveSource)
              }) else {
            NSSound.beep()
            return
        }

        sourceLanguagePopUp.selectItem(at: newSourceIndex)
        languagePopUp.selectItem(at: newTargetIndex)
        handleTranslationLanguageChanged()
    }

    @objc private func handleCollapseTranslation() {
        guard !isTextOnlyMode, isTranslationSectionExpanded else { return }
        cancelPendingAutoRetranslation()
        displayMode = .original
        setTranslationSectionExpanded(false)
        copyButton.isEnabled = !currentEditableOriginalText.isEmpty
    }

    @objc private func handleCancelOCR() {
        onCancelOCR?()
    }

    @objc private func handleRetryOCR() {
        onRetryOCR?()
    }

    @objc private func handleFallbackToSystemOCR() {
        onFallbackToSystemOCR?()
    }

    @objc private func handleOpenOCRSettings() {
        onOpenOCRSettings?()
    }

    @objc private func handleShowInPlaceOverlay() {
        onShowInPlaceOverlay?()
    }

    @objc private func handleCopy() {
        let payload = smartCopyText
        guard !payload.isEmpty else {
            NSSound.beep()
            return
        }
        onCopyAll?(payload)
        copyButton.flashCopiedFeedback()
    }

    @objc private func handleCopyOriginal() {
        let payload = currentEditableOriginalText
        guard !payload.isEmpty else {
            NSSound.beep()
            return
        }
        onCopyAll?(payload)
        copyOriginalButton.flashCopiedFeedback()
    }

    @objc private func handleCopyBilingual() {
        guard let result = translationResult else { return }
        let payload = Self.bilingualText(for: result)
        guard !payload.isEmpty else { return }
        onCopyAll?(payload)
        copyBilingualButton.flashCopiedFeedback()
    }

    private func triggerRetranslateShortcut() {
        guard !isTranslating,
              translationAvailability.isAvailable,
              !currentEditableOriginalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            NSSound.beep()
            return
        }
        cancelPendingAutoRetranslation()
        onTranslate?(selectedSourceLanguage, selectedTargetLanguage)
    }

    private func triggerSmartCopy() {
        handleCopy()
    }
}

/// 顶对齐滚动容器辅助视图（用于二维码卡片滚动列表）。
private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// 打开结果面板时的系统翻译入口状态闸门。
///
/// 借助 `AppleTranslationBridge` 极薄 SwiftUI 桥接，本机系统翻译版本台阶降至 **macOS 15.0**。
enum TranslationSupport {

    static func availability(
        for strategy: TranslationStrategy,
        isCloudConfigured: Bool
    ) -> TranslationAvailability {
        switch strategy {
        case .automatic:
            if isCloudConfigured { return .available }
            return localGate()
        case .appleTranslation:
            return localGate()
        case .openAICompatible, .claude:
            guard let kind = strategy.explicitKind else { return .available }
            return isCloudConfigured ? .available : .notConfigured(provider: kind.displayName)
        }
    }

    /// 本机翻译的系统版本台阶（macOS 15.0+）。
    private static func localGate() -> TranslationAvailability {
        if #available(macOS 15.0, *) { return .available }
        return .requiresNewerSystem(
            required: TranslationProviderKind.appleTranslation.requiredSystemVersion ?? "macOS 15.0"
        )
    }
}
