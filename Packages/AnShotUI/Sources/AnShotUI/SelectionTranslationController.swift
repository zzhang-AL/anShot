//
//  SelectionTranslationController.swift
//  AnShotUI
//
//  划词翻译（⌥D）与可选悬浮「翻译」胶囊控制器。
//
//  ── 安全与隐私红线 ────────────────────────────────────────────
//
//  1. 仅使用辅助功能 API（AXUIElement）读取当前聚焦控件的选中文本，
//     **严禁**模拟 ⌘C 污染用户剪贴板；
//  2. 在焦点控件及父级回溯链上均显式识别并拦截密码输入框
//     （`AXSecureTextField` 或含 `Secure`/`Password` 角色/子角色），绝不读取或弹出翻译胶囊。
//

import AnShotCapture
import AnShotCore
import AppKit
import ApplicationServices

private let logger = AnShotLog.translation

/// 划词读取实现已下沉到 `AnShotCapture.SelectionTextReader`：
/// `AXUIElement` 查询是跨进程阻塞调用，不能再占用主 actor。
///
/// 这里保留同名类型别名，既让既有调用点无需改签名，也让
/// `@testable import AnShotUI` 的既有单测继续无缝访问安全规则与文本清洗。
typealias SelectionTextReader = AnShotCapture.SelectionTextReader

/// 划词翻译（`⌥D`）与可选悬浮「翻译」胶囊控制器。
@MainActor
final class SelectionTranslationController {

    private let settings: AppSettings
    private let onTranslateText: (String, CGRect) -> Void
    private let onRequestAccessibilityPermission: () -> Void

    nonisolated(unsafe) private var globalMonitor: Any?
    /// 仅在悬浮「翻译」胶囊真正显示的那几秒内挂载，用于监听按键/滚轮即时收起，平时严格 0 监听 0 唤醒。
    nonisolated(unsafe) private var visibleDismissMonitor: Any?
    private var mouseDownLocation: CGPoint?
    private var probeTask: Task<Void, Never>?
    private var hideButtonTask: Task<Void, Never>?
    private var releasePanelTask: Task<Void, Never>?

    /// 划词读取代次。AX 查询改到后台后，多次探测可能乱序返回；
    /// 只有代次仍是最新的结果才允许弹胶囊或翻译浮窗。
    private var readGeneration = 0

    /// 按需创建的划词悬浮胶囊：隐藏空闲 5 秒后彻底销毁，杜绝毛玻璃窗口与 IOSurface 永久常驻。
    private var floatingButtonPanelStorage: SelectionTranslateBubblePanel?
    private var pendingFloatingText: String?
    private var pendingAnchorRect: CGRect = .zero

    init(
        settings: AppSettings,
        onTranslateText: @escaping (String, CGRect) -> Void,
        onRequestAccessibilityPermission: @escaping () -> Void
    ) {
        self.settings = settings
        self.onTranslateText = onTranslateText
        self.onRequestAccessibilityPermission = onRequestAccessibilityPermission
        refreshFloatingMonitor()
    }

    deinit {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let visibleDismissMonitor { NSEvent.removeMonitor(visibleDismissMonitor) }
    }

    /// 响应全局热键 `⌥D` 或菜单项：异步读取选中文本并弹出独立翻译浮窗。
    ///
    /// **不再同步阻塞主线程**：AX 查询下沉到 `SelectionTextReader` 的专用队列，
    /// 主 actor 只负责在结果返回后更新界面。鼠标锚点必须在发起时取快照，
    /// 否则读取期间用户移动鼠标会让浮窗出现在错误位置。
    func triggerSelectionTranslate() {
        hideFloatingButton()
        let generation = advanceReadGeneration()
        let mouse = NSEvent.mouseLocation
        let anchorRect = CGRect(x: mouse.x - 16, y: mouse.y - 16, width: 32, height: 32)

        Task { @MainActor [weak self] in
            let result = await SelectionTextReader.readFocusedSelectedTextAsync(
                excludingOwnProcess: false
            )
            guard let self, self.readGeneration == generation else { return }

            switch result {
            case .text(let text):
                logger.notice("划词翻译触发：\(text.count, privacy: .public) 字符")
                self.onTranslateText(text, anchorRect)
            case .noPermission:
                NSSound.beep()
                ToastPresenter.show(
                    "划词翻译需要辅助功能权限",
                    actionTitle: "去授权"
                ) { [weak self] in
                    self?.onRequestAccessibilityPermission()
                }
            case .sensitiveField:
                NSSound.beep()
                ToastPresenter.show("出于安全保护，密码输入框不支持划词翻译")
            case .empty:
                NSSound.beep()
                ToastPresenter.show(Self.emptySelectionMessage(settings: self.settings))
            }
        }
    }

    /// 根据当前快捷键绑定状态生成空选中提示，避免向未绑定热键的新装用户虚报组合键。
    static func emptySelectionMessage(settings: AppSettings) -> String {
        let sel = settings.optionalShortcut(for: .selectionTranslate)
        let ocrTrans = settings.optionalShortcut(for: .ocrAutoTranslate)
        switch (sel, ocrTrans) {
        case let (s?, o?):
            return "请先选中文字后按 \(s.displayName)，或用 \(o.displayName) 框选翻译"
        case let (s?, nil):
            return "请先选中文字后按 \(s.displayName)，或通过菜单栏使用「框选翻译」"
        case let (nil, o?):
            return "请先选中文字再触发划词翻译，或按 \(o.displayName) 框选翻译"
        case (nil, nil):
            return "请先选中文字再触发划词翻译，或通过菜单栏使用「框选翻译」"
        }
    }

    /// 推进读取代次；在途的旧探测返回时会因代次不匹配而被丢弃。
    @discardableResult
    private func advanceReadGeneration() -> Int {
        readGeneration &+= 1
        return readGeneration
    }

    /// 根据设置开关安装或卸载全局鼠标拖选监听（默认关闭，仅用户显式开启时运行）。
    func refreshFloatingMonitor(isDiagnosticRun: Bool = false) {
        let shouldMonitor = settings.selectionTranslateFloatingButton && !isDiagnosticRun
        if shouldMonitor {
            installMonitorsIfNeeded()
        } else {
            removeMonitors()
            hideFloatingButton()
        }
    }

    private func installMonitorsIfNeeded() {
        guard globalMonitor == nil else { return }
        // 平时仅监听鼠标按下/抬起，绝不常驻监听全系统 .keyDown 与 120Hz .scrollWheel，彻底消除后台无效唤醒。
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let eventType = event.type
            let location = NSEvent.mouseLocation
            let clickCount = (eventType == .leftMouseUp) ? event.clickCount : 0
            MainActor.assumeIsolated {
                guard let self else { return }
                switch eventType {
                case .leftMouseDown:
                    self.handleGlobalMouseDown(at: location)
                case .leftMouseUp:
                    self.handleGlobalMouseUp(at: location, clickCount: clickCount)
                default:
                    break
                }
            }
        }
        logger.notice("划词悬浮翻译胶囊监听已启用")
    }

    private func installVisibleDismissMonitorIfNeeded() {
        guard visibleDismissMonitor == nil else { return }
        visibleDismissMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .scrollWheel]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hideFloatingButton()
            }
        }
    }

    private func removeVisibleDismissMonitor() {
        if let visibleDismissMonitor {
            NSEvent.removeMonitor(visibleDismissMonitor)
            self.visibleDismissMonitor = nil
        }
    }

    private func removeMonitors() {
        // 监听卸载后不再需要任何在途探测结果，代次推进让它们全部失效。
        advanceReadGeneration()
        probeTask?.cancel()
        probeTask = nil
        removeVisibleDismissMonitor()
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
    }

    private func handleGlobalMouseDown(at location: CGPoint) {
        mouseDownLocation = location
        if let panel = floatingButtonPanelStorage, panel.isVisible, !panel.frame.contains(location) {
            hideFloatingButton()
        }
    }

    private func handleGlobalMouseUp(at location: CGPoint, clickCount: Int) {
        guard settings.selectionTranslateFloatingButton else { return }
        let start = mouseDownLocation ?? location
        mouseDownLocation = nil
        let distance = hypot(location.x - start.x, location.y - start.y)
        // 仅在拖选位移 > 6pt 或双击/三击选词时探测，避免普通单击频繁轮询 AX。
        guard distance > 6 || clickCount >= 2 else { return }

        probeTask?.cancel()
        let generation = advanceReadGeneration()
        probeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self, !Task.isCancelled, self.readGeneration == generation else { return }
            // 异步读取：等待 AX 期间主线程可继续处理鼠标 / 键盘事件。
            let result = await SelectionTextReader.readFocusedSelectedTextAsync(
                excludingOwnProcess: true
            )
            guard !Task.isCancelled, self.readGeneration == generation else { return }
            guard case .text(let text) = result, text.count >= 2 else {
                self.hideFloatingButton()
                return
            }
            self.showFloatingButton(for: text, near: location)
        }
    }

    private func ensureFloatingButtonPanel() -> SelectionTranslateBubblePanel {
        if let existing = floatingButtonPanelStorage {
            return existing
        }
        let panel = SelectionTranslateBubblePanel()
        floatingButtonPanelStorage = panel
        return panel
    }

    private func showFloatingButton(for text: String, near mouseLocation: CGPoint) {
        releasePanelTask?.cancel()
        releasePanelTask = nil
        pendingFloatingText = text
        pendingAnchorRect = CGRect(x: mouseLocation.x - 16, y: mouseLocation.y - 16, width: 32, height: 32)
        let panel = ensureFloatingButtonPanel()
        panel.onClick = { [weak self] in
            guard let self, let text = self.pendingFloatingText else { return }
            let anchor = self.pendingAnchorRect
            self.hideFloatingButton()
            self.onTranslateText(text, anchor)
        }
        panel.show(near: mouseLocation)
        installVisibleDismissMonitorIfNeeded()

        hideButtonTask?.cancel()
        hideButtonTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(4500))
            guard let self, !Task.isCancelled else { return }
            self.hideFloatingButton()
        }
    }

    private func hideFloatingButton() {
        hideButtonTask?.cancel()
        hideButtonTask = nil
        removeVisibleDismissMonitor()
        pendingFloatingText = nil
        guard let panel = floatingButtonPanelStorage else { return }
        panel.hide()
        scheduleIdlePanelRelease()
    }

    /// 悬浮胶囊收起 5 秒未再弹出时彻底销毁毛玻璃窗口并归还堆内存。
    private func scheduleIdlePanelRelease() {
        releasePanelTask?.cancel()
        releasePanelTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled else { return }
            self.releasePanelTask = nil
            guard let panel = self.floatingButtonPanelStorage, !panel.isVisible else { return }
            panel.onClick = nil
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
            self.floatingButtonPanelStorage = nil
            IdleMemoryReclaimer.shared.schedule()
        }
    }
}

// MARK: - 现代划词悬浮「翻译」胶囊面板

/// 现代无焦点划词悬浮胶囊面板（`[译文图标 翻译]`，点击不抢占前台窗口焦点即可直达翻译）。
@MainActor
final class SelectionTranslateBubblePanel: NSPanel {

    var onClick: (() -> Void)?

    static let bubbleSize = CGSize(width: 82, height: 32)
    private let pillView: SelectionTranslatePillView

    init() {
        pillView = SelectionTranslatePillView(frame: CGRect(origin: .zero, size: Self.bubbleSize))
        super.init(
            contentRect: CGRect(origin: .zero, size: Self.bubbleSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        hidesOnDeactivate = false
        appearance = nil
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]

        pillView.onClick = { [weak self] in
            self?.onClick?()
        }
        contentView = pillView
    }

    #if DEBUG
    /// 供测试确认划词翻译浮标真实挂载了激活态原生毛玻璃。
    var usesGlassSurfaceForTesting: Bool {
        pillView.hasRealBackdropBlurForTesting
    }
    #endif

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private var visibilityGeneration: UInt64 = 0

    func show(near mouseLocation: CGPoint) {
        let screen = NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        // 默认落在光标右上方偏离 10pt，不遮挡刚选中的文字行；空间不足则智能翻转。
        var x = mouseLocation.x + 10
        var y = mouseLocation.y + 12
        if x + Self.bubbleSize.width > visible.maxX - 8 {
            x = mouseLocation.x - Self.bubbleSize.width - 10
        }
        if y + Self.bubbleSize.height > visible.maxY - 8 {
            y = mouseLocation.y - Self.bubbleSize.height - 12
        }
        x = max(visible.minX + 8, min(x, visible.maxX - Self.bubbleSize.width - 8))
        y = max(visible.minY + 8, min(y, visible.maxY - Self.bubbleSize.height - 8))

        visibilityGeneration &+= 1
        pillView.resetInteractionState()
        setFrameOrigin(CGPoint(x: x, y: y))
        orderFrontRegardless()
        AnShotMotion.animateSurfacePresent(
            self,
            fromScale: 0.92,
            offsetY: 4,
            anchorRatioX: 0.5,
            anchorRatioY: 0.0,
            duration: 0.135
        )
    }

    func hide(animated: Bool = true) {
        visibilityGeneration &+= 1
        let expectedGen = visibilityGeneration
        guard animated, isVisible, !AnShotMotion.prefersReducedMotion else {
            orderOut(nil)
            return
        }
        AnShotMotion.animateSurfaceDismiss(
            self,
            toScale: 0.94,
            offsetY: 3,
            anchorRatioX: 0.5,
            anchorRatioY: 0.0,
            duration: 0.095
        ) { [weak self] in
            guard let self, self.visibilityGeneration == expectedGen else { return }
            self.orderOut(nil)
        }
    }
}

/// 划词悬浮胶囊视图（01 精修版：底层真实 `NSVisualEffectView(.behindWindow)` 毛玻璃 + 顶层透明前景画布）。
final class SelectionTranslatePillView: NSView {

    var onClick: (() -> Void)?

    /// 供离线渲染验收模拟悬停高亮态。
    var isHoveredForPreview: Bool = false {
        didSet {
            if oldValue != isHoveredForPreview {
                isHovered = isHoveredForPreview
            }
        }
    }

    #if DEBUG
    /// 供测试校验本浮标是否真实挂载了激活态背景毛玻璃。
    var hasRealBackdropBlurForTesting: Bool {
        backdropBlurView.superview === self && backdropBlurView.state == .active
    }
    #endif

    private let backdropBlurView = GlassBackdropEffectView(frame: .zero)
    private let foregroundCanvas = SelectionTranslateForegroundView(frame: .zero)

    private var isHovered = false {
        didSet { if oldValue != isHovered { foregroundCanvas.needsDisplay = true } }
    }

    private var isPressed = false {
        didSet { if oldValue != isPressed { foregroundCanvas.needsDisplay = true } }
    }

    private static let translationCoral = NSColor(srgbRed: 0.94, green: 0.34, blue: 0.42, alpha: 1)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = AnShotTheme.popoverRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        toolTip = "翻译选中文字"

        backdropBlurView.frame = bounds
        backdropBlurView.material = .hudWindow
        backdropBlurView.blendingMode = .behindWindow
        backdropBlurView.state = .active
        backdropBlurView.wantsLayer = true
        backdropBlurView.layer?.cornerRadius = AnShotTheme.popoverRadius
        backdropBlurView.layer?.cornerCurve = .continuous
        backdropBlurView.layer?.masksToBounds = true
        backdropBlurView.autoresizingMask = [.width, .height]

        foregroundCanvas.frame = bounds
        foregroundCanvas.autoresizingMask = [.width, .height]
        foregroundCanvas.onDraw = { [weak self] ctx in
            self?.drawPillForeground(in: ctx)
        }

        addSubview(backdropBlurView)
        addSubview(foregroundCanvas)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        backdropBlurView.frame = bounds
        if foregroundCanvas.frame != bounds {
            foregroundCanvas.frame = bounds
            foregroundCanvas.needsDisplay = true
        }
    }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            super.needsDisplay = newValue
            if newValue {
                foregroundCanvas.needsDisplay = true
            }
        }
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        foregroundCanvas.setNeedsDisplay(invalidRect)
    }

    func resetInteractionState() {
        isHovered = false
        isPressed = false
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
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        if inside {
            onClick?()
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        foregroundCanvas.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // 真实毛玻璃由 `backdropBlurView` 实时模糊，前景晶光与文字由 `foregroundCanvas` 绘制。
    }

    private func drawPillForeground(in ctx: CGContext) {
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        let radius = AnShotTheme.popoverRadius

        let border: NSColor
        if isPressed {
            border = AnShotTheme.accent.withAlphaComponent(0.60)
        } else if isHovered {
            border = Self.translationCoral.withAlphaComponent(0.58)
        } else {
            border = palette.border
        }

        AnShotTheme.drawGlassRoundedRect(
            bounds,
            radius: radius,
            palette: palette,
            isSecondaryPanel: false,
            usesRealBackdropBlur: true,
            borderColor: border,
            borderWidth: (isHovered || isPressed) ? 1.05 : 0.85,
            drawsTopHighlight: true,
            isFlipped: true,
            in: ctx
        )
        if isPressed {
            AnShotTheme.fillRoundedRect(
                bounds.insetBy(dx: 0.5, dy: 0.5),
                radius: radius,
                color: AnShotTheme.accent.withAlphaComponent(0.14),
                in: ctx
            )
        } else if isHovered {
            AnShotTheme.fillRoundedRect(
                bounds.insetBy(dx: 0.5, dy: 0.5),
                radius: radius,
                color: palette.hoverFill,
                in: ctx
            )
        }

        // 左侧柔和珊瑚粉译文图标 + 同源墨水色文案
        let iconTint = isHovered ? Self.translationCoral : Self.translationCoral.withAlphaComponent(0.92)
        let symConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [iconTint]))
        let icon = NSImage(systemSymbolName: "character.book.closed.fill", accessibilityDescription: "翻译")?
            .withSymbolConfiguration(symConfig)

        let textAttr = NSAttributedString(string: "翻译", attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: palette.primaryInk,
        ])
        let textSize = textAttr.size()
        let iconW = icon?.size.width ?? 0
        let gap: CGFloat = 5
        let totalW = iconW + gap + textSize.width
        var x = bounds.midX - totalW / 2

        if let icon {
            let s = icon.size
            icon.draw(in: CGRect(
                x: x,
                y: bounds.midY - s.height / 2,
                width: s.width,
                height: s.height
            ))
            x += s.width + gap
        }
        textAttr.draw(at: CGPoint(x: x, y: bounds.midY - textSize.height / 2))
    }
}

private final class SelectionTranslateForegroundView: NSView {
    var onDraw: ((CGContext) -> Void)?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        onDraw?(ctx)
    }
}
