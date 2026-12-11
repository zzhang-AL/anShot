//
//  ToastPresenter.swift
//  AnShotUI
//
//  轻提示：屏幕底部居中的深色胶囊，一行文案 + 可选的右侧小按钮。
//
//  ── 与 `PinNotice` 的分工 ────────────────────────────────────
//
//  `PinNotice` 是「钉住流程内的纯文字公告」，文案与停留时长都固定；
//  本类型是**全局操作反馈**（已复制 / 已保存 / 已加入历史），
//  需要动作按钮、可由调用方指定屏幕与时长、可被显式关闭。两者窗口纪律
//  相同（非激活、不抢焦点、不可被捕获），但状态模型不同，故不合并。
//
//  ── 为什么按钮要单独待在一个窗口里 ───────────────────────────
//
//  `NSWindow.ignoresMouseEvents` 是**窗口级**开关，AppKit 没有「某个视图
//  鼠标穿透给其它 App」的等价能力：只要胶囊窗口接收鼠标，胶囊矩形内的
//  每一次点击都会被本应用吃掉。而提示多数时候只是通知，没理由把屏幕底部
//  一条 36pt 高的区域从桌面交互里挖走 1.8 秒。
//
//  因此胶囊窗口**永远** `ignoresMouseEvents = true`，真正可点的动作按钮
//  放进一个贴合在胶囊右上角、同样非激活的小窗口。鼠标只有落在按钮上才会
//  被拦住；其余部分直接到达下面的应用。代价是两个窗口必须一起摆放、
//  一起收起，所以状态集中在本类型的静态变量里。
//
//  ── 悬停暂停为什么不用视图 tracking area ───────────────────
//
//  带标题按钮的提示里，胶囊窗口必须 `ignoresMouseEvents = true`（见上一节），
//  挂在胶囊上的 `NSTrackingArea` 因此永远收不到鼠标进入——「悬停暂停自动关闭」
//  在按钮形态下是失效的。这里改为在展示期间安装一对 `mouseMoved` 监听
//  （本地 + 全局各一份），用「胶囊窗口 ∪ 按钮窗口」的合并矩形做命中判定：
//  鼠标停进任何一块都冻结计时，离开后按剩余比例重新计时。监听必须与提示
//  同生共死，`dismissImmediately()` 与新提示接管时成对移除，绝不泄漏。
//
//  ── 停留时长为什么是动态的 ─────────────────────────────────
//
//  带动作按钮的提示需要「读完 → 瞄准 → 点击」的完整时间，固定 2 秒往往
//  来不及；长文案同理。默认时长按「显式传参 > 有动作 6s > 长文案 3.2s >
//  短提示 2s」解析（见 `resolvedDuration`），调用方仍可显式覆盖。
//
//  ── 为什么计时用 Timer 而不是 `Task.sleep` ─────────────────
//
//  新消息要**立刻**接管：旧消息的计时必须能同步取消，否则旧延时到点会把
//  刚出现的新提示关掉。`Timer.invalidate()` 提供了这个同步取消点。
//  定时器挂在 `RunLoop.main` 的 `.common` 模式：截图/录制期间鼠标可能正处在
//  事件追踪循环里，默认模式的定时器要等追踪结束才触发，提示会滞留不走。
//
//  ── 生命周期 ───────────────────────────────────────────────
//
//  所有静态状态在 `dismiss()` 里一次性清空（窗口、定时器、回调、鼠标监听）。
//  回调闭包常强引用控制器/面板，提示消失后继续持有它们就是泄漏。
//

import AppKit

/// 全局轻提示的场景分类（与「设置 › 通知」中的按场景管理开关一一对应）。
public enum ToastCategory: String, CaseIterable, Sendable {
    /// 截图、标注、固定截图、长截图、取色、识别与翻译反馈。
    case captureAndEdit = "captureAndEdit"
    /// 录屏控制、演播室预览导出与工程管理反馈。
    case recordingAndStudio = "recordingAndStudio"
    /// 顶边暂存坞与多端同步操作反馈。
    case shelfAndSync = "shelfAndSync"
    /// 自动更新、诊断日志与系统级操作提醒。
    case updatesAndSystem = "updatesAndSystem"
    /// 未显式分类的常规提示（默认跟随「截图、标注与贴图」与总开关）。
    case general = "general"
}

/// 全局轻提示的屏幕展示位置。
public enum ToastPosition: String, CaseIterable, Sendable {
    case bottomCenter = "bottomCenter"
    case topCenter = "topCenter"
    case topRight = "topRight"
    case bottomRight = "bottomRight"

    @MainActor
    public var displayName: String {
        switch self {
        case .bottomCenter: return "屏幕底部居中"
        case .topCenter:    return "屏幕顶部居中"
        case .topRight:     return "屏幕右上角"
        case .bottomRight:  return "屏幕右下角"
        }
    }
}

/// 全局轻提示的停留时长节奏。
public enum ToastDurationPreset: String, CaseIterable, Sendable {
    case brief = "brief"
    case standard = "standard"
    case extended = "extended"

    @MainActor
    public var displayName: String {
        switch self {
        case .brief:    return "简短"
        case .standard: return "标准"
        case .extended: return "较长"
        }
    }

    /// 相对默认停留时长的倍率（`.standard` 严格为 1.0，保持既有节奏）。
    public var multiplier: Double {
        switch self {
        case .brief:    return 0.75
        case .standard: return 1.0
        case .extended: return 1.5
        }
    }
}

/// 全局轻提示。同一时刻至多显示一条。
@MainActor
public final class ToastPresenter {

    /// 统一通知展示配置（由 `AppSettings` 持久化并同步）。
    public struct Configuration: Equatable, Sendable {
        public var isEnabled: Bool
        public var position: ToastPosition
        public var durationPreset: ToastDurationPreset
        public var pauseOnHover: Bool
        public var alwaysShowWarningsAndErrors: Bool
        public var alwaysShowActionableToasts: Bool
        public var captureAndEditEnabled: Bool
        public var recordingAndStudioEnabled: Bool
        public var shelfAndSyncEnabled: Bool
        public var updatesAndSystemEnabled: Bool

        public init(
            isEnabled: Bool = true,
            position: ToastPosition = .bottomCenter,
            durationPreset: ToastDurationPreset = .standard,
            pauseOnHover: Bool = true,
            alwaysShowWarningsAndErrors: Bool = true,
            alwaysShowActionableToasts: Bool = true,
            captureAndEditEnabled: Bool = true,
            recordingAndStudioEnabled: Bool = true,
            shelfAndSyncEnabled: Bool = true,
            updatesAndSystemEnabled: Bool = true
        ) {
            self.isEnabled = isEnabled
            self.position = position
            self.durationPreset = durationPreset
            self.pauseOnHover = pauseOnHover
            self.alwaysShowWarningsAndErrors = alwaysShowWarningsAndErrors
            self.alwaysShowActionableToasts = alwaysShowActionableToasts
            self.captureAndEditEnabled = captureAndEditEnabled
            self.recordingAndStudioEnabled = recordingAndStudioEnabled
            self.shelfAndSyncEnabled = shelfAndSyncEnabled
            self.updatesAndSystemEnabled = updatesAndSystemEnabled
        }

        public func isCategoryEnabled(_ category: ToastCategory) -> Bool {
            switch category {
            case .captureAndEdit, .general:
                return captureAndEditEnabled
            case .recordingAndStudio:
                return recordingAndStudioEnabled
            case .shelfAndSync:
                return shelfAndSyncEnabled
            case .updatesAndSystem:
                return updatesAndSystemEnabled
            }
        }
    }

    /// 语义状态类型（决定左侧 SF Symbol 图标与强调色）。
    public enum Tone: Sendable {
        case auto
        case info
        case success
        case warning
        case error

        fileprivate func resolved(for message: String) -> Tone {
            guard self == .auto else { return self }
            let lower = message.lowercased()
            if message.contains("失败") || message.contains("无法") || message.contains("错误") || message.contains("异常")
                || lower.contains("failed") || lower.contains("error") || lower.contains("unable")
                || lower.contains("cannot") || lower.contains("invalid") {
                return .error
            }
            if message.contains("上限") || message.contains("请先") || message.contains("未授权") || message.contains("暂未")
                || lower.contains("limit") || lower.contains("permission") || lower.contains("unauthorized")
                || lower.contains("please ") || lower.contains("not yet") {
                return .warning
            }
            if message.contains("已") || message.contains("成功") || message.contains("完成")
                || lower.contains("updated") || lower.contains("copied") || lower.contains("saved")
                || lower.contains("exported") || lower.contains("success") || lower.contains("completed")
                || lower.contains("enabled") || lower.contains("disabled") {
                return .success
            }
            return .info
        }

        fileprivate var symbolName: String {
            switch self {
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error:   return "xmark.circle.fill"
            case .info, .auto: return "info.circle.fill"
            }
        }

        fileprivate var tintColor: NSColor {
            switch self {
            case .success: return AnShotTheme.success
            case .warning: return AnShotTheme.warning
            case .error:   return AnShotTheme.danger
            case .info, .auto: return AnShotTheme.accent
            }
        }
    }

    /// 统一通知配置（由 `AppSettings` 在启动与每次修改设置时同步）。
    public static var configuration = Configuration()

    /// 全局完成轻提示总开关（兼容既有调用点，读写桥接至 `configuration.isEnabled`）。
    public static var isEnabled: Bool {
        get { configuration.isEnabled }
        set { configuration.isEnabled = newValue }
    }

    /// 判定某条轻提示在给定通知配置下是否应当展示。
    internal static func shouldPresent(
        tone: Tone,
        category: ToastCategory,
        hasAction: Bool,
        force: Bool,
        configuration: Configuration
    ) -> Bool {
        if force {
            return true
        }
        // 错误提示始终作为安全兜底；当开启「静默时仍显示错误与警告」时同时放行警告。
        if tone == .error {
            return true
        }
        if tone == .warning && configuration.alwaysShowWarningsAndErrors {
            return true
        }
        if hasAction && configuration.alwaysShowActionableToasts {
            return true
        }
        guard configuration.isEnabled else {
            return false
        }
        return configuration.isCategoryEnabled(category)
    }

    /// 显示一条提示；已有提示会被替换，计时重新开始。
    public static func show(
        _ message: String,
        on screen: NSScreen? = nil,
        duration: TimeInterval? = nil,
        actionTitle: String? = nil,
        tone: Tone = .auto,
        category: ToastCategory = .general,
        force: Bool = false,
        action: (() -> Void)? = nil
    ) {
        let resolvedTone = tone.resolved(for: message)
        guard shouldPresent(
            tone: resolvedTone,
            category: category,
            hasAction: action != nil,
            force: force,
            configuration: configuration
        ) else {
            return
        }

        // 先拆旧的：旧回调不能在新提示上被触发，旧计时也不能再关新窗口。
        dismissImmediately()

        let targetScreen = screen ?? screenUnderMouse()
        let screenFrame = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let messageFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        let trimmedTitle = actionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usableTitle = (action != nil && trimmedTitle?.isEmpty == false) ? trimmedTitle : nil

        // 标题按钮与「整条可点」都算动作入口，两者的默认停留时长一致。
        let effectiveDuration = resolvedDuration(
            message: message,
            hasAction: action != nil,
            explicitDuration: duration,
            preset: configuration.durationPreset
        )

        let layout = measureLayout(
            message: message,
            messageFont: messageFont,
            actionTitle: usableTitle,
            screenFrame: screenFrame
        )
        let capsuleWidth = layout.capsuleSize.width
        let capsuleHeight = layout.capsuleSize.height
        let textWidth = layout.textSize.width
        let messageHeight = layout.textSize.height
        let buttonSize = layout.buttonSize
        let buttonFont = Self.actionButtonFont
        let iconAreaWidth: CGFloat = iconSize + iconGap

        let origin = resolvedOrigin(
            capsuleSize: layout.capsuleSize,
            screenFrame: screenFrame,
            position: configuration.position
        )

        let capsule = ToastCapsuleView(
            frame: CGRect(x: 0, y: 0, width: capsuleWidth, height: capsuleHeight),
            cornerRadius: layout.isMultiline ? AnShotTheme.toolbarRadius : AnShotTheme.popoverRadius
        )

        let iconView = NSImageView(frame: CGRect(
            x: horizontalPadding - 2,
            y: (capsuleHeight - iconSize) / 2,
            width: iconSize,
            height: iconSize
        ))
        iconView.image = NSImage(systemSymbolName: resolvedTone.symbolName, accessibilityDescription: nil)
        iconView.contentTintColor = resolvedTone.tintColor
        iconView.imageScaling = .scaleProportionallyUpOrDown
        capsule.addSubview(iconView)

        let label = makeMessageLabel(
            message: message,
            font: messageFont,
            isMultiline: layout.isMultiline
        )
        label.frame = CGRect(
            x: horizontalPadding + iconAreaWidth,
            y: ((capsuleHeight - messageHeight) / 2).rounded(),
            width: textWidth,
            height: messageHeight
        )
        capsule.addSubview(label)

        let capsuleHandlesClick = action != nil && usableTitle == nil
        if capsuleHandlesClick, let action {
            capsule.onClick = {
                ToastPresenter.dismissImmediately()
                action()
            }
        }
        capsule.onHoverChanged = { _ in
            // 视图回调只当作额外的采样点：真正的命中仍由合并矩形决定，
            // 避免胶囊与按钮面板交界处两侧回调互相覆盖造成悬停闪烁。
            ToastPresenter.refreshHoverState(at: NSEvent.mouseLocation)
        }

        let panel = ToastPanel(
            contentRect: CGRect(x: origin.x, y: origin.y, width: capsuleWidth, height: capsuleHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        configure(panel)
        panel.hasShadow = true
        panel.ignoresMouseEvents = !capsuleHandlesClick
        panel.alphaValue = 0
        panel.contentView = capsule

        var buttonPanel: ToastButtonPanel?
        if usableTitle != nil, let action {
            let relay = ToastActionRelay {
                ToastPresenter.dismissImmediately()
                action()
            }

            let button = makeActionButton(title: usableTitle ?? "", font: buttonFont, target: relay)
            button.frame = CGRect(origin: .zero, size: buttonSize)
            if let toastButton = button as? ToastActionButton {
                toastButton.onHoverChanged = { _ in
                    // 同上：按钮悬停也只触发一次统一命中判定，不直接改计时。
                    ToastPresenter.refreshHoverState(at: NSEvent.mouseLocation)
                }
            }

            let buttonFrame = CGRect(
                x: capsuleWidth - horizontalPadding - buttonSize.width,
                y: (capsuleHeight - buttonSize.height) / 2,
                width: buttonSize.width,
                height: buttonSize.height
            )
            let panelForButton = ToastButtonPanel(
                contentRect: CGRect(
                    x: origin.x + buttonFrame.minX,
                    y: origin.y + buttonFrame.minY,
                    width: buttonSize.width,
                    height: buttonSize.height
                ),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            configure(panelForButton)
            panelForButton.hasShadow = false
            panelForButton.ignoresMouseEvents = false
            panelForButton.alphaValue = 0
            panelForButton.contentView = button

            buttonPanel = panelForButton
            self.buttonRelay = relay
        }

        self.panel = panel
        self.buttonPanel = buttonPanel
        self.activeDuration = effectiveDuration
        self.toastGeneration &+= 1
        let currentGen = self.toastGeneration

        panel.orderFrontRegardless()
        buttonPanel?.orderFrontRegardless()

        // 155ms 纯 GPU 轻盈托起浮现（自动适配减弱动态效果）。
        AnShotMotion.animateSurfacePresent(
            panel,
            fromScale: 0.96,
            offsetY: 6,
            anchorRatioX: 0.5,
            anchorRatioY: 0.0,
            duration: 0.155
        )
        if let buttonPanel {
            AnShotMotion.animateSurfacePresent(
                buttonPanel,
                fromScale: 0.96,
                offsetY: 6,
                anchorRatioX: 0.5,
                anchorRatioY: 0.0,
                duration: 0.155
            )
        }

        scheduleAutoDismiss(after: effectiveDuration, generation: currentGen)

        // 视图 tracking area 在 `ignoresMouseEvents` 的窗口上收不到事件，
        // 悬停暂停统一由合并矩形命中驱动；仅在开启「悬停暂停」时安装监听，避免多余事件开销。
        if configuration.pauseOnHover {
            installMouseMonitors()
            refreshHoverState(at: NSEvent.mouseLocation)
        }
    }

    /// 淡出并关闭当前提示（退场 110ms 比入场更干脆，尊重减弱动态效果）。
    public static func dismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        // 淡出期间不再响应悬停：监听立即成对移除，避免整个淡出阶段继续收事件。
        removeMouseMonitors()
        guard let currentPanel = panel else { return }
        let currentButton = buttonPanel
        let expectedGen = toastGeneration

        if let currentButton {
            AnShotMotion.animateSurfaceDismiss(
                currentButton,
                toScale: 0.965,
                offsetY: 4,
                anchorRatioX: 0.5,
                anchorRatioY: 0.0,
                duration: 0.11
            ) {
                guard ToastPresenter.toastGeneration == expectedGen else { return }
                currentButton.orderOut(nil)
            }
        }
        AnShotMotion.animateSurfaceDismiss(
            currentPanel,
            toScale: 0.965,
            offsetY: 4,
            anchorRatioX: 0.5,
            anchorRatioY: 0.0,
            duration: 0.11
        ) {
            guard ToastPresenter.toastGeneration == expectedGen else { return }
            ToastPresenter.dismissImmediately()
        }
    }

    /// 立即同步关闭（供切换新消息、点击动作或测试清理使用）。
    public static func dismissImmediately() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        // 新提示接管、动作点击、淡出收尾都会走到这里：监听必须在这里成对移除，
        // 否则每次展示都会遗留一对全局监听。`removeMouseMonitors` 重复调用安全。
        removeMouseMonitors()
        panel?.orderOut(nil)
        buttonPanel?.orderOut(nil)
        panel = nil
        buttonPanel = nil
        buttonRelay = nil
        activeDuration = 0
    }

    private static func scheduleAutoDismiss(after duration: TimeInterval, generation: UInt64) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard duration > 0 else { return }
        let timer = Timer(timeInterval: duration, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard ToastPresenter.toastGeneration == generation else { return }
                ToastPresenter.dismiss()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dismissTimer = timer
    }

    // MARK: - 悬停暂停

    /// 悬停状态翻转时调整计时。
    ///
    /// 进入提示区域立即冻结自动关闭；离开后按原时长的 60% 重新倒计时，
    /// 既不会「刚挪开就消失」，也不会让提示无限滞留。用状态守卫保证
    /// 同一次悬停只生效一次，多个触发源重复上报不会把计时反复重置。
    private static func handleHoverChanged(_ hovered: Bool) {
        guard configuration.pauseOnHover else { return }
        guard hovered != isHoveringToast else { return }
        isHoveringToast = hovered
        if hovered {
            dismissTimer?.invalidate()
            dismissTimer = nil
        } else if activeDuration > 0 {
            scheduleAutoDismiss(after: max(0.8, activeDuration * 0.6), generation: toastGeneration)
        }
    }

    /// 用当前可见窗口的合并矩形刷新悬停状态。
    ///
    /// 所有触发源（本地/全局鼠标监听、胶囊与按钮的 tracking area）都汇到这里，
    /// 命中判定只认几何矩形，交界处不会出现两路回调互相覆盖的悬停闪烁。
    private static func refreshHoverState(at point: NSPoint) {
        guard let panel else {
            handleHoverChanged(false)
            return
        }
        var frames = [panel.frame]
        if let buttonPanel {
            frames.append(buttonPanel.frame)
        }
        handleHoverChanged(isPointInsideToastRegions(point, frames: frames))
    }

    /// 安装鼠标移动监听。仅在提示展示期间存在，关闭时必须成对移除。
    private static func installMouseMonitors() {
        // 防御性清理：绝不允许两个 token 并存，否则漏掉一次 removeMonitor。
        removeMouseMonitors()

        // 本地监听：事件先经过本应用（例如提示覆盖在 AnShot 自己的窗口上时）。
        // AppKit 的本地监听在 `sendEvent:` 派发链上同步回调，必然位于主线程。
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
            MainActor.assumeIsolated {
                ToastPresenter.refreshHoverState(at: NSEvent.mouseLocation)
            }
            return event
        }

        // 全局监听：其它应用处在前台时本应用收不到 `.mouseMoved`，只有全局
        // 监听才能感知指针移入/移出。回调线程不保证，统一切回主 actor 再判定；
        // 切回后重新读取指针位置，避免多个 Task 乱序执行时用旧坐标覆盖新状态。
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { _ in
            Task { @MainActor in
                ToastPresenter.refreshHoverState(at: NSEvent.mouseLocation)
            }
        }
    }

    /// 成对移除监听并复位悬停状态；重复调用安全。
    private static func removeMouseMonitors() {
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        isHoveringToast = false
    }

    // MARK: - 静态状态

    private static var panel: ToastPanel?
    private static var buttonPanel: ToastButtonPanel?
    private static var dismissTimer: Timer?
    private static var buttonRelay: ToastActionRelay?
    private static var activeDuration: TimeInterval = 0
    private static var toastGeneration: UInt64 = 0

    /// 悬停暂停监听 token：本地（事件先经过本应用）与全局（其它应用在前台）各一份。
    private static var localMouseMonitor: Any?
    private static var globalMouseMonitor: Any?

    /// 鼠标是否悬停在当前提示的可交互区域内（由合并矩形命中得出）。
    private static var isHoveringToast = false

    private static let actionButtonFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let toastLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)

    /// 供生产展示与单元测试共用的精确排版度量结果。
    struct MeasuredLayout {
        let capsuleSize: CGSize
        let textSize: CGSize
        let buttonSize: CGSize
        let isMultiline: Bool
    }

    /// 通过真实 `NSTextFieldCell` 测量文本宽高（天然计入 AppKit 单元格左右内边距），
    /// 彻底杜绝单行中文（如「已复制到剪贴板」）因少算 4pt cell padding 被折行裁断成「已复制到」。
    static func measureLayout(
        message: String,
        messageFont: NSFont = NSFont.systemFont(ofSize: 13, weight: .medium),
        actionTitle: String?,
        screenFrame: CGRect
    ) -> MeasuredLayout {
        let buttonTitleSize = actionTitle.map {
            ($0 as NSString).size(withAttributes: [.font: actionButtonFont])
        } ?? .zero
        let buttonSize = CGSize(
            width: ceil(buttonTitleSize.width) + buttonHorizontalPadding * 2 + 2,
            height: ceil(buttonTitleSize.height) + buttonVerticalPadding * 2
        )
        let buttonAreaWidth = actionTitle == nil ? 0 : buttonGap + buttonSize.width
        let iconAreaWidth: CGFloat = iconSize + iconGap

        let maxCapsuleWidth = max(minimumAvailableWidth, screenFrame.width - screenInset * 2)
        let maxTextWidth = max(1, min(maximumTextWidth, maxCapsuleWidth - horizontalPadding * 2 - iconAreaWidth - buttonAreaWidth))

        let hasExplicitNewline = message.contains("\n")
        // 1. 先按单行标签实测自然宽度（含 NSTextFieldCell 自身左右 padding）。
        let singleProbe = NSTextField(labelWithString: message)
        singleProbe.font = messageFont
        let naturalSingleSize = singleProbe.cell?.cellSize(
            forBounds: CGRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 140)
        ) ?? singleProbe.fittingSize
        let naturalSingleWidth = ceil(naturalSingleSize.width) + 4
        let singleLineHeight = ceil(naturalSingleSize.height)

        let textWidth: CGFloat
        let messageHeight: CGFloat
        let isMultiline: Bool

        if !hasExplicitNewline && naturalSingleWidth <= maxTextWidth {
            textWidth = max(1, naturalSingleWidth)
            messageHeight = singleLineHeight
            isMultiline = false
        } else {
            let multiProbe = makeMessageLabel(message: message, font: messageFont, isMultiline: true)
            let wrappedSize = multiProbe.cell?.cellSize(
                forBounds: CGRect(x: 0, y: 0, width: maxTextWidth, height: 200)
            ) ?? CGSize(width: maxTextWidth, height: singleLineHeight * 2)
            textWidth = max(1, min(maxTextWidth, ceil(wrappedSize.width) + 4))
            messageHeight = max(singleLineHeight, ceil(wrappedSize.height) + 2)
            isMultiline = messageHeight > singleLineHeight * 1.35 || hasExplicitNewline
        }

        let capsuleHeight = max(minimumCapsuleHeight, messageHeight + verticalPadding * 2)
        let capsuleWidth = horizontalPadding * 2 + iconAreaWidth + textWidth + buttonAreaWidth
        return MeasuredLayout(
            capsuleSize: CGSize(width: capsuleWidth, height: capsuleHeight),
            textSize: CGSize(width: textWidth, height: messageHeight),
            buttonSize: buttonSize,
            isMultiline: isMultiline
        )
    }

    /// 纯几何命中：判断点是否落在任一提示区域。
    ///
    /// `inset` 取负值会让 `NSRect.insetBy` 向外扩展。默认外扩 2pt，用来抹平
    /// 胶囊窗口与按钮窗口之间 1–2pt 的接缝——鼠标扫过缝隙时悬停状态不应
    /// 闪断，否则自动关闭计时会被反复重置。
    internal static func isPointInsideToastRegions(
        _ point: NSPoint,
        frames: [NSRect],
        inset: CGFloat = -2
    ) -> Bool {
        frames.contains { $0.insetBy(dx: inset, dy: inset).contains(point) }
    }

    /// 解析实际停留时长（秒）。
    ///
    /// 优先级：显式传参 > 带动作（标题按钮或整条可点）> 长文案 > 普通短提示。
    /// 显式值夹到 0.5 秒下限，避免误传极小值导致提示一闪而过。
    internal static func resolvedDuration(
        message: String,
        hasAction: Bool,
        explicitDuration: TimeInterval?,
        preset: ToastDurationPreset = .standard
    ) -> TimeInterval {
        if let explicitDuration {
            return max(0.5, explicitDuration)
        }
        let base: TimeInterval
        if hasAction {
            base = 6.0
        } else if message.count >= 22 {
            base = 3.2
        } else {
            base = 2.0
        }
        if preset == .standard {
            return base
        }
        return max(1.2, (base * preset.multiplier * 10).rounded() / 10)
    }

    /// 按屏幕可视区域与位置偏好计算气泡左下角坐标，始终夹在屏幕安全边距内。
    internal static func resolvedOrigin(
        capsuleSize: CGSize,
        screenFrame: CGRect,
        position: ToastPosition
    ) -> CGPoint {
        let minX = screenFrame.minX + screenInset
        let maxX = max(minX, screenFrame.maxX - screenInset - capsuleSize.width)
        let minY = screenFrame.minY + cornerEdgeInset
        let maxY = max(minY, screenFrame.maxY - topInset - capsuleSize.height)

        let rawX: CGFloat
        let rawY: CGFloat
        switch position {
        case .bottomCenter:
            rawX = screenFrame.midX - capsuleSize.width / 2
            rawY = screenFrame.minY + bottomInset
        case .topCenter:
            rawX = screenFrame.midX - capsuleSize.width / 2
            rawY = screenFrame.maxY - topInset - capsuleSize.height
        case .topRight:
            rawX = screenFrame.maxX - cornerEdgeInset - capsuleSize.width
            rawY = screenFrame.maxY - topInset - capsuleSize.height
        case .bottomRight:
            rawX = screenFrame.maxX - cornerEdgeInset - capsuleSize.width
            rawY = screenFrame.minY + cornerEdgeInset
        }

        return CGPoint(
            x: min(maxX, max(minX, rawX.rounded())),
            y: min(maxY, max(minY, rawY.rounded()))
        )
    }

    /// 供测试校验当前活跃轻提示是否可见及窗口坐标。
    internal static var isVisibleForTesting: Bool {
        panel != nil
    }

    internal static var activePanelFrameForTesting: NSRect? {
        panel?.frame
    }

    /// 供测试校验当前活跃轻提示是否使用原生真毛玻璃容器。
    internal static var usesGlassSurfaceForTesting: Bool {
        (panel?.contentView as? AnShotGlassSurfaceView)?.hasRealBackdropBlurForTesting == true
    }

    private static func makeMessageLabel(message: String, font: NSFont, isMultiline: Bool) -> NSTextField {
        let label: NSTextField
        if isMultiline {
            label = NSTextField(wrappingLabelWithString: message)
            label.usesSingleLineMode = false
            label.lineBreakMode = .byWordWrapping
            label.maximumNumberOfLines = 4
        } else {
            label = NSTextField(labelWithString: message)
            label.usesSingleLineMode = true
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
        }
        label.font = font
        label.textColor = .labelColor
        label.alignment = .left
        label.isSelectable = false
        return label
    }
    private static let bottomInset: CGFloat = 72
    private static let topInset: CGFloat = 24
    private static let cornerEdgeInset: CGFloat = 24
    private static let horizontalPadding: CGFloat = 16
    private static let verticalPadding: CGFloat = 10
    private static let iconSize: CGFloat = 15
    private static let iconGap: CGFloat = 8
    private static let maximumTextWidth: CGFloat = 420
    private static let screenInset: CGFloat = 24
    private static let minimumCapsuleHeight: CGFloat = 36
    private static let minimumAvailableWidth: CGFloat = 120
    private static let buttonGap: CGFloat = 14
    private static let buttonHorizontalPadding: CGFloat = 10
    private static let buttonVerticalPadding: CGFloat = 4

    /// 纯静态类型，不提供实例。
    private init() {}

    // MARK: - 内部实现

    /// 默认屏幕：鼠标所在的屏。多显示器下用户刚操作的就是这块屏。
    private static func screenUnderMouse() -> NSScreen? {
        let location = NSEvent.mouseLocation
        if let hovered = NSScreen.screens.first(where: { $0.frame.contains(location) }) {
            return hovered
        }
        // 鼠标恰好在屏幕之间的缝隙：退回 `NSScreen.main`（当前活动窗口所在屏），
        // 再不行取第一块屏。
        return NSScreen.main ?? NSScreen.screens.first
    }

    /// 两个窗口共用的配置：非激活、悬浮于覆盖层之上、不可被屏幕捕获。
    private static func configure(_ window: NSPanel) {
        window.level = toastLevel
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        // 系统默认的出现动画有可见延迟，提示要「立刻看见」。
        window.animationBehavior = .none
        window.isMovable = false
        window.isMovableByWindowBackground = false
        // 全空间可见、不参与 Exposé 的空间变换、不进入 Cmd+Tab/窗口循环。
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // 提示不该出现在用户下一张截图或别人的录屏里。
        window.sharingType = .none
    }

    private static func makeActionButton(title: String, font: NSFont, target: ToastActionRelay) -> NSButton {
        let button = ToastActionButton(title: title, font: font, target: target, action: #selector(ToastActionRelay.fire))
        return button
    }
}

// MARK: - 窗口与视图

/// 胶囊窗口：不可成为 key/main，否则点击按钮时会把提示变成焦点窗口。
private final class ToastPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 动作按钮窗口：只覆盖按钮那一小块，是「有 action 时仅按钮可点」的载体。
private final class ToastButtonPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 轻提示原生真毛玻璃容器（01 精修版，跟随系统浅/深外观）。
/// 整块可点只在「有回调但没有按钮标题」的兜底路径下启用。
private final class ToastCapsuleView: AnShotGlassSurfaceView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard onClick != nil, bounds.contains(point) else { return nil }
        return self
    }
}

private final class ToastActionButton: NSButton {
    var onHoverChanged: (@MainActor (Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    private let labelFont: NSFont
    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    init(title: String, font: NSFont, target: AnyObject?, action: Selector?) {
        self.labelFont = font
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        setButtonType(.momentaryChange)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        onHoverChanged?(false)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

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
            .font: labelFont,
            .foregroundColor: palette.primaryInk,
        ])
        let size = attr.size()
        attr.draw(at: CGPoint(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2
        ))
    }
}

/// 按钮的 target。`NSControl` 不持有 target，实例由 `ToastPresenter` 静态持有。
@MainActor
private final class ToastActionRelay: NSObject {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @objc func fire() {
        // 回调里会 dismiss()，而 dismiss 会清空静态引用（本对象唯一的强引用）。
        // 显式延长生命周期，避免方法还没返回对象就被释放。
        withExtendedLifetime(self) {
            handler()
        }
    }
}
