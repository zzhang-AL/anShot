import AppKit
import AnShotCapture
import AnShotCore

/// 可选的录制范围类型。
public enum RecordingScopeKind: String, CaseIterable, Sendable {
    /// 当前截图选区。
    case region
    /// 单个窗口。
    case window
    /// 一个应用在本显示器内的全部窗口。
    case application
    /// 整块显示器。
    case display

    /// 界面提示用的中文名。
    public var displayName: String {
        switch self {
        case .region: return "区域"
        case .window: return "窗口"
        case .application: return "应用"
        case .display: return "全屏"
        }
    }

    /// 范围对应的系统矢量图标。
    var symbolName: String {
        switch self {
        case .region:      return "crop"
        case .window:      return "macwindow"
        case .application: return "app.dashed"
        case .display:     return "display"
        }
    }

    /// 是否需要用户点选一个具体目标（窗口 / 应用）才能成立。
    public var requiresTarget: Bool {
        self == .window || self == .application
    }
}

/// 录制准备浮岛面板（三段分离式悬浮液态玻璃胶囊布局）。
///
/// 布局结构（零传统复选框，一眼直达）：
/// 1. 顶部双层控制胶囊：
///    - 上层：`[🎚️ 参数气泡]` | `[尺寸 / 当前目标胶囊 + 快捷全屏]` | `[范围切换格]`
///    - 下层：5 宫格超大图标开关 + 底部 ✓（麦克风 / 系统声音 / 摄像头实时预览 / 点击波纹 / 按键字幕）
/// 2. 按需条件提示胶囊（平时完全隐藏）：窗口/应用选取指引 或 麦克风权限引导条
/// 3. 中间双行直录胶囊：`录制 GIF (⌥↩)` + `录制视频 (↩)`
/// 4. 底部独立主角胶囊：`演播室模式录制 (?)`（自动跟随鼠标缩放 + 背景美化 + 矢量光标 + 粗剪）
@MainActor
public final class RecordingSetupPanel: NSObject {

    /// 一个可选的录制范围。
    public struct ScopeOption {
        public let kind: RecordingScopeKind
        public let title: String

        public init(kind: RecordingScopeKind, title: String) {
            self.kind = kind
            self.title = title
        }
    }

    /// 用户确认后的录制启动结果。
    public struct Outcome {
        public let kind: RecordingScopeKind
        public let audio: AudioSettings
        public let output: RecordingOutputChoice
        public let countdownSeconds: Int
        public let launchOptions: RecordingLaunchOptions

        public init(
            kind: RecordingScopeKind,
            audio: AudioSettings,
            output: RecordingOutputChoice,
            countdownSeconds: Int = 0,
            launchOptions: RecordingLaunchOptions = RecordingLaunchOptions()
        ) {
            self.kind = kind
            self.audio = audio
            self.output = output
            self.countdownSeconds = countdownSeconds
            self.launchOptions = launchOptions
        }
    }

    /// 供「窗口 / 应用」快捷列表直选的候选目标项（支持原生 App 图标与精准副标题）。
    public struct PickableTarget {
        public let id: String
        public let kind: RecordingScopeKind
        public let title: String
        public let subtitle: String
        public let appIcon: NSImage?

        public init(
            id: String,
            kind: RecordingScopeKind,
            title: String,
            subtitle: String,
            appIcon: NSImage? = nil
        ) {
            self.id = id
            self.kind = kind
            self.title = title
            self.subtitle = subtitle
            self.appIcon = appIcon
        }
    }

    private static let countdownPreferenceKey = "recording.countdown3sEnabled"
    private static let lastGIFDurationKey = "recording.lastGIFDuration"
    private static let lastGIFDimensionKey = "recording.lastGIFDimension"
    private static let islandWidth: CGFloat = 348
    private static let islandCornerRadius: CGFloat = 16
    private static let capsuleSpacing: CGFloat = 8
    /// 外圈阴影衰减安全区（必须 ≥ 2.2 × shadowRadius + |shadowOffset|），
    /// 保证硬件高斯阴影在抵达 NSPanel 窗口边缘前完全衰减至透明，绝不出现阴影硬切方框。
    private static let outerPadding: CGFloat = 28

    public static var preferredCountdownSeconds: Int {
        UserDefaults.standard.bool(forKey: countdownPreferenceKey) ? 3 : 0
    }

    // MARK: - 外部回调

    public var onStart: ((Outcome) -> Void)?
    public var onCancel: (() -> Void)?
    public var onKindChanged: ((RecordingScopeKind) -> Void)?
    public var onPickRequested: ((RecordingScopeKind) -> Void)?
    /// 用户从准备岛「窗口 / 应用」快捷列表直接点选了某一目标。
    public var onTargetPickedFromList: ((RecordingScopeKind, String) -> Void)?
    /// 摄像头预览开关切换时立即回调，驱动实时悬浮自拍预览气泡显隐。
    public var onCameraPreviewChanged: ((Bool) -> Void)?

    // MARK: - 窗口与核心状态

    private let panel: NSPanel
    private let rootStack = NSStackView()
    private var topCapsule: IslandShadowCapsuleHost!
    private var actionCapsule: IslandShadowCapsuleHost!
    private var studioCapsule: IslandShadowCapsuleHost!
    private var statusCapsule: IslandShadowCapsuleHost!
    private var micHintCapsule: IslandShadowCapsuleHost!

    // 顶行控件
    private let settingsIconButton = IslandIconSegmentButton(symbol: "slider.horizontal.3", toolTip: "高级录制参数（帧率、倒计时、GIF 档位、演播室光标）")
    private let widthChipLabel = NSTextField(labelWithString: "1470")
    private let multiplyLabel = NSTextField(labelWithString: "×")
    private let heightChipLabel = NSTextField(labelWithString: "956")
    private let targetPickerPill = IslandTargetPickerButton()
    private let dimensionsGroup = NSStackView()
    private let targetGroup = NSStackView()
    private let quickFullScreenButton = IslandIconSegmentButton(symbol: "arrow.up.left.and.arrow.down.right", toolTip: "一键切换全屏 / 区域录制")
    private let scopeTileButton = IslandScopeTileButton()

    // 5 宫格图标开关（图标 + 底部 ✓ 指示，替代传统复选框）
    // 注意：快捷键字幕使用通透描边键帽 `command.square`，避免 `command.square.fill`
    // 在单色 palette 渲染下糊成实心黑块。
    private let micTile = IslandToggleTile(symbol: "mic.fill", offSymbol: "mic.slash.fill", toolTip: "麦克风旁白")
    private let systemAudioTile = IslandToggleTile(symbol: "speaker.wave.2.fill", offSymbol: "speaker.slash.fill", toolTip: "系统内录声音")
    private let cameraTile = IslandToggleTile(symbol: "video.fill", offSymbol: "video.slash.fill", toolTip: "摄像头画中画（开启立即预览）")
    private let clickTile = IslandToggleTile(symbol: "cursorarrow.click.2", offSymbol: "cursorarrow.click.2", toolTip: "鼠标点击脉冲波纹")
    private let keystrokeTile = IslandToggleTile(symbol: "command.square", offSymbol: "command.square", toolTip: "键盘快捷键字幕（自动屏蔽密码框）")

    // 条件提示条（选取目标状态 / 麦克风权限四态）
    private let statusLabel = NSTextField(labelWithString: "")
    private let pickButton = RecordingGlassMicroButton(title: "点选")
    private let targetListButton = RecordingGlassMicroButton(title: "列表 ▾")
    private let micWarningLabel = NSTextField(labelWithString: "")
    private let micGrantButton = RecordingGlassMicroButton(title: "授权")
    private let micSettingsButton = RecordingGlassMicroButton(title: "去设置")
    private let micDisableButton = RecordingGlassMicroButton(title: "不录麦")

    // 三条直录主动作按钮
    private let recordGIFRow = IslandActionRowButton(
        badgeText: "GIF",
        symbol: nil,
        title: "录制 GIF",
        shortcutHint: "⌥↩",
        trailingInfoTooltip: nil
    )
    private let recordVideoRow = IslandActionRowButton(
        badgeText: nil,
        symbol: "video.fill",
        title: "录制视频",
        shortcutHint: "↩",
        trailingInfoTooltip: nil
    )
    private let recordStudioRow = IslandActionRowButton(
        badgeText: nil,
        symbol: "film",
        title: "演播室模式录制",
        shortcutHint: nil,
        trailingInfoTooltip: "自动跟随鼠标缩放移动、背景美化、高清矢量光标、粗剪与双音轨调音（快捷键 ⇧↩）"
    )

    // 高级设置 / 范围选择 / 演播室说明同源液态玻璃子浮窗（彻底替代突兀的系统原生 NSPopover 与 NSMenu）
    private var activePopoverPanel: IslandGlassFloatingDrawer?
    private enum ActiveDrawerKind {
        case settings
        case scopeMenu
        case targetList
        case studioInfo
    }
    private var activeDrawerKind: ActiveDrawerKind?
    /// 非激活浮窗专用同源液态玻璃悬停提示器（彻底解决 `.nonactivatingPanel` 下原生 `toolTip` 不触发的问题）。
    private let hoverTooltip = IslandGlassTooltipController()

    // MARK: - 模型状态

    private var options: [ScopeOption] = []
    private var selectedScopeIndex: Int = 0
    private var lockedTitles: [RecordingScopeKind: String] = [:]
    private var lockedTargetIDs: [RecordingScopeKind: String] = [:]
    private var availableTargets: [RecordingScopeKind: [PickableTarget]] = [:]
    private var candidateTitle: String?
    private var isPicking = false
    private var isPointerOverIsland = false
    private var referenceScreenRect: CGRect?

    // 偏好态（镜像控件状态，避免依赖隐藏控件）
    private var currentMode: RecordingMode = .studio
    private var currentOutputIsGIF: Bool = false
    private var currentGIFSettings: GIFSettings = GIFSettings()
    private var currentFrameRate: Int = 60
    private var currentAutoZoom: Bool = true
    private var currentHideSystemCursor: Bool = true
    private var currentCountdown3s: Bool = false
    private var currentSystemAudio: Bool = true
    private var currentMicrophone: Bool = true
    private var currentCamera: Bool = false
    private var currentClickHighlight: Bool = true
    private var currentKeystrokes: Bool = false

    /// 麦克风权限状态提供者（供测试注入四态）。
    var microphoneStatusProvider: () -> MicrophonePermission.Status = {
        MicrophonePermission.status
    }

    public var isVisible: Bool { panel.isVisible }

    public var selectedKind: RecordingScopeKind? {
        guard !options.isEmpty else { return nil }
        let idx = min(max(0, selectedScopeIndex), options.count - 1)
        return options[idx].kind
    }

    public var selectedMode: RecordingMode { currentMode }
    public var selectedFrameRate: Int { currentFrameRate }

    public var selectedOutput: RecordingOutputChoice {
        guard currentMode == .quick, currentOutputIsGIF else { return .movie }
        return .gif(currentGIFSettings)
    }

    // MARK: - 初始化

    public override init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.islandWidth + Self.outerPadding * 2, height: 280),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        configurePanel()
    }

    // MARK: - 对外接口

    public func show(near rect: CGRect?, options: [ScopeOption], preferredIndex: Int = 0) {
        guard !options.isEmpty else { return }
        self.options = options
        self.referenceScreenRect = rect
        lockedTitles = [:]
        lockedTargetIDs = [:]
        candidateTitle = nil
        isPicking = false
        isPointerOverIsland = false
        panel.alphaValue = 1.0
        selectedScopeIndex = min(max(0, preferredIndex), options.count - 1)

        restorePreferences()
        refreshAllUI()
        position(near: rect)
        panel.orderFrontRegardless()
        AnShotMotion.animatePanelPresent(panel, offsetY: 6)
        // 隐私铁律：摄像头绝不在弹出准备面板时自动打开，仅在用户主动点亮摄像头图标时拉起实时气泡。
    }

    public func close() {
        hoverTooltip.hideImmediately()
        dismissFloatingDrawer()
        panel.orderOut(nil)
    }

    public func discard() {
        hoverTooltip.discard()
        dismissFloatingDrawer()
        onStart = nil
        onCancel = nil
        onKindChanged = nil
        onPickRequested = nil
        onTargetPickedFromList = nil
        onCameraPreviewChanged = nil
        lockedTitles = [:]
        lockedTargetIDs = [:]
        availableTargets = [:]
        candidateTitle = nil
        isPicking = false
        isPointerOverIsland = false
        panel.alphaValue = 1.0
        panel.orderOut(nil)
        panel.close()
    }

    /// 注入当前屏幕全部可见窗口与运行中应用，供「列表直选」使用（不惧浮岛遮挡或叠窗覆盖）。
    public func setAvailableTargets(windows: [PickableTarget], applications: [PickableTarget]) {
        availableTargets[.window] = windows
        availableTargets[.application] = applications
        refreshAllUI()
    }

    public func setTarget(kind: RecordingScopeKind, title: String?, targetID: String? = nil) {
        if let title {
            lockedTitles[kind] = title
            if let targetID {
                lockedTargetIDs[kind] = targetID
            } else {
                lockedTargetIDs.removeValue(forKey: kind)
            }
        } else {
            lockedTitles.removeValue(forKey: kind)
            lockedTargetIDs.removeValue(forKey: kind)
        }
        refreshAllUI()
    }

    public func setCandidateTitle(_ title: String?) {
        guard candidateTitle != title else { return }
        candidateTitle = title
        refreshAllUI()
    }

    public func setPicking(_ picking: Bool) {
        isPicking = picking
        if !picking { candidateTitle = nil }
        refreshAllUI()
        updatePickingFadeAppearance()
    }

    /// 当用户在摄像头预览气泡上点击关闭时同步熄灭摄像头图标。
    public func syncCameraToggleFromBubble(enabled: Bool) {
        guard currentCamera != enabled else { return }
        currentCamera = enabled
        RecordingPreferencesStore.shared.capturesCamera = enabled
        refreshToggleTiles()
    }

    /// 更新当前预览区域尺寸读数（范围切换或窗口锁定时同步更新顶部 `W × H`）。
    public func updatePreviewRect(_ rect: CGRect?) {
        referenceScreenRect = rect
        refreshHeaderBar()
    }

    /// 回车键默认启动录制（保留原回车确认契约）。
    func activateStart() {
        if currentMode == .studio {
            launchRecording(mode: .studio, isGIF: false)
        } else {
            launchRecording(mode: .quick, isGIF: currentOutputIsGIF)
        }
    }

    /// 供快捷键直接触发特定录制方式（`⌥↩` GIF / `↩` 视频 / `⇧↩` 演播室）。
    func activateQuickStart(mode: RecordingMode, isGIF: Bool) {
        launchRecording(mode: mode, isGIF: isGIF)
    }

    // MARK: - 浮岛界面构建

    private func configurePanel() {
        panel.appearance = nil
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // 阴影落在每块独立玻璃胶囊上，层次更通透
        panel.isMovableByWindowBackground = true

        let rootView = MovableIslandContainerView(frame: panel.contentRect(forFrameRect: panel.frame))
        rootView.onHoverChanged = { [weak self] inside in
            guard let self else { return }
            self.isPointerOverIsland = inside
            self.updatePickingFadeAppearance()
        }
        panel.contentView = rootView

        topCapsule = IslandShadowCapsuleHost(glassSurface: makeTopControlCapsule())
        statusCapsule = IslandShadowCapsuleHost(glassSurface: makeStatusCapsule())
        micHintCapsule = IslandShadowCapsuleHost(glassSurface: makeMicHintCapsule())
        actionCapsule = IslandShadowCapsuleHost(glassSurface: makeRecordActionCapsule())
        studioCapsule = IslandShadowCapsuleHost(glassSurface: makeStudioCapsule())

        for capsule in [topCapsule!, statusCapsule!, micHintCapsule!, actionCapsule!, studioCapsule!] {
            capsule.translatesAutoresizingMaskIntoConstraints = false
            rootStack.addArrangedSubview(capsule)
            capsule.widthAnchor.constraint(equalToConstant: Self.islandWidth).isActive = true
        }

        rootStack.orientation = .vertical
        rootStack.alignment = .centerX
        rootStack.spacing = Self.capsuleSpacing
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(rootStack)
        rootView.interactiveBoundsProvider = { [weak self] in
            self?.rootStack.frame ?? .zero
        }

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: Self.outerPadding),
            rootStack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -Self.outerPadding),
            rootStack.topAnchor.constraint(equalTo: rootView.topAnchor, constant: Self.outerPadding)
        ])

        statusCapsule.isHidden = true
        micHintCapsule.isHidden = true
    }

    /// 块 1：双层控制岛（上层参数与尺寸 + 下层 5 宫格图标开关）。
    private func makeTopControlCapsule() -> AnShotGlassSurfaceView {
        let surface = AnShotGlassSurfaceView(
            frame: NSRect(x: 0, y: 0, width: Self.islandWidth, height: 99),
            cornerRadius: Self.islandCornerRadius,
            isSecondaryPanel: false
        )

        // ── 上层（44pt）
        let upperBar = NSView()
        upperBar.translatesAutoresizingMaskIntoConstraints = false

        settingsIconButton.target = self
        settingsIconButton.action = #selector(openSettingsPopover)
        settingsIconButton.translatesAutoresizingMaskIntoConstraints = false
        bindHoverTooltip(to: settingsIconButton) { "高级录制参数（帧率 / 倒计时 / GIF 上限）" }

        let leftDiv = IslandHairlineView()
        let rightDiv = IslandHairlineView()

        // 中部尺寸芯片（区域模式显示 `1512 × 851`）
        for chip in [widthChipLabel, heightChipLabel] {
            chip.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
            chip.textColor = .labelColor
            chip.alignment = .center
        }
        multiplyLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        multiplyLabel.textColor = .tertiaryLabelColor

        let wPill = wrapDimensionChip(widthChipLabel)
        let hPill = wrapDimensionChip(heightChipLabel)
        dimensionsGroup.orientation = .horizontal
        dimensionsGroup.alignment = .centerY
        dimensionsGroup.spacing = 5
        dimensionsGroup.addArrangedSubview(wPill)
        dimensionsGroup.addArrangedSubview(multiplyLabel)
        dimensionsGroup.addArrangedSubview(hPill)
        dimensionsGroup.translatesAutoresizingMaskIntoConstraints = false

        // 中部容器：让尺寸芯片与快捷全屏按钮自然水平居中排布
        let centerSlot = NSView()
        centerSlot.translatesAutoresizingMaskIntoConstraints = false
        centerSlot.addSubview(dimensionsGroup)
        centerSlot.addSubview(targetGroup)
        centerSlot.addSubview(quickFullScreenButton)

        // 中部非区域目标芯片（窗口 / 应用：可点击直接打开带 App 图标的目标直选列表）
        targetPickerPill.target = self
        targetPickerPill.action = #selector(openTargetListMenu)
        targetPickerPill.translatesAutoresizingMaskIntoConstraints = false
        bindHoverTooltip(to: targetPickerPill) { [weak self] in
            guard let self, let kind = self.selectedKind else { return "选择录制目标" }
            return "点击从当前可见\(kind.displayName)列表中直接挑选，或在屏幕上聚光点选"
        }
        targetGroup.orientation = .horizontal
        targetGroup.alignment = .centerY
        targetGroup.spacing = 6
        targetGroup.addArrangedSubview(targetPickerPill)
        targetGroup.translatesAutoresizingMaskIntoConstraints = false

        quickFullScreenButton.target = self
        quickFullScreenButton.action = #selector(quickFullScreenTapped)
        quickFullScreenButton.translatesAutoresizingMaskIntoConstraints = false
        bindHoverTooltip(to: quickFullScreenButton) { [weak self] in
            self?.selectedKind == .display ? "切回框选区域录制" : "一键切换全屏录制"
        }

        scopeTileButton.target = self
        scopeTileButton.action = #selector(openScopeMenu)
        scopeTileButton.translatesAutoresizingMaskIntoConstraints = false
        bindHoverTooltip(to: scopeTileButton) { "切换录制范围（区域 / 窗口 / 应用 / 全屏）" }

        upperBar.addSubview(settingsIconButton)
        upperBar.addSubview(leftDiv)
        upperBar.addSubview(centerSlot)
        upperBar.addSubview(rightDiv)
        upperBar.addSubview(scopeTileButton)

        // ── 水平细分隔线
        let midDivider = IslandHairlineView()

        // ── 下层 5 宫格图标开关（54pt）
        micTile.target = self
        micTile.action = #selector(micTileTapped)
        bindHoverTooltip(to: micTile) { [weak self] in
            guard let self else { return "麦克风旁白" }
            return self.currentMicrophone ? "麦克风旁白：已开启（点击关闭）" : "麦克风旁白：已关闭（点击开启）"
        }
        systemAudioTile.target = self
        systemAudioTile.action = #selector(systemAudioTileTapped)
        bindHoverTooltip(to: systemAudioTile) { [weak self] in
            guard let self else { return "系统内录声音" }
            return self.currentSystemAudio ? "系统内录声音：已开启（点击关闭）" : "系统内录声音：已关闭（点击开启）"
        }
        cameraTile.target = self
        cameraTile.action = #selector(cameraTileTapped)
        bindHoverTooltip(to: cameraTile) { [weak self] in
            guard let self else { return "摄像头画中画" }
            if !CameraPermission.hasAvailableCamera { return "未检测到可用摄像头设备" }
            return self.currentCamera ? "摄像头自拍气泡：已开启（点击关闭）" : "摄像头自拍气泡：已关闭（点击开启实时预览）"
        }
        clickTile.target = self
        clickTile.action = #selector(clickTileTapped)
        bindHoverTooltip(to: clickTile) { [weak self] in
            guard let self else { return "鼠标点击波纹" }
            return self.currentClickHighlight ? "鼠标点击波纹：已开启（点击关闭）" : "鼠标点击波纹：已关闭（点击开启）"
        }
        keystrokeTile.target = self
        keystrokeTile.action = #selector(keystrokeTileTapped)
        bindHoverTooltip(to: keystrokeTile) { [weak self] in
            guard let self else { return "键盘快捷键字幕" }
            return self.currentKeystrokes ? "键盘快捷键字幕：已开启（自动屏蔽密码框）" : "键盘快捷键字幕：已关闭（点击开启）"
        }

        let tiles = [micTile, systemAudioTile, cameraTile, clickTile, keystrokeTile]
        let lowerBar = NSView()
        lowerBar.translatesAutoresizingMaskIntoConstraints = false
        for tile in tiles {
            tile.translatesAutoresizingMaskIntoConstraints = false
            lowerBar.addSubview(tile)
        }
        var vDivs: [IslandHairlineView] = []
        for _ in 0..<(tiles.count - 1) {
            let d = IslandHairlineView()
            lowerBar.addSubview(d)
            vDivs.append(d)
        }

        surface.addSubview(upperBar)
        surface.addSubview(midDivider)
        surface.addSubview(lowerBar)

        NSLayoutConstraint.activate([
            surface.heightAnchor.constraint(equalToConstant: 99),

            upperBar.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            upperBar.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            upperBar.topAnchor.constraint(equalTo: surface.topAnchor),
            upperBar.heightAnchor.constraint(equalToConstant: 44),

            settingsIconButton.leadingAnchor.constraint(equalTo: upperBar.leadingAnchor),
            settingsIconButton.topAnchor.constraint(equalTo: upperBar.topAnchor),
            settingsIconButton.bottomAnchor.constraint(equalTo: upperBar.bottomAnchor),
            settingsIconButton.widthAnchor.constraint(equalToConstant: 50),

            leftDiv.leadingAnchor.constraint(equalTo: settingsIconButton.trailingAnchor),
            leftDiv.topAnchor.constraint(equalTo: upperBar.topAnchor),
            leftDiv.bottomAnchor.constraint(equalTo: upperBar.bottomAnchor),
            leftDiv.widthAnchor.constraint(equalToConstant: 0.5),

            scopeTileButton.trailingAnchor.constraint(equalTo: upperBar.trailingAnchor),
            scopeTileButton.topAnchor.constraint(equalTo: upperBar.topAnchor),
            scopeTileButton.bottomAnchor.constraint(equalTo: upperBar.bottomAnchor),
            scopeTileButton.widthAnchor.constraint(equalToConstant: 64),

            rightDiv.trailingAnchor.constraint(equalTo: scopeTileButton.leadingAnchor),
            rightDiv.topAnchor.constraint(equalTo: upperBar.topAnchor),
            rightDiv.bottomAnchor.constraint(equalTo: upperBar.bottomAnchor),
            rightDiv.widthAnchor.constraint(equalToConstant: 0.5),

            centerSlot.leadingAnchor.constraint(equalTo: leftDiv.trailingAnchor),
            centerSlot.trailingAnchor.constraint(equalTo: rightDiv.leadingAnchor),
            centerSlot.topAnchor.constraint(equalTo: upperBar.topAnchor),
            centerSlot.bottomAnchor.constraint(equalTo: upperBar.bottomAnchor),

            quickFullScreenButton.trailingAnchor.constraint(equalTo: centerSlot.trailingAnchor, constant: -6),
            quickFullScreenButton.centerYAnchor.constraint(equalTo: centerSlot.centerYAnchor),
            quickFullScreenButton.widthAnchor.constraint(equalToConstant: 28),
            quickFullScreenButton.heightAnchor.constraint(equalToConstant: 28),

            dimensionsGroup.centerXAnchor.constraint(equalTo: centerSlot.centerXAnchor, constant: -14),
            dimensionsGroup.centerYAnchor.constraint(equalTo: centerSlot.centerYAnchor),

            targetGroup.leadingAnchor.constraint(equalTo: centerSlot.leadingAnchor, constant: 8),
            targetGroup.trailingAnchor.constraint(equalTo: centerSlot.trailingAnchor, constant: -8),
            targetGroup.centerYAnchor.constraint(equalTo: centerSlot.centerYAnchor),
            targetPickerPill.heightAnchor.constraint(equalToConstant: 28),
            targetPickerPill.widthAnchor.constraint(equalTo: targetGroup.widthAnchor),

            midDivider.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            midDivider.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            midDivider.topAnchor.constraint(equalTo: upperBar.bottomAnchor),
            midDivider.heightAnchor.constraint(equalToConstant: 0.5),

            lowerBar.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            lowerBar.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            lowerBar.topAnchor.constraint(equalTo: midDivider.bottomAnchor),
            lowerBar.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
        ])

        // 5 枚图标格等宽排布 + 竖向 0.5pt 极细分割丝
        for (i, tile) in tiles.enumerated() {
            tile.topAnchor.constraint(equalTo: lowerBar.topAnchor).isActive = true
            tile.bottomAnchor.constraint(equalTo: lowerBar.bottomAnchor).isActive = true
            if i == 0 {
                tile.leadingAnchor.constraint(equalTo: lowerBar.leadingAnchor).isActive = true
            } else {
                tile.leadingAnchor.constraint(equalTo: tiles[i - 1].trailingAnchor).isActive = true
                tile.widthAnchor.constraint(equalTo: tiles[0].widthAnchor).isActive = true
                let div = vDivs[i - 1]
                NSLayoutConstraint.activate([
                    div.leadingAnchor.constraint(equalTo: tile.leadingAnchor),
                    div.topAnchor.constraint(equalTo: lowerBar.topAnchor),
                    div.bottomAnchor.constraint(equalTo: lowerBar.bottomAnchor),
                    div.widthAnchor.constraint(equalToConstant: 0.5)
                ])
            }
            if i == tiles.count - 1 {
                tile.trailingAnchor.constraint(equalTo: lowerBar.trailingAnchor).isActive = true
            }
        }

        return surface
    }

    private func wrapDimensionChip(_ label: NSTextField) -> NSView {
        let chip = IslandInsetChipView()
        chip.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(label)
        NSLayoutConstraint.activate([
            chip.heightAnchor.constraint(equalToConstant: 26),
            chip.widthAnchor.constraint(greaterThanOrEqualToConstant: 58),
            label.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: chip.centerYAnchor)
        ])
        return chip
    }

    /// 条件块 A：窗口/应用目标选取指引条（仅选窗口/应用且需指引时显示）。
    private func makeStatusCapsule() -> AnShotGlassSurfaceView {
        let surface = AnShotGlassSurfaceView(
            frame: NSRect(x: 0, y: 0, width: Self.islandWidth, height: 34),
            cornerRadius: 11,
            isSecondaryPanel: true
        )
        statusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        pickButton.target = self
        pickButton.action = #selector(pickTapped)
        Self.styleCapsuleMicroButton(pickButton)

        targetListButton.target = self
        targetListButton.action = #selector(openTargetListMenu)
        Self.styleCapsuleMicroButton(targetListButton)

        let row = NSStackView(views: [statusLabel, pickButton, targetListButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(row)

        NSLayoutConstraint.activate([
            surface.heightAnchor.constraint(equalToConstant: 36),
            row.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: surface.centerYAnchor)
        ])
        return surface
    }

    /// 条件块 B：麦克风权限四态引导胶囊（已授权时完全隐藏）。
    private func makeMicHintCapsule() -> AnShotGlassSurfaceView {
        let surface = AnShotGlassSurfaceView(
            frame: NSRect(x: 0, y: 0, width: Self.islandWidth, height: 34),
            cornerRadius: 11,
            isSecondaryPanel: true
        )
        micWarningLabel.font = .systemFont(ofSize: 10.5)
        micWarningLabel.lineBreakMode = .byTruncatingTail
        micWarningLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        micWarningLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        for btn in [micGrantButton, micSettingsButton, micDisableButton] {
            Self.styleCapsuleMicroButton(btn)
        }
        micGrantButton.target = self
        micGrantButton.action = #selector(micGrantTapped)
        micSettingsButton.target = self
        micSettingsButton.action = #selector(micSettingsOpenTapped)
        micDisableButton.target = self
        micDisableButton.action = #selector(micDisableTapped)

        let row = NSStackView(views: [micWarningLabel, micGrantButton, micSettingsButton, micDisableButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 4
        row.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(row)

        NSLayoutConstraint.activate([
            surface.heightAnchor.constraint(equalToConstant: 36),
            row.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: surface.centerYAnchor)
        ])
        return surface
    }

    /// 块 2：双行快速直录胶囊（`录制 GIF` + `录制视频`）。
    private func makeRecordActionCapsule() -> AnShotGlassSurfaceView {
        let surface = AnShotGlassSurfaceView(
            frame: NSRect(x: 0, y: 0, width: Self.islandWidth, height: 91),
            cornerRadius: Self.islandCornerRadius,
            isSecondaryPanel: false
        )
        let div = IslandHairlineView()
        recordGIFRow.target = self
        recordGIFRow.action = #selector(recordGIFTapped)
        recordGIFRow.translatesAutoresizingMaskIntoConstraints = false

        recordVideoRow.target = self
        recordVideoRow.action = #selector(recordVideoTapped)
        recordVideoRow.translatesAutoresizingMaskIntoConstraints = false

        surface.addSubview(recordGIFRow)
        surface.addSubview(div)
        surface.addSubview(recordVideoRow)

        NSLayoutConstraint.activate([
            surface.heightAnchor.constraint(equalToConstant: 91),

            recordGIFRow.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            recordGIFRow.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            recordGIFRow.topAnchor.constraint(equalTo: surface.topAnchor),
            recordGIFRow.heightAnchor.constraint(equalToConstant: 45),

            div.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            div.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            div.topAnchor.constraint(equalTo: recordGIFRow.bottomAnchor),
            div.heightAnchor.constraint(equalToConstant: 0.5),

            recordVideoRow.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            recordVideoRow.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            recordVideoRow.topAnchor.constraint(equalTo: div.bottomAnchor),
            recordVideoRow.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
        ])
        return surface
    }

    /// 块 3：底部独立主角胶囊（`演播室模式录制` + 右侧 `?` 问号说明）。
    private func makeStudioCapsule() -> AnShotGlassSurfaceView {
        let surface = AnShotGlassSurfaceView(
            frame: NSRect(x: 0, y: 0, width: Self.islandWidth, height: 48),
            cornerRadius: Self.islandCornerRadius,
            isSecondaryPanel: false
        )
        recordStudioRow.isEmphasized = true
        recordStudioRow.target = self
        recordStudioRow.action = #selector(recordStudioTapped)
        recordStudioRow.onTrailingInfoTapped = { [weak self] in
            self?.hoverTooltip.hideImmediately()
            self?.toggleStudioInfoDrawer()
        }
        recordStudioRow.onTrailingInfoHoverChanged = { [weak self] hovering, anchorView in
            guard let self else { return }
            if hovering {
                self.hoverTooltip.schedule(text: "点击查看演播室自动跟镜与精修说明", anchorView: anchorView, anchorSubrect: CGRect(x: anchorView.bounds.maxX - 36, y: 0, width: 32, height: anchorView.bounds.height))
            } else {
                self.hoverTooltip.hideImmediately()
            }
        }
        recordStudioRow.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(recordStudioRow)

        NSLayoutConstraint.activate([
            surface.heightAnchor.constraint(equalToConstant: 48),
            recordStudioRow.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            recordStudioRow.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            recordStudioRow.topAnchor.constraint(equalTo: surface.topAnchor),
            recordStudioRow.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
        ])
        return surface
    }

    private static func styleCapsuleMicroButton(_ button: NSButton) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    // MARK: - 刷新与自适应高度

    private func refreshAllUI() {
        refreshHeaderBar()
        refreshToggleTiles()
        refreshStatusAndActions()
        refreshMicrophoneHint()
        resizePanelToFit(preservingTopEdge: panel.isVisible)
    }

    private func refreshHeaderBar() {
        guard let kind = selectedKind else { return }
        scopeTileButton.update(symbol: kind.symbolName, label: kind.displayName)

        let displaySize: CGSize
        if let rect = referenceScreenRect, rect.width > 1, rect.height > 1 {
            displaySize = rect.size
        } else if let screen = screen(containing: referenceScreenRect) {
            displaySize = screen.frame.size
        } else {
            displaySize = CGSize(width: 1440, height: 900)
        }

        if kind == .region || kind == .display {
            dimensionsGroup.isHidden = false
            targetGroup.isHidden = true
            widthChipLabel.stringValue = "\(Int(displaySize.width.rounded()))"
            heightChipLabel.stringValue = "\(Int(displaySize.height.rounded()))"
        } else {
            dimensionsGroup.isHidden = true
            targetGroup.isHidden = false
            let lockedID = lockedTargetIDs[kind]
            let matchedItem = lockedID.flatMap { id in availableTargets[kind]?.first(where: { $0.id == id }) }
            if isPicking {
                let text = candidateTitle.map { "瞄准：\($0)" } ?? "在屏幕上点选\(kind.displayName)…"
                targetPickerPill.update(
                    symbol: kind.symbolName,
                    appIcon: nil,
                    title: text,
                    isPlaceholder: candidateTitle == nil,
                    showsChevron: true
                )
            } else if let locked = lockedTitles[kind] {
                targetPickerPill.update(
                    symbol: kind.symbolName,
                    appIcon: matchedItem?.appIcon,
                    title: locked,
                    isPlaceholder: false,
                    showsChevron: true
                )
            } else {
                targetPickerPill.update(
                    symbol: kind.symbolName,
                    appIcon: nil,
                    title: "选择要录制的\(kind.displayName)…",
                    isPlaceholder: true,
                    showsChevron: true
                )
            }
        }

        // 快捷全屏切换图标仅在区域/全屏模式下展示，避免窗口/应用模式下与目标芯片互相挤压误触
        let hasRegionOption = options.contains { $0.kind == .region }
        let showQuickFull = (kind == .region) || (kind == .display && hasRegionOption)
        quickFullScreenButton.isHidden = !showQuickFull
        quickFullScreenButton.toolTip = (kind == .display) ? "切回区域录制" : "一键切换全屏录制"
    }

    private func refreshToggleTiles() {
        let isGIF = (currentMode == .quick && currentOutputIsGIF)
        micTile.isEnabled = !isGIF
        systemAudioTile.isEnabled = !isGIF
        micTile.isSelectedTile = currentMicrophone && !isGIF
        systemAudioTile.isSelectedTile = currentSystemAudio && !isGIF

        let micStatus = microphoneStatusProvider()
        micTile.showsWarningBadge = currentMicrophone && !isGIF && (micStatus == .denied || micStatus == .restricted)

        let hasCamera = CameraPermission.hasAvailableCamera
        cameraTile.isEnabled = hasCamera
        cameraTile.isSelectedTile = currentCamera && hasCamera
        cameraTile.toolTip = hasCamera
            ? "摄像头画中画（开启立即预览并可自由拖拽）"
            : "当前未检测到可用摄像头设备"

        clickTile.isSelectedTile = currentClickHighlight
        keystrokeTile.isSelectedTile = currentKeystrokes
    }

    private func refreshStatusAndActions() {
        guard let kind = selectedKind else {
            statusLabel.stringValue = ""
            statusCapsule.isHidden = true
            setActionsEnabled(false)
            return
        }

        guard kind.requiresTarget else {
            statusLabel.stringValue = kind == .region ? "录制所选区域" : "录制全屏"
            pickButton.isHidden = true
            targetListButton.isHidden = true
            statusCapsule.isHidden = true
            setActionsEnabled(true)
            return
        }

        let noun = kind.displayName
        let locked = lockedTitles[kind]
        let hasList = !(availableTargets[kind]?.isEmpty ?? true)
        if isPicking {
            if kind == .window {
                statusLabel.stringValue = candidateTitle != nil
                    ? "单击锁定当前窗口 · Tab 穿透叠窗"
                    : "移动指针瞄准窗口，单击锁定"
            } else {
                statusLabel.stringValue = candidateTitle != nil
                    ? "单击锁定此应用（仅录其全部窗口）"
                    : "移动指针瞄准应用，单击锁定"
            }
        } else if let locked {
            if kind == .application {
                statusLabel.stringValue = "仅录「\(locked)」全部窗口，屏蔽其他"
            } else if let rect = referenceScreenRect, rect.width > 1, rect.height > 1 {
                statusLabel.stringValue = "已锁定窗口 · \(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
            } else {
                statusLabel.stringValue = "已锁定\(noun)：\(locked)"
            }
        } else {
            statusLabel.stringValue = "尚未选定\(noun)，可点选或从列表挑"
        }

        pickButton.isHidden = isPicking
        pickButton.title = locked == nil ? "屏幕点选" : "重选"
        targetListButton.isHidden = !hasList
        statusCapsule.isHidden = false
        setActionsEnabled(locked != nil && !isPicking)
    }

    private func setActionsEnabled(_ enabled: Bool) {
        recordGIFRow.isEnabled = enabled
        recordVideoRow.isEnabled = enabled
        recordStudioRow.isEnabled = enabled
    }

    private func refreshMicrophoneHint() {
        let isGIF = (currentMode == .quick && currentOutputIsGIF)
        let wantsMic = !isGIF && currentMicrophone
        guard wantsMic else {
            micHintCapsule.isHidden = true
            return
        }

        switch microphoneStatusProvider() {
        case .granted:
            micHintCapsule.isHidden = true
        case .notDetermined:
            micHintCapsule.isHidden = false
            micWarningLabel.stringValue = "尚未授权麦克风，点此提前授权或开录时询问"
            micWarningLabel.textColor = .secondaryLabelColor
            micGrantButton.isHidden = false
            micSettingsButton.isHidden = true
            micDisableButton.isHidden = true
        case .denied, .restricted:
            micHintCapsule.isHidden = false
            micWarningLabel.stringValue = "系统已拒绝麦克风权限，需在系统设置中开启"
            micWarningLabel.textColor = .systemOrange
            micGrantButton.isHidden = true
            micSettingsButton.isHidden = false
            micDisableButton.isHidden = false
        }
    }

    private func resizePanelToFit(preservingTopEdge: Bool) {
        guard let contentView = panel.contentView else { return }
        let oldTop = panel.frame.maxY
        contentView.layoutSubtreeIfNeeded()
        let contentHeight = rootStack.fittingSize.height
        let finalSize = CGSize(
            width: Self.islandWidth + Self.outerPadding * 2,
            height: ceil(contentHeight + Self.outerPadding * 2)
        )
        if preservingTopEdge {
            var frame = panel.frame
            frame.size = finalSize
            frame.origin.y = oldTop - finalSize.height
            if let visible = screen(containing: frame)?.visibleFrame {
                frame.origin.y = min(max(visible.minY + 8, frame.origin.y), visible.maxY - frame.height - 8)
            }
            panel.setFrame(frame, display: true)
        } else {
            panel.setContentSize(finalSize)
        }
        contentView.frame = NSRect(origin: .zero, size: finalSize)
        contentView.layoutSubtreeIfNeeded()
    }

    private func screen(containing rect: CGRect?) -> NSScreen? {
        rect.flatMap(RecordingControlBar.screen(overlapping:)) ?? NSScreen.screens.first
    }

    private func position(near rect: CGRect?) {
        guard let visible = screen(containing: rect)?.visibleFrame else {
            panel.center()
            return
        }
        let size = panel.frame.size
        var origin: CGPoint
        if let rect, rect.width > 1 {
            // 尽量居中悬停于选区内部下方或就近外侧，兼顾可见性与不遮挡主体
            let inside = CGPoint(
                x: rect.midX - size.width * 0.5,
                y: rect.midY - size.height * 0.5
            )
            let above = CGPoint(x: rect.midX - size.width * 0.5, y: rect.maxY + 12)
            let below = CGPoint(x: rect.midX - size.width * 0.5, y: rect.minY - size.height - 12)
            if rect.width >= size.width + 60 && rect.height >= size.height + 60 {
                origin = inside
            } else if above.y + size.height <= visible.maxY {
                origin = above
            } else {
                origin = below
            }
        } else {
            origin = CGPoint(
                x: visible.midX - size.width * 0.5,
                y: visible.midY - size.height * 0.5
            )
        }
        origin.x = min(max(visible.minX + 10, origin.x), visible.maxX - size.width - 10)
        origin.y = min(max(visible.minY + 10, origin.y), visible.maxY - size.height - 10)
        panel.setFrameOrigin(origin)
    }

    // MARK: - 偏好加载

    private func restorePreferences() {
        let prefs = RecordingPreferencesStore.shared
        currentMode = prefs.recordingMode
        currentFrameRate = prefs.frameRate
        currentAutoZoom = prefs.studioAutoZoom
        currentHideSystemCursor = prefs.studioHideSystemCursor
        currentClickHighlight = prefs.highlightsMouseClicks
        currentKeystrokes = prefs.showsKeystrokes
        currentSystemAudio = prefs.systemAudio
        currentMicrophone = prefs.microphone
        // 摄像头为高隐私硬件：每次新弹出录制准备面板均默认关闭，绝不自动亮灯弹自拍。
        currentCamera = false
        prefs.capturesCamera = false
        currentCountdown3s = UserDefaults.standard.bool(forKey: Self.countdownPreferenceKey)

        if case .gif(let settings) = prefs.output {
            currentOutputIsGIF = true
            currentGIFSettings = settings
        } else {
            currentOutputIsGIF = false
            let defaults = UserDefaults.standard
            let savedDur = defaults.double(forKey: Self.lastGIFDurationKey)
            let savedDim = defaults.integer(forKey: Self.lastGIFDimensionKey)
            currentGIFSettings = GIFSettings(
                maximumDuration: savedDur > 0 ? savedDur : GIFSettings.defaultDuration,
                maximumPixelDimension: savedDim > 0 ? savedDim : GIFSettings.defaultPixelDimension
            )
        }
    }

    // MARK: - 交互动作

    @objc private func micTileTapped() {
        currentMicrophone.toggle()
        RecordingPreferencesStore.shared.microphone = currentMicrophone
        refreshToggleTiles()
        refreshMicrophoneHint()
        resizePanelToFit(preservingTopEdge: true)
    }

    @objc private func systemAudioTileTapped() {
        currentSystemAudio.toggle()
        RecordingPreferencesStore.shared.systemAudio = currentSystemAudio
        refreshToggleTiles()
    }

    @objc private func cameraTileTapped() {
        guard CameraPermission.hasAvailableCamera else { return }
        currentCamera.toggle()
        RecordingPreferencesStore.shared.capturesCamera = currentCamera
        refreshToggleTiles()
        onCameraPreviewChanged?(currentCamera)
    }

    @objc private func clickTileTapped() {
        currentClickHighlight.toggle()
        RecordingPreferencesStore.shared.highlightsMouseClicks = currentClickHighlight
        refreshToggleTiles()
    }

    @objc private func keystrokeTileTapped() {
        currentKeystrokes.toggle()
        RecordingPreferencesStore.shared.showsKeystrokes = currentKeystrokes
        refreshToggleTiles()
    }

    @objc private func quickFullScreenTapped() {
        guard let current = selectedKind else { return }
        let targetKind: RecordingScopeKind = (current == .display) ? .region : .display
        if let idx = options.firstIndex(where: { $0.kind == targetKind }) {
            selectScope(at: idx)
        }
    }

    private func bindHoverTooltip(to control: IslandHoverReportingControl, textProvider: @escaping () -> String) {
        control.onHoverChanged = { [weak self, weak control] hovering in
            guard let self, let control else { return }
            if hovering {
                // 打开抽屉时不再叠放 tooltip，避免遮挡抽屉
                guard self.activePopoverPanel?.isVisible != true else { return }
                self.hoverTooltip.schedule(text: textProvider(), anchorView: control)
            } else {
                self.hoverTooltip.hideImmediately()
            }
        }
    }

    private func dismissFloatingDrawer() {
        hoverTooltip.hideImmediately()
        activePopoverPanel?.dismiss()
        activePopoverPanel = nil
        activeDrawerKind = nil
        settingsIconButton.isActiveToggle = false
        updatePickingFadeAppearance()
    }

    /// 选取窗口/应用期间，鼠标离开准备浮岛去屏幕瞄准目标时，将浮岛平滑淡避至 0.42 不透明度，
    /// 避免浮岛正中遮挡想选的目标窗口；鼠标移回浮岛、打开列表或结束选取时瞬间恢复 1.0。
    private func updatePickingFadeAppearance() {
        guard panel.isVisible else { return }
        let shouldFade = isPicking && !isPointerOverIsland && (activePopoverPanel?.isVisible != true)
        let targetAlpha: CGFloat = shouldFade ? 0.42 : 1.0
        guard abs(panel.alphaValue - targetAlpha) > 0.01 else { return }
        if AnShotMotion.prefersReducedMotion {
            panel.alphaValue = targetAlpha
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = shouldFade ? 0.18 : 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = targetAlpha
            }
        }
    }

    @objc private func openScopeMenu() {
        if activeDrawerKind == .scopeMenu, activePopoverPanel?.isVisible == true {
            dismissFloatingDrawer()
            return
        }
        dismissFloatingDrawer()

        let regionSizeHint: String? = {
            guard let rect = referenceScreenRect, rect.width > 1, rect.height > 1 else { return nil }
            return "\(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
        }()

        let listView = IslandGlassScopeListView(
            options: options,
            selectedIndex: selectedScopeIndex,
            lockedTitles: lockedTitles,
            regionSizeHint: regionSizeHint
        ) { [weak self] idx in
            self?.dismissFloatingDrawer()
            self?.selectScope(at: idx)
        }
        let drawer = IslandGlassFloatingDrawer(contentView: listView, width: 244) { [weak self] in
            self?.activePopoverPanel = nil
            self?.activeDrawerKind = nil
            self?.settingsIconButton.isActiveToggle = false
            self?.updatePickingFadeAppearance()
        }
        activePopoverPanel = drawer
        activeDrawerKind = .scopeMenu

        let anchorRect = scopeTileButton.window?.convertToScreen(
            scopeTileButton.convert(scopeTileButton.bounds, to: nil)
        ) ?? panel.frame
        drawer.show(anchoredTo: anchorRect, alignment: .trailingBelow)
        updatePickingFadeAppearance()
    }

    @objc private func openTargetListMenu() {
        guard let kind = selectedKind, kind.requiresTarget else { return }
        if activeDrawerKind == .targetList, activePopoverPanel?.isVisible == true {
            dismissFloatingDrawer()
            return
        }
        dismissFloatingDrawer()

        let targets = availableTargets[kind] ?? []
        if targets.isEmpty {
            onPickRequested?(kind)
            return
        }

        let listView = IslandGlassTargetListView(
            kind: kind,
            targets: targets,
            selectedTargetID: lockedTargetIDs[kind],
            onPickOnScreen: { [weak self] in
                self?.dismissFloatingDrawer()
                self?.onPickRequested?(kind)
            },
            onSelectTarget: { [weak self] targetID in
                self?.dismissFloatingDrawer()
                self?.onTargetPickedFromList?(kind, targetID)
            }
        )
        let drawer = IslandGlassFloatingDrawer(contentView: listView, width: 288) { [weak self] in
            self?.activePopoverPanel = nil
            self?.activeDrawerKind = nil
            self?.updatePickingFadeAppearance()
        }
        activePopoverPanel = drawer
        activeDrawerKind = .targetList

        let anchorView: NSView = targetGroup.isHidden ? targetListButton : targetPickerPill
        let anchorRect = anchorView.window?.convertToScreen(
            anchorView.convert(anchorView.bounds, to: nil)
        ) ?? panel.frame
        drawer.show(anchoredTo: anchorRect, alignment: .centerBelow)
        updatePickingFadeAppearance()
    }

    private func selectScope(at index: Int) {
        guard options.indices.contains(index) else { return }
        selectedScopeIndex = index
        candidateTitle = nil
        refreshAllUI()
        if let kind = selectedKind {
            onKindChanged?(kind)
        }
    }

    @objc private func openSettingsPopover() {
        if activeDrawerKind == .settings, activePopoverPanel?.isVisible == true {
            dismissFloatingDrawer()
            return
        }
        dismissFloatingDrawer()

        let settingsView = RecordingIslandGlassSettingsView(
            frameRate: currentFrameRate,
            countdown3s: currentCountdown3s,
            autoZoom: currentAutoZoom,
            hideSystemCursor: currentHideSystemCursor,
            gifSettings: currentGIFSettings
        ) { [weak self] updated in
            guard let self else { return }
            self.currentFrameRate = updated.frameRate
            self.currentCountdown3s = updated.countdown3s
            self.currentAutoZoom = updated.autoZoom
            self.currentHideSystemCursor = updated.hideSystemCursor
            self.currentGIFSettings = updated.gifSettings

            let prefs = RecordingPreferencesStore.shared
            prefs.frameRate = updated.frameRate
            prefs.studioAutoZoom = updated.autoZoom
            prefs.studioHideSystemCursor = updated.hideSystemCursor
            UserDefaults.standard.set(updated.countdown3s, forKey: Self.countdownPreferenceKey)
            UserDefaults.standard.set(updated.gifSettings.maximumDuration, forKey: Self.lastGIFDurationKey)
            UserDefaults.standard.set(updated.gifSettings.maximumPixelDimension, forKey: Self.lastGIFDimensionKey)
            if self.currentOutputIsGIF {
                prefs.output = .gif(updated.gifSettings)
            }
        }
        let drawer = IslandGlassFloatingDrawer(contentView: settingsView, width: 292) { [weak self] in
            self?.activePopoverPanel = nil
            self?.activeDrawerKind = nil
            self?.settingsIconButton.isActiveToggle = false
        }
        activePopoverPanel = drawer
        activeDrawerKind = .settings
        settingsIconButton.isActiveToggle = true

        let anchorRect = settingsIconButton.window?.convertToScreen(
            settingsIconButton.convert(settingsIconButton.bounds, to: nil)
        ) ?? panel.frame
        drawer.show(anchoredTo: anchorRect, alignment: .leadingOrAbove)
    }

    private func toggleStudioInfoDrawer() {
        if activeDrawerKind == .studioInfo, activePopoverPanel?.isVisible == true {
            dismissFloatingDrawer()
            return
        }
        dismissFloatingDrawer()

        let infoView = IslandStudioInfoContentView()
        let drawer = IslandGlassFloatingDrawer(contentView: infoView, width: 278) { [weak self] in
            self?.activePopoverPanel = nil
            self?.activeDrawerKind = nil
        }
        activePopoverPanel = drawer
        activeDrawerKind = .studioInfo

        let anchorRect = studioCapsule.window?.convertToScreen(
            studioCapsule.convert(studioCapsule.bounds, to: nil)
        ) ?? panel.frame
        drawer.show(anchoredTo: anchorRect, alignment: .trailingBelow)
    }

    @objc private func micGrantTapped() {
        micGrantButton.isEnabled = false
        Task { @MainActor [weak self] in
            _ = await MicrophonePermission.request()
            guard let self else { return }
            self.micGrantButton.isEnabled = true
            self.refreshToggleTiles()
            self.refreshMicrophoneHint()
            self.resizePanelToFit(preservingTopEdge: true)
        }
    }

    @objc private func micSettingsOpenTapped() {
        guard let url = MicrophonePermission.settingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func micDisableTapped() {
        currentMicrophone = false
        RecordingPreferencesStore.shared.microphone = false
        refreshToggleTiles()
        refreshMicrophoneHint()
        resizePanelToFit(preservingTopEdge: true)
    }

    @objc private func pickTapped() {
        guard let kind = selectedKind, kind.requiresTarget else { return }
        onPickRequested?(kind)
    }

    @objc private func recordGIFTapped() {
        launchRecording(mode: .quick, isGIF: true)
    }

    @objc private func recordVideoTapped() {
        launchRecording(mode: .quick, isGIF: false)
    }

    @objc private func recordStudioTapped() {
        launchRecording(mode: .studio, isGIF: false)
    }

    private func launchRecording(mode: RecordingMode, isGIF: Bool) {
        guard recordVideoRow.isEnabled, let kind = selectedKind else {
            NSSound.beep()
            return
        }
        currentMode = mode
        currentOutputIsGIF = (mode == .quick && isGIF)
        let prefs = RecordingPreferencesStore.shared
        prefs.recordingMode = mode
        prefs.output = currentOutputIsGIF ? .gif(currentGIFSettings) : .movie

        let audio = AudioSettings(
            systemAudio: currentSystemAudio,
            microphone: currentMicrophone
        )
        let countdownSeconds = currentCountdown3s ? 3 : 0
        let launchOptions = RecordingLaunchOptions(
            mode: mode,
            frameRate: currentFrameRate,
            hideSystemCursorInStudio: currentHideSystemCursor,
            autoGenerateStudioZoom: currentAutoZoom,
            highlightsMouseClicks: currentClickHighlight,
            showsKeystrokes: currentKeystrokes,
            capturesCamera: !currentOutputIsGIF && currentCamera && CameraPermission.hasAvailableCamera,
            countdownSeconds: countdownSeconds
        )
        hoverTooltip.hideImmediately()
        dismissFloatingDrawer()
        panel.orderOut(nil)
        onStart?(Outcome(
            kind: kind,
            audio: audio,
            output: currentOutputIsGIF ? .gif(currentGIFSettings) : .movie,
            countdownSeconds: countdownSeconds,
            launchOptions: launchOptions
        ))
    }

    // MARK: - 诊断与单测兼容契约

    #if DEBUG
    public func confirmForDiagnostics() {
        activateStart()
    }

    public func cancelForDiagnostics() {
        close()
        onCancel?()
    }

    public var currentAudioForDiagnostics: AudioSettings {
        AudioSettings(systemAudio: currentSystemAudio, microphone: currentMicrophone)
    }

    public func setSystemAudioForDiagnostics(_ on: Bool) {
        currentSystemAudio = on
        RecordingPreferencesStore.shared.systemAudio = on
        refreshAllUI()
    }

    public func selectScopeForDiagnostics(index: Int) {
        selectScope(at: index)
    }

    public var scopeOptionCountForDiagnostics: Int { options.count }
    public var scopeOptionKindsForDiagnostics: [RecordingScopeKind] { options.map(\.kind) }
    public var startEnabledForDiagnostics: Bool { recordVideoRow.isEnabled }
    public var isPickingForDiagnostics: Bool { isPicking }
    public var statusTextForDiagnostics: String { statusLabel.stringValue }
    public var candidateTitleForDiagnostics: String? { candidateTitle }

    public func selectOutputForDiagnostics(_ isGIF: Bool) {
        currentMode = .quick
        currentOutputIsGIF = isGIF
        let prefs = RecordingPreferencesStore.shared
        prefs.recordingMode = .quick
        prefs.output = isGIF ? .gif(currentGIFSettings) : .movie
        refreshAllUI()
    }

    public func selectModeForDiagnostics(_ mode: RecordingMode) {
        currentMode = mode
        if mode == .studio { currentOutputIsGIF = false }
        RecordingPreferencesStore.shared.recordingMode = mode
        refreshAllUI()
    }

    public var currentOutputForDiagnostics: RecordingOutputChoice { selectedOutput }

    public func setGIFSettingsForDiagnostics(_ settings: GIFSettings) {
        currentGIFSettings = settings
        UserDefaults.standard.set(settings.maximumDuration, forKey: Self.lastGIFDurationKey)
        UserDefaults.standard.set(settings.maximumPixelDimension, forKey: Self.lastGIFDimensionKey)
        if currentOutputIsGIF {
            RecordingPreferencesStore.shared.output = .gif(settings)
        }
        refreshAllUI()
    }

    public var audioControlsEnabledForDiagnostics: Bool {
        micTile.isEnabled && systemAudioTile.isEnabled
    }

    public func setMicrophoneStatusForDiagnostics(_ status: MicrophonePermission.Status) {
        microphoneStatusProvider = { status }
        refreshToggleTiles()
        refreshMicrophoneHint()
        resizePanelToFit(preservingTopEdge: panel.isVisible)
    }

    public func setMicrophoneToggleForDiagnostics(_ on: Bool) {
        currentMicrophone = on
        RecordingPreferencesStore.shared.microphone = on
        refreshToggleTiles()
        refreshMicrophoneHint()
        resizePanelToFit(preservingTopEdge: panel.isVisible)
    }

    public var microphoneHintRowVisibleForDiagnostics: Bool { !micHintCapsule.isHidden }
    public var microphoneHintTextForDiagnostics: String { micWarningLabel.stringValue }
    public var microphoneGrantButtonVisibleForDiagnostics: Bool { !micGrantButton.isHidden }
    public var microphoneSettingsButtonVisibleForDiagnostics: Bool { !micSettingsButton.isHidden }
    public var microphoneDisableButtonVisibleForDiagnostics: Bool { !micDisableButton.isHidden }
    public func disableMicrophoneForDiagnostics() { micDisableTapped() }

    public var microphoneMicroButtonsUseCapsuleStyleForDiagnostics: Bool {
        [micGrantButton, micSettingsButton, micDisableButton].allSatisfy { button in
            !button.isBordered
                && button.bezelStyle == .regularSquare
                && (button.layer?.cornerRadius ?? 0) >= 5
                && button.layer?.backgroundColor != nil
        }
    }

    public var gifNoSoundNoticeVisibleForDiagnostics: Bool { currentMode == .quick && currentOutputIsGIF }
    public var gifParameterRowVisibleForDiagnostics: Bool { currentMode == .quick && currentOutputIsGIF }
    public var panelHeightForDiagnostics: CGFloat { panel.frame.height }
    public var contentFittingHeightForDiagnostics: CGFloat { rootStack.fittingSize.height }

    public var contentClearanceForDiagnostics: CGFloat {
        panel.frame.height - (Self.outerPadding * 2 + contentFittingHeightForDiagnostics)
    }

    public var startButtonRectForDiagnostics: CGRect {
        guard let content = panel.contentView else { return .zero }
        return recordStudioRow.convert(recordStudioRow.bounds, to: content)
    }

    var panelAppearanceForTesting: NSAppearance? { panel.appearance }
    var usesGlassSurfaceForTesting: Bool {
        topCapsule?.glassSurface.hasRealBackdropBlurForTesting == true
    }

    /// 供像素级回归测试直接校验准备面板窗口四边无阴影硬切边框。
    var contentViewForTesting: NSView? {
        panel.contentView
    }

    public var contentBoundsForDiagnostics: CGRect {
        panel.contentView?.bounds ?? .zero
    }
    #endif
}

// MARK: - 浮岛专属组件

private final class MovableIslandContainerView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    /// 返回真实可交互胶囊包围盒（不含外围 28pt 纯透明阴影衰减区），确保透明边距鼠标穿透。
    var interactiveBoundsProvider: (() -> CGRect)?

    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let active = interactiveBoundsProvider?(), !active.isEmpty, !active.contains(point) {
            return nil
        }
        return super.hitTest(point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        let activeRect = interactiveBoundsProvider?() ?? bounds
        let trackRect = activeRect.isEmpty ? bounds : activeRect
        addTrackingArea(NSTrackingArea(
            rect: trackRect,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self
        ))
    }
    override func mouseEntered(with event: NSEvent) { onHoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChanged?(false) }
}

/// 独立胶囊硬件阴影承载容器：
/// 外层 `masksToBounds = false` 搭配 `CALayer.shadowPath`（连续曲率圆角路径）投射原生硬件阴影，
/// 彻底避免将 `NSShadow` 直接挂在 `masksToBounds = true` 的 `NSVisualEffectView` 上产生脏矩形硬框。
private final class IslandShadowCapsuleHost: NSView {
    let glassSurface: AnShotGlassSurfaceView

    init(glassSurface: AnShotGlassSurfaceView) {
        self.glassSurface = glassSurface
        super.init(frame: glassSurface.frame)
        wantsLayer = true
        layer?.masksToBounds = false

        glassSurface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glassSurface)
        NSLayoutConstraint.activate([
            glassSurface.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassSurface.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassSurface.topAnchor.constraint(equalTo: topAnchor),
            glassSurface.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        updateShadowAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override var isOpaque: Bool { false }

    override var isHidden: Bool {
        didSet {
            if glassSurface.isHidden != isHidden {
                glassSurface.isHidden = isHidden
            }
        }
    }

    override func layout() {
        super.layout()
        updateShadowPath()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateShadowAppearance()
    }

    private func updateShadowAppearance() {
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer.shadowColor = NSColor.black.cgColor
        // 浅色下轻盈克制，深色下沉稳立体；半径 10pt 配合 28pt 外安全区，抵达窗口边沿前衰减至完全透明
        layer.shadowOpacity = isDark ? 0.34 : 0.16
        layer.shadowRadius = isDark ? 11.0 : 10.0
        layer.shadowOffset = CGSize(width: 0, height: isDark ? -4.5 : -3.5)
        updateShadowPath()
    }

    private func updateShadowPath() {
        guard let layer, bounds.width > 1, bounds.height > 1 else { return }
        layer.shadowPath = ContinuousCornerClip.continuousRoundedPath(
            in: bounds,
            cornerRadius: Double(glassSurface.cornerRadius)
        )
    }
}

/// 顶栏中部「窗口 / 应用」模式下的可点击目标芯片（带原生 App 图标 / 系统符号 + 标题 + 尾随微下拉箭头）。
private final class IslandTargetPickerButton: NSButton, IslandHoverReportingControl {
    private var symbolName: String = "macwindow"
    private var appIcon: NSImage?
    private var titleText: String = ""
    private var isPlaceholder: Bool = true
    private var showsChevron: Bool = true
    var onHoverChanged: ((Bool) -> Void)?
    private var isHovered = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
                onHoverChanged?(isHovered)
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    func update(symbol: String, appIcon: NSImage?, title: String, isPlaceholder: Bool, showsChevron: Bool) {
        self.symbolName = symbol
        self.appIcon = appIcon
        self.titleText = title
        self.isPlaceholder = isPlaceholder
        self.showsChevron = showsChevron
        needsDisplay = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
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

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        let bg = isHovered
            ? palette.hoverFill
            : palette.controlFill.withAlphaComponent(isDark ? 0.28 : 0.16)
        AnShotTheme.fillRoundedRect(bounds, radius: 8, color: bg, in: ctx)

        let border = isHovered
            ? AnShotTheme.accent.withAlphaComponent(0.45)
            : palette.separator.withAlphaComponent(0.55)
        let borderPath = CaptureFrameStyle.continuousRoundedRect(bounds.insetBy(dx: 0.25, dy: 0.25), radius: 8)
        ctx.saveGState()
        ctx.addPath(borderPath)
        ctx.setStrokeColor(border.cgColor)
        ctx.setLineWidth(0.5)
        ctx.strokePath()
        ctx.restoreGState()

        // 左侧图标（优先真实原生 App 图标）
        let iconLeft: CGFloat = 8
        let iconDim: CGFloat = 15
        if let appIcon {
            appIcon.draw(in: CGRect(x: iconLeft, y: bounds.midY - iconDim * 0.5, width: iconDim, height: iconDim))
        } else {
            let iconColor = isPlaceholder ? AnShotTheme.accent : palette.primaryInk
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
                .applying(.init(paletteColors: [iconColor]))
            if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let s = img.size
                img.draw(in: CGRect(x: iconLeft + (iconDim - s.width) * 0.5, y: bounds.midY - s.height * 0.5, width: s.width, height: s.height))
            }
        }

        // 右侧下拉微箭头
        let chevronArea: CGFloat = showsChevron ? 20 : 8
        if showsChevron {
            let cCfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
                .applying(.init(paletteColors: [palette.secondaryInk]))
            if let chev = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(cCfg) {
                let cs = chev.size
                chev.draw(in: CGRect(x: bounds.maxX - cs.width - 7, y: bounds.midY - cs.height * 0.5, width: cs.width, height: cs.height))
            }
        }

        // 中部省略截断标题
        let textLeft = iconLeft + iconDim + 6
        let textWidth = max(12, bounds.width - textLeft - chevronArea)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attr = NSAttributedString(string: titleText, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: isPlaceholder ? .medium : .semibold),
            .foregroundColor: isPlaceholder ? palette.secondaryInk : palette.primaryInk,
            .paragraphStyle: para
        ])
        let ts = attr.size()
        attr.draw(in: CGRect(x: textLeft, y: bounds.midY - ts.height * 0.5, width: textWidth, height: ts.height))
    }
}

private final class IslandHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let p = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        layer?.backgroundColor = p.separator.withAlphaComponent(p.separator.alphaComponent * 0.72).cgColor
    }
}

private final class IslandInsetChipView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7.5
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let p = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = p.controlFill.withAlphaComponent(isDark ? 0.28 : 0.16).cgColor
        layer?.borderColor = p.separator.withAlphaComponent(0.55).cgColor
        layer?.borderWidth = 0.5
    }
}

@MainActor
private protocol IslandHoverReportingControl: NSView {
    var onHoverChanged: ((Bool) -> Void)? { get set }
}

/// 顶行图标按钮（左侧 🎚️ 与中部快捷全屏切换）。
private final class IslandIconSegmentButton: NSButton, IslandHoverReportingControl {
    private let symbolName: String
    var onHoverChanged: ((Bool) -> Void)?
    private var isHovered = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
                onHoverChanged?(isHovered)
            }
        }
    }
    var isActiveToggle = false { didSet { if oldValue != isActiveToggle { needsDisplay = true } } }

    init(symbol: String, toolTip: String) {
        self.symbolName = symbol
        super.init(frame: .zero)
        self.toolTip = toolTip
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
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

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        if isActiveToggle {
            ctx.setFillColor(AnShotTheme.accent.withAlphaComponent(0.22).cgColor)
            ctx.fill(bounds)
        } else if isHovered || isHighlighted {
            ctx.setFillColor(palette.hoverFill.cgColor)
            ctx.fill(bounds)
        }
        let tint = isActiveToggle ? AnShotTheme.accent : palette.primaryInk
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?.withSymbolConfiguration(cfg) {
            let s = img.size
            img.draw(in: CGRect(x: bounds.midX - s.width * 0.5, y: bounds.midY - s.height * 0.5, width: s.width, height: s.height))
        }
    }
}

/// 右上角范围切换格（矢量图标 + 紧凑标签）。
private final class IslandScopeTileButton: NSButton, IslandHoverReportingControl {
    private var symbolName = "crop"
    private var labelText = "区域"
    var onHoverChanged: ((Bool) -> Void)?
    private var isHovered = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
                onHoverChanged?(isHovered)
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
        toolTip = "切换录制范围（区域 / 窗口 / 应用 / 全屏）"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    func update(symbol: String, label: String) {
        symbolName = symbol
        labelText = label
        needsDisplay = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        if isHovered || isHighlighted {
            ctx.setFillColor(palette.hoverFill.cgColor)
            ctx.fill(bounds)
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [palette.primaryInk]))
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: labelText)?.withSymbolConfiguration(cfg) {
            let s = img.size
            img.draw(in: CGRect(x: bounds.midX - s.width * 0.5, y: bounds.midY - 1, width: s.width, height: s.height))
        }
        let attr = NSAttributedString(string: labelText, attributes: [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: palette.secondaryInk
        ])
        let ts = attr.size()
        attr.draw(at: CGPoint(x: bounds.midX - ts.width * 0.5, y: 5))
    }
}

/// 5 宫格大图标开关（通栏贴合胶囊，上方矢量图标 + 底部精致小 ✓ 勾）。
private final class IslandToggleTile: NSButton, IslandHoverReportingControl {
    private let onSymbol: String
    private let offSymbol: String
    var onHoverChanged: ((Bool) -> Void)?
    private var isHovered = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
                onHoverChanged?(isHovered)
            }
        }
    }

    var isSelectedTile = false { didSet { if oldValue != isSelectedTile { needsDisplay = true } } }
    var showsWarningBadge = false { didSet { if oldValue != showsWarningBadge { needsDisplay = true } } }
    override var isEnabled: Bool { didSet { if oldValue != isEnabled { needsDisplay = true } } }

    init(symbol: String, offSymbol: String, toolTip: String) {
        self.onSymbol = symbol
        self.offSymbol = offSymbol
        super.init(frame: .zero)
        self.toolTip = toolTip
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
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

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        // 满格顺滑填充（由外层液态玻璃胶囊统一做 Apple G2 圆角裁切，零补丁方框感）
        if isHovered && isEnabled {
            ctx.setFillColor(palette.hoverFill.cgColor)
            ctx.fill(bounds)
        } else if isSelectedTile && isEnabled {
            let subtleTint = isDark
                ? NSColor(white: 1.0, alpha: 0.075)
                : NSColor(white: 0.0, alpha: 0.055)
            ctx.setFillColor(subtleTint.cgColor)
            ctx.fill(bounds)
        }

        let alpha: CGFloat = isEnabled ? (isSelectedTile ? 0.98 : 0.38) : 0.22
        let iconColor = palette.primaryInk.withAlphaComponent(alpha)
        let symName = isSelectedTile ? onSymbol : offSymbol
        let symWeight: NSFont.Weight = isSelectedTile ? .semibold : .regular
        let cfg = NSImage.SymbolConfiguration(pointSize: 17.5, weight: symWeight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [iconColor]))
        if let img = NSImage(systemSymbolName: symName, accessibilityDescription: toolTip)?.withSymbolConfiguration(cfg) {
            let s = img.size
            img.draw(in: CGRect(
                x: bounds.midX - s.width * 0.5,
                y: bounds.midY - s.height * 0.5 + 6.5,
                width: s.width,
                height: s.height
            ))
        }

        // 底部勾选 ✓（或权限警告 !）
        if showsWarningBadge && isEnabled {
            let warnCfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.systemOrange]))
            if let warn = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: "权限受限")?.withSymbolConfiguration(warnCfg) {
                let s = warn.size
                warn.draw(in: CGRect(x: bounds.midX - s.width * 0.5, y: 6.5, width: s.width, height: s.height))
            }
        } else if isSelectedTile && isEnabled {
            let checkColor = isDark
                ? NSColor(white: 1.0, alpha: 0.94)
                : AnShotTheme.accent
            let checkCfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [checkColor]))
            if let check = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "已开启")?.withSymbolConfiguration(checkCfg) {
                let s = check.size
                check.draw(in: CGRect(x: bounds.midX - s.width * 0.5, y: 7, width: s.width, height: s.height))
            }
        }
    }
}

/// 整行直录大按钮（`录制 GIF` / `录制视频` / `演播室模式录制`）。
private final class IslandActionRowButton: NSButton {
    private let badgeText: String?
    private let symbolName: String?
    private let actionTitle: String
    private let shortcutHint: String?
    private let trailingInfoTooltip: String?
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    private var isInfoHovered = false {
        didSet {
            if oldValue != isInfoHovered {
                needsDisplay = true
                onTrailingInfoHoverChanged?(isInfoHovered, self)
            }
        }
    }

    var onTrailingInfoTapped: (() -> Void)?
    var onTrailingInfoHoverChanged: ((Bool, NSView) -> Void)?
    var isEmphasized = false { didSet { needsDisplay = true } }
    override var isEnabled: Bool { didSet { if oldValue != isEnabled { needsDisplay = true } } }

    init(
        badgeText: String?,
        symbol: String?,
        title: String,
        shortcutHint: String?,
        trailingInfoTooltip: String?
    ) {
        self.badgeText = badgeText
        self.symbolName = symbol
        self.actionTitle = title
        self.shortcutHint = shortcutHint
        self.trailingInfoTooltip = trailingInfoTooltip
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
        self.toolTip = trailingInfoTooltip == nil ? title : nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    private var infoHitRect: CGRect {
        CGRect(x: bounds.maxX - 40, y: 0, width: 40, height: bounds.height)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseMoved(with event: NSEvent) {
        guard trailingInfoTooltip != nil else { return }
        let pt = convert(event.locationInWindow, from: nil)
        isInfoHovered = infoHitRect.contains(pt)
    }
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isInfoHovered = false
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func mouseDown(with event: NSEvent) {
        if trailingInfoTooltip != nil,
           let onTrailingInfoTapped,
           infoHitRect.contains(convert(event.locationInWindow, from: nil)) {
            onTrailingInfoTapped()
            return
        }
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        let alpha: CGFloat = isEnabled ? (isHighlighted ? 0.72 : 1.0) : 0.36

        if isHovered && isEnabled && !isInfoHovered {
            ctx.setFillColor(palette.hoverFill.cgColor)
            ctx.fill(bounds)
        }

        let ink = palette.primaryInk.withAlphaComponent(alpha)
        let iconCenterX: CGFloat = 29

        if let badgeText {
            let badgeRect = CGRect(x: iconCenterX - 13, y: bounds.midY - 8.5, width: 26, height: 17)
            AnShotTheme.fillRoundedRect(badgeRect, radius: 4.5, color: ink, in: ctx)
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let badgeAttr = NSAttributedString(string: badgeText, attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .heavy),
                .foregroundColor: isDark ? NSColor(white: 0.1, alpha: 1) : NSColor.white
            ])
            let bs = badgeAttr.size()
            badgeAttr.draw(at: CGPoint(x: badgeRect.midX - bs.width * 0.5, y: badgeRect.midY - bs.height * 0.5))
        } else if let symbolName {
            let iconTint: NSColor = isEmphasized ? AnShotTheme.accent.withAlphaComponent(alpha) : ink
            let cfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [iconTint]))
            if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: actionTitle)?.withSymbolConfiguration(cfg) {
                let s = img.size
                img.draw(in: CGRect(x: iconCenterX - s.width * 0.5, y: bounds.midY - s.height * 0.5, width: s.width, height: s.height))
            }
        }

        let titleAttr = NSAttributedString(string: actionTitle, attributes: [
            .font: NSFont.systemFont(ofSize: 14.5, weight: .semibold),
            .foregroundColor: ink
        ])
        let ts = titleAttr.size()
        titleAttr.draw(at: CGPoint(x: 52, y: bounds.midY - ts.height * 0.5))

        if let shortcutHint {
            let hintAttr = NSAttributedString(string: shortcutHint, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: palette.secondaryInk.withAlphaComponent(alpha * 0.82)
            ])
            let hs = hintAttr.size()
            hintAttr.draw(at: CGPoint(x: bounds.maxX - hs.width - 18, y: bounds.midY - hs.height * 0.5))
        } else if trailingInfoTooltip != nil {
            // 高对比手绘圆底 + 锐利 `?` 字母（浅/深毛玻璃下均 100% 清晰可见，绝不淡化隐形）
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let circleD: CGFloat = 19
            let circleRect = CGRect(
                x: bounds.maxX - circleD - 15,
                y: bounds.midY - circleD * 0.5,
                width: circleD,
                height: circleD
            )
            let circleFill: NSColor
            let qInk: NSColor
            if isInfoHovered {
                circleFill = AnShotTheme.accent
                qInk = .white
            } else if isDark {
                circleFill = NSColor(white: 1.0, alpha: 0.22 * alpha)
                qInk = NSColor(white: 1.0, alpha: 0.94 * alpha)
            } else {
                circleFill = NSColor(white: 0.0, alpha: 0.16 * alpha)
                qInk = NSColor(white: 0.12, alpha: 0.92 * alpha)
            }
            ctx.saveGState()
            ctx.setFillColor(circleFill.cgColor)
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(palette.primaryInk.withAlphaComponent(isInfoHovered ? 0.0 : 0.14 * alpha).cgColor)
            ctx.setLineWidth(0.5)
            ctx.strokeEllipse(in: circleRect.insetBy(dx: 0.25, dy: 0.25))
            ctx.restoreGState()

            let qAttr = NSAttributedString(string: "?", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .bold),
                .foregroundColor: qInk
            ])
            let qs = qAttr.size()
            qAttr.draw(at: CGPoint(
                x: circleRect.midX - qs.width * 0.5,
                y: circleRect.midY - qs.height * 0.5
            ))
        }
    }
}

// MARK: - 同源液态玻璃悬浮子浮窗（彻底替代突兀系统 NSPopover / NSMenu）

@MainActor
private final class IslandGlassFloatingDrawer: NSObject {

    enum Alignment {
        case leadingOrAbove
        case trailingBelow
        case centerBelow
    }

    private let drawerPanel: NSPanel
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var onDismiss: (() -> Void)?
    private var isDismissing = false

    var isVisible: Bool { drawerPanel.isVisible && !isDismissing }

    isolated deinit {
        removeDismissMonitors()
        drawerPanel.orderOut(nil)
        drawerPanel.close()
    }

    init(contentView: NSView, width: CGFloat, onDismiss: (() -> Void)?) {
        self.onDismiss = onDismiss
        let surface = AnShotGlassSurfaceView(
            frame: NSRect(x: 0, y: 0, width: width, height: 120),
            cornerRadius: 14,
            isSecondaryPanel: false
        )
        contentView.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(contentView)
        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            contentView.topAnchor.constraint(equalTo: surface.topAnchor),
            contentView.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            surface.widthAnchor.constraint(equalToConstant: width)
        ])
        surface.layoutSubtreeIfNeeded()
        let fit = surface.fittingSize
        let finalSize = NSSize(width: width, height: max(40, fit.height))
        surface.frame = NSRect(origin: .zero, size: finalSize)

        // 单胶囊浮窗直接使用 macOS WindowServer 原生窗口阴影（hasShadow = true），
        // 阴影完全位于窗口外部无限自然羽化，零矩形硬切边且锚点对齐精度 0pt。
        drawerPanel = NSPanel(
            contentRect: NSRect(origin: .zero, size: finalSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        drawerPanel.appearance = nil
        drawerPanel.isReleasedWhenClosed = false
        drawerPanel.isFloatingPanel = true
        drawerPanel.becomesKeyOnlyIfNeeded = true
        drawerPanel.hidesOnDeactivate = false
        drawerPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        drawerPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        drawerPanel.isOpaque = false
        drawerPanel.backgroundColor = .clear
        drawerPanel.hasShadow = true
        drawerPanel.contentView = surface
        drawerPanel.invalidateShadow()
    }

    func show(anchoredTo anchorRect: CGRect, alignment: Alignment) {
        let size = drawerPanel.frame.size
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchorRect) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        var origin: CGPoint
        switch alignment {
        case .leadingOrAbove:
            // 优先在左侧展开（不遮挡浮岛本体）；若左侧空间不够则落到正下方
            let leftCandidate = anchorRect.minX - size.width - 8
            if leftCandidate >= visible.minX + 8 {
                origin = CGPoint(x: leftCandidate, y: anchorRect.maxY - size.height)
            } else {
                origin = CGPoint(x: anchorRect.minX, y: anchorRect.minY - size.height - 6)
            }
        case .trailingBelow:
            origin = CGPoint(x: anchorRect.maxX - size.width, y: anchorRect.minY - size.height - 6)
        case .centerBelow:
            origin = CGPoint(x: anchorRect.midX - size.width * 0.5, y: anchorRect.minY - size.height - 6)
        }

        origin.x = min(max(visible.minX + 8, origin.x), visible.maxX - size.width - 8)
        origin.y = min(max(visible.minY + 8, origin.y), visible.maxY - size.height - 8)
        drawerPanel.setFrameOrigin(origin)
        drawerPanel.orderFrontRegardless()
        AnShotMotion.animateSurfacePresent(
            drawerPanel,
            fromScale: 0.96,
            offsetY: -5,
            anchorRatioX: 0.5,
            anchorRatioY: 1.0,
            duration: 0.15
        )
        installDismissMonitors()
    }

    func dismiss(animated: Bool = false) {
        removeDismissMonitors()
        if !animated {
            isDismissing = true
            let cb = onDismiss
            onDismiss = nil
            drawerPanel.orderOut(nil)
            drawerPanel.close()
            cb?()
            return
        }
        guard !isDismissing else { return }
        isDismissing = true
        let cb = onDismiss
        onDismiss = nil
        if !AnShotMotion.prefersReducedMotion && drawerPanel.isVisible {
            let panelRef = drawerPanel
            AnShotMotion.animateSurfaceDismiss(
                panelRef,
                toScale: 0.965,
                offsetY: -4,
                anchorRatioX: 0.5,
                anchorRatioY: 1.0,
                duration: 0.105
            ) {
                panelRef.orderOut(nil)
                panelRef.close()
                cb?()
            }
        } else {
            drawerPanel.orderOut(nil)
            drawerPanel.close()
            cb?()
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.dismiss(animated: true)
                    return nil
                }
                return event
            }
            if event.window !== self.drawerPanel {
                self.dismiss(animated: true)
            }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismiss(animated: true)
            }
        }
    }

    private func removeDismissMonitors() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
    }
}

/// 顶栏 🎚️ 同源液态玻璃高级参数视图（0 原生复选框、0 原生下拉菜单）。
@MainActor
private final class RecordingIslandGlassSettingsView: NSView {

    struct Values {
        var frameRate: Int
        var countdown3s: Bool
        var autoZoom: Bool
        var hideSystemCursor: Bool
        var gifSettings: GIFSettings
    }

    private var values: Values
    private let onChange: (Values) -> Void

    init(
        frameRate: Int,
        countdown3s: Bool,
        autoZoom: Bool,
        hideSystemCursor: Bool,
        gifSettings: GIFSettings,
        onChange: @escaping (Values) -> Void
    ) {
        self.values = Values(
            frameRate: frameRate,
            countdown3s: countdown3s,
            autoZoom: autoZoom,
            hideSystemCursor: hideSystemCursor,
            gifSettings: gifSettings
        )
        self.onChange = onChange
        super.init(frame: .zero)

        let title = NSTextField(labelWithString: "录制参数")
        title.font = .systemFont(ofSize: 12.5, weight: .semibold)
        title.textColor = .labelColor

        let fpsSegment = StudioSegmentedControl(
            items: [.init("30 fps"), .init("60 fps")],
            selectedIndex: frameRate >= 60 ? 1 : 0,
            height: 26,
            fontSize: 11.5,
            useGlassStyle: true
        )
        fpsSegment.onSelectionChanged = { [weak self] idx in
            guard let self else { return }
            self.values.frameRate = idx == 1 ? 60 : 30
            self.onChange(self.values)
        }
        let fpsRow = makeLabeledSegmentRow(label: "帧率", segment: fpsSegment)

        let countdownRow = StudioToggleRow(title: "开始前 3 秒倒计时", isOn: countdown3s, fontSize: 12)
        countdownRow.onToggle = { [weak self] on in
            guard let self else { return }
            self.values.countdown3s = on
            self.onChange(self.values)
        }

        let autoZoomRow = StudioToggleRow(title: "演播室自动跟随缩放", isOn: autoZoom, fontSize: 12)
        autoZoomRow.onToggle = { [weak self] on in
            guard let self else { return }
            self.values.autoZoom = on
            self.onChange(self.values)
        }

        let hideCursorRow = StudioToggleRow(title: "隐藏原光标（演播室重绘）", isOn: hideSystemCursor, fontSize: 12)
        hideCursorRow.onToggle = { [weak self] on in
            guard let self else { return }
            self.values.hideSystemCursor = on
            self.onChange(self.values)
        }

        let sep = IslandHairlineView()
        sep.heightAnchor.constraint(equalToConstant: 0.5).isActive = true

        let gifTitle = NSTextField(labelWithString: "GIF 输出上限")
        gifTitle.font = .systemFont(ofSize: 11, weight: .semibold)
        gifTitle.textColor = .secondaryLabelColor

        let durItems = GIFSettings.durationOptions.map { StudioSegmentedControl.Item("\(Int($0))s") }
        let durIdx = GIFSettings.durationOptions.firstIndex(of: gifSettings.maximumDuration) ?? 0
        let durSegment = StudioSegmentedControl(items: durItems, selectedIndex: durIdx, height: 24, fontSize: 11, useGlassStyle: true)
        durSegment.onSelectionChanged = { [weak self] idx in
            guard let self, GIFSettings.durationOptions.indices.contains(idx) else { return }
            self.values.gifSettings = GIFSettings(
                maximumDuration: GIFSettings.durationOptions[idx],
                maximumPixelDimension: self.values.gifSettings.maximumPixelDimension
            )
            self.onChange(self.values)
        }

        let dimItems = GIFSettings.pixelDimensionOptions.map { StudioSegmentedControl.Item("\($0)p") }
        let dimIdx = GIFSettings.pixelDimensionOptions.firstIndex(of: gifSettings.maximumPixelDimension) ?? 0
        let dimSegment = StudioSegmentedControl(items: dimItems, selectedIndex: dimIdx, height: 24, fontSize: 11, useGlassStyle: true)
        dimSegment.onSelectionChanged = { [weak self] idx in
            guard let self, GIFSettings.pixelDimensionOptions.indices.contains(idx) else { return }
            self.values.gifSettings = GIFSettings(
                maximumDuration: self.values.gifSettings.maximumDuration,
                maximumPixelDimension: GIFSettings.pixelDimensionOptions[idx]
            )
            self.onChange(self.values)
        }

        let stack = NSStackView(views: [
            title,
            fpsRow,
            countdownRow,
            autoZoomRow,
            hideCursorRow,
            sep,
            gifTitle,
            durSegment,
            dimSegment
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(10, after: title)
        stack.setCustomSpacing(10, after: hideCursorRow)
        stack.setCustomSpacing(6, after: gifTitle)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 13),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13),

            fpsRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            countdownRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            autoZoomRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hideCursorRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sep.widthAnchor.constraint(equalTo: stack.widthAnchor),
            durSegment.widthAnchor.constraint(equalTo: stack.widthAnchor),
            dimSegment.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    private func makeLabeledSegmentRow(label: String, segment: StudioSegmentedControl) -> NSView {
        let l = NSTextField(labelWithString: label)
        l.font = .systemFont(ofSize: 12, weight: .medium)
        l.textColor = .secondaryLabelColor
        segment.widthAnchor.constraint(equalToConstant: 148).isActive = true

        let row = NSStackView(views: [l, segment])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .equalSpacing
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }
}

/// 同源液态玻璃双行范围选择列表（清晰讲明 区域 / 窗口 / 应用 / 全屏 的录制语义差异）。
@MainActor
private final class IslandGlassScopeListView: NSView {

    init(
        options: [RecordingSetupPanel.ScopeOption],
        selectedIndex: Int,
        lockedTitles: [RecordingScopeKind: String],
        regionSizeHint: String?,
        onPick: @escaping (Int) -> Void
    ) {
        super.init(frame: .zero)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        for (idx, opt) in options.enumerated() {
            let subtitle: String
            switch opt.kind {
            case .region:
                subtitle = regionSizeHint.map { "框选区域 · \($0)" } ?? "录制自定义框选画面"
            case .window:
                subtitle = lockedTitles[.window].map { "已锁定：\($0)" } ?? "仅录单个窗口，跟随移动裁切"
            case .application:
                subtitle = lockedTitles[.application].map { "已锁定：\($0)（屏蔽其他应用）" } ?? "仅录该应用全部窗口，屏蔽其他"
            case .display:
                subtitle = "录制当前整块显示器画面"
            }

            let row = ScopeOptionRowButton(
                symbol: opt.kind.symbolName,
                title: opt.title,
                subtitle: subtitle,
                isSelected: idx == selectedIndex
            ) {
                onPick(idx)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    private final class ScopeOptionRowButton: NSButton {
        private let symbol: String
        private let itemTitle: String
        private let itemSubtitle: String
        private let isSelectedOption: Bool
        private let onTap: () -> Void
        private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

        init(symbol: String, title: String, subtitle: String, isSelected: Bool, onTap: @escaping () -> Void) {
            self.symbol = symbol
            self.itemTitle = title
            self.itemSubtitle = subtitle
            self.isSelectedOption = isSelected
            self.onTap = onTap
            super.init(frame: .zero)
            isBordered = false
            focusRingType = .none
            setButtonType(.momentaryChange)
            translatesAutoresizingMaskIntoConstraints = false
            heightAnchor.constraint(equalToConstant: 44).isActive = true
            target = self
            action = #selector(tapped)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

        @objc private func tapped() { onTap() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }
        override func mouseEntered(with event: NSEvent) { isHovered = true }
        override func mouseExited(with event: NSEvent) { isHovered = false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if isHovered {
                AnShotTheme.fillRoundedRect(bounds, radius: 9, color: palette.hoverFill, in: ctx)
            } else if isSelectedOption {
                AnShotTheme.fillRoundedRect(bounds, radius: 9, color: AnShotTheme.accent.withAlphaComponent(isDark ? 0.20 : 0.12), in: ctx)
            }

            // 左侧圆角图标底盘
            let badgeRect = CGRect(x: 9, y: bounds.midY - 13, width: 26, height: 26)
            let badgeBg = isSelectedOption
                ? AnShotTheme.accent.withAlphaComponent(isDark ? 0.28 : 0.16)
                : palette.controlFill.withAlphaComponent(isDark ? 0.34 : 0.18)
            AnShotTheme.fillRoundedRect(badgeRect, radius: 7, color: badgeBg, in: ctx)

            let ink = isSelectedOption ? AnShotTheme.accent : palette.primaryInk
            let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
                .applying(.init(paletteColors: [ink]))
            if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: itemTitle)?.withSymbolConfiguration(cfg) {
                let s = img.size
                img.draw(in: CGRect(x: badgeRect.midX - s.width * 0.5, y: badgeRect.midY - s.height * 0.5, width: s.width, height: s.height))
            }

            let textLeft: CGFloat = 43
            let textW = max(20, bounds.width - textLeft - 26)
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail

            let titleAttr = NSAttributedString(string: itemTitle, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: isSelectedOption ? .semibold : .medium),
                .foregroundColor: ink,
                .paragraphStyle: para
            ])
            let subAttr = NSAttributedString(string: itemSubtitle, attributes: [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
                .foregroundColor: palette.secondaryInk,
                .paragraphStyle: para
            ])
            let titleSize = titleAttr.size()
            let subSize = subAttr.size()
            titleAttr.draw(in: CGRect(x: textLeft, y: bounds.midY + 1, width: textW, height: titleSize.height))
            subAttr.draw(in: CGRect(x: textLeft, y: bounds.midY - subSize.height - 1, width: textW, height: subSize.height))

            if isSelectedOption {
                let cCfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .bold)
                    .applying(.init(paletteColors: [AnShotTheme.accent]))
                if let cImg = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?.withSymbolConfiguration(cCfg) {
                    let cs = cImg.size
                    cImg.draw(in: CGRect(x: bounds.maxX - cs.width - 10, y: bounds.midY - cs.height * 0.5, width: cs.width, height: cs.height))
                }
            }
        }
    }
}

/// 同源液态玻璃「当前可见窗口 / 运行应用」双通道快捷直选列表抽屉。
@MainActor
private final class IslandGlassTargetListView: NSView {

    init(
        kind: RecordingScopeKind,
        targets: [RecordingSetupPanel.PickableTarget],
        selectedTargetID: String?,
        onPickOnScreen: @escaping () -> Void,
        onSelectTarget: @escaping (String) -> Void
    ) {
        super.init(frame: .zero)
        let outer = NSStackView()
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 4
        outer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outer)

        let pickActionRow = TargetRowButton(
            appIcon: nil,
            fallbackSymbol: "scope",
            title: "在屏幕上点选\(kind.displayName)…",
            subtitle: kind == .window ? "支持聚光高亮与 Tab 穿透叠窗" : "悬停高亮并仅录该应用全部窗口",
            isSelected: false,
            isAccentAction: true,
            onTap: onPickOnScreen
        )
        outer.addArrangedSubview(pickActionRow)
        pickActionRow.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true

        let divider = IslandHairlineView()
        outer.addArrangedSubview(divider)
        divider.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 0.5).isActive = true

        let listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 2
        listStack.translatesAutoresizingMaskIntoConstraints = false

        for item in targets {
            let row = TargetRowButton(
                appIcon: item.appIcon,
                fallbackSymbol: kind.symbolName,
                title: item.title,
                subtitle: item.subtitle,
                isSelected: item.id == selectedTargetID,
                isAccentAction: false
            ) {
                onSelectTarget(item.id)
            }
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }

        let maxVisibleRows = 6
        if targets.count > maxVisibleRows {
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            scroll.translatesAutoresizingMaskIntoConstraints = false

            let doc = FlippedTargetListDocumentView()
            doc.translatesAutoresizingMaskIntoConstraints = false
            doc.addSubview(listStack)
            scroll.documentView = doc

            NSLayoutConstraint.activate([
                listStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                listStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
                listStack.topAnchor.constraint(equalTo: doc.topAnchor),
                listStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
                doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                scroll.heightAnchor.constraint(equalToConstant: CGFloat(maxVisibleRows) * 44)
            ])
            outer.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        } else {
            outer.addArrangedSubview(listStack)
            listStack.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            outer.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    private final class FlippedTargetListDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    private final class TargetRowButton: NSButton {
        private let appIcon: NSImage?
        private let fallbackSymbol: String
        private let itemTitle: String
        private let itemSubtitle: String
        private let isSelectedOption: Bool
        private let isAccentAction: Bool
        private let onTap: () -> Void
        private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

        init(
            appIcon: NSImage?,
            fallbackSymbol: String,
            title: String,
            subtitle: String,
            isSelected: Bool,
            isAccentAction: Bool,
            onTap: @escaping () -> Void
        ) {
            self.appIcon = appIcon
            self.fallbackSymbol = fallbackSymbol
            self.itemTitle = title
            self.itemSubtitle = subtitle
            self.isSelectedOption = isSelected
            self.isAccentAction = isAccentAction
            self.onTap = onTap
            super.init(frame: .zero)
            isBordered = false
            focusRingType = .none
            setButtonType(.momentaryChange)
            translatesAutoresizingMaskIntoConstraints = false
            heightAnchor.constraint(equalToConstant: 42).isActive = true
            target = self
            action = #selector(tapped)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

        @objc private func tapped() { onTap() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }
        override func mouseEntered(with event: NSEvent) { isHovered = true }
        override func mouseExited(with event: NSEvent) { isHovered = false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

            if isHovered {
                AnShotTheme.fillRoundedRect(bounds, radius: 9, color: palette.hoverFill, in: ctx)
            } else if isSelectedOption {
                AnShotTheme.fillRoundedRect(bounds, radius: 9, color: AnShotTheme.accent.withAlphaComponent(isDark ? 0.20 : 0.12), in: ctx)
            }

            let iconRect = CGRect(x: 9, y: bounds.midY - 11, width: 22, height: 22)
            if let appIcon {
                appIcon.draw(in: iconRect)
            } else {
                let badgeBg = isAccentAction
                    ? AnShotTheme.accent.withAlphaComponent(isDark ? 0.28 : 0.16)
                    : palette.controlFill.withAlphaComponent(isDark ? 0.34 : 0.18)
                AnShotTheme.fillRoundedRect(iconRect, radius: 6.5, color: badgeBg, in: ctx)
                let symColor = isAccentAction || isSelectedOption ? AnShotTheme.accent : palette.primaryInk
                let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
                    .applying(.init(paletteColors: [symColor]))
                if let img = NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                    let s = img.size
                    img.draw(in: CGRect(x: iconRect.midX - s.width * 0.5, y: iconRect.midY - s.height * 0.5, width: s.width, height: s.height))
                }
            }

            let textLeft: CGFloat = 39
            let textW = max(20, bounds.width - textLeft - 24)
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail

            let titleColor = (isAccentAction || isSelectedOption) ? AnShotTheme.accent : palette.primaryInk
            let titleAttr = NSAttributedString(string: itemTitle, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: (isAccentAction || isSelectedOption) ? .semibold : .medium),
                .foregroundColor: titleColor,
                .paragraphStyle: para
            ])
            let subAttr = NSAttributedString(string: itemSubtitle, attributes: [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
                .foregroundColor: palette.secondaryInk,
                .paragraphStyle: para
            ])
            let ts = titleAttr.size()
            let ss = subAttr.size()
            titleAttr.draw(in: CGRect(x: textLeft, y: bounds.midY + 0.5, width: textW, height: ts.height))
            subAttr.draw(in: CGRect(x: textLeft, y: bounds.midY - ss.height - 0.5, width: textW, height: ss.height))

            if isSelectedOption {
                let cCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
                    .applying(.init(paletteColors: [AnShotTheme.accent]))
                if let cImg = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?.withSymbolConfiguration(cCfg) {
                    let cs = cImg.size
                    cImg.draw(in: CGRect(x: bounds.maxX - cs.width - 10, y: bounds.midY - cs.height * 0.5, width: cs.width, height: cs.height))
                }
            }
        }
    }
}

/// 底部 `?` 按钮展开的演播室模式优雅说明卡片。
@MainActor
private final class IslandStudioInfoContentView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        let title = NSTextField(labelWithString: "演播室模式录制  ⇧↩")
        title.font = .systemFont(ofSize: 12.5, weight: .semibold)
        title.textColor = .labelColor

        let desc = NSTextField(wrappingLabelWithString: "录制结束后自动进入剪辑工作台：\n• 自动跟随鼠标点击平滑缩放与手动定点\n• 壁纸背景、画幅比例（含 9:16）与连续圆角\n• 粗剪删段、高清矢量光标与双音轨调音导出")
        desc.font = .systemFont(ofSize: 11.5)
        desc.textColor = .secondaryLabelColor
        desc.maximumNumberOfLines = 6

        let stack = NSStackView(views: [title, desc])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            desc.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }
}

/// 非激活浮窗专用同源液态玻璃 Tooltip 提示胶囊（悬停 0.35s 丝滑淡出，移开 0ms 收起，严守零窗口释放）。
@MainActor
private final class IslandGlassTooltipController {

    private var delayTask: Task<Void, Never>?
    private var tooltipPanel: NSPanel?
    private let label = NSTextField(labelWithString: "")

    func schedule(text: String, anchorView: NSView, anchorSubrect: CGRect? = nil) {
        delayTask?.cancel()
        delayTask = Task { @MainActor [weak self, weak anchorView] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self, let anchorView, anchorView.window?.isVisible == true else {
                return
            }
            self.present(text: text, anchorView: anchorView, anchorSubrect: anchorSubrect)
        }
    }

    func hideImmediately() {
        delayTask?.cancel()
        delayTask = nil
        tooltipPanel?.orderOut(nil)
    }

    func discard() {
        delayTask?.cancel()
        delayTask = nil
        if let p = tooltipPanel {
            p.orderOut(nil)
            p.close()
        }
        tooltipPanel = nil
    }

    private func present(text: String, anchorView: NSView, anchorSubrect: CGRect?) {
        guard let window = anchorView.window else { return }
        let localRect = anchorSubrect ?? anchorView.bounds
        let screenAnchor = window.convertToScreen(anchorView.convert(localRect, to: nil))

        let panel = ensurePanel()
        label.stringValue = text
        label.sizeToFit()
        let contentW = ceil(label.frame.width) + 20
        let contentH: CGFloat = 26
        let totalSize = NSSize(width: contentW, height: contentH)

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(screenAnchor) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        // 优先悬停在控件正上方 8pt；若上方贴顶则自动落到下方 8pt
        var originX = screenAnchor.midX - totalSize.width * 0.5
        var originY = screenAnchor.maxY + 8
        if originY + totalSize.height > visible.maxY - 6 {
            originY = screenAnchor.minY - totalSize.height - 8
        }
        originX = min(max(visible.minX + 8, originX), visible.maxX - totalSize.width - 8)
        originY = min(max(visible.minY + 8, originY), visible.maxY - totalSize.height - 8)

        panel.setFrame(NSRect(origin: CGPoint(x: originX, y: originY), size: totalSize), display: true)
        panel.invalidateShadow()
        panel.orderFrontRegardless()
        AnShotMotion.animatePanelPresent(panel, offsetY: 3)
    }

    private func ensurePanel() -> NSPanel {
        if let tooltipPanel { return tooltipPanel }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 140, height: 26),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.appearance = nil
        p.isReleasedWhenClosed = false
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true

        let glass = AnShotGlassSurfaceView(frame: NSRect(x: 0, y: 0, width: 140, height: 26), cornerRadius: 8.5, isSecondaryPanel: true)
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        glass.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: glass.centerYAnchor)
        ])
        p.contentView = glass
        tooltipPanel = p
        return p
    }
}

/// 录制准备面板微按钮（延续统一液态玻璃语言）。
private final class RecordingGlassMicroButton: NSButton {
    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        self.font = .systemFont(ofSize: 11, weight: .semibold)
        self.isBordered = false
        self.bezelStyle = .regularSquare
        self.focusRingType = .none
        self.setButtonType(.momentaryChange)
        self.wantsLayer = true
        self.layer?.cornerRadius = AnShotTheme.controlRadius
        self.layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
        ])
        return NSSize(width: ceil(size.width) + 12, height: 22)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        let bg = isHovered ? palette.hoverFill : palette.controlFill
        AnShotTheme.fillRoundedRect(bounds, radius: AnShotTheme.controlRadius, color: bg, in: ctx)
        let attr = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: palette.primaryInk,
        ])
        let size = attr.size()
        attr.draw(at: CGPoint(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2
        ))
    }
}
