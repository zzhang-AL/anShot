//
//  StatusBarMenuPopoverController.swift
//  AnShotUI
//
//  状态栏快捷弹出面板：紧贴 macOS 状态栏底沿（5pt 呼吸间隙）的现代原生液态玻璃双列工作台。
//
//  为什么取代纯单列 NSMenu：
//  1. 位置绝对可控：直接锚定 `screen.visibleFrame.maxY - 5`（状态栏物理底沿正下方）与状态栏图标中心，
//     彻底告别 macOS 26/27 / 菜单栏收纳工具环境下原生 `NSStatusItem.menu` 偏下离状态栏很远的问题；
//  2. 清爽与可发现性兼得：核心捕获 6 格 + 效率工作台 4 格（灵动暂存坞 / 图片工作室 / 演示白板 / 历史记录）
//     第一屏一眼全览、一点即开，低频排障与文件工具优雅收敛于底栏「更多 ⋯」；
//  3. 空闲零驻留：关闭即销毁窗口与外部点击监听，严守菜单栏常驻程序「空闲期零窗口」约束。
//

import AppKit
import AnShotCapture
import AnShotCore

/// 状态栏快捷面板数据快照（每次展开由 `AppDelegate` 现算注入，保证状态 100% 实时）。
@MainActor
struct StatusBarMenuSnapshot {
    let permission: ScreenCapturePermission
    let isRecording: Bool
    let isRecordingPaused: Bool
    let recordingElapsedText: String
    let exportProgressPercent: Int?
    let clickThroughPinCount: Int
    let pinCount: Int
    let pinLimit: Int
    let historyCount: Int
    let isTopDockShelfEnabled: Bool
    var isTopDockShelfVisible: Bool = false
    var shelfItemCount: Int = 0
    var shelfPlacement: TopDockShelfPlacement = .topNotch
    let isSelectionTranslateFloatingEnabled: Bool

    let captureShortcut: String?
    let windowCaptureShortcut: String?
    let longScreenshotShortcut: String?
    let ocrShortcut: String?
    let ocrTranslateShortcut: String?
    let selectionTranslateShortcut: String?
    let recordingShortcut: String?
    var toggleShelfShortcut: String? = nil
}

/// 状态栏快捷面板动作回调集合。
@MainActor
struct StatusBarMenuActions {
    let onRequestPermission: () -> Void
    let onOpenScreenRecordingSettings: () -> Void
    let onDisableClickThrough: () -> Void
    let onStopRecording: () -> Void
    let onToggleRecordingPause: () -> Void
    let onCancelRecording: () -> Void

    let onCapture: () -> Void
    let onWindowCapture: () -> Void
    let onLongScreenshot: () -> Void
    let onRecording: () -> Void
    let onFullScreenRecording: () -> Void
    var onReopenLatestStudio: (() -> Void)? = nil
    var onImportVideoToStudio: (() -> Void)? = nil
    var makeStudioRecentSubmenu: (() -> NSMenu)? = nil
    let onOCR: () -> Void
    let onOCRTranslate: () -> Void
    let onSelectionTranslate: () -> Void
    let onToggleSelectionTranslateFloating: () -> Void

    let onToggleTopDockShelf: () -> Void
    var onSetTopDockShelfEnabled: ((Bool) -> Void)? = nil
    var onSelectTopDockShelfPlacement: ((TopDockShelfPlacement) -> Void)? = nil
    var onOpenShelfSettings: (() -> Void)? = nil
    let onOpenImageStudio: () -> Void
    let onStartDemoWhiteboard: () -> Void
    let onOpenHistory: () -> Void

    let makePinSubmenu: () -> NSMenu
    let makeMoreMenu: () -> NSMenu

    let onOpenSettings: () -> Void
    let onQuit: () -> Void
}

/// 紧贴状态栏底沿的现代原生液态玻璃快捷面板控制器。
@MainActor
final class StatusBarMenuPopoverController {

    /// 面板顶缘与状态栏物理底沿（`screen.visibleFrame.maxY`）之间的精准间隙（pt）。
    static let gapBelowMenuBar: CGFloat = 5
    /// 面板固定宽度（容纳 2 列精致玻璃磁贴，视觉平衡紧凑）。
    static let panelWidth: CGFloat = 324
    /// 面板与屏幕左右边缘的最小安全留白。
    static let screenEdgeMargin: CGFloat = 10

    var onDismiss: (() -> Void)?

    private var panel: StatusBarPopoverPanel?
    private var rootView: StatusBarPopoverRootView?
    private var globalDismissMonitor: Any?
    private var localKeyMonitor: Any?
    private var appResignObserver: NSObjectProtocol?
    private weak var highlightedButton: NSStatusBarButton?
    private var isDismissing = false
    private var didNotifyDismiss = false
    private var lastAnchorRatioX: CGFloat = 0.5

    var isShown: Bool {
        panel?.isVisible == true && !isDismissing
    }

    /// 面板当前是否处于展开或退场动画中的任意活跃阶段（防止外部覆写控制器泄露僵尸窗口）。
    var hasPanel: Bool {
        panel != nil
    }

    isolated deinit {
        tearDownImmediately()
    }

    /// 计算紧贴状态栏物理底沿的精确面板 frame（供产品路径与单元测试共用）。
    ///
    /// - Parameters:
    ///   - anchorRectOnScreen: 状态栏图标在全局屏幕坐标系下的矩形（无效时使用 `fallbackAnchorX`）。
    ///   - fallbackAnchorX: 备用水平锚点（通常为当前鼠标 X）。
    ///   - screenFrame: 目标显示器完整 frame（左下原点）。
    ///   - visibleFrame: 目标显示器可见区域 frame（其 `maxY` 即状态栏物理下沿）。
    ///   - panelSize: 面板自身宽高。
    static func computePanelFrame(
        anchorRectOnScreen: NSRect?,
        fallbackAnchorX: CGFloat,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        panelSize: NSSize
    ) -> NSRect {
        let menuBarBottomY: CGFloat
        if visibleFrame.maxY > screenFrame.minY && visibleFrame.maxY < screenFrame.maxY {
            menuBarBottomY = visibleFrame.maxY
        } else {
            // 极端自动隐藏菜单栏场景：退回标准 28pt 状态栏高度。
            menuBarBottomY = screenFrame.maxY - 28
        }

        let centerX: CGFloat
        if let anchor = anchorRectOnScreen,
           anchor.width > 1,
           anchor.midX >= screenFrame.minX,
           anchor.midX <= screenFrame.maxX
        {
            centerX = anchor.midX
        } else {
            centerX = fallbackAnchorX
        }

        let minX = screenFrame.minX + screenEdgeMargin
        let maxX = max(minX, screenFrame.maxX - panelSize.width - screenEdgeMargin)
        let originX = min(max((centerX - panelSize.width * 0.5).rounded(), minX), maxX)
        let topY = (menuBarBottomY - gapBelowMenuBar).rounded()
        let originY = max(screenFrame.minY + screenEdgeMargin, topY - panelSize.height)

        return NSRect(x: originX, y: originY, width: panelSize.width, height: panelSize.height)
    }

    /// 展开或切换关闭状态栏快捷面板。
    func toggle(
        relativeTo button: NSStatusBarButton?,
        snapshot: StatusBarMenuSnapshot,
        actions: StatusBarMenuActions
    ) {
        if isShown {
            dismiss(animated: true)
            return
        }
        present(relativeTo: button, snapshot: snapshot, actions: actions)
    }

    /// 紧贴状态栏底沿展开面板。
    func present(
        relativeTo button: NSStatusBarButton?,
        snapshot: StatusBarMenuSnapshot,
        actions: StatusBarMenuActions
    ) {
        tearDownImmediately()
        isDismissing = false
        didNotifyDismiss = false

        let contentView = StatusBarPopoverRootView(
            snapshot: snapshot,
            actions: actions,
            dismissHandler: { [weak self] immediate in
                self?.dismiss(animated: !immediate)
            }
        )
        let targetWidth = Self.panelWidth
        contentView.frame = NSRect(x: 0, y: 0, width: targetWidth, height: 420)
        let targetHeight = contentView.measureHeight(forWidth: targetWidth)
        let panelSize = NSSize(width: targetWidth, height: targetHeight)
        contentView.frame = NSRect(origin: .zero, size: panelSize)
        contentView.layoutSubtreeIfNeeded()

        let (anchorRect, targetScreen) = Self.resolveAnchorAndScreen(for: button)
        let screenFrame = targetScreen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 868)
        let finalFrame = Self.computePanelFrame(
            anchorRectOnScreen: anchorRect,
            fallbackAnchorX: NSEvent.mouseLocation.x,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            panelSize: panelSize
        )

        let window = StatusBarPopoverPanel(
            contentRect: finalFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = .popUpMenu
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.isMovable = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        window.contentView = contentView
        window.onEscape = { [weak self] in
            self?.dismiss(animated: true)
        }
        window.onCommandShortcut = { [weak self] key in
            guard let self else { return false }
            if key == "," {
                self.dismiss(animated: false)
                actions.onOpenSettings()
                return true
            }
            if key == "q" {
                self.dismiss(animated: false)
                actions.onQuit()
                return true
            }
            return false
        }

        panel = window
        rootView = contentView
        highlightedButton = button
        button?.highlight(true)

        installDismissMonitors()

        let anchorCenterX = anchorRect?.midX ?? NSEvent.mouseLocation.x
        let anchorRatioX = min(max((anchorCenterX - finalFrame.minX) / max(1, finalFrame.width), 0.12), 0.88)
        lastAnchorRatioX = anchorRatioX

        // 纯 GPU 120Hz 锚点弹出：从菜单栏图标正下方轻盈微缩展开（零 setFrame 抖动，完整尊重减弱动态）。
        window.setFrame(finalFrame, display: true)
        window.orderFrontRegardless()
        AnShotMotion.animateSurfacePresent(
            window,
            fromScale: 0.96,
            offsetY: -6,
            anchorRatioX: anchorRatioX,
            anchorRatioY: 1.0,
            duration: 0.165
        )
    }

    /// 关闭并释放面板（关闭后严格 0 窗口、0 监听）。
    func dismiss(animated: Bool = true) {
        guard let window = panel else {
            tearDownImmediately()
            return
        }
        // 非动画强制关闭必须随时放行（即使正处于 105ms 退场动画中），立即同步拆净窗口。
        if !animated {
            tearDownImmediately()
            notifyDismissIfNeeded()
            return
        }
        guard !isDismissing else { return }
        isDismissing = true
        removeDismissMonitors()
        highlightedButton?.highlight(false)
        highlightedButton = nil

        guard !AnShotMotion.prefersReducedMotion else {
            tearDownImmediately()
            notifyDismissIfNeeded()
            return
        }

        // 退场比入场更快（105ms），以同一图标锚点干脆向上微缩收束；显式捕获窗口防止控制器提前释放残留僵尸窗。
        let targetWindow = window
        AnShotMotion.animateSurfaceDismiss(
            targetWindow,
            toScale: 0.965,
            offsetY: -5,
            anchorRatioX: lastAnchorRatioX,
            anchorRatioY: 1.0,
            duration: 0.105
        ) { [weak self] in
            if let self {
                // 若期间已通过 present/dismiss(animated: false) 换新，避免误关新窗口。
                if self.panel === targetWindow {
                    self.tearDownImmediately()
                } else {
                    targetWindow.orderOut(nil)
                    targetWindow.contentView = nil
                    targetWindow.close()
                }
                self.notifyDismissIfNeeded()
            } else {
                targetWindow.orderOut(nil)
                targetWindow.contentView = nil
                targetWindow.close()
            }
        }
    }

    private func notifyDismissIfNeeded() {
        guard !didNotifyDismiss else { return }
        didNotifyDismiss = true
        onDismiss?()
    }

    #if DEBUG
    /// 供离线渲染审计与单元测试直接构建面板视图。
    func makeAuditViewForTesting(
        snapshot: StatusBarMenuSnapshot,
        actions: StatusBarMenuActions
    ) -> NSView {
        let view = StatusBarPopoverRootView(
            snapshot: snapshot,
            actions: actions,
            dismissHandler: { _ in }
        )
        let w = Self.panelWidth
        let h = view.measureHeight(forWidth: w)
        view.frame = NSRect(x: 0, y: 0, width: w, height: h)
        view.layoutSubtreeIfNeeded()
        return view
    }

    var panelFrameForTesting: NSRect? { panel?.frame }

    var hasActiveMonitorsForTesting: Bool {
        globalDismissMonitor != nil || localKeyMonitor != nil || appResignObserver != nil
    }
    #endif

    private func tearDownImmediately() {
        removeDismissMonitors()
        highlightedButton?.highlight(false)
        highlightedButton = nil
        var didDestroyWindow = false
        if let window = panel {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            didDestroyWindow = true
        }
        panel = nil
        rootView = nil
        isDismissing = false
        if didDestroyWindow {
            IdleMemoryReclaimer.shared.schedule()
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        globalDismissMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleOutsideMouseDown(at: NSEvent.mouseLocation)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.dismiss(animated: true)
                    return nil
                }
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if mods == .command, let chars = event.charactersIgnoringModifiers?.lowercased(),
                   self.panel?.onCommandShortcut?(chars) == true
                {
                    return nil
                }
                return event
            }
            // 本地点击：若落在面板外部且不是状态栏按钮本身（按钮自己负责 toggle），立刻收起。
            if let window = self.panel, event.window !== window {
                if let btnWindow = self.highlightedButton?.window, event.window === btnWindow {
                    return event
                }
                self.dismiss(animated: true)
            }
            return event
        }
        appResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dismiss(animated: true)
            }
        }
    }

    private func removeDismissMonitors() {
        if let monitor = globalDismissMonitor {
            NSEvent.removeMonitor(monitor)
            globalDismissMonitor = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        if let observer = appResignObserver {
            NotificationCenter.default.removeObserver(observer)
            appResignObserver = nil
        }
    }

    private func handleOutsideMouseDown(at screenPoint: NSPoint) {
        guard let window = panel, !isDismissing else { return }
        if window.frame.contains(screenPoint) { return }
        // 点击落在状态栏按钮本体时交给按钮 action 统一处理 toggle，避免与 statusItemButtonClicked 双重触发撞车。
        if let button = highlightedButton, let btnWindow = button.window {
            let buttonRect = btnWindow.convertToScreen(button.convert(button.bounds, to: nil))
            if buttonRect.insetBy(dx: -4, dy: -4).contains(screenPoint) {
                return
            }
        }
        // 若正在展示子弹出菜单（如「更多」或「录制模式」），放行直到子菜单结束。
        if rootView?.isPresentingSubmenu == true { return }
        dismiss(animated: true)
    }

    /// 精确解析状态栏按钮的屏幕矩形与所属屏幕（优先使用按钮窗口坐标，失效时回退到鼠标所在屏）。
    private static func resolveAnchorAndScreen(for button: NSStatusBarButton?) -> (NSRect?, NSScreen?) {
        let mouse = NSEvent.mouseLocation
        let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        if let button, let btnWindow = button.window {
            let screenRect = btnWindow.convertToScreen(button.convert(button.bounds, to: nil))
            if screenRect.width > 1, screenRect.height > 1 {
                let btnScreen = btnWindow.screen
                    ?? NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: screenRect.midX, y: screenRect.midY)) })
                    ?? mouseScreen
                return (screenRect, btnScreen)
            }
        }
        return (nil, mouseScreen)
    }
}

// MARK: - 面板窗口

private final class StatusBarPopoverPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onCommandShortcut: ((String) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, let chars = event.charactersIgnoringModifiers?.lowercased(),
           onCommandShortcut?(chars) == true
        {
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

// MARK: - 主视图

@MainActor
private final class StatusBarPopoverRootView: NSView {

    private static let outerCornerRadius: CGFloat = 14
    private static let horizontalInset: CGFloat = 12
    private static let verticalInset: CGFloat = 12
    private static let gridGap: CGFloat = 8
    private static let sectionGap: CGFloat = 10

    var isPresentingSubmenu = false

    private let snapshot: StatusBarMenuSnapshot
    private let actions: StatusBarMenuActions
    private let dismissHandler: (Bool) -> Void

    private let effectView = NSVisualEffectView()
    private let glassTintLayer = CALayer()
    private let borderLayer = CAShapeLayer()
    private let topHighlightLayer = CALayer()

    private let mainStack = NSStackView()

    override var isFlipped: Bool { true }

    init(
        snapshot: StatusBarMenuSnapshot,
        actions: StatusBarMenuActions,
        dismissHandler: @escaping (Bool) -> Void
    ) {
        self.snapshot = snapshot
        self.actions = actions
        self.dismissHandler = dismissHandler
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Self.outerCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        setupBackdrop()
        setupContent()
        updateGlassPalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func measureHeight(forWidth width: CGFloat) -> CGFloat {
        frame = NSRect(x: 0, y: 0, width: width, height: 800)
        layoutSubtreeIfNeeded()
        let contentHeight = mainStack.fittingSize.height
        return ceil(contentHeight + Self.verticalInset * 2)
    }

    override func layout() {
        super.layout()
        effectView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glassTintLayer.frame = bounds
        borderLayer.frame = bounds
        let path = ContinuousCornerClip.continuousRoundedPath(
            in: bounds.insetBy(dx: 0.45, dy: 0.45),
            cornerRadius: Self.outerCornerRadius
        )
        borderLayer.path = path
        topHighlightLayer.frame = CGRect(x: 16, y: 0.5, width: max(0, bounds.width - 32), height: 1)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateGlassPalette()
    }

    private func setupBackdrop() {
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        addSubview(effectView)

        layer?.addSublayer(glassTintLayer)
        borderLayer.fillColor = nil
        borderLayer.lineWidth = 0.85
        layer?.addSublayer(borderLayer)
        layer?.addSublayer(topHighlightLayer)
    }

    private func updateGlassPalette() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let glass = AnShotTheme.GlassPalette.resolve(isDark: dark)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glassTintLayer.backgroundColor = (dark
            ? glass.glassTint
            : NSColor(white: 1.0, alpha: 0.38)).cgColor
        borderLayer.strokeColor = glass.border.cgColor
        topHighlightLayer.backgroundColor = glass.topInnerHighlight.withAlphaComponent(dark ? 0.20 : 0.78).cgColor
        CATransaction.commit()
    }

    private func setupContent() {
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = Self.sectionGap
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalInset),
            mainStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.horizontalInset),
            mainStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.horizontalInset),
        ])

        // 1. 动态状态横幅：穿透恢复 / 权限未授 / 录屏实时控制（平时零占位）
        if snapshot.clickThroughPinCount > 0 {
            let banner = PopoverBannerView(
                symbol: "cursorarrow.click.badge.clock",
                title: "取消贴图穿透（\(snapshot.clickThroughPinCount)）",
                tone: .accent,
                onTap: { [weak self] in
                    self?.dismissHandler(true)
                    self?.actions.onDisableClickThrough()
                }
            )
            addFullWidth(banner)
        }

        if snapshot.isRecording {
            addFullWidth(makeRecordingBanner())
        }

        if snapshot.permission != .granted {
            let isNeverRequested = snapshot.permission == .notRequested
            let banner = PopoverBannerView(
                symbol: isNeverRequested ? "checkmark.shield" : "lock.shield",
                title: isNeverRequested ? "请求屏幕录制权限以开始截图…" : "未授屏幕录制权限 · 打开系统设置…",
                tone: .warning,
                onTap: { [weak self] in
                    self?.dismissHandler(true)
                    if isNeverRequested {
                        self?.actions.onRequestPermission()
                    } else {
                        self?.actions.onOpenScreenRecordingSettings()
                    }
                }
            )
            addFullWidth(banner)
        } else {
            // 2. 核心捕获区（2×3 双列精致玻璃磁贴）
            addFullWidth(makeSectionHeader("捕获"))

            let captureTile = PopoverActionTile(
                symbol: "viewfinder",
                title: "区域截图",
                subtitle: snapshot.captureShortcut ?? "自由框选",
                prominent: true,
                onTap: { [weak self] in
                    self?.dismissHandler(true)
                    self?.actions.onCapture()
                }
            )
            let windowTile = PopoverActionTile(
                symbol: "macwindow",
                title: "窗体截图",
                subtitle: snapshot.windowCaptureShortcut ?? "自动识别窗口",
                onTap: { [weak self] in
                    self?.dismissHandler(true)
                    self?.actions.onWindowCapture()
                }
            )
            let longshotTile = PopoverActionTile(
                symbol: "arrow.up.and.down.text.horizontal",
                title: "滚动长截图",
                subtitle: snapshot.longScreenshotShortcut ?? "自动拼接",
                onTap: { [weak self] in
                    self?.dismissHandler(true)
                    self?.actions.onLongScreenshot()
                }
            )
            let recordTile = PopoverActionTile(
                symbol: "record.circle",
                title: "录制屏幕",
                subtitle: snapshot.recordingShortcut ?? "GIF · MP4",
                hasMenuChevron: true,
                onTap: { [weak self] in
                    self?.dismissHandler(true)
                    self?.actions.onRecording()
                },
                onChevronTap: { [weak self] anchorView in
                    self?.popRecordingMenu(from: anchorView)
                }
            )
            let ocrTile = PopoverActionTile(
                symbol: "text.viewfinder",
                title: "识别文字",
                subtitle: snapshot.ocrShortcut ?? "原位 OCR",
                onTap: { [weak self] in
                    self?.dismissHandler(true)
                    self?.actions.onOCR()
                }
            )
            let translateTile = PopoverActionTile(
                symbol: "translate",
                title: "识图翻译",
                subtitle: snapshot.ocrTranslateShortcut ?? "框选 · 划词",
                hasMenuChevron: true,
                onTap: { [weak self] in
                    self?.dismissHandler(true)
                    self?.actions.onOCRTranslate()
                },
                onChevronTap: { [weak self] anchorView in
                    self?.popTranslateMenu(from: anchorView)
                }
            )

            addFullWidth(makeTwoColumnRows([
                (captureTile, windowTile),
                (longshotTile, recordTile),
                (ocrTile, translateTile),
            ]))
        }

        // 3. 效率工作台（2×2 精致磁贴 — 所有新增重磅功能第一屏一眼直达！）
        addFullWidth(makeSectionHeader("工作台"))

        let shelfSubtitle: String
        if !snapshot.isTopDockShelfEnabled {
            shelfSubtitle = "已关闭 · 点击开启"
        } else if snapshot.isTopDockShelfVisible {
            shelfSubtitle = "已展开 · 点击收起"
        } else if snapshot.shelfItemCount > 0 {
            shelfSubtitle = "展开 · \(snapshot.shelfItemCount) 条"
        } else {
            shelfSubtitle = "已开启 · 点击展开"
        }
        let shelfTile = PopoverActionTile(
            symbol: snapshot.shelfPlacement.symbolName,
            title: "灵动暂存坞",
            subtitle: shelfSubtitle,
            isStatusActive: snapshot.isTopDockShelfEnabled,
            hasMenuChevron: true,
            compact: true,
            onTap: { [weak self] in
                self?.dismissHandler(true)
                self?.actions.onToggleTopDockShelf()
            },
            onChevronTap: { [weak self] anchorView in
                self?.popTopDockShelfMenu(from: anchorView)
            }
        )
        let studioTile = PopoverActionTile(
            symbol: "square.grid.2x2",
            title: "图片工作室",
            subtitle: "拼图 · PDF",
            compact: true,
            onTap: { [weak self] in
                self?.dismissHandler(true)
                self?.actions.onOpenImageStudio()
            }
        )
        let whiteboardTile = PopoverActionTile(
            symbol: "pencil.tip.crop.circle",
            title: "演示白板",
            subtitle: "实时标注",
            compact: true,
            onTap: { [weak self] in
                self?.dismissHandler(true)
                self?.actions.onStartDemoWhiteboard()
            }
        )
        let historySubtitle = snapshot.historyCount > 0 ? "\(snapshot.historyCount) 条记录" : "浏览历史"
        let historyTile = PopoverActionTile(
            symbol: "clock.arrow.circlepath",
            title: "历史记录",
            subtitle: historySubtitle,
            compact: true,
            onTap: { [weak self] in
                self?.dismissHandler(true)
                self?.actions.onOpenHistory()
            }
        )
        addFullWidth(makeTwoColumnRows([
            (shelfTile, studioTile),
            (whiteboardTile, historyTile),
        ]))

        // 动态固定贴图条（仅存在贴图时出现，零闲置占用）
        if snapshot.pinCount > 0 {
            let pinBar = PopoverBannerView(
                symbol: "pin.fill",
                title: "固定截图",
                trailingDetail: "\(snapshot.pinCount)/\(snapshot.pinLimit)",
                tone: .neutral,
                showsChevron: true,
                onTapWithView: { [weak self] anchor in
                    guard let self else { return }
                    let menu = self.actions.makePinSubmenu()
                    self.presentPopupMenu(menu, from: anchor)
                }
            )
            addFullWidth(pinBar)
        }

        // 4. 底部精致工具栏：更多 ⋯ ｜ 设置 ⌘, ｜ 退出
        let divider = PopoverHairlineDivider()
        addFullWidth(divider)
        addFullWidth(makeFooterBar())
    }

    private func addFullWidth(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        mainStack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
    }

    private func makeSectionHeader(_ title: String) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        let wrapper = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            label.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 3),
            label.trailingAnchor.constraint(lessThanOrEqualTo: wrapper.trailingAnchor),
        ])
        return wrapper
    }

    private func makeTwoColumnRows(_ pairs: [(NSView, NSView)]) -> NSView {
        let vStack = NSStackView()
        vStack.orientation = .vertical
        vStack.alignment = .leading
        vStack.spacing = Self.gridGap
        vStack.translatesAutoresizingMaskIntoConstraints = false

        for (left, right) in pairs {
            let row = NSStackView(views: [left, right])
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.alignment = .centerY
            row.spacing = Self.gridGap
            row.translatesAutoresizingMaskIntoConstraints = false
            vStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: vStack.widthAnchor).isActive = true
        }
        return vStack
    }

    private func makeRecordingBanner() -> NSView {
        if let pct = snapshot.exportProgressPercent {
            return PopoverBannerView(
                symbol: "film",
                title: "正在生成 GIF…（\(pct)%）",
                tone: .neutral,
                onTap: {}
            )
        }
        let container = PopoverRecordingBar(
            elapsedText: snapshot.recordingElapsedText,
            isPaused: snapshot.isRecordingPaused,
            onStop: { [weak self] in
                self?.dismissHandler(true)
                self?.actions.onStopRecording()
            },
            onPauseResume: { [weak self] in
                self?.dismissHandler(true)
                self?.actions.onToggleRecordingPause()
            },
            onCancel: { [weak self] in
                self?.dismissHandler(true)
                self?.actions.onCancelRecording()
            }
        )
        return container
    }

    private func makeFooterBar() -> NSView {
        let moreButton = PopoverFooterButton(
            symbol: "ellipsis.circle",
            title: "更多",
            onTap: { [weak self] sender in
                guard let self else { return }
                let menu = self.actions.makeMoreMenu()
                self.presentPopupMenu(menu, from: sender)
            }
        )
        let settingsButton = PopoverFooterButton(
            symbol: "gearshape",
            title: "设置",
            onTap: { [weak self] _ in
                self?.dismissHandler(true)
                self?.actions.onOpenSettings()
            }
        )
        let quitButton = PopoverFooterButton(
            symbol: "power",
            title: nil,
            toolTip: "退出 anShot (⌘Q)",
            isDangerHover: true,
            onTap: { [weak self] _ in
                self?.dismissHandler(true)
                self?.actions.onQuit()
            }
        )

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        // 「设置」与危险退出图标之间加入 12pt 细竖分隔线并拉出呼吸间距，防止误点退出常驻进程。
        let quitSeparator = PopoverVerticalHairline()

        let row = NSStackView(views: [moreButton, spacer, settingsButton, quitSeparator, quitButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setCustomSpacing(8, after: settingsButton)
        row.setCustomSpacing(8, after: quitSeparator)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return row
    }

    private func popRecordingMenu(from anchor: NSView) {
        let menu = NSMenu()
        let region = makePopupMenuItem(
            title: "区域 / 窗口 / GIF 录制…",
            symbol: "rectangle.dashed.badge.record",
            shortcut: snapshot.recordingShortcut
        ) { [weak self] in
            self?.dismissHandler(true)
            self?.actions.onRecording()
        }
        let full = makePopupMenuItem(
            title: "立即全屏录制（MP4）",
            symbol: "display",
            shortcut: nil
        ) { [weak self] in
            self?.dismissHandler(true)
            self?.actions.onFullScreenRecording()
        }
        menu.addItem(region)
        menu.addItem(full)
        menu.addItem(.separator())

        let reopen = makePopupMenuItem(
            title: "继续上次演播室编辑",
            symbol: "film.stack",
            shortcut: nil
        ) { [weak self] in
            self?.dismissHandler(true)
            self?.actions.onReopenLatestStudio?()
        }
        reopen.isEnabled = StudioProjectLibrary.latestProject() != nil
        menu.addItem(reopen)

        let importItem = makePopupMenuItem(
            title: "导入视频进入演播室…",
            symbol: "plus.rectangle.on.folder",
            shortcut: nil
        ) { [weak self] in
            self?.dismissHandler(true)
            self?.actions.onImportVideoToStudio?()
        }
        menu.addItem(importItem)

        if let recentMenu = actions.makeStudioRecentSubmenu?() {
            let recentRoot = NSMenuItem(title: "最近演播室工程", action: nil, keyEquivalent: "")
            recentRoot.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
            recentRoot.submenu = recentMenu
            menu.addItem(recentRoot)
        }

        presentPopupMenu(menu, from: anchor)
    }

    private func popTranslateMenu(from anchor: NSView) {
        let menu = NSMenu()
        let ocr = makePopupMenuItem(
            title: "框选翻译",
            symbol: "rectangle.and.text.magnifyingglass",
            shortcut: snapshot.ocrTranslateShortcut
        ) { [weak self] in
            self?.dismissHandler(true)
            self?.actions.onOCRTranslate()
        }
        let sel = makePopupMenuItem(
            title: "划词翻译",
            symbol: "character.book.closed",
            shortcut: snapshot.selectionTranslateShortcut
        ) { [weak self] in
            self?.dismissHandler(true)
            self?.actions.onSelectionTranslate()
        }
        let floating = makePopupMenuItem(
            title: "划词显示悬浮翻译按钮",
            symbol: "sparkles.rectangle.stack",
            shortcut: nil
        ) { [weak self] in
            self?.dismissHandler(true)
            self?.actions.onToggleSelectionTranslateFloating()
        }
        floating.state = snapshot.isSelectionTranslateFloatingEnabled ? .on : .off
        menu.addItem(ocr)
        menu.addItem(sel)
        menu.addItem(.separator())
        menu.addItem(floating)
        presentPopupMenu(menu, from: anchor)
    }

    private func popTopDockShelfMenu(from anchor: NSView) {
        let menu = NSMenu()
        if snapshot.isTopDockShelfEnabled {
            let toggleVisibleTitle = snapshot.isTopDockShelfVisible ? "收起暂存坞" : "展开暂存坞"
            let toggleVisibleSymbol = snapshot.isTopDockShelfVisible ? "chevron.up" : snapshot.shelfPlacement.symbolName
            menu.addItem(makePopupMenuItem(
                title: toggleVisibleTitle,
                symbol: toggleVisibleSymbol,
                shortcut: snapshot.toggleShelfShortcut
            ) { [weak self] in
                self?.dismissHandler(true)
                self?.actions.onToggleTopDockShelf()
            })
        }

        let placementRoot = NSMenuItem(title: "显示位置（\(snapshot.shelfPlacement.displayName)）", action: nil, keyEquivalent: "")
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        placementRoot.image = NSImage(systemSymbolName: snapshot.shelfPlacement.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        placementRoot.image?.isTemplate = true
        let placementSubmenu = NSMenu()
        for option in TopDockShelfPlacement.allCases {
            let optionItem = makePopupMenuItem(title: option.displayName, symbol: option.symbolName, shortcut: nil) { [weak self] in
                self?.dismissHandler(true)
                self?.actions.onSelectTopDockShelfPlacement?(option)
            }
            optionItem.state = (option == snapshot.shelfPlacement) ? .on : .off
            placementSubmenu.addItem(optionItem)
        }
        placementRoot.submenu = placementSubmenu
        menu.addItem(placementRoot)

        let powerTitle = snapshot.isTopDockShelfEnabled ? "关闭灵动暂存坞" : "开启灵动暂存坞"
        let powerSymbol = snapshot.isTopDockShelfEnabled ? "power" : "checkmark.circle"
        let powerItem = makePopupMenuItem(title: powerTitle, symbol: powerSymbol, shortcut: nil) { [weak self] in
            guard let self else { return }
            let next = !self.snapshot.isTopDockShelfEnabled
            self.dismissHandler(true)
            self.actions.onSetTopDockShelfEnabled?(next)
        }
        menu.addItem(powerItem)
        menu.addItem(.separator())
        menu.addItem(makePopupMenuItem(title: "暂存坞设置…", symbol: "gearshape", shortcut: nil) { [weak self] in
            self?.dismissHandler(true)
            self?.actions.onOpenShelfSettings?()
        })
        presentPopupMenu(menu, from: anchor)
    }

    private func makePopupMenuItem(
        title: String,
        symbol: String,
        shortcut: String?,
        handler: @escaping () -> Void
    ) -> NSMenuItem {
        let box = PopoverMenuClosureBox(handler: handler)
        let fullTitle = shortcut.map { "\(title)  (\($0))" } ?? title
        let item = NSMenuItem(title: fullTitle, action: #selector(PopoverMenuClosureBox.invoke), keyEquivalent: "")
        item.target = box
        item.representedObject = box
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        item.image = img
        return item
    }

    private func presentPopupMenu(_ menu: NSMenu, from anchor: NSView) {
        isPresentingSubmenu = true
        defer { isPresentingSubmenu = false }
        let point = NSPoint(x: 0, y: anchor.bounds.height + 4)
        menu.popUp(positioning: nil, at: point, in: anchor)
    }
}

private final class PopoverMenuClosureBox: NSObject {
    private let handler: () -> Void
    init(handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke() { handler() }
}

// MARK: - 玻璃功能磁贴

@MainActor
private final class PopoverActionTile: NSView {

    private let symbolName: String
    private let titleText: String
    private let subtitleText: String
    private let prominent: Bool
    private let isStatusActive: Bool
    private let hasMenuChevron: Bool
    private let compact: Bool
    private let onTap: () -> Void
    private let onChevronTap: ((NSView) -> Void)?

    private var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            needsDisplay = true
        }
    }
    private var isPressed = false {
        didSet {
            guard oldValue != isPressed else { return }
            needsDisplay = true
        }
    }
    private var isChevronHovered = false {
        didSet {
            guard oldValue != isChevronHovered else { return }
            needsDisplay = true
        }
    }
    private var trackingArea: NSTrackingArea?

    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let symbolImage: NSImage?

    /// 严格锁定 28×28pt 数学正圆底盘（彻底脱离 NSImageView.alignmentRectInsets 引起的竖椭圆畸变）。
    private static let badgeDiameter: CGFloat = 28
    private static let badgeLeading: CGFloat = 10
    /// 图标安全内盒上限：保证宽幅符号（如 translate / 滚动长截图）在 28pt 正圆内四周均有充足呼吸留白。
    private static let maxIconBox: CGFloat = 15.0

    private var badgeRect: CGRect {
        CGRect(
            x: Self.badgeLeading,
            y: ((bounds.height - Self.badgeDiameter) * 0.5).rounded(),
            width: Self.badgeDiameter,
            height: Self.badgeDiameter
        )
    }

    override var isFlipped: Bool { true }

    init(
        symbol: String,
        title: String,
        subtitle: String,
        prominent: Bool = false,
        isStatusActive: Bool = false,
        hasMenuChevron: Bool = false,
        compact: Bool = false,
        onTap: @escaping () -> Void,
        onChevronTap: ((NSView) -> Void)? = nil
    ) {
        self.symbolName = symbol
        self.titleText = title
        self.subtitleText = subtitle
        self.prominent = prominent
        self.isStatusActive = isStatusActive
        self.hasMenuChevron = hasMenuChevron
        self.compact = compact
        self.onTap = onTap
        self.onChevronTap = onChevronTap

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: compact ? 13.0 : 13.5, weight: .medium)
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(symbolConfig)
        img?.isTemplate = true
        self.symbolImage = img

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(title)，\(subtitle)")
        heightAnchor.constraint(equalToConstant: compact ? 44 : 50).isActive = true

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.stringValue = subtitle
        subtitleLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1.5
        textStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textStack)

        let textLeading: CGFloat = Self.badgeLeading + Self.badgeDiameter + 9
        let textTrailing: CGFloat = hasMenuChevron ? -24 : -9
        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: textLeading),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: textTrailing),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        refreshTextColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    private var chevronHotRect: NSRect {
        guard hasMenuChevron else { return .zero }
        return NSRect(x: bounds.width - 24, y: 0, width: 24, height: bounds.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateChevronHover(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateChevronHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        isChevronHovered = false
    }

    private func updateChevronHover(with event: NSEvent) {
        guard hasMenuChevron else { return }
        let local = convert(event.locationInWindow, from: nil)
        isChevronHovered = chevronHotRect.contains(local)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if hasMenuChevron, chevronHotRect.contains(local) {
            onChevronTap?(self)
            return
        }
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        guard wasPressed else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return }
        onTap()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTextColors()
        needsDisplay = true
    }

    private func resolvedAccentInk(dark: Bool) -> NSColor {
        dark
            ? (AnShotTheme.accent.usingColorSpace(.sRGB)?.blended(withFraction: 0.28, of: .white) ?? AnShotTheme.accent)
            : AnShotTheme.accent
    }

    private func refreshTextColors() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let glass = AnShotTheme.GlassPalette.resolve(isDark: dark)
        let accentInk = resolvedAccentInk(dark: dark)
        titleLabel.textColor = glass.primaryInk
        subtitleLabel.textColor = isStatusActive
            ? accentInk
            : glass.secondaryInk
    }

    /// 把模板 SF Symbol 按指定颜色严格数学居中绘制进正圆底盘内（自动等比收敛进安全内盒，完全免疫 alignmentRect 偏移）。
    private func drawCenteredSymbol(in circleRect: CGRect, tint: NSColor, context: CGContext) {
        guard let symbolImage else { return }
        let rawSize = symbolImage.size
        guard rawSize.width > 0.5, rawSize.height > 0.5 else { return }

        // 按最大边等比收敛到安全内盒内，确保宽幅符号（如 translate / 滚动长截图）也留出对称舒适的圆内边距。
        let scale = min(1.0, Self.maxIconBox / max(rawSize.width, rawSize.height))
        let drawW = rawSize.width * scale
        let drawH = rawSize.height * scale
        var proposed = CGRect(origin: .zero, size: rawSize)
        guard let cgImage = symbolImage.cgImage(
            forProposedRect: &proposed,
            context: NSGraphicsContext.current,
            hints: nil
        ) else {
            return
        }

        // 计算图标真实墨水（alpha > 16）像素包围盒，消除 SF Symbol 内置基线/顶部非对称留白，实现绝对视觉居中。
        let drawOriginX: CGFloat
        let drawOriginY: CGFloat
        if let inkNorm = Self.inkCenterOffsetFraction(of: cgImage) {
            // inkNorm 为墨水包围盒中心相对图像中心的归一化偏移（[-0.5, 0.5]，向上为正）
            drawOriginX = circleRect.midX - drawW * 0.5 - inkNorm.x * drawW
            drawOriginY = circleRect.midY - drawH * 0.5 + inkNorm.y * drawH
        } else {
            drawOriginX = circleRect.midX - drawW * 0.5
            drawOriginY = circleRect.midY - drawH * 0.5
        }
        let targetRect = CGRect(x: drawOriginX, y: drawOriginY, width: drawW, height: drawH)

        // 在 flipped 视图（isFlipped == true）中用 CGContext.clip(to:mask:) 必须翻转局部坐标系使图标正向显示。
        context.saveGState()
        context.translateBy(x: targetRect.minX, y: targetRect.maxY)
        context.scaleBy(x: 1, y: -1)
        let localRect = CGRect(origin: .zero, size: targetRect.size)
        context.clip(to: localRect, mask: cgImage)
        context.setFillColor(tint.cgColor)
        context.fill(localRect)
        context.restoreGState()
    }

    /// 计算图标 CGImage 真实非透明像素包围盒中心相对整图中心的归一化偏移（y 向上为正，供视觉居中补偿）。
    private static func inkCenterOffsetFraction(of cgImage: CGImage) -> CGPoint? {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0, w <= 128, h <= 128 else { return nil }
        var alphaBytes = [UInt8](repeating: 0, count: w * h)
        let ok = alphaBytes.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
                  )
            else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            let row = y * w
            for x in 0..<w where alphaBytes[row + x] > 16 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        // 注意：CGContext 数据行 0 为图像顶行（对应绘制坐标系 top），因此墨水中心在图像顶下坐标为 inkMidYTopDown。
        let inkMidX = (CGFloat(minX) + CGFloat(maxX) + 1) * 0.5
        let inkMidYTopDown = (CGFloat(minY) + CGFloat(maxY) + 1) * 0.5
        let dx = (inkMidX - CGFloat(w) * 0.5) / CGFloat(w)
        // 向下偏移为正时，flipped 视图里应把目标往上移（即减少 y），所以取符号使 inkNorm.y 向下为负、向上为正：
        let dyUp = (CGFloat(h) * 0.5 - inkMidYTopDown) / CGFloat(h)
        return CGPoint(x: dx, y: dyUp)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let glass = AnShotTheme.GlassPalette.resolve(isDark: dark)
        let radius: CGFloat = 10

        let bgPath = ContinuousCornerClip.continuousRoundedPath(in: bounds.insetBy(dx: 0.5, dy: 0.5), cornerRadius: radius)
        let fillColor: NSColor
        if isPressed {
            fillColor = dark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.10)
        } else if isHovered {
            fillColor = dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.065)
        } else if prominent {
            fillColor = AnShotTheme.accent.withAlphaComponent(dark ? 0.17 : 0.11)
        } else {
            fillColor = dark ? NSColor.white.withAlphaComponent(0.065) : NSColor.white.withAlphaComponent(0.72)
        }
        ctx.saveGState()
        ctx.addPath(bgPath)
        ctx.setFillColor(fillColor.cgColor)
        ctx.fillPath()

        let strokeColor: NSColor
        if prominent {
            strokeColor = AnShotTheme.accent.withAlphaComponent(dark ? 0.36 : 0.24)
        } else if isHovered {
            strokeColor = glass.border.withAlphaComponent(dark ? 0.24 : 0.14)
        } else {
            strokeColor = glass.controlBorder
        }
        ctx.addPath(bgPath)
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(0.75)
        ctx.strokePath()

        // 严格 28×28pt 数学正圆图标底盘 + 像素居中矢量图标（1:1 正圆，零椭圆畸变、零偏移）
        let circleRect = badgeRect
        let badgePath = CGPath(ellipseIn: circleRect, transform: nil)
        let badgeFill: NSColor
        if prominent || isStatusActive {
            badgeFill = AnShotTheme.accent.withAlphaComponent(dark ? 0.34 : 0.16)
        } else {
            badgeFill = dark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.055)
        }
        ctx.addPath(badgePath)
        ctx.setFillColor(badgeFill.cgColor)
        ctx.fillPath()

        // 深色模式下强调/活跃蓝圆底改配高对比亮白图标，彻底消除蓝底暗蓝图标发暗问题。
        let iconTint: NSColor
        if prominent || isStatusActive {
            iconTint = dark ? NSColor.white.withAlphaComponent(0.96) : AnShotTheme.accent
        } else {
            iconTint = glass.primaryInk.withAlphaComponent(0.88)
        }
        drawCenteredSymbol(in: circleRect, tint: iconTint, context: ctx)

        // 活跃状态绿点（精确贴于 28×28 正圆右上弧边缘，附带微白/微暗环边更有质感）
        if isStatusActive {
            let dotRect = CGRect(x: circleRect.maxX - 7.0, y: circleRect.minY + 0.5, width: 7.0, height: 7.0)
            let ringColor = dark ? NSColor(white: 0.16, alpha: 0.95) : NSColor(white: 0.98, alpha: 0.96)
            ctx.setFillColor(ringColor.cgColor)
            ctx.fillEllipse(in: dotRect.insetBy(dx: -1.1, dy: -1.1))
            ctx.setFillColor(NSColor.systemGreen.cgColor)
            ctx.fillEllipse(in: dotRect)
        }

        // 右侧分体下拉热区：左缘 0.5pt 极细竖丝线明确区分「左点触发主动作 / 右点展开子菜单」。
        if hasMenuChevron {
            let splitX = (bounds.width - 24).rounded() + 0.5
            ctx.saveGState()
            ctx.setStrokeColor((dark ? NSColor.white : NSColor.black).withAlphaComponent(dark ? 0.11 : 0.08).cgColor)
            ctx.setLineWidth(0.75)
            ctx.move(to: CGPoint(x: splitX, y: 10))
            ctx.addLine(to: CGPoint(x: splitX, y: bounds.height - 10))
            ctx.strokePath()
            ctx.restoreGState()

            if isChevronHovered {
                let pill = NSRect(x: bounds.width - 21, y: (bounds.height - 20) / 2, width: 16, height: 20)
                let p = CGPath(roundedRect: pill, cornerWidth: 5, cornerHeight: 5, transform: nil)
                ctx.addPath(p)
                ctx.setFillColor((dark ? NSColor.white : NSColor.black).withAlphaComponent(0.10).cgColor)
                ctx.fillPath()
            }
            let cx = bounds.width - 13
            let cy = bounds.midY
            let chevron = CGMutablePath()
            chevron.move(to: CGPoint(x: cx - 3, y: cy - 1.5))
            chevron.addLine(to: CGPoint(x: cx, y: cy + 1.8))
            chevron.addLine(to: CGPoint(x: cx + 3, y: cy - 1.5))
            ctx.addPath(chevron)
            ctx.setStrokeColor(glass.secondaryInk.withAlphaComponent(isChevronHovered ? 0.95 : 0.65).cgColor)
            ctx.setLineWidth(1.3)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}

// MARK: - 动态横幅与底栏组件

@MainActor
private final class PopoverBannerView: NSView {
    enum Tone { case accent, warning, neutral }

    private let tone: Tone
    private let showsChevron: Bool
    private let onTap: (() -> Void)?
    private let onTapWithView: ((NSView) -> Void)?
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(
        symbol: String,
        title: String,
        trailingDetail: String? = nil,
        tone: Tone,
        showsChevron: Bool = false,
        onTap: (() -> Void)? = nil,
        onTapWithView: ((NSView) -> Void)? = nil
    ) {
        self.tone = tone
        self.showsChevron = showsChevron
        self.onTap = onTap
        self.onTapWithView = onTapWithView
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(trailingDetail.map { "\(title) \($0)" } ?? title)
        heightAnchor.constraint(equalToConstant: 32).isActive = true

        let icon = NSImageView()
        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        icon.image = img
        icon.imageScaling = .scaleProportionallyDown
        icon.contentTintColor = tone == .warning ? .systemOrange : (tone == .accent ? AnShotTheme.accent : .secondaryLabelColor)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(icon)

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)

        var constraints: [NSLayoutConstraint] = [
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]

        if let trailingDetail, !trailingDetail.isEmpty {
            let detailLabel = NSTextField(labelWithString: trailingDetail)
            detailLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            detailLabel.textColor = .secondaryLabelColor
            detailLabel.translatesAutoresizingMaskIntoConstraints = false
            detailLabel.setContentHuggingPriority(.required, for: .horizontal)
            detailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            addSubview(detailLabel)
            constraints.append(contentsOf: [
                label.trailingAnchor.constraint(lessThanOrEqualTo: detailLabel.leadingAnchor, constant: -8),
                detailLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: showsChevron ? -22 : -10),
                detailLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        } else {
            constraints.append(
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: showsChevron ? -22 : -10)
            )
        }
        NSLayoutConstraint.activate(constraints)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if let onTapWithView {
            onTapWithView(self)
        } else {
            onTap?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let path = ContinuousCornerClip.continuousRoundedPath(in: bounds.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 8)
        let fill: NSColor
        switch tone {
        case .accent:
            fill = AnShotTheme.accent.withAlphaComponent(isHovered ? 0.22 : 0.14)
        case .warning:
            fill = NSColor.systemOrange.withAlphaComponent(isHovered ? 0.22 : 0.14)
        case .neutral:
            fill = (dark ? NSColor.white : NSColor.black).withAlphaComponent(isHovered ? 0.11 : 0.055)
        }
        ctx.addPath(path)
        ctx.setFillColor(fill.cgColor)
        ctx.fillPath()

        if showsChevron {
            let cx = bounds.width - 12
            let cy = bounds.midY
            let p = CGMutablePath()
            p.move(to: CGPoint(x: cx - 2, y: cy - 3.5))
            p.addLine(to: CGPoint(x: cx + 2, y: cy))
            p.addLine(to: CGPoint(x: cx - 2, y: cy + 3.5))
            ctx.addPath(p)
            ctx.setStrokeColor(NSColor.secondaryLabelColor.cgColor)
            ctx.setLineWidth(1.3)
            ctx.setLineCap(.round)
            ctx.strokePath()
        }
    }
}

@MainActor
private final class PopoverRecordingBar: NSView {
    override var isFlipped: Bool { true }

    init(
        elapsedText: String,
        isPaused: Bool,
        onStop: @escaping () -> Void,
        onPauseResume: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        heightAnchor.constraint(equalToConstant: 36).isActive = true

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = (isPaused ? NSColor.systemOrange : NSColor.systemRed).cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true

        let timerLabel = NSTextField(labelWithString: isPaused ? "已暂停 \(elapsedText)" : "录制中 \(elapsedText)")
        timerLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        timerLabel.textColor = .labelColor

        let pauseBtn = PopoverFooterButton(symbol: isPaused ? "play.fill" : "pause.fill", title: nil, toolTip: isPaused ? "继续录制" : "暂停录制") { _ in onPauseResume() }
        let stopBtn = PopoverFooterButton(symbol: "stop.fill", title: "停止", isDangerHover: true) { _ in onStop() }
        let cancelBtn = PopoverFooterButton(symbol: "xmark", title: nil, toolTip: "取消并丢弃") { _ in onCancel() }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [dot, timerLabel, spacer, pauseBtn, stopBtn, cancelBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let path = ContinuousCornerClip.continuousRoundedPath(in: bounds.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 9)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.12).cgColor)
        ctx.fillPath()
    }
}

@MainActor
private final class PopoverFooterButton: NSView {
    private let isDangerHover: Bool
    private let onTap: (NSView) -> Void
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true; refreshColors() } } }
    private var trackingArea: NSTrackingArea?
    private let iconView = NSImageView()
    private let label: NSTextField?

    override var isFlipped: Bool { true }

    init(
        symbol: String,
        title: String?,
        toolTip: String? = nil,
        isDangerHover: Bool = false,
        onTap: @escaping (NSView) -> Void
    ) {
        self.isDangerHover = isDangerHover
        self.onTap = onTap
        self.label = title.map { NSTextField(labelWithString: $0) }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        self.toolTip = toolTip
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title ?? toolTip ?? symbol)

        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title ?? toolTip)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        iconView.image = img
        iconView.translatesAutoresizingMaskIntoConstraints = false

        var arranged: [NSView] = [iconView]
        if let label {
            label.font = .systemFont(ofSize: 12, weight: .medium)
            arranged.append(label)
        }
        let stack = NSStackView(views: arranged)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        let padX: CGFloat = title == nil ? 7 : 9
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padX),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padX),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onTap(self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
        needsDisplay = true
    }

    private func refreshColors() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let glass = AnShotTheme.GlassPalette.resolve(isDark: dark)
        if isHovered && isDangerHover {
            iconView.contentTintColor = glass.dangerInk
            label?.textColor = glass.dangerInk
        } else {
            iconView.contentTintColor = isHovered ? glass.primaryInk : glass.secondaryInk
            label?.textColor = isHovered ? glass.primaryInk : glass.secondaryInk
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let glass = AnShotTheme.GlassPalette.resolve(isDark: dark)
        let path = ContinuousCornerClip.continuousRoundedPath(in: bounds, cornerRadius: 7)
        ctx.addPath(path)
        ctx.setFillColor((isDangerHover ? glass.dangerHoverFill : glass.hoverFill).cgColor)
        ctx.fillPath()
    }
}

private final class PopoverHairlineDivider: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let glass = AnShotTheme.GlassPalette.resolve(isDark: dark)
        glass.separator.setFill()
        bounds.fill()
    }
}

private final class PopoverVerticalHairline: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 1),
            heightAnchor.constraint(equalToConstant: 14),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let glass = AnShotTheme.GlassPalette.resolve(isDark: dark)
        glass.separator.setFill()
        bounds.fill()
    }
}
