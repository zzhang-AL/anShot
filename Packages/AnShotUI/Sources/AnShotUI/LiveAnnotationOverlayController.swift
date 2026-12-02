//
//  LiveAnnotationOverlayController.swift
//  AnShotUI
//
//  P2 实时桌面标注 / 全屏演示白板的窗口生命周期与悬浮控制胶囊。
//
//  ── 窗口分工（录屏可见性是第一原则）────────────────────────────
//
//  · 画布窗口：`sharingType = .readOnly`，ScreenCaptureKit 能正常捕获，
//    因此「边录边标注」的笔迹与激光笔会真实进入录像；
//  · 控制胶囊：`sharingType = .none`，并对外暴露 `controlBarWindowID`，
//    由录屏装配层把它加入排除列表，视频里不会出现工具条本身。
//
//  ── 鼠标穿透 ──────────────────────────────────────────────────
//
//  反引号（keyCode 50）在「标注态」与「穿透态」之间一键切换：
//  穿透态只关闭画布窗口的鼠标事件（`ignoresMouseEvents = true`），
//  控制胶囊永远保持可点击，且画布笔迹始终留在画面上。
//  穿透期间额外安装全局按键监听，确保用户在别的 App 里也能按反引号回来；
//  监听在切回标注态、`stop()`、`discard()` 与 `deinit` 时全部注销。
//
//  ── 空闲零窗口纪律 ────────────────────────────────────────────
//
//  `init()` 不创建任何 `NSWindow`/`NSPanel`；所有窗口在 `start(mode:)`
//  时才惰性创建。关闭时统一 `orderOut` + `close`，清空笔画、背景大图与
//  事件监听，触发一次 `onClose` 并调度 `IdleMemoryReclaimer`。
//

import AppKit
import CoreGraphics
import QuartzCore
import UniformTypeIdentifiers

// MARK: - 动效辅助

/// 实时标注浮层私有的极简动效工具（不跨文件引用公共动效组件）。
private enum LiveAnnotationMotion {

    /// 系统「减弱动态效果」：开启后取消位移与脉冲，只保留极轻淡入。
    static var reducesMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Apple snappy 缓出 `(0.22, 1.0, 0.36, 1.0)`。
    static var snappy: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }

    /// 柔和淡入 / 淡出。
    static var gentle: CAMediaTimingFunction {
        CAMediaTimingFunction(name: .easeInEaseOut)
    }
}

// MARK: - 运行模式

/// 实时标注控制器的运行模式。
@MainActor
public enum LiveAnnotationMode: Equatable, Sendable {
    /// 边录边标注：覆盖指定区域（rect 为全局屏幕坐标）或整块屏幕。
    case recordingOverlay(rect: CGRect?, screen: NSScreen?)
    /// 全屏演示白板：默认柔白背景，可切换预设与导入演示图。
    case demoWhiteboard
}

// MARK: - 控制条动作

/// 悬浮控制胶囊上的动作。
enum LiveAnnotationBarAction {
    case toggleClickThrough
    case selectTool(LiveAnnotationTool)
    case selectColor(LiveAnnotationColor)
    case cycleLineWidth
    case undo
    case clear
    case boardSettings
    case importBackgroundImages
    case previousBackgroundImage
    case nextBackgroundImage
    case requestRecording
    case close
}

// MARK: - 控制器

/// 实时桌面标注与演示白板的生命周期控制器。
@MainActor
public final class LiveAnnotationOverlayController: NSObject {

    // MARK: 公开契约

    /// 退出（✕ / Esc / 外部关闭）后的回调，保证最多触发一次。
    public var onClose: (() -> Void)?

    /// 演示白板里点击「演示录屏」时透出给 `AppDelegate`。
    public var onToggleRecordingRequested: (() -> Void)?

    /// 当前是否正在呈现（画布与控制胶囊已创建）。
    public private(set) var isPresenting = false

    /// 当前是否处于鼠标穿透态。
    public private(set) var isClickThrough = false

    /// 控制胶囊窗口 ID，供录屏排除；未呈现时为 nil。
    public var controlBarWindowID: CGWindowID?

    // MARK: 内部状态

    private var mode: LiveAnnotationMode?
    private var barScreen: NSScreen?

    private var canvasPanel: LiveAnnotationCanvasPanel?
    private var controlBarPanel: LiveAnnotationBarPanel?
    private var canvasView: LiveAnnotationCanvasView?
    private var controlBarContainer: AnShotGlassSurfaceView?
    private var controlBarStack: NSStackView?

    private var toolButtons: [LiveAnnotationTool: LiveAnnotationBarButton] = [:]
    private var colorButtons: [LiveAnnotationColor: LiveAnnotationBarButton] = [:]
    private var widthButton: LiveAnnotationBarButton?
    private var clickThroughButton: LiveAnnotationBarButton?
    private var undoButton: LiveAnnotationBarButton?
    private var boardButton: LiveAnnotationBarButton?
    private var importButton: LiveAnnotationBarButton?
    private var previousPageButton: LiveAnnotationBarButton?
    private var nextPageButton: LiveAnnotationBarButton?

    private var boardPopover: NSPopover?
    private var boardPopoverController: LiveAnnotationBoardPopoverController?

    /// 事件监听令牌。nonisolated(unsafe) 让 deinit 也能完成注销，绝不泄漏监听。
    private nonisolated(unsafe) var localKeyMonitor: Any?
    private nonisolated(unsafe) var globalKeyMonitor: Any?

    private static let barHeight: CGFloat = 40
    private static let barTopInset: CGFloat = 18
    private static let fallbackScreenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)

    // MARK: 生命周期

    public override init() {
        super.init()
    }

    deinit {
        // 兜底清理：即使调用方漏了 stop/discard，也不把按键监听留给后续会话。
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
        }
    }

    /// 开始呈现。`init()` 之前不会创建任何窗口。
    public func start(mode: LiveAnnotationMode) {
        guard !isPresenting else { return }
        self.mode = mode
        isPresenting = true
        isClickThrough = false

        let screen = resolveScreen(for: mode)
        barScreen = screen
        let canvasFrame = resolveCanvasFrame(for: mode, screen: screen)

        // ① 画布窗口与画布视图。
        let canvas = LiveAnnotationCanvasView(frame: CGRect(origin: .zero, size: canvasFrame.size))
        canvas.boardBackground = isDemoMode ? .whiteboard : .transparent
        canvas.backgroundOpacity = 1.0
        canvas.onStateChange = { [weak self] in self?.refreshControlBarState() }
        canvas.onRequestClickThroughToggle = { [weak self] in self?.toggleClickThrough() }
        canvas.onRequestClose = { [weak self] in self?.stop() }
        canvasView = canvas

        let canvasPanel = makeCanvasPanel(frame: canvasFrame)
        canvasPanel.contentView = canvas
        canvas.frame = CGRect(origin: .zero, size: canvasFrame.size)
        self.canvasPanel = canvasPanel

        // ② 顶部居中的悬浮控制胶囊。
        let barPanel = LiveAnnotationBarPanel(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: Self.barHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        configureControlBarPanel(barPanel)
        controlBarPanel = barPanel
        buildControlBar()

        // ③ 入屏。演示模式主动拿键盘焦点；边录边标注模式不打断用户当前应用。
        canvasPanel.orderFrontRegardless()
        barPanel.orderFrontRegardless()
        canvasPanel.makeFirstResponder(canvas)
        if isDemoMode {
            activateAppForKeyboardFocus()
            canvasPanel.makeKeyAndOrderFront(nil)
            canvasPanel.makeFirstResponder(canvas)
        }

        installLocalKeyMonitor()
        refreshControlBarState()
        revealControlBar()
        controlBarWindowID = barPanel.windowNumber > 0 ? CGWindowID(barPanel.windowNumber) : nil
    }

    /// 控制胶囊首次出现：0.20s 顶边微降落 + 淡入，与暂存坞的垂落语言同源。
    private func revealControlBar() {
        guard let panel = controlBarPanel else { return }
        // 测试 / 无界面进程里窗口未上屏时直接落定，避免动画残留。
        guard panel.isVisible else {
            panel.alphaValue = 1
            return
        }

        let target = panel.frame
        panel.alphaValue = 0
        guard !LiveAnnotationMotion.reducesMotion else {
            panel.setFrame(target, display: false)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                context.timingFunction = LiveAnnotationMotion.gentle
                panel.animator().alphaValue = 1
            }
            return
        }

        panel.setFrame(target.offsetBy(dx: 0, dy: 6), display: false)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.20
            context.timingFunction = LiveAnnotationMotion.snappy
            panel.animator().alphaValue = 1
            panel.animator().setFrame(target, display: true)
        }
    }

    /// 结束呈现并释放全部资源。可重复调用，`onClose` 只触发一次。
    public func stop() {
        teardown()
    }

    /// 丢弃当前会话，语义与 `stop()` 一致（统一收尾并触发一次 `onClose`）。
    public func discard() {
        teardown()
    }

    /// 一键切换鼠标穿透。控制胶囊永远保持可点击。
    public func toggleClickThrough() {
        guard isPresenting else { return }
        setClickThrough(!isClickThrough)
    }

    // MARK: - 鼠标穿透

    private func setClickThrough(_ enabled: Bool) {
        guard isPresenting, enabled != isClickThrough else { return }
        isClickThrough = enabled

        // 切换瞬间收掉半截草稿，避免 mouseUp 丢失留下悬空笔画。
        canvasView?.endActiveStroke()
        canvasPanel?.ignoresMouseEvents = enabled
        // 控制栏永远可点：即使画布穿透，也能一键切回。
        controlBarPanel?.ignoresMouseEvents = false

        if enabled {
            installClickThroughGlobalMonitor()
            // 让出前台，用户可以直接操作被标注 / 被演示的应用。
            if NSApp.isActive, isRunningInsideAppBundle {
                NSApp.deactivate()
            }
        } else {
            removeGlobalKeyMonitor()
            activateAppForKeyboardFocus()
            if let panel = canvasPanel, let canvas = canvasView {
                panel.makeKeyAndOrderFront(nil)
                panel.makeFirstResponder(canvas)
            }
        }

        refreshControlBarState()
    }

    /// 命令行测试进程不是 .app，跳过主动激活以免抢走终端焦点。
    private var isRunningInsideAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    private func activateAppForKeyboardFocus() {
        guard isRunningInsideAppBundle else { return }
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: - 键盘监听

    private func installLocalKeyMonitor() {
        guard localKeyMonitor == nil else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // 只把 Sendable 的原始值带进 assumeIsolated，NSEvent 本身留在当前调用栈。
            let keyCode = event.keyCode
            let characters = event.charactersIgnoringModifiers
            let modifierRawValue = event.modifierFlags.rawValue
            let handled = MainActor.assumeIsolated {
                self.handleLocalKeyValues(
                    keyCode: keyCode,
                    characters: characters,
                    modifierRawValue: modifierRawValue
                )
            }
            return handled ? nil : event
        }
    }

    /// 穿透态下的全局反引号监听：用户在任意 App 中都能切回标注态。
    private func installClickThroughGlobalMonitor() {
        guard globalKeyMonitor == nil else { return }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 50 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isPresenting, self.isClickThrough else { return }
                self.setClickThrough(false)
            }
        }
    }

    private func removeGlobalKeyMonitor() {
        guard let monitor = globalKeyMonitor else { return }
        NSEvent.removeMonitor(monitor)
        globalKeyMonitor = nil
    }

    private func removeKeyMonitors() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
    }

    /// 局部按键处理。仅在本控制器的窗口是 key window 时消费，避免影响其它窗口与文件面板。
    private func handleLocalKeyValues(
        keyCode: UInt16,
        characters: String?,
        modifierRawValue: UInt
    ) -> Bool {
        guard isPresenting else { return false }
        guard canvasPanel?.isKeyWindow == true || controlBarPanel?.isKeyWindow == true else {
            return false
        }

        let flags = NSEvent.ModifierFlags(rawValue: modifierRawValue)
            .intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            guard characters?.lowercased() == "z" else { return false }
            guard let canvas = canvasView else { return false }
            if flags.contains(.shift) {
                canvas.redo()
            } else {
                canvas.undo()
            }
            return true
        }
        if flags.contains(.control) || flags.contains(.option) {
            return false
        }

        switch keyCode {
        case 50:
            toggleClickThrough()
            return true
        case 53:
            stop()
            return true
        case 116, 121, 123, 124:
            guard isDemoMode else { return false }
            return canvasView?.handlePageNavigationKey(keyCode) == true
        default:
            break
        }

        switch characters?.lowercased() {
        case "c":
            canvasView?.clear()
            return true
        case "[":
            adjustLineWidth(backward: true)
            return true
        case "]":
            adjustLineWidth(backward: false)
            return true
        default:
            return false
        }
    }

    private func adjustLineWidth(backward: Bool) {
        guard let canvas = canvasView else { return }
        let all = LiveAnnotationLineWidth.allCases
        if backward {
            let index = all.firstIndex(of: canvas.lineWidth) ?? 0
            canvas.lineWidth = all[(index - 1 + all.count) % all.count]
        } else {
            canvas.lineWidth = canvas.lineWidth.next
        }
    }

    // MARK: - 窗口创建

    private func makeCanvasPanel(frame: CGRect) -> LiveAnnotationCanvasPanel {
        let styleMask: NSWindow.StyleMask = isDemoMode ? [.borderless] : [.borderless, .nonactivatingPanel]
        let panel = LiveAnnotationCanvasPanel(
            contentRect: frame,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        // 层级高于普通浮窗，低于控制胶囊；可覆盖菜单栏与全屏应用。
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        // 关键：画布允许被 ScreenCaptureKit 捕获，标注才能进入录像。
        panel.sharingType = .readOnly
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = false
        return panel
    }

    private func configureControlBarPanel(_ panel: LiveAnnotationBarPanel) {
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
        // 控制栏绝不进入录像：装配层还会按 controlBarWindowID 再排除一次。
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = false
    }

    // MARK: - 控制胶囊搭建

    private func buildControlBar() {
        guard let barPanel = controlBarPanel, let canvas = canvasView else { return }

        let container = AnShotGlassSurfaceView(
            frame: CGRect(x: 0, y: 0, width: 640, height: Self.barHeight),
            cornerRadius: AnShotTheme.toolbarRadius,
            isSecondaryPanel: false,
            blendingMode: .behindWindow,
            showsDragHandle: false,
            drawsTopHighlight: true
        )
        container.autoresizingMask = [.width, .height]

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])

        // ① 6 点拖拽握把。
        stack.addArrangedSubview(LiveAnnotationGripView())
        stack.addArrangedSubview(makeBarSeparator())

        // ② 鼠标穿透。
        let clickThrough = makeBarButton(
            kind: .glyph(.clickThrough),
            action: .toggleClickThrough,
            tooltip: "鼠标穿透（`）：标注保持可见，鼠标直接操作下层应用"
        )
        clickThrough.showsActiveCaption = true
        clickThrough.usesAccentActiveStyle = true
        clickThroughButton = clickThrough
        stack.addArrangedSubview(clickThrough)
        stack.addArrangedSubview(makeBarSeparator())

        // ③ 6 种工具。
        for tool in LiveAnnotationTool.allCases {
            let button = makeBarButton(kind: .glyph(.tool(tool)), action: .selectTool(tool), tooltip: tool.tooltip)
            toolButtons[tool] = button
            stack.addArrangedSubview(button)
        }
        stack.addArrangedSubview(makeBarSeparator())

        // ④ 7 色预设。
        for color in LiveAnnotationColor.allCases {
            let button = makeBarButton(
                kind: .color(color),
                action: .selectColor(color),
                tooltip: "颜色：\(color.displayName)"
            )
            colorButtons[color] = button
            stack.addArrangedSubview(button)
        }
        stack.addArrangedSubview(makeBarSeparator())

        // ⑤ 线宽循环（细 / 中 / 粗）。
        let width = makeBarButton(
            kind: .glyph(.width(canvas.lineWidth)),
            action: .cycleLineWidth,
            tooltip: "线宽：\(canvas.lineWidth.displayName)（单击循环）"
        )
        widthButton = width
        stack.addArrangedSubview(width)
        stack.addArrangedSubview(makeBarSeparator())

        // ⑥ 撤销 / 清屏。
        let undo = makeBarButton(kind: .glyph(.undo), action: .undo, tooltip: "撤销 ⌘Z（⌥ 单击重做）")
        undoButton = undo
        stack.addArrangedSubview(undo)
        stack.addArrangedSubview(makeBarButton(kind: .glyph(.clear), action: .clear, tooltip: "清屏（C）"))

        // ⑦ 仅演示白板：背景、导入多图翻页、演示录屏。
        if isDemoMode {
            stack.addArrangedSubview(makeBarSeparator())
            let board = makeBarButton(
                kind: .glyph(.background(canvas.boardBackground)),
                action: .boardSettings,
                tooltip: "演示背景与不透明度"
            )
            boardButton = board
            stack.addArrangedSubview(board)

            let importButton = makeBarButton(
                kind: .glyph(.importImages),
                action: .importBackgroundImages,
                tooltip: "导入背景演示图（可多选）"
            )
            self.importButton = importButton
            stack.addArrangedSubview(importButton)

            let previous = makeBarButton(
                kind: .glyph(.previousPage),
                action: .previousBackgroundImage,
                tooltip: "上一张（PgUp / ←）"
            )
            previousPageButton = previous
            stack.addArrangedSubview(previous)

            let next = makeBarButton(
                kind: .glyph(.nextPage),
                action: .nextBackgroundImage,
                tooltip: "下一张（PgDn / →）"
            )
            nextPageButton = next
            stack.addArrangedSubview(next)

            stack.addArrangedSubview(
                makeBarButton(
                    kind: .glyph(.record),
                    action: .requestRecording,
                    tooltip: "开始录屏（演示白板）"
                ))
        }

        // ⑧ 退出。
        stack.addArrangedSubview(makeBarSeparator())
        stack.addArrangedSubview(makeBarButton(kind: .glyph(.close), action: .close, tooltip: "退出标注（Esc）"))

        barPanel.contentView = container
        controlBarContainer = container
        controlBarStack = stack
        resizeBarToFit(reposition: true)
    }

    private func makeBarButton(
        kind: LiveAnnotationBarButton.Kind,
        action: LiveAnnotationBarAction,
        tooltip: String
    ) -> LiveAnnotationBarButton {
        let button = LiveAnnotationBarButton(kind: kind, barAction: action, tooltip: tooltip)
        button.target = self
        button.action = #selector(handleBarButton(_:))
        return button
    }

    private func makeBarSeparator() -> NSView {
        let view = LiveAnnotationHairlineView()
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 1),
            view.heightAnchor.constraint(equalToConstant: 16),
        ])
        return view
    }

    /// 按内容自适应宽度，并保持顶部居中（用户拖动过后则保持其顶部中心不跳）。
    private func resizeBarToFit(reposition: Bool) {
        guard
            let barPanel = controlBarPanel,
            let container = controlBarContainer,
            let stack = controlBarStack
        else { return }

        container.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        // 不读 `stack.fittingSize`：它已被左右约束固定到容器宽度，演示态按钮一多
        // 就会把宽度误报成旧值并压缩按钮。按每个子视图的固有宽度逐项求和最可靠。
        let arranged = stack.arrangedSubviews
        let contentWidth = arranged.reduce(CGFloat(0)) { partial, view in
            partial + max(0, view.fittingSize.width)
        }
        let gaps = CGFloat(max(0, arranged.count - 1)) * stack.spacing
        let desiredWidth = max(300, ceil(contentWidth + gaps + 22))
        let current = barPanel.frame
        if !reposition, abs(current.width - desiredWidth) < 0.5 {
            return
        }

        let screen = barPanel.screen ?? barScreen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? Self.fallbackScreenFrame
        var frame = current
        frame.size = CGSize(width: desiredWidth, height: Self.barHeight)
        if reposition || current.width <= 0 {
            frame.origin = CGPoint(
                x: visible.midX - desiredWidth / 2,
                y: visible.maxY - Self.barHeight - Self.barTopInset
            )
        } else {
            frame.origin = CGPoint(
                x: current.midX - desiredWidth / 2,
                y: current.maxY - Self.barHeight
            )
        }
        frame.origin.x = min(max(frame.origin.x, visible.minX + 8), visible.maxX - desiredWidth - 8)
        frame.origin.y = min(max(frame.origin.y, visible.minY + 8), visible.maxY - Self.barHeight - 8)
        barPanel.setFrame(frame, display: true)
        container.frame = CGRect(origin: .zero, size: frame.size)
        container.layoutSubtreeIfNeeded()
    }

    // MARK: - 状态刷新

    /// 同步画布状态到控制胶囊的激活态 / 可用态。
    func refreshControlBarState() {
        guard isPresenting, let canvas = canvasView else { return }

        for (tool, button) in toolButtons {
            button.isActive = tool == canvas.tool
        }
        for (color, button) in colorButtons {
            button.isActive = color == canvas.color
        }
        widthButton?.kind = .glyph(.width(canvas.lineWidth))
        widthButton?.toolTip = "线宽：\(canvas.lineWidth.displayName)（单击循环）"
        widthButton?.setAccessibilityLabel(widthButton?.toolTip)
        widthButton?.needsDisplay = true

        undoButton?.isEnabled = canvas.canUndo
        clickThroughButton?.isActive = isClickThrough

        boardButton?.kind = .glyph(.background(canvas.boardBackground))
        boardButton?.needsDisplay = true

        importButton?.isActive = canvas.backgroundImageCount > 0
        let importTip =
            canvas.backgroundImageCount > 0
            ? "导入背景演示图（已导入 \(canvas.backgroundImageCount) 张）"
            : "导入背景演示图（可多选）"
        importButton?.toolTip = importTip
        importButton?.setAccessibilityLabel(importTip)

        let canPage = canvas.backgroundImageCount > 1
        previousPageButton?.isEnabled = canPage && canvas.backgroundImageIndex > 0
        nextPageButton?.isEnabled = canPage && canvas.backgroundImageIndex < canvas.backgroundImageCount - 1

        resizeBarToFit(reposition: false)
        boardPopoverController?.refresh(current: canvas.boardBackground, opacity: canvas.backgroundOpacity)
    }

    // MARK: - 动作分发

    @objc private func handleBarButton(_ sender: LiveAnnotationBarButton) {
        guard let action = sender.barAction else { return }
        performBarAction(action)
    }

    private func performBarAction(_ action: LiveAnnotationBarAction) {
        guard isPresenting, let canvas = canvasView else { return }

        switch action {
        case .toggleClickThrough:
            toggleClickThrough()
        case .selectTool(let tool):
            if isClickThrough {
                setClickThrough(false)
            }
            canvas.tool = tool
        case .selectColor(let color):
            canvas.color = color
        case .cycleLineWidth:
            canvas.lineWidth = canvas.lineWidth.next
        case .undo:
            if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
                canvas.redo()
            } else {
                canvas.undo()
            }
        case .clear:
            canvas.clear()
        case .boardSettings:
            guard isDemoMode else { return }
            toggleBoardPopover()
        case .importBackgroundImages:
            guard isDemoMode else { return }
            importBackgroundImages()
        case .previousBackgroundImage:
            guard isDemoMode else { return }
            canvas.showPreviousBackgroundImage()
        case .nextBackgroundImage:
            guard isDemoMode else { return }
            canvas.showNextBackgroundImage()
        case .requestRecording:
            guard isDemoMode else { return }
            onToggleRecordingRequested?()
        case .close:
            stop()
            return
        }

        refreshControlBarState()
    }

    // MARK: - 演示背景弹层

    private func toggleBoardPopover() {
        guard isDemoMode, let canvas = canvasView, let button = boardButton else { return }
        if let popover = boardPopover, popover.isShown {
            popover.performClose(nil)
            return
        }

        let controller = LiveAnnotationBoardPopoverController(
            current: canvas.boardBackground,
            opacity: canvas.backgroundOpacity
        )
        controller.onSelect = { [weak self] style in
            guard let self, let canvas = self.canvasView else { return }
            canvas.boardBackground = style
            self.refreshControlBarState()
        }
        controller.onOpacityChange = { [weak self] opacity in
            guard let self, let canvas = self.canvasView else { return }
            canvas.backgroundOpacity = opacity
            self.refreshControlBarState()
        }

        let popover = NSPopover()
        popover.behavior = .transient
        // 关掉系统整窗缩放，改由内容自己 0.15s 柔和淡入：弹层出现得更轻、更现代。
        popover.animates = false
        popover.contentViewController = controller
        popover.delegate = self
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        boardPopover = popover
        boardPopoverController = controller

        if !LiveAnnotationMotion.reducesMotion {
            let contentView = controller.view
            contentView.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                context.timingFunction = LiveAnnotationMotion.gentle
                contentView.animator().alphaValue = 1
            }
        }
    }

    private func importBackgroundImages() {
        guard isDemoMode, let canvas = canvasView else { return }
        let openPanel = NSOpenPanel()
        openPanel.title = "导入背景演示图"
        openPanel.message = "可一次选择多张图片，导入后用 PgUp / PgDn 或 ← / → 翻页。"
        openPanel.prompt = "导入"
        openPanel.allowsMultipleSelection = true
        openPanel.canChooseDirectories = false
        openPanel.canChooseFiles = true
        openPanel.allowedContentTypes = [.image]
        guard openPanel.runModal() == .OK else { return }

        var images: [CGImage] = []
        for url in openPanel.urls {
            autoreleasepool {
                guard
                    let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                else { return }
                images.append(image)
            }
        }
        guard !images.isEmpty else { return }
        canvas.setBackgroundImages(images)
        if let panel = canvasPanel, let view = canvasView {
            panel.makeFirstResponder(view)
        }
        refreshControlBarState()
    }

    // MARK: - 屏幕与几何

    private var isDemoMode: Bool {
        if case .demoWhiteboard = mode {
            return true
        }
        return false
    }

    private func resolveScreen(for mode: LiveAnnotationMode) -> NSScreen? {
        switch mode {
        case .recordingOverlay(let rect, let screen):
            if let screen {
                return screen
            }
            if let rect, let matching = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) {
                return matching
            }
            return NSScreen.main ?? NSScreen.screens.first
        case .demoWhiteboard:
            return NSScreen.main ?? NSScreen.screens.first
        }
    }

    private func resolveCanvasFrame(for mode: LiveAnnotationMode, screen: NSScreen?) -> CGRect {
        switch mode {
        case .recordingOverlay(let rect, _):
            if let rect, rect.width > 2, rect.height > 2 {
                return rect
            }
            return screen?.frame ?? Self.fallbackScreenFrame
        case .demoWhiteboard:
            return screen?.frame ?? Self.fallbackScreenFrame
        }
    }

    // MARK: - 收尾

    private func teardown() {
        guard isPresenting || canvasPanel != nil || controlBarPanel != nil else { return }

        // 先落状态，保证 onClose 内重入 start()/stop() 的行为稳定。
        isPresenting = false
        isClickThrough = false
        removeKeyMonitors()

        boardPopover?.performClose(nil)
        boardPopover = nil
        boardPopoverController = nil

        if let canvas = canvasView {
            canvas.onStateChange = nil
            canvas.onRequestClickThroughToggle = nil
            canvas.onRequestClose = nil
            // 清空笔画、激光 Timer 与背景大图，释放堆内存。
            canvas.resetAllContent()
        }

        canvasPanel?.orderOut(nil)
        controlBarPanel?.orderOut(nil)
        canvasPanel?.close()
        controlBarPanel?.close()
        canvasPanel = nil
        controlBarPanel = nil
        canvasView = nil
        controlBarContainer = nil
        controlBarStack = nil

        toolButtons = [:]
        colorButtons = [:]
        widthButton = nil
        clickThroughButton = nil
        undoButton = nil
        boardButton = nil
        importButton = nil
        previousPageButton = nil
        nextPageButton = nil

        mode = nil
        barScreen = nil
        controlBarWindowID = nil

        // 断开全部闭包，避免装配层与控制器互相持有。
        let closeHandler = onClose
        onClose = nil
        onToggleRecordingRequested = nil
        closeHandler?()

        IdleMemoryReclaimer.shared.schedule()
    }

    // MARK: - 单测 / 诊断钩子

    var canvasPanelForTesting: NSPanel? { canvasPanel }
    var controlBarPanelForTesting: NSPanel? { controlBarPanel }
    var canvasViewForTesting: LiveAnnotationCanvasView? { canvasView }
    var modeForTesting: LiveAnnotationMode? { mode }
    var hasCreatedWindowsForTesting: Bool { canvasPanel != nil || controlBarPanel != nil }
    var hasActiveLocalKeyMonitorForTesting: Bool { localKeyMonitor != nil }
    var hasActiveGlobalKeyMonitorForTesting: Bool { globalKeyMonitor != nil }
    var hasBoardControlsForTesting: Bool { boardButton != nil }
    var boardPopoverIsShownForTesting: Bool { boardPopover?.isShown == true }

    /// 让单测直接触发控制胶囊动作（按钮点击的同一路径）。
    func performBarActionForTesting(_ action: LiveAnnotationBarAction) {
        performBarAction(action)
    }
}

// MARK: - 弹层代理

extension LiveAnnotationOverlayController: NSPopoverDelegate {
    public func popoverDidClose(_ notification: Notification) {
        guard (notification.object as? NSPopover) === boardPopover else { return }
        boardPopover = nil
        boardPopoverController = nil
    }
}

// MARK: - 私有面板

/// 画布面板：允许成为 key window，但永不成为 main window。
private final class LiveAnnotationCanvasPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 控制胶囊面板：非激活浮窗，点击按钮不会抢走当前应用焦点。
private final class LiveAnnotationBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - 控制胶囊按钮

/// 控制胶囊的矢量图标种类。
enum LiveAnnotationBarGlyph {
    case laser
    case clickThrough
    case tool(LiveAnnotationTool)
    case width(LiveAnnotationLineWidth)
    case undo
    case clear
    case background(LiveAnnotationBoardBackground)
    case importImages
    case previousPage
    case nextPage
    case record
    case close
}

/// 自绘胶囊按钮：无边框、极性反色激活底、悬停微亮、动态外观。
final class LiveAnnotationBarButton: NSButton {

    /// 按钮内容种类。
    enum Kind {
        /// 工具 / 动作图标。
        case glyph(LiveAnnotationBarGlyph)
        /// 颜色圆点。
        case color(LiveAnnotationColor)
        /// 弹层里的背景预设（色块 + 中文名）。
        case board(LiveAnnotationBoardBackground)
    }

    /// 点击后由控制器分发的动作；弹层预设按钮为 nil。
    let barAction: LiveAnnotationBarAction?

    /// 当前内容，可在状态变化时替换（如线宽、背景预设）。
    var kind: Kind {
        didSet {
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    /// 是否处于极性反色激活态。
    var isActive = false {
        didSet {
            guard oldValue != isActive else { return }
            needsDisplay = true
            invalidateIntrinsicContentSize()
            updateAccentActivationFeedback(becameActive: isActive)
        }
    }

    /// 穿透按钮在激活时显示「穿透中」文字胶囊。
    var showsActiveCaption = false {
        didSet {
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    /// 激活态改用克制的强调色实底（鼠标穿透按钮专用），并附一次轻微脉冲。
    var usesAccentActiveStyle = false

    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?
    private var hasPendingAccentPulse = false

    private static let captionFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let boardTitleFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)

    init(kind: Kind, barAction: LiveAnnotationBarAction?, tooltip: String) {
        self.kind = kind
        self.barAction = barAction
        super.init(frame: .zero)
        title = ""
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .none
        toolTip = tooltip
        setAccessibilityLabel(tooltip)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        // 按钮永远保持固有宽度，胶囊按内容精确收缩，绝不挤压图标。
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize {
        switch kind {
        case .glyph:
            if showsActiveCaption, isActive {
                let textWidth = ("穿透中" as NSString).size(withAttributes: [.font: Self.captionFont]).width
                return NSSize(width: ceil(textWidth) + 18 + 6 + 16, height: 28)
            }
            return NSSize(width: 28, height: 28)
        case .color:
            return NSSize(width: 22, height: 28)
        case .board:
            return NSSize(width: 118, height: 30)
        }
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        let active = isActive && isEnabled
        let radius: CGFloat = {
            if case .board = kind { return 8 }
            return 7
        }()

        let backgroundRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let isColorSwatch: Bool = {
            if case .color = kind { return true }
            return false
        }()

        if !isColorSwatch {
            if active {
                if usesAccentActiveStyle {
                    // 穿透态：实心系统强调蓝 + 白字，一眼可辨。
                    AnShotTheme.fillRoundedRect(
                        backgroundRect,
                        radius: radius,
                        color: AnShotTheme.accent,
                        in: context
                    )
                } else {
                    // 工具选中态：与主截图工具栏同源的柔和强调蓝软底 + 精致细边，告别死黑/死白块。
                    AnShotTheme.fillRoundedRect(
                        backgroundRect,
                        radius: radius,
                        color: AnShotTheme.accentSoft,
                        in: context
                    )
                    AnShotTheme.strokeRoundedRect(
                        backgroundRect,
                        radius: radius,
                        color: AnShotTheme.accent.withAlphaComponent(0.40),
                        lineWidth: 0.8,
                        in: context
                    )
                }
            } else if isHighlighted || isHovered {
                AnShotTheme.fillRoundedRect(backgroundRect, radius: radius, color: palette.hoverFill, in: context)
            }
        }

        let ink: NSColor
        if !isEnabled {
            ink = palette.secondaryInk.withAlphaComponent(0.32)
        } else if active {
            ink = usesAccentActiveStyle ? NSColor.white : AnShotTheme.accent
        } else if isHighlighted || isHovered {
            ink = palette.primaryInk
        } else {
            ink = palette.primaryInk.withAlphaComponent(0.78)
        }

        switch kind {
        case .glyph(let glyph):
            drawGlyphKind(glyph, ink: ink, context: context)
        case .color(let color):
            drawColorSwatch(color, ink: ink, active: active, context: context)
        case .board(let style):
            drawBoardPreset(style, ink: ink, context: context)
        }
    }

    override func layout() {
        super.layout()
        if hasPendingAccentPulse, bounds.width > 1 {
            hasPendingAccentPulse = false
            playAccentPulse()
        }
    }

    /// 激活态切换：淡变底色，并在切到穿透时补一次克制的强调色脉冲。
    private func updateAccentActivationFeedback(becameActive: Bool) {
        guard usesAccentActiveStyle, !LiveAnnotationMotion.reducesMotion else { return }

        if let layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.16
            fade.timingFunction = LiveAnnotationMotion.gentle
            layer.add(fade, forKey: "accent-state-fade")
        }
        guard becameActive else { return }
        hasPendingAccentPulse = true
        needsLayout = true
    }

    /// 一圈极轻的强调色脉冲，从按钮中心柔缓扩散后消失（只播一次，不常驻动画）。
    private func playAccentPulse() {
        guard let layer else { return }
        let pulse = CALayer()
        pulse.frame = bounds
        pulse.cornerRadius = bounds.height / 2
        pulse.cornerCurve = .continuous
        pulse.backgroundColor = AnShotTheme.accent.withAlphaComponent(0.42).cgColor
        pulse.opacity = 0
        layer.addSublayer(pulse)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.96
        scale.toValue = 1.22
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.55
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.36
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = true
        pulse.add(group, forKey: "accent-pulse")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
            pulse.removeFromSuperlayer()
        }
    }

    private func drawGlyphKind(_ glyph: LiveAnnotationBarGlyph, ink: NSColor, context: CGContext) {
        if showsActiveCaption, isActive {
            let iconRect = CGRect(x: 6, y: (bounds.height - 18) / 2, width: 18, height: 18)
            LiveAnnotationBarGlyphRenderer.draw(glyph, in: iconRect, ink: ink, context: context)
            let text = "穿透中" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: Self.captionFont,
                .foregroundColor: ink,
            ]
            let size = text.size(withAttributes: attributes)
            text.draw(
                at: NSPoint(x: iconRect.maxX + 5, y: bounds.midY - size.height / 2),
                withAttributes: attributes
            )
            return
        }
        let iconRect = CGRect(
            x: bounds.midX - 9,
            y: bounds.midY - 9,
            width: 18,
            height: 18
        )
        LiveAnnotationBarGlyphRenderer.draw(glyph, in: iconRect, ink: ink, context: context)
    }

    private func drawColorSwatch(
        _ color: LiveAnnotationColor,
        ink: NSColor,
        active: Bool,
        context: CGContext
    ) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let diameter: CGFloat = active ? 11.5 : 12.0
        let dotRect = CGRect(
            x: bounds.midX - diameter / 2,
            y: bounds.midY - diameter / 2,
            width: diameter,
            height: diameter
        )
        context.saveGState()
        context.setFillColor(color.nsColor.cgColor)
        context.fillEllipse(in: dotRect)
        // 极细自然收边：浅白/纯黑色点在任何磨砂背景上均清晰利落。
        let strokeRim = dark
            ? NSColor.white.withAlphaComponent(0.22)
            : NSColor.black.withAlphaComponent(0.14)
        context.setStrokeColor(strokeRim.cgColor)
        context.setLineWidth(0.75)
        context.strokeEllipse(in: dotRect.insetBy(dx: 0.4, dy: 0.4))
        if active {
            // 精致双层同心环色点指示：无黑底方块，视觉轻盈清晰。
            let ring = dotRect.insetBy(dx: -2.8, dy: -2.8)
            let ringColor = dark
                ? NSColor.white.withAlphaComponent(0.88)
                : NSColor.black.withAlphaComponent(0.55)
            context.setStrokeColor(ringColor.cgColor)
            context.setLineWidth(1.5)
            context.strokeEllipse(in: ring)
        } else if isHovered {
            let ring = dotRect.insetBy(dx: -2.2, dy: -2.2)
            context.setStrokeColor(ink.withAlphaComponent(0.32).cgColor)
            context.setLineWidth(1.0)
            context.strokeEllipse(in: ring)
        }
        context.restoreGState()
    }

    private func drawBoardPreset(
        _ style: LiveAnnotationBoardBackground,
        ink: NSColor,
        context: CGContext
    ) {
        let swatchRect = CGRect(x: 9, y: bounds.midY - 7, width: 14, height: 14)
        LiveAnnotationBarGlyphRenderer.drawBoardSwatch(
            style,
            in: swatchRect,
            ink: ink,
            context: context
        )
        let text = style.displayName as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Self.boardTitleFont,
            .foregroundColor: ink,
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(
            at: NSPoint(x: swatchRect.maxX + 7, y: bounds.midY - size.height / 2),
            withAttributes: attributes
        )
    }
}

// MARK: - 拖拽握把

/// 6 点微粒拖拽握把：与 Wave 2 工具栏同源的 `drawDragHandleDots`。
private final class LiveAnnotationGripView: NSView {

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 14),
            heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 14, height: 28) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        AnShotTheme.drawDragHandleDots(
            centeredAt: CGPoint(x: bounds.midX, y: bounds.midY),
            palette: palette,
            isDark: AnShotTheme.isDark(for: effectiveAppearance),
            in: context
        )
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

// MARK: - 动态极细分隔线

/// 跟随浅 / 深外观自动重解析颜色的 1pt 分隔线。
private final class LiveAnnotationHairlineView: NSView {

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.rowSeparator.cgColor
    }
}

// MARK: - 图标绘制

/// 控制胶囊的自绘图标。工具类图标直接复用 `AnnotationToolbarIcons` 的双色线性语法。
private enum LiveAnnotationBarGlyphRenderer {

    static func draw(
        _ glyph: LiveAnnotationBarGlyph,
        in rect: CGRect,
        ink: NSColor,
        context: CGContext
    ) {
        let style = AnnotationToolbarIcons.Style(inkColor: ink, alpha: 1)
        switch glyph {
        case .tool(.pen):
            AnnotationToolbarIcons.drawFreehand(in: rect, style: style, context: context)
        case .tool(.highlighter):
            AnnotationToolbarIcons.drawHighlight(in: rect, style: style, context: context)
        case .tool(.rectangle):
            AnnotationToolbarIcons.drawRectangle(in: rect, style: style, context: context)
        case .tool(.ellipse):
            AnnotationToolbarIcons.drawEllipse(in: rect, style: style, context: context)
        case .tool(.arrow):
            AnnotationToolbarIcons.drawArrow(in: rect, style: style, context: context)
        case .tool(.laser), .laser:
            drawLaser(in: rect, ink: ink, context: context)
        case .clickThrough:
            drawClickThrough(in: rect, ink: ink, context: context)
        case .width(let width):
            drawLineWidth(width, in: rect, ink: ink, context: context)
        case .undo:
            AnnotationToolbarIcons.drawHistory(isUndo: true, in: rect, style: style, context: context)
        case .clear:
            AnnotationToolbarIcons.drawDelete(in: rect, style: style, context: context)
        case .background(let background):
            drawBoardSwatch(background, in: rect.insetBy(dx: 1, dy: 4), ink: ink, context: context)
        case .importImages:
            drawImport(in: rect, ink: ink, context: context)
        case .previousPage:
            drawPageChevron(next: false, in: rect, ink: ink, context: context)
        case .nextPage:
            drawPageChevron(next: true, in: rect, ink: ink, context: context)
        case .record:
            AnnotationToolbarIcons.drawRecord(in: rect, style: style, context: context)
        case .close:
            AnnotationToolbarIcons.drawCancel(in: rect, style: style, context: context)
        }
    }

    // MARK: 20×20 逻辑网格

    private static let gridScale: CGFloat = 18.0 / 20.0
    private static var primaryStroke: CGFloat { 1.55 / gridScale }
    private static var detailStroke: CGFloat { 1.25 / gridScale }

    private static func withGrid(
        _ rect: CGRect,
        context: CGContext,
        body: (CGContext) -> Void
    ) {
        context.saveGState()
        context.translateBy(x: rect.midX - 9, y: rect.midY - 9)
        context.scaleBy(x: gridScale, y: gridScale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        body(context)
        context.restoreGState()
    }

    /// 激光笔：虚线余晖 + 三层发光点核。
    private static func drawLaser(in rect: CGRect, ink: NSColor, context: CGContext) {
        withGrid(rect, context: context) { ctx in
            ctx.setStrokeColor(ink.withAlphaComponent(0.34).cgColor)
            ctx.setLineWidth(detailStroke)
            ctx.setLineDash(phase: 0, lengths: [2.0, 2.4])
            ctx.move(to: CGPoint(x: 3.2, y: 16.8))
            ctx.addLine(to: CGPoint(x: 10.6, y: 9.4))
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])

            ctx.setFillColor(ink.withAlphaComponent(0.16).cgColor)
            ctx.fillEllipse(in: CGRect(x: 8.2, y: 5.8, width: 9.6, height: 9.6))
            ctx.setFillColor(ink.withAlphaComponent(0.42).cgColor)
            ctx.fillEllipse(in: CGRect(x: 10.0, y: 7.6, width: 6.0, height: 6.0))
            ctx.setFillColor(ink.cgColor)
            ctx.fillEllipse(in: CGRect(x: 11.5, y: 9.1, width: 3.0, height: 3.0))
        }
    }

    /// 鼠标穿透：一条虚线穿过指针，表达「点击穿透到下层」。
    private static func drawClickThrough(in rect: CGRect, ink: NSColor, context: CGContext) {
        withGrid(rect, context: context) { ctx in
            ctx.setStrokeColor(ink.withAlphaComponent(0.30).cgColor)
            ctx.setLineWidth(detailStroke)
            ctx.setLineDash(phase: 0, lengths: [1.8, 2.2])
            ctx.move(to: CGPoint(x: 2.6, y: 16.6))
            ctx.addLine(to: CGPoint(x: 17.4, y: 3.4))
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])

            let pointer = CGMutablePath()
            pointer.move(to: CGPoint(x: 6.6, y: 5.5))
            pointer.addLine(to: CGPoint(x: 6.6, y: 15.2))
            pointer.addLine(to: CGPoint(x: 9.4, y: 12.6))
            pointer.addLine(to: CGPoint(x: 11.3, y: 16.6))
            pointer.addLine(to: CGPoint(x: 13.0, y: 15.8))
            pointer.addLine(to: CGPoint(x: 11.1, y: 11.9))
            pointer.addLine(to: CGPoint(x: 14.8, y: 11.5))
            pointer.closeSubpath()

            ctx.setFillColor(ink.withAlphaComponent(0.20).cgColor)
            ctx.addPath(pointer)
            ctx.fillPath()
            ctx.setStrokeColor(ink.cgColor)
            ctx.setLineWidth(primaryStroke * 0.92)
            ctx.addPath(pointer)
            ctx.strokePath()
        }
    }

    /// 线宽：三条不同粗细的横线，当前档位高亮。
    private static func drawLineWidth(
        _ width: LiveAnnotationLineWidth,
        in rect: CGRect,
        ink: NSColor,
        context: CGContext
    ) {
        let lines: [(level: LiveAnnotationLineWidth, y: CGFloat, thickness: CGFloat)] = [
            (.thin, 5.6, 1.1),
            (.medium, 10.0, 1.9),
            (.thick, 14.4, 2.9),
        ]
        withGrid(rect, context: context) { ctx in
            for line in lines {
                let alpha: CGFloat = line.level == width ? 1 : 0.26
                ctx.setStrokeColor(ink.withAlphaComponent(alpha).cgColor)
                ctx.setLineWidth(line.thickness)
                ctx.move(to: CGPoint(x: 2.4, y: line.y))
                ctx.addLine(to: CGPoint(x: 17.6, y: line.y))
                ctx.strokePath()
            }
        }
    }

    /// 画布图标的公共绘制：透明预设画棋盘格，其余填充预设色。
    static func drawBoardSwatch(
        _ background: LiveAnnotationBoardBackground,
        in rect: CGRect,
        ink: NSColor,
        context: CGContext
    ) {
        let box = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
        guard box.width > 2, box.height > 2 else { return }
        let radius = min(3, min(box.width, box.height) * 0.30)
        let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)

        context.saveGState()
        if let fill = background.nsColor {
            context.setFillColor(fill.cgColor)
            context.addPath(path)
            context.fillPath()
            // 顶部一条极细高光，让小色块也有玻璃质感。
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor)
            context.setLineWidth(1)
            context.move(to: CGPoint(x: box.minX + radius, y: box.maxY - 1))
            context.addLine(to: CGPoint(x: box.maxX - radius, y: box.maxY - 1))
            context.strokePath()
        } else {
            context.addPath(path)
            context.clip()
            context.setFillColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            context.fill(box)
            context.setFillColor(NSColor(white: 0.68, alpha: 1).cgColor)
            let cell = max(2.5, box.width / 4)
            var row = 0
            var y = box.minY
            while y < box.maxY {
                var column = 0
                var x = box.minX
                while x < box.maxX {
                    if (row + column) % 2 == 0 {
                        context.fill(CGRect(x: x, y: y, width: cell, height: cell))
                    }
                    x += cell
                    column += 1
                }
                y += cell
                row += 1
            }
        }
        context.restoreGState()

        context.saveGState()
        context.setStrokeColor(ink.withAlphaComponent(0.48).cgColor)
        context.setLineWidth(1.1)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    /// 导入背景图：托盘 + 下箭头。
    private static func drawImport(in rect: CGRect, ink: NSColor, context: CGContext) {
        withGrid(rect, context: context) { ctx in
            let tray = CGMutablePath()
            tray.move(to: CGPoint(x: 3.2, y: 11.8))
            tray.addLine(to: CGPoint(x: 3.2, y: 15.2))
            tray.addQuadCurve(to: CGPoint(x: 6.4, y: 17.0), control: CGPoint(x: 3.2, y: 17.0))
            tray.addLine(to: CGPoint(x: 13.6, y: 17.0))
            tray.addQuadCurve(to: CGPoint(x: 16.8, y: 15.2), control: CGPoint(x: 16.8, y: 17.0))
            tray.addLine(to: CGPoint(x: 16.8, y: 11.8))
            ctx.setStrokeColor(ink.cgColor)
            ctx.setLineWidth(primaryStroke * 0.92)
            ctx.addPath(tray)
            ctx.strokePath()

            ctx.move(to: CGPoint(x: 10.0, y: 3.4))
            ctx.addLine(to: CGPoint(x: 10.0, y: 11.3))
            ctx.strokePath()

            ctx.move(to: CGPoint(x: 6.6, y: 8.2))
            ctx.addLine(to: CGPoint(x: 10.0, y: 11.5))
            ctx.addLine(to: CGPoint(x: 13.4, y: 8.2))
            ctx.strokePath()
        }
    }

    /// 背景图翻页：页轮廓 + 左 / 右箭头。
    private static func drawPageChevron(next: Bool, in rect: CGRect, ink: NSColor, context: CGContext) {
        withGrid(rect, context: context) { ctx in
            let page = CGMutablePath()
            page.addRoundedRect(
                in: CGRect(x: 3.4, y: 3.4, width: 9.4, height: 13.2),
                cornerWidth: 1.8,
                cornerHeight: 1.8
            )
            ctx.setStrokeColor(ink.withAlphaComponent(0.42).cgColor)
            ctx.setLineWidth(detailStroke)
            ctx.addPath(page)
            ctx.strokePath()

            ctx.setStrokeColor(ink.cgColor)
            ctx.setLineWidth(primaryStroke)
            if next {
                ctx.move(to: CGPoint(x: 13.0, y: 7.4))
                ctx.addLine(to: CGPoint(x: 16.2, y: 10.0))
                ctx.addLine(to: CGPoint(x: 13.0, y: 12.6))
            } else {
                ctx.move(to: CGPoint(x: 16.2, y: 7.4))
                ctx.addLine(to: CGPoint(x: 13.0, y: 10.0))
                ctx.addLine(to: CGPoint(x: 16.2, y: 12.6))
            }
            ctx.strokePath()
        }
    }
}

// MARK: - 演示背景弹层

/// 演示背景弹层：4 个预设胶囊 + 背景不透明度滑杆。
@MainActor
final class LiveAnnotationBoardPopoverController: NSViewController {

    /// 选中某个背景预设。
    var onSelect: ((LiveAnnotationBoardBackground) -> Void)?
    /// 拖动不透明度滑杆。
    var onOpacityChange: ((CGFloat) -> Void)?

    private var current: LiveAnnotationBoardBackground
    private var currentOpacity: CGFloat
    private var presetButtons: [LiveAnnotationBoardBackground: LiveAnnotationBarButton] = [:]
    private let opacitySlider = NSSlider()
    private let opacityValueLabel = NSTextField(labelWithString: "100%")

    init(current: LiveAnnotationBoardBackground, opacity: CGFloat) {
        self.current = current
        self.currentOpacity = opacity
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 272, height: 208))
        root.wantsLayer = false

        let title = makeLabel("演示背景", size: 11.5, weight: .semibold, color: .secondaryLabelColor)

        let grid = NSGridView(views: [
            [makePresetButton(.transparent), makePresetButton(.whiteboard)],
            [makePresetButton(.chalkboard), makePresetButton(.darkStage)],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.xPlacement = .fill
        grid.yPlacement = .fill
        grid.translatesAutoresizingMaskIntoConstraints = false

        let separator = LiveAnnotationHairlineView()
        separator.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            separator.heightAnchor.constraint(equalToConstant: 1)
        ])

        let opacityTitle = makeLabel("背景不透明度", size: 11, weight: .medium, color: .secondaryLabelColor)
        opacityTitle.setContentHuggingPriority(.required, for: .horizontal)
        opacitySlider.controlSize = .small
        opacitySlider.minValue = Double(LiveAnnotationCanvasView.backgroundOpacityRange.lowerBound)
        opacitySlider.maxValue = Double(LiveAnnotationCanvasView.backgroundOpacityRange.upperBound)
        opacitySlider.doubleValue = Double(currentOpacity)
        opacitySlider.isContinuous = true
        opacitySlider.target = self
        opacitySlider.action = #selector(handleOpacityChanged(_:))
        opacitySlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        opacitySlider.translatesAutoresizingMaskIntoConstraints = false
        opacityValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        opacityValueLabel.textColor = .secondaryLabelColor
        opacityValueLabel.alignment = .right
        opacityValueLabel.stringValue = percentText(for: currentOpacity)
        opacityValueLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            opacityValueLabel.widthAnchor.constraint(equalToConstant: 38)
        ])

        let opacityRow = NSStackView(views: [opacityTitle, opacitySlider, opacityValueLabel])
        opacityRow.orientation = .horizontal
        opacityRow.alignment = .centerY
        opacityRow.spacing = 8
        opacityRow.translatesAutoresizingMaskIntoConstraints = false

        let hint = makeLabel(
            "翻页：PgUp / PgDn 或 ← / →",
            size: 10.5,
            weight: .regular,
            color: .tertiaryLabelColor
        )

        let stack = NSStackView(views: [title, grid, separator, opacityRow, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            separator.widthAnchor.constraint(equalTo: stack.widthAnchor),
            opacityRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        view = root
        root.layoutSubtreeIfNeeded()
        let height = ceil(stack.fittingSize.height + 28)
        preferredContentSize = NSSize(width: 272, height: height)
        root.frame = NSRect(origin: .zero, size: preferredContentSize)
        refresh(current: current, opacity: currentOpacity)
    }

    /// 外部状态变化时同步激活态与滑杆显示。
    func refresh(current: LiveAnnotationBoardBackground, opacity: CGFloat) {
        self.current = current
        self.currentOpacity = opacity
        for (style, button) in presetButtons {
            button.isActive = style == current
        }
        if abs(opacitySlider.doubleValue - Double(opacity)) > 0.001 {
            opacitySlider.doubleValue = Double(opacity)
        }
        opacityValueLabel.stringValue = percentText(for: opacity)
    }

    private func makePresetButton(_ style: LiveAnnotationBoardBackground) -> LiveAnnotationBarButton {
        let button = LiveAnnotationBarButton(kind: .board(style), barAction: nil, tooltip: style.displayName)
        button.target = self
        button.action = #selector(handlePreset(_:))
        button.isActive = style == current
        presetButtons[style] = button
        return button
    }

    private func makeLabel(
        _ text: String,
        size: CGFloat,
        weight: NSFont.Weight,
        color: NSColor
    ) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        return label
    }

    private func percentText(for opacity: CGFloat) -> String {
        "\(Int((opacity * 100).rounded()))%"
    }

    @objc private func handlePreset(_ sender: LiveAnnotationBarButton) {
        guard case .board(let style) = sender.kind else { return }
        current = style
        for (candidate, button) in presetButtons {
            button.isActive = candidate == style
        }
        onSelect?(style)
    }

    @objc private func handleOpacityChanged(_ sender: NSSlider) {
        let value = CGFloat(sender.doubleValue)
        currentOpacity = value
        opacityValueLabel.stringValue = percentText(for: value)
        onOpacityChange?(value)
    }
}
