//
//  SettingsWindowController.swift
//  AnShotUI
//
//  设置窗口。单窗格，两张卡片（快捷键 / 保存位置）。
//
//  ── 视觉结构 ──────────────────────────────────────────────────
//
//      页头（图标块 + 标题 + 一句说明）
//      ┌─ 卡片：截图快捷键 ────────────────────┐
//      │ 开始截图   [⌃][1]          恢复默认    │
//      └──────────────────────────────────────┘
//      ┌─ 卡片：保存位置 ──────────────────────┐
//      │ [每次询问] [保存到文件夹]              │
//      │ ┌ 文件夹内嵌面 ─────────────────────┐ │
//      │ │ 📁 Screenshots       [更改…][访达] │ │
//      │ └───────────────────────────────────┘ │
//      └──────────────────────────────────────┘
//
//  两列「标签右对齐 + 控件左对齐」的表格式布局已经被放弃：
//  它在只有两个设置项时是合适的，但无法表达分组、层级与状态。
//  卡片结构把「哪些控件属于同一件事」直接画出来。
//
//  ── 为什么不引入 SwiftUI ──────────────────────────────────────
//
//  这个窗口需要的东西（圆角卡片、键帽、内嵌面）都是几十行自绘，
//  而引入 SwiftUI 意味着两套布局体系、两套调试方式，以及与
//  现有 AppKit 覆盖层不一致的观感。框架选择不改变上面那张图的复杂度。
//
//  ── 没有「保存 / 取消」按钮 ───────────────────────────────────
//
//  HIG 明确要求设置窗口 modeless、改动立即生效；
//  「先改一堆再点确定」在 macOS 上是不被期望的交互。
//

import AppKit
import ApplicationServices
import AnShotCapture
import AnShotCore
import UniformTypeIdentifiers

private let logger = AnShotLog.settings
// MARK: - 快捷键宿主协议

/// 设置窗口向应用层请求快捷键变更的接口。
///
/// 为什么不让设置窗口直接持有 `GlobalHotKey`：
/// 热键的所有权与生命周期属于应用层（`AppDelegate`）——它要负责菜单栏状态、
/// 注册失败提示、以及应用退出时的清理。设置窗口只是一个**编辑器**，
/// 不应成为第二个所有者，否则「谁该在什么时候注销」会立刻变得含糊。
///
/// 本协议把「尝试注册」建模成一次可失败的操作而不是一次赋值，
/// 因为 Carbon 的注册本来就可能失败（组合被占用返回 -9878）。
@MainActor
protocol ShortcutHosting: AnyObject {

    /// 尝试把截图快捷键换成新的。
    ///
    /// - Returns: 成功返回 `nil`；失败返回**面向用户的中文原因**。
    ///   失败时旧快捷键必须仍然有效——调用方依赖这一点来保证
    ///   「用户改坏了也不会丢掉热键」。
    func applyCaptureShortcut(_ shortcut: Shortcut) -> String?

    /// 让出全局热键，供录制控件接收按键。
    ///
    /// - Returns: 是否成功让出。返回 `false` 时录制不应开始。
    @discardableResult
    func suspendCaptureShortcut() -> Bool

    /// 恢复之前让出的全局热键。重复调用安全。
    ///
    /// - Returns: 成功返回 `nil`；失败返回原因。
    ///   失败意味着**用户的热键没装回去**，调用方必须把它告诉用户，
    ///   不能只写日志——那是静默丢失热键。
    func resumeCaptureShortcut() -> String?

    /// 尝试把「隐藏/显示全部固定截图」的热键换成新的。
    ///
    /// 与 `applyCaptureShortcut` 同一条事务纪律：**注册成功才写设置**，
    /// 失败时旧热键必须仍然有效，并返回面向用户的原因。
    ///
    /// 这个热键不参与录制的让出/恢复（见 `AppDelegate.applyPinToggleShortcut`）。
    func applyPinToggleShortcut(_ shortcut: Shortcut) -> String?

    /// 让出 Pin 切换热键，供设置里的录制控件接收按键。
    ///
    /// 与 `suspendCaptureShortcut` 是同一件事，只是对象不同：
    /// 不让出的话，用户按当前组合会被 Carbon 截获并真的收起一次固定截图，
    /// 录制控件一个事件都收不到。
    @discardableResult
    func suspendPinToggleShortcut() -> Bool

    /// 恢复之前让出的 Pin 切换热键。重复调用安全。
    func resumePinToggleShortcut() -> String?

    /// 尝试把某个全局动作换成新的组合。
    ///
    /// 录制 / 长截图 / OCR 与截图、Pin 走同一条事务纪律：
    /// 注册成功才写设置，失败时旧热键仍有效并返回原因。
    func applyGlobalShortcut(_ shortcut: Shortcut, for action: GlobalShortcutAction) -> String?

    /// 让出某个全局动作的热键，供设置里的录制控件接收按键。
    @discardableResult
    func suspendGlobalShortcut(for action: GlobalShortcutAction) -> Bool

    /// 恢复之前让出的全局动作热键。重复调用安全。
    func resumeGlobalShortcut(for action: GlobalShortcutAction) -> String?

    /// 清空并解绑某个全局动作的热键（反注册系统热键并持久化未绑定标记）。
    func clearGlobalShortcut(for action: GlobalShortcutAction)
}

extension ShortcutHosting {
    /// 默认实现让只为测试提供 capture/pin 的宿主无需一次实现全部动作。
    func applyGlobalShortcut(_ shortcut: Shortcut, for action: GlobalShortcutAction) -> String? {
        "当前环境不支持修改这个快捷键。"
    }

    @discardableResult
    func suspendGlobalShortcut(for action: GlobalShortcutAction) -> Bool { true }

    func resumeGlobalShortcut(for action: GlobalShortcutAction) -> String? { nil }

    func clearGlobalShortcut(for action: GlobalShortcutAction) {}
}

// MARK: - 设置窗口控制器

/// 设置窗口控制器。
///
/// 可见性为 internal：它只由本模块内的 `AppDelegate` 使用。
@MainActor
final class SettingsWindowController: NSWindowController {

    /// 窗口位置自动保存名（v2：升级至 860×680 黄金比例，避免旧版 800×620 缓存尺寸压住新比例）。
    ///
    /// HIG 要求「首次居中显示，此后恢复上次位置」。`NSWindow` 的 autosave
    /// 就是干这个的，不需要自己往 UserDefaults 里写坐标。
    private static let frameAutosaveName = "anShotSettingsWindow.v2"

    private let settings: AppSettings
    private weak var shortcutHost: ShortcutHosting?
    private let contentController: SettingsViewController

    /// 窗口已关闭时调用。宿主（`AppDelegate`）在此释放本控制器。
    ///
    /// 本应用是菜单栏辅助程序，「空闲期零窗口」是既定约束，
    /// 因此不能在 AppDelegate 里永久持有这个对象。
    var onClose: (() -> Void)?

    /// 「重置 TCC 自愈」成功后选择「打开系统设置并重启」时调用。
    ///
    /// 由 `AppDelegate` 注入，与菜单里的「重启 anShot」走同一条 `relaunch()` 路径：
    /// 重启必须在旧进程完全退出后由独立 shell 拉起新实例，绝不能让两个实例重叠。
    var onRelaunch: (() -> Void)?

    /// 「全部恢复默认」二次确认的测试注入点。
    ///
    /// 为 `nil` 时走真实 `NSAlert`；测试注入闭包后可以确定性地验证
    /// 「用户取消时绝不覆盖任何自定义快捷键」。
    var confirmResetShortcutsOverride: (() -> Bool)? {
        get { contentController.confirmResetShortcutsOverride }
        set { contentController.confirmResetShortcutsOverride = newValue }
    }

    /// 应用重新激活通知的注册令牌。
    ///
    /// `nonisolated(unsafe)`：`deinit` 是 nonisolated 的，需要在其中注销监听；
    /// 这里只做「移除通知」这一件事，不访问其它隔离状态。
    nonisolated(unsafe) private var didBecomeActiveObserver: NSObjectProtocol?
    nonisolated(unsafe) private var topDockShelfStateObserver: NSObjectProtocol?
    nonisolated(unsafe) private var shelfSyncStateObserver: NSObjectProtocol?

    init(
        settings: AppSettings,
        shortcutHost: ShortcutHosting,
        pinCountProvider: (() -> Int)? = nil,
        shelfStoreProvider: (() -> ClipboardHistoryStore?)? = nil,
        shelfSyncServiceProvider: (() -> ShelfSyncService?)? = nil
    ) {
        self.settings = settings
        self.shortcutHost = shortcutHost
        self.contentController = SettingsViewController(
            settings: settings,
            shortcutHost: shortcutHost,
            pinCountProvider: pinCountProvider,
            shelfStoreProvider: shelfStoreProvider,
            shelfSyncServiceProvider: shelfSyncServiceProvider
        )

        let window = NSWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SettingsTheme.windowWidth,
                height: SettingsTheme.windowHeight
            ),
            // 一体化全高内容窗（初始 860×680，最小 740×560）：左侧毛玻璃直通红绿灯区，消除多余大额头标题栏。
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L("settings.windowTitle", fallback: "anShot 设置")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.minSize = AnShotTheme.windowMinSize
        window.contentViewController = contentController

        // 让 Autosave 生效必须关掉这个：默认 true 时窗口关闭即释放，
        // 下次打开会重新 alloc，位置恢复就成了「有时好有时坏」。
        // 位置本身由 autosaveName 记忆，不依赖这个对象存活。
        window.isReleasedWhenClosed = false

        // 明确禁止「失焦即隐藏」。
        //
        // 本应用是 LSUIElement（无 Dock 图标）的常驻程序，设置窗口是用户主动
        // 打开来改配置的；«切到别处看一眼再切回来»是最常见的用法，
        // 失焦就消失会让它根本没法用。`NSWindow` 的默认值是 false，
        // 这里写出来是因为它一旦为 true，症状是「窗口莫名不见」而没有任何报错。
        window.hidesOnDeactivate = false

        super.init(window: window)

        // 内容控制器是私有类型：把宿主注入的重启动作与测试确认注入点转发给它。
        contentController.onRelaunch = { [weak self] in
            self?.onRelaunch?()
        }

        // 用户从系统设置授权后切回本应用时，权限徽章必须立即反映最新授权。
        // 只监听 `windowDidBecomeKey` 不够：多窗口并存（如欢迎页、OCR 面板）时
        // 设置窗口未必重新成为 key，但应用确实已被激活。
        didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.contentController.refreshPermissionStatusLabels()
                self?.contentController.refreshShelfStorageSummaryIfLoaded()
                self?.contentController.refreshSyncPageIfLoaded()
            }
        }
        topDockShelfStateObserver = NotificationCenter.default.addObserver(
            forName: AppDelegate.topDockShelfDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.contentController.refreshShelfStorageSummaryIfLoaded()
            }
        }
        shelfSyncStateObserver = NotificationCenter.default.addObserver(
            forName: AppDelegate.shelfSyncStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.contentController.refreshSyncPageIfLoaded()
            }
        }

        // 顺序有讲究：必须先 setFrameUsingName 再 setFrameAutosaveName。
        // 反过来的话，autosave 会先把当前（零）位置写进去，把上次的覆盖掉。
        if window.setFrameUsingName(Self.frameAutosaveName) {
            // 若旧版保存的 frame 小于新版最小尺寸，抬升至合法最小宽高防止内容挤压。
            var frame = window.frame
            if frame.width < AnShotTheme.windowMinSize.width || frame.height < AnShotTheme.windowMinSize.height {
                let topEdge = frame.maxY
                frame.size.width = max(frame.width, SettingsTheme.windowWidth)
                frame.size.height = max(frame.height, SettingsTheme.windowHeight)
                frame.origin.y = topEdge - frame.height
                window.setFrame(frame, display: false)
            }
        } else {
            window.center()
        }
        window.setFrameAutosaveName(Self.frameAutosaveName)

        // 关闭按钮与 ⌘W 都走这里：结束时如果录制还开着，必须收尾，
        // 否则热键会一直处于「已让出」状态，用户的热键就消失了。
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    deinit {
        // 注销进程级激活通知：设置窗口会被反复创建/释放，
        // 不清理的话通知中心会一直持有指向已释放页面的闭包。
        if let didBecomeActiveObserver {
            NotificationCenter.default.removeObserver(didBecomeActiveObserver)
        }
        if let topDockShelfStateObserver {
            NotificationCenter.default.removeObserver(topDockShelfStateObserver)
        }
        if let shelfSyncStateObserver {
            NotificationCenter.default.removeObserver(shelfSyncStateObserver)
        }
    }

    #if DEBUG
    /// 暴露跨分类搜索接口供测试验证过滤与页跳转。
    func applySearchForTesting(_ query: String) {
        contentController.applySearchQuery(query)
    }

    /// 返回当前搜索后侧边栏可见的分类页列表（测试用）。
    var visibleSidebarPagesForTesting: [SettingsPage] {
        contentController.visibleSidebarPages
    }

    var currentPageForTesting: SettingsPage {
        contentController.currentPage
    }

    func simulateSyncToggleForTesting(enabled: Bool) {
        contentController.simulateSyncToggleForTesting(enabled: enabled)
    }

    func simulateSyncModeSelectForTesting(_ mode: ShelfSyncMode) {
        contentController.simulateSyncModeSelectForTesting(mode)
    }

    var isSyncToggleOnForTesting: Bool {
        contentController.isSyncToggleOnForTesting
    }

    var selectedSyncModeIndexForTesting: Int {
        contentController.selectedSyncModeIndexForTesting
    }

    var isSyncLANGuideVisibleForTesting: Bool {
        contentController.isSyncLANGuideVisibleForTesting
    }

    var isSyncSelfHostedGuideVisibleForTesting: Bool {
        contentController.isSyncSelfHostedGuideVisibleForTesting
    }

    var isDetailSheetPresentedForTesting: Bool {
        contentController.isDetailSheetPresentedForTesting
    }

    @discardableResult
    func presentSyncQRPreviewForTesting(selfHosted: Bool) -> Bool {
        contentController.presentSyncQRPreviewForTesting(selfHosted: selfHosted)
    }

    @discardableResult
    func importSyncPairingStringForTesting(_ raw: String) -> Bool {
        contentController.importSyncPairingStringForTesting(raw)
    }

    func showFeedbackBubbleForTesting(
        _ message: String,
        style: SettingsFeedbackBubbleView.Style = .info
    ) {
        contentController.presentFeedbackForTesting(message, style: style)
    }

    var isFeedbackBubblePresentedForTesting: Bool {
        contentController.isFeedbackBubblePresentedForTesting
    }

    var feedbackBubbleMessageForTesting: String {
        contentController.feedbackBubbleMessageForTesting
    }

    func triggerNotificationPreviewForTesting() {
        contentController.triggerNotificationPreviewForTesting()
    }

    /// 把界面重新同步到当前设置（测试用）。
    func reloadFromSettings() {
        contentController.reloadFromSettings()
    }

    /// 当前显示的页（测试断言用）。
    var currentPageForDiagnostics: SettingsPage {
        contentController.currentPage
    }

    /// 切到某一页（测试用）。
    func showPageForDiagnostics(_ page: SettingsPage) {
        contentController.showPageForDiagnostics(page)
    }

    /// 供测试直接触发「全部恢复默认」的完整流程（含确认门禁）。
    func resetAllIntentShortcutsForTesting() {
        contentController.resetAllIntentShortcutsForTesting()
    }
    #endif

    // MARK: 显示

    /// 把设置窗口带到前台，并可先切到指定分页。
    ///
    /// 必须先让视图完成加载再切页：`showPage` 依赖 `loadView` 里构建好的页面容器，
    /// 窗口尚未显示就切页会命中「页面尚未构建」的早退分支。
    /// 通过访问 `.view` 触发加载（`loadViewIfNeeded()` 需要 macOS 14，本包最低 13）。
    func present(page: SettingsPage?) {
        guard window != nil else { return }
        _ = contentController.view
        if let page {
            contentController.selectPage(page)
        }
        show()
    }

    /// 打开设置窗口。重复调用只把已有窗口带到前台，**不**创建第二个。
    func show() {
        guard let window else { return }

        // 通过前台激活策略协调器保持 `.regular`，支持多窗口并存时 `⌘Tab` 切回。
        ForegroundPolicyCoordinator.acquire("settings")

        // 默认不是活跃应用，不主动激活的话窗口会出现在后台，
        // 用户看不到却以为「点了没反应」。
        // `SessionExporter.saveWithPanel` 出于同样的理由做同样的事。
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// 恢复菜单栏程序形态（由协调器在所有独立窗口关闭后统一切换）。
    func restoreAccessoryPolicy() {
        ForegroundPolicyCoordinator.release("settings")
    }

    // MARK: 权限文案

    /// 麦克风权限四态 → 面向用户的精确徽章文案。
    ///
    /// 关键修复：`.denied` 不再笼统显示成「按需」——被拒绝后系统不再弹窗，
    /// 写成「按需」会让用户以为下次录屏时系统还会再询问，结果一直等不到。
    static func microphonePermissionText(for status: MicrophonePermission.Status) -> String {
        switch status {
        case .granted:       return "已授权"
        case .notDetermined: return "未询问（录屏含麦克风时询问）"
        case .denied:        return "已拒绝（需在系统设置开启）"
        case .restricted:    return "受系统限制"
        }
    }

    // MARK: 敏感剪贴板

    /// 保密类型标记：告知剪贴板管理器「这条内容含敏感信息」。
    static let concealedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    /// 临时类型标记：告知剪贴板管理器「这条内容只应短暂存在，不要持久化/同步」。
    static let transientPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// 把访问令牌等敏感文本写入剪贴板，并附加保密 / 临时类型标记与自动清理。
    ///
    /// 为什么要类型标记：第三方剪贴板历史工具遵循 nspasteboard.org 约定，
    /// 看到 `org.nspasteboard.ConcealedType` 或 `TransientType` 就不会记录、
    /// 也不会通过 iCloud 等通道跨设备同步——否则 MCP 访问令牌会被复制到用户
    /// 完全没预期的地方。
    ///
    /// 自动清理只清自己的内容：调度时记下 `changeCount`，到期时若已被别的
    /// 内容覆写就绝不清空，避免误删用户之后复制的东西。
    ///
    /// - Parameters:
    ///   - secret: 要写入的敏感文本。
    ///   - seconds: 自动清理延迟；传 `0`（或负数）表示不调度清理，供单元测试检查类型标记。
    ///   - pasteboard: 目标剪贴板。默认系统剪贴板，测试可注入私有命名剪贴板，
    ///     不覆盖用户真实剪贴板内容。
    static func copySecretToPasteboard(
        _ secret: String,
        autoClearAfter seconds: TimeInterval = 60,
        in pasteboard: NSPasteboard = .general
    ) {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(secret, forType: .string)
        // 两个标记都以空 Data 写入：约定只关心类型是否存在，不关心载荷。
        item.setData(Data(), forType: concealedPasteboardType)
        item.setData(Data(), forType: transientPasteboardType)
        _ = pasteboard.writeObjects([item])

        guard seconds > 0 else { return }
        let expectedChangeCount = pasteboard.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            // 期间用户复制了别的内容 → changeCount 变化，绝不能清掉新内容。
            guard pasteboard.changeCount == expectedChangeCount else { return }
            pasteboard.clearContents()
        }
    }

    /// 读取随包内置（或开发源码树）的精简版 `anshot-screenshot/SKILL.md` 单源文本。
    static func loadBundledAgentSkillMarkdown() -> String? {
        let fm = FileManager.default
        if let res = Bundle.main.resourceURL {
            for rel in ["skills/anshot-screenshot/SKILL.md", "anshot-screenshot/SKILL.md"] {
                let candidate = res.appendingPathComponent(rel)
                if fm.fileExists(atPath: candidate.path),
                   let text = try? String(contentsOf: candidate, encoding: .utf8),
                   !text.isEmpty
                {
                    return text
                }
            }
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AnShotUI
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // AnShotUI
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let devURL = repoRoot.appendingPathComponent("skills/anshot-screenshot/SKILL.md")
        if let text = try? String(contentsOf: devURL, encoding: .utf8), !text.isEmpty {
            return text
        }
        return nil
    }
}

// MARK: - 窗口代理

extension SettingsWindowController: NSWindowDelegate {

    public func windowDidBecomeKey(_ notification: Notification) {
        // 从系统设置修改登录项后切回窗口，立即同步 SMAppService 最新状态。
        contentController.refreshLaunchAtLoginStateFromSystem()
        // 从系统设置授权后切回窗口：三行权限徽章与麦克风按钮文案立即刷新，
        // 不让用户对着过期状态再点一次「刷新状态」。
        contentController.refreshPermissionStatusLabels()
    }

    public func windowDidResignKey(_ notification: Notification) {
        // 窗口失去键盘焦点时，若还在录制快捷键就必须收尾。
        // 不做的话热键会停留在「已让出」状态，用户的热键静默失效。
        contentController.cancelRecordingIfNeeded()
    }

    public func windowWillClose(_ notification: Notification) {
        contentController.cancelRecordingIfNeeded()
        contentController.dismissFeedbackBubbleImmediately()
        // 取消更新状态订阅：coordinator 是进程级单例，设置窗口却会被释放；
        // 不清空的话它会一直持有一个指向已关闭页面的 weak 回调。
        contentController.detachUpdateObserver()
        // 先归还前台策略计数，再通知外部销毁控制器。
        restoreAccessoryPolicy()
        onClose?()
    }
}

// MARK: - 设置内容视图控制器

/// 设置窗口的内容。
@MainActor
final class SettingsViewController: NSViewController {

    let settings: AppSettings
    weak var shortcutHost: ShortcutHosting?

    /// 当前固定截图的数量（给上限行做「超出新上限」的提示用）。
    ///
    /// 用闭包而不是直接持 `PinManager`：设置窗口只需要一个数字，
    /// 为了它把整个管理器做进依赖里会把「谁能改 Pin」的边界搞模糊。
    let pinCountProvider: (() -> Int)?
    let shelfStoreProvider: (() -> ClipboardHistoryStore?)?
    let shelfSyncServiceProvider: (() -> ShelfSyncService?)?
    var fallbackShelfStore: ClipboardHistoryStore?

    /// 「重置 TCC 自愈」成功后选择「打开系统设置并重启」时调用（由外层控制器转发）。
    var onRelaunch: (() -> Void)?

    /// 「全部恢复默认」二次确认的测试注入点；`nil` 时使用真实 `NSAlert`。
    var confirmResetShortcutsOverride: (() -> Bool)?

    /// 三行权限行尾直达按钮：动态同步「去授权 / 请求授权 / 打开设置」且保持右缘等宽对齐。
    var screenPermissionButton: SettingsPushButton?
    var micPermissionButton: SettingsPushButton?
    var axPermissionButton: SettingsPushButton?

    var recorder: ShortcutRecorderView!
    var captureClearButton: SettingsIconButton?
    var captureResetButton: SettingsIconButton?
    var messageLabel: NSTextField!
    var askOption: SettingsOptionButton!
    var folderOption: SettingsOptionButton!
    var folderSurface: SettingsFolderSurface!

    /// 「登录时自动启动」的开关行。通用页懒构建，首次进入该页时才有值。
    var launchAtLoginRow: SettingsToggleRow!

    // MARK: 分页结构

    /// 右侧滚动容器与文档内容容器：切页时只替换文档容器的子视图。
    var contentScrollView: NSScrollView!
    var contentContainer: NSView!
    var searchField: NSSearchField!
    var searchEmptyLabel: NSTextField!
    var sidebarItems: [SettingsSidebarItem] = []
    var sidebarGroupDividers: [NSView] = []

    /// 当前侧边栏未被搜索过滤的分类页列表。
    var visibleSidebarPages: [SettingsPage] {
        sidebarItems.filter { !$0.isHidden }.map(\.page)
    }

    // 现代设置控件引用
    let feedbackBubble = SettingsFeedbackBubbleView()
    var appearancePicker: SettingsAppearancePicker!
    var toastToggleRow: SettingsToggleRow!
    var toastPositionRow: SettingsControlRow?
    var toastDurationRow: SettingsControlRow?
    var toastPositionPopUp: NSPopUpButton?
    var toastDurationSegment: NSSegmentedControl?
    var toastPauseOnHoverRow: SettingsToggleRow?
    var toastAlwaysActionableRow: SettingsToggleRow?
    var toastAlwaysWarningsRow: SettingsToggleRow?
    var toastCatCaptureRow: SettingsToggleRow?
    var toastCatRecordingRow: SettingsToggleRow?
    var toastCatShelfRow: SettingsToggleRow?
    var toastCatUpdatesRow: SettingsToggleRow?
    var recordingFrameToggleRow: SettingsToggleRow!
    var overlayShortcutHintToggleRow: SettingsToggleRow!
    var isAutomationGuideExpanded = false
    var automationGuideToggleButton: NSButton?
    var automationGuideContentStack: NSStackView?
    var automationEnabledToggleRow: SettingsToggleRow?
    var automationRequireTokenToggleRow: SettingsToggleRow?
    var automationProtectSensitiveToggleRow: SettingsToggleRow?
    var automationTokenStatusLabel: NSTextField?
    var automationMCPConfigPreviewLabel: NSTextField?
    var activeDetailSheet: SettingsDetailSheetPanel?
    var screenPermPill: SettingsStatusPill!
    var micPermPill: SettingsStatusPill!
    var axPermPill: SettingsStatusPill!
    var toolbarSlotGrid: SettingsToolbarSlotChipGrid!
    /// 工具栏可视化拖拽定制窗（按需懒建、关闭即销毁）。
    var toolbarCustomizerStorage: ToolbarCustomizerWindowController?
    /// 灵动暂存坞偏好与控件引用。
    let topDockShelfPreferences = TopDockShelfPreferences()
    var topDockEnabledRow: SettingsToggleRow!
    var topDockPlacementPicker: ShelfPlacementVisualPicker?
    var topDockThemePicker: ShelfThemeVisualPicker?
    var shelfToggleShortcutRecorder: ShortcutRecorderView?
    var shelfToggleShortcutClearButton: SettingsIconButton?
    var shelfToggleShortcutResetButton: SettingsIconButton?
    var shelfToggleShortcutMessageLabel: NSTextField?
    var topDockAutoPasteRow: SettingsToggleRow!
    var topDockMonitorClipboardRow: SettingsToggleRow!
    var topDockAutoAddRow: SettingsToggleRow!
    var topDockAutoHoverRow: SettingsToggleRow!
    var topDockAntiTouchRow: SettingsToggleRow!
    var topDockAntiTouchModifierRow: SettingsControlRow?
    var topDockAntiTouchModifierPopUp: NSPopUpButton!
    var topDockExpandButton: SettingsPushButton?
    var topDockAutoPasteAccessLabel: NSTextField?
    var topDockAutoPasteAccessButton: SettingsPushButton?
    var shelfItemCountValueLabel: NSTextField?
    var shelfStorageSizeValueLabel: NSTextField?
    var shelfStoragePathValueLabel: NSTextField?
    var shelfRetentionPopUp: NSPopUpButton?
    var shelfMaxEntriesPopUp: NSPopUpButton?
    var shelfMaxStoragePopUp: NSPopUpButton?
    var shelfMaxImageSizePopUp: NSPopUpButton?
    var shelfProtectPinnedRow: SettingsToggleRow?
    var shelfOrganizeStatusLabel: NSTextField?
    var shelfOrganizeButton: SettingsPushButton?
    var shelfUndoOrganizeButton: SettingsPushButton?
    var isShelfMigrationExpanded = false
    var shelfMigrationToggleButton: NSButton?
    var shelfMigrationContentStack: NSStackView?
    var shelfCustomStorageRow: SettingsToggleRow?
    var shelfCustomStoragePathLabel: NSTextField?
    var shelfChooseStorageButton: SettingsPushButton?
    var shelfBlacklistRow: SettingsFieldRow?
    var shelfEmptyTrashButton: SettingsPushButton?

    /// 多端加密同步偏好与页面控件引用（按模式动态切换专属引导，互不干扰）。
    let shelfSyncPreferences = ShelfSyncPreferences()
    var detectedLANInterfaces: [ShelfLANInterface] = []
    var detectedGlobalIPv6Interfaces: [ShelfLANInterface] = []
    var detectedTailscaleInterfaces: [ShelfLANInterface] = []
    var isSyncAdvancedExpanded = false
    var syncEnabledRow: SettingsToggleRow?
    var syncStatusDot: NSView?
    var syncStatusLabel: NSTextField?
    var syncModeControl: NSSegmentedControl?
    var syncModeSubtitleLabel: NSTextField?
    struct SyncQRPreviewInfo {
        let title: String
        let subtitle: String
        let smartURL: String
        let appPairingURL: String
        let addressLines: [String]
    }

    // 局域网 / Tailscale 专属引导区控件
    var syncLANGuideContainer: NSStackView?
    var syncLANHeaderLabel: NSTextField?
    var syncLANQRContainer: SyncQRInteractiveContainerView?
    var syncLANQRImageView: NSImageView?
    var syncLANQROverlayView: NSView?
    var syncLANQRPreviewInfo: SyncQRPreviewInfo?
    var syncLANStep1Label: NSTextField?
    var syncLANStep2Label: NSTextField?
    var syncLANAddressLabel: NSTextField?
    var syncLANFallbackAddressLabel: NSTextField?
    var syncLANInterfaceBar: NSStackView?
    var syncLANInterfacePopUp: NSPopUpButton?
    var syncLANZoomQRButton: SettingsPushButton?
    var syncLANCopyLinkButton: SettingsPushButton?
    var syncLANSyncNowButton: SettingsPushButton?
    var syncTailscaleConfigBox: NSStackView?
    var syncTailscaleStatusLabel: NSTextField?
    var syncTailscaleHostRow: SettingsFieldRow?
    var syncTailscaleTestButton: SettingsPushButton?
    // 自部署 / 局域网+自部署 引导区控件
    var syncSelfHostedGuideContainer: NSStackView?
    var syncSHStep1TitleLabel: NSTextField?
    var syncSHStep2TitleLabel: NSTextField?
    var syncSHStep3TitleLabel: NSTextField?
    var syncOneLineCmdLabel: NSTextField?
    var syncServerURLRow: SettingsFieldRow?
    var syncTestButton: SettingsPushButton?
    var syncSelfHostedQRContainer: SyncQRInteractiveContainerView?
    var syncSelfHostedQRImageView: NSImageView?
    var syncSelfHostedQROverlayView: NSView?
    var syncSelfHostedQRPreviewInfo: SyncQRPreviewInfo?
    var syncSelfHostedAddressLabel: NSTextField?
    var syncSelfHostedPrimaryLANLabel: NSTextField?
    var syncSelfHostedZoomQRButton: SettingsPushButton?
    var syncSelfHostedCopyLinkButton: SettingsPushButton?
    var syncSelfHostedSyncNowButton: SettingsPushButton?
    // 共用偏好与高级折叠区控件
    var syncPolicyCardView: SettingsCardView?
    var syncPassphraseRow: SettingsFieldRow?
    var syncAccessKeyRow: SettingsFieldRow?
    var syncLANPortRow: SettingsFieldRow?
    var syncIPv6FallbackRow: SettingsToggleRow?
    var syncDeviceNameRow: SettingsFieldRow?
    var syncImagesRow: SettingsToggleRow?
    var syncAutoCopyRow: SettingsToggleRow?
    var syncPinFavRow: SettingsToggleRow?
    var syncShortcutsRow: SettingsToggleRow?
    var syncMaxImageRow: SettingsControlRow?
    var syncMaxImageMBPopUp: NSPopUpButton?
    var syncAdvancedToggleButton: NSButton?
    var syncAdvancedContentStack: NSStackView?
    var syncEndpointSummaryLabel: NSTextField?
    var exportFormatPopUp: NSPopUpButton!
    var exportQualityRow: SettingsControlRow?
    var exportQualitySlider: NSSlider!
    var exportQualityValueLabel: NSTextField!
    var pngOptimizeRow: SettingsToggleRow!
    var lazyTIFFRow: SettingsToggleRow!

    /// 已构建的页面视图。懒创建 + 缓存（理由见 `showPage`）。
    var pageViews: [SettingsPage: NSView] = [:]

    /// 当前显示的页。切页时更新；诊断用它断言分页确实在工作。
    var currentPage: SettingsPage = .general

    // MARK: 文字识别卡片的状态

    let ocrSettings = OCRProviderSettings()
    let translationSettings = TranslationProviderSettings()
    var ocrProviderPopUp: NSPopUpButton!
    var ocrEndpointRow: SettingsFieldRow!
    var ocrModelRow: SettingsFieldRow!
    var ocrKeyRow: SettingsFieldRow!
    var ocrSecretRow: SettingsFieldRow!

    // 翻译卡片。与识别侧同构，单独一组属性：两边的 provider 是独立选择的。
    var translationProviderPopUp: NSPopUpButton!
    var translationCloudRow: SettingsControlRow!
    var translationCloudPopUp: NSPopUpButton!
    var translationEndpointRow: SettingsFieldRow!
    var translationModelRow: SettingsFieldRow!
    var translationKeyRow: SettingsFieldRow!
    var translationPrivacyBanner: ThemedSurfaceView?
    var translationPrivacyIcon: NSImageView?
    var translationPrivacyLabel: NSTextField!
    var translationActionSummaryLabel: NSTextField?
    var translationTestButton: SettingsPushButton!
    var translationAXWarningBar: NSStackView?
    var ocrPrivacyIcon: NSImageView?
    var ocrPrivacyLabel: NSTextField!
    var ocrTestButton: SettingsPushButton!
    var ocrEngineStatusPill: SettingsStatusPill?
    var ocrActionSummaryLabel: NSTextField?
    var ocrSurfaceModeControl: OCRSegmentedControl?
    var ocrSurfaceHintLabel: NSTextField?
    var ocrMergeLineBreaksRow: SettingsToggleRow?

    /// 密钥行集合。
    ///
    /// 隐藏态拒绝粘贴时要按「谁收到了命令」反查是哪一行，
    /// 所以留一份引用而不是各处硬编码。
    var secureRows: [SettingsFieldRow] = []

    // 固定截图卡片。单独一组属性：它的控件与截图快捷键卡片不复用，
    // 两者的失败原因也必须分别展示（一个是截图热键，一个是收起热键）。
    var pinLimitValueLabel: NSTextField!
    var pinLimitStepper: NSStepper!
    var pinToggleRecorder: ShortcutRecorderView!
    var pinToggleClearButton: SettingsIconButton?
    var pinToggleResetButton: SettingsIconButton?
    /// 快捷键页中同步展示的「收起 / 展开全部固定截图」录制行，与固定截图页双向同步。
    var shortcutsPagePinToggleRecorder: ShortcutRecorderView?
    var shortcutsPagePinToggleClearButton: SettingsIconButton?
    var shortcutsPagePinToggleResetButton: SettingsIconButton?
    var pinShowBorderRow: SettingsToggleRow!
    var pinMessageLabel: NSTextField!

    // 文字识别与翻译扩展偏好控件
    var ocrLanguagePrefPopUp: NSPopUpButton!
    var ocrDetectBarcodesRow: SettingsToggleRow!
    var translationTargetPrefPopUp: NSPopUpButton!
    var selectionFloatingButtonRow: SettingsToggleRow!
    var longshotAutoScrollRow: SettingsToggleRow!
    var longshotSpeedRow: SettingsControlRow?
    var longshotSpeedPopUp: NSPopUpButton!

    /// 录制 / 长截图 / OCR / 框选翻译 / 划词翻译直达入口的录制控件与行尾动作按钮。
    var intentRecorders: [GlobalShortcutAction: ShortcutRecorderView] = [:]
    var intentClearButtons: [GlobalShortcutAction: SettingsIconButton] = [:]
    var intentResetButtons: [GlobalShortcutAction: SettingsIconButton] = [:]
    var intentMessageLabel: NSTextField!

    /// 直达动作的显示顺序（也是重置按钮 tag 的序号来源，含 Phase 5 新增 `.windowCapture` 与暂存坞 `.toggleShelf`）。
    static let intentShortcutActions: [GlobalShortcutAction] = [
        .windowCapture, .longScreenshot, .ocr, .recording, .ocrAutoTranslate, .selectionTranslate, .toggleShelf
    ]

    // MARK: 关于页的状态

    /// 「自动检查更新」开关。恢复控件状态时要回写。
    var aboutAutoCheckRow: SettingsToggleRow!
    /// 检查更新的状态行。由 `UpdateCoordinator.onStateChange` 驱动。
    var aboutUpdateStatusLabel: NSTextField!
    var aboutUpdateCheckButton: SettingsPushButton!
    var hasPendingManualUpdateFeedback = false
    /// 崩溃报告数量与按钮引用（0 条崩溃时禁用「查看崩溃日志…」并使用中性图标）。
    var aboutCrashCard: SettingsCardView?
    var aboutCrashCountLabel: NSTextField!
    var aboutCrashViewButton: SettingsPushButton?

    init(
        settings: AppSettings,
        shortcutHost: ShortcutHosting,
        pinCountProvider: (() -> Int)? = nil,
        shelfStoreProvider: (() -> ClipboardHistoryStore?)? = nil,
        shelfSyncServiceProvider: (() -> ShelfSyncService?)? = nil
    ) {
        self.settings = settings
        self.shortcutHost = shortcutHost
        self.pinCountProvider = pinCountProvider
        self.shelfStoreProvider = shelfStoreProvider
        self.shelfSyncServiceProvider = shelfSyncServiceProvider
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    // MARK: 视图装配

    override func loadView() {
        let root = SettingsBackgroundView()

        // 左侧导航 + 顶部跨分类实时搜索框
        let sidebar = SettingsSidebarView()
        sidebar.translatesAutoresizingMaskIntoConstraints = false

        let search = NSSearchField()
        search.placeholderString = L("settings.searchPlaceholder", fallback: "搜索设置项 (⌘F)…")
        search.controlSize = .regular
        search.sendsSearchStringImmediately = true
        search.sendsWholeSearchString = false
        search.target = self
        search.action = #selector(searchFieldChanged(_:))
        search.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(search)
        searchField = search

        let emptySearch = NSTextField(labelWithString: "未找到匹配分类")
        emptySearch.font = .systemFont(ofSize: 11.5)
        emptySearch.textColor = .tertiaryLabelColor
        emptySearch.alignment = .center
        emptySearch.isHidden = true
        emptySearch.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(emptySearch)
        searchEmptyLabel = emptySearch

        var items: [SettingsSidebarItem] = []
        var stackViews: [NSView] = []
        var dividers: [NSView] = []
        // 4 个逻辑分组间插入克制的极细微线：常规与通知 / 核心采集与导出 / 暂存与智能服务 / 关于
        let dividerAfterPages: Set<SettingsPage> = [.notifications, .pin, .translation]
        for page in SettingsPage.allCases {
            let item = SettingsSidebarItem(page: page, target: self, action: #selector(sidebarItemClicked(_:)))
            items.append(item)
            stackViews.append(item)
            if dividerAfterPages.contains(page) {
                let dividerHolder = NSView()
                dividerHolder.translatesAutoresizingMaskIntoConstraints = false
                let hairline = SettingsRowDivider()
                dividerHolder.addSubview(hairline)
                NSLayoutConstraint.activate([
                    dividerHolder.heightAnchor.constraint(equalToConstant: 9),
                    hairline.leadingAnchor.constraint(equalTo: dividerHolder.leadingAnchor, constant: 8),
                    hairline.trailingAnchor.constraint(equalTo: dividerHolder.trailingAnchor, constant: -8),
                    hairline.centerYAnchor.constraint(equalTo: dividerHolder.centerYAnchor),
                ])
                dividers.append(dividerHolder)
                stackViews.append(dividerHolder)
            }
        }
        sidebarItems = items
        sidebarGroupDividers = dividers

        let itemStack = NSStackView(views: stackViews)
        itemStack.orientation = .vertical
        itemStack.alignment = .leading
        itemStack.spacing = 2.5
        itemStack.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(itemStack)

        // 侧边栏底部克制的版本微标识。
        let rawVersion = UpdateCoordinator.shared.currentVersionDescription
        let footerText = rawVersion.contains("未知") ? "anShot · 1.1.4" : "anShot · \(rawVersion)"
        let versionFooter = NSTextField(labelWithString: footerText)
        versionFooter.font = .systemFont(ofSize: 10.5, weight: .medium)
        versionFooter.textColor = .tertiaryLabelColor
        versionFooter.lineBreakMode = .byTruncatingTail
        versionFooter.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(versionFooter)

        // 右侧内容舞台：大圆角轮廓 + 细微内边距，让卡片群浮在一个清晰、内凹的舞台上。
        let stage = ThemedSurfaceView(kind: .stage)
        stage.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stage)

        // 右侧内容滚动容器
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        contentScrollView = scrollView

        let content = SettingsScrollDocumentView()
        content.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = content
        contentContainer = content

        root.addSubview(sidebar)
        root.addSubview(scrollView)
        root.addSubview(feedbackBubble)

        let minDocHeight = content.heightAnchor.constraint(equalTo: scrollView.contentView.heightAnchor)
        minDocHeight.priority = .defaultLow

        let stageInset = SettingsTheme.stageInset
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: SettingsTheme.sidebarWidth),

            // 一体化标题栏：顶部留 38pt 避让窗口关闭按钮红灯，消除传统横贯标题栏断层。
            search.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 38),
            search.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            search.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),

            stage.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: stageInset),
            stage.topAnchor.constraint(equalTo: root.topAnchor, constant: stageInset),
            stage.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -stageInset),
            stage.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -stageInset),

            // 滚动容器贴近大圆角舞台内缘（告别 42pt 三层套娃厚白框，同时保持 1px 舞台细描边完整露出）。
            scrollView.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: 2),
            scrollView.topAnchor.constraint(equalTo: stage.topAnchor, constant: 4),
            scrollView.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -2),
            scrollView.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -4),

            // 窗口内真毛玻璃悬浮气泡：叠于内容舞台底部之上，完全脱离卡片与窗口尺寸约束，绝不撑大窗口。
            feedbackBubble.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            feedbackBubble.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -18),
            feedbackBubble.leadingAnchor.constraint(greaterThanOrEqualTo: stage.leadingAnchor, constant: 24),
            feedbackBubble.trailingAnchor.constraint(lessThanOrEqualTo: stage.trailingAnchor, constant: -24),

            content.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            content.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            minDocHeight,

            itemStack.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 14),
            itemStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
            itemStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),

            emptySearch.topAnchor.constraint(equalTo: itemStack.bottomAnchor, constant: 16),
            emptySearch.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            emptySearch.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),

            versionFooter.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            versionFooter.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor, constant: -12),
            versionFooter.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -12),
        ])
        for item in items {
            item.widthAnchor.constraint(equalTo: itemStack.widthAnchor).isActive = true
        }
        for divider in dividers {
            divider.widthAnchor.constraint(equalTo: itemStack.widthAnchor).isActive = true
        }

        view = root

        // 预创建全部页面，而不是打开时才建。
        //
        // 两个具体原因：
        // - 诊断会直接读保存分组的控件状态（`saveControlsState`），
        //   懒加载会让「没切到那一页」变成一次崩溃，而不是一个断言失败；
        // - `reloadFromSettings` 要把设置回写到各个控件，
        //   页面不存在时那些回写只能被静默跳过，等于「改完设置界面不更新」。
        for page in SettingsPage.allCases {
            pageViews[page] = buildPage(page)
        }
        showPage(.general)
    }

    // MARK: 页面切换

    /// 切换当前页。
    ///
    /// 页面视图预先建好并一直存在，切页只是换掉容器里的子视图——
    /// 这样输入框里未提交的内容与第一响应者都不会因为切页而丢。
    @objc func sidebarItemClicked(_ sender: SettingsSidebarItem) {
        showPage(sender.page)
    }

    func showPage(_ page: SettingsPage) {
        // 切页前先取消仍在进行的快捷键录制并恢复热键，避免录制框离开可视区后热键悬空。
        cancelRecordingIfNeeded()
        // 切页时立即收起上一页的瞬态悬浮反馈气泡。
        feedbackBubble.dismissImmediately()

        let isPageSwitch = currentPage != page && contentScrollView?.window?.isVisible == true
        currentPage = page
        for item in sidebarItems {
            item.isCurrent = (item.page == page)
        }
        guard let pageView = pageViews[page] else { return }

        if isPageSwitch {
            contentScrollView?.wantsLayer = true
            AnShotMotion.animateLayerCrossDissolve(
                contentScrollView?.layer,
                duration: AnShotMotion.Duration.micro
            )
        }
        contentContainer.subviews.forEach { $0.removeFromSuperview() }
        pageView.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(pageView)

        let margin = SettingsTheme.margin
        NSLayoutConstraint.activate([
            pageView.topAnchor.constraint(equalTo: contentContainer.topAnchor, constant: margin),
            pageView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: margin),
            pageView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -margin),
            // 内容超出视口时撑开文档视图以允许滚动，未超出时由低优先级等高约束保持顶部对齐与留白。
            pageView.bottomAnchor.constraint(lessThanOrEqualTo: contentContainer.bottomAnchor, constant: -margin),
        ])
        contentScrollView?.contentView.scroll(to: .zero)
        contentScrollView?.reflectScrolledClipView(contentScrollView.contentView)

        // 崩溃报告数量是一份「当下」的事实，且要枚举多个系统目录。
        // 只在真的切到这一页时读取，避免每次打开设置都做一次与当前页无关的 I/O。
        if page == .about {
            refreshAboutPage()
        } else if page == .shelf {
            refreshShelfStorageSummaryIfLoaded()
        } else if page == .sync {
            refreshSyncPageIfLoaded()
        } else if page == .recognition {
            refreshOCRControls()
        } else if page == .translation {
            refreshTranslationControls()
        }
    }

    @objc func searchFieldChanged(_ sender: NSSearchField) {
        applySearchQuery(sender.stringValue)
    }

    /// 跨分类实时过滤并自动跳转至首个命中的设置分类。
    func applySearchQuery(_ rawQuery: String) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var firstMatch: SettingsPage?
        var matchCount = 0
        for item in sidebarItems {
            let matched = item.page.matches(query: query)
            item.isHidden = !matched
            if matched {
                matchCount += 1
                if firstMatch == nil { firstMatch = item.page }
            }
        }
        searchEmptyLabel?.isHidden = matchCount > 0
        let hideDividers = !query.isEmpty
        for divider in sidebarGroupDividers {
            divider.isHidden = hideDividers
        }
        if let firstMatch, !currentPage.matches(query: query) {
            showPage(firstMatch)
        }
    }

    func buildPage(_ page: SettingsPage) -> NSView {
        let cards: [NSView]
        switch page {
        case .general:
            cards = [
                makeAppearanceAndLanguageCard(),
                makePermissionsCard(),
                makeAutomationAndAgentCard(),
            ]
        case .notifications:
            cards = [
                makeGlobalToastCard(),
                makeNotificationCategoriesCard(),
                makeInScreenHintsCard(),
            ]
        case .capture:
            cards = [
                makeCaptureBehaviorCard(),
                makeLongshotCard(),
                makeToolbarSlotsCard(),
            ]
        case .shortcuts:
            cards = [
                makeShortcutCard(),
                makeDirectActionCard(),
                makeOverlayShortcutReferenceCard(),
            ]
        case .save:
            cards = [
                makeSaveCard(),
                makeExportPipelineCard(),
            ]
        case .pin:
            cards = [makePinCard()]
        case .shelf:
            cards = [
                makeShelfBehaviorCard(),
                makeShelfStorageAndOrganizeCard(),
                makeShelfRetentionCard(),
                makeShelfStorageAndDataCard(),
            ]
        case .sync:
            cards = [
                makeSyncQuickStartCard(),
                makeSyncPolicyCard(),
                makeSyncAdvancedCard(),
            ]
        case .recognition:
            cards = [
                makeOCRBehaviorCard(),
                makeOCREngineCard(),
            ]
        case .translation:
            cards = [
                makeTranslationGeneralCard(),
                makeTranslationEngineCard(),
            ]
        case .about:
            cards = [
                makeAboutVersionCard(),
                makeAboutLinksCard(),
                makeAboutCrashCard(),
            ]
        }
        return makePage(page, cards: cards)
    }

    /// 拼一个页面：彩徽页头 + 若干分组卡片，垂直排列。
    func makePage(_ page: SettingsPage, cards: [NSView]) -> NSView {
        let header = SettingsHeaderView(
            symbolName: page.symbolName,
            title: page.title,
            subtitle: page.subtitle,
            badgeColor: page.badgeColor
        )

        let stack = NSStackView(views: [header] + cards)
        stack.orientation = .vertical
        stack.alignment = .leading
        // 通用与通知页三张精简卡片采用紧凑 10pt 间距，确保完整落入 680pt 单屏无底部裁切。
        switch page {
        case .general, .notifications:
            stack.spacing = 10
        case .shortcuts:
            stack.spacing = 12
        default:
            stack.spacing = SettingsTheme.cardGap
        }
        stack.setHuggingPriority(.required, for: .vertical)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        for card in cards {
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return container
    }


    // MARK: 状态刷新

    /// 刷新保存分组的可用状态与路径显示。
    func refreshSaveControls() {
        let isFolderMode: Bool
        if case .folder = settings.saveDestination {
            isFolderMode = true
        } else {
            isFolderMode = false
        }

        askOption.state = isFolderMode ? .off : .on
        folderOption.state = isFolderMode ? .on : .off

        // 未选过目录时卡片仍保持可点击：点击后 `saveModeChanged` 会直接弹出目录选择面板。
        let remembered = settings.rememberedSaveFolder
        folderOption.isEnabled = true
        folderOption.alphaValue = 1

        folderSurface.render(folder: remembered)
        // 未生效时压暗：让「记住了但当前不用」与「正在用」可区分。
        folderSurface.alphaValue = isFolderMode ? 1 : 0.55
    }

    /// 设置提示/错误行。`nil` 或空串表示清除。
    func setMessage(_ message: String?) {
        guard let message, !message.isEmpty else {
            messageLabel.stringValue = ""
            messageLabel.isHidden = true
            return
        }
        messageLabel.stringValue = message
        messageLabel.isHidden = false
    }

    /// 设置固定截图卡片的消息行。
    func setPinMessage(_ message: String?) {
        guard let message, !message.isEmpty else {
            pinMessageLabel.stringValue = ""
            pinMessageLabel.isHidden = true
            return
        }
        pinMessageLabel.stringValue = message
        pinMessageLabel.isHidden = false
    }

    // MARK: 动作

    @objc func resetShortcut() {
        guard let desired = settings.defaultShortcut(for: .capture) else {
            shortcutHost?.clearGlobalShortcut(for: .capture)
            recorder.shortcut = nil
            setMessage(nil)
            refreshShortcutRowButtonStates()
            return
        }
        // 同样不在 UI 层短路「已经就是默认值」。
        // 启动期注册失败时，设置里显示的就是默认值但热键并不存在，
        // 短路会让「恢复默认」看上去成功而实际什么都没发生。
        if let reason = shortcutHost?.applyCaptureShortcut(desired) {
            setMessage(reason)
            refreshShortcutRowButtonStates()
            return
        }
        recorder.shortcut = desired
        setMessage(nil)
        refreshShortcutRowButtonStates()
    }

    /// 恢复某个直达入口的默认快捷键（若当前版本默认未绑定则清空解绑）。
    @objc func resetIntentShortcut(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < Self.intentShortcutActions.count else { return }
        let action = Self.intentShortcutActions[sender.tag]
        guard let desired = settings.defaultShortcut(for: action) else {
            shortcutHost?.clearGlobalShortcut(for: action)
            intentRecorders[action]?.shortcut = nil
            if action == .toggleShelf {
                shelfToggleShortcutRecorder?.shortcut = nil
                setShelfShortcutMessage(nil)
            }
            setIntentMessage(nil)
            refreshShortcutRowButtonStates()
            return
        }
        // 与截图快捷键一样：不在 UI 层短路「已经是默认值」。
        if let reason = shortcutHost?.applyGlobalShortcut(desired, for: action) {
            setIntentMessage(reason)
            refreshShortcutRowButtonStates()
            return
        }
        intentRecorders[action]?.shortcut = desired
        if action == .toggleShelf {
            shelfToggleShortcutRecorder?.shortcut = desired
            setShelfShortcutMessage(nil)
        }
        setIntentMessage(nil)
        refreshShortcutRowButtonStates()
    }

    /// 上限步进器被拨动。
    @objc func pinLimitChanged(_ sender: NSStepper) {
        settings.setPinMaximumCount(sender.integerValue)
        // 回写控件：`setPinMaximumCount` 会把越界值夹回区间，
        // 不回写就会出现「控件显示的值与设置里的值不一致」这种状态分叉。
        sender.integerValue = settings.pinMaximumCount
        pinLimitValueLabel.stringValue = Self.pinLimitText(settings.pinMaximumCount)

        // 已有数量超过新上限时**不**自动关掉任何一张：用户明确要求保留的图，
        // 不该因为改了一个数字就被丢掉。这里只说清现状，把决定交回用户。
        let count = pinCountProvider?() ?? 0
        if count > settings.pinMaximumCount {
            setPinMessage("当前已有 \(count) 张固定截图，超出上限的部分不会被自动关闭；"
                + "请手动关闭几张后「钉住」才会恢复。")
        } else {
            setPinMessage(nil)
        }
    }

    /// 恢复默认的收起/展开热键（若当前版本默认未绑定则清空解绑）。
    @objc func resetPinToggleShortcut() {
        guard let desired = settings.defaultShortcut(for: .pinToggle) else {
            shortcutHost?.clearGlobalShortcut(for: .pinToggle)
            pinToggleRecorder?.shortcut = nil
            shortcutsPagePinToggleRecorder?.shortcut = nil
            setPinMessage(nil)
            setIntentMessage(nil)
            refreshShortcutRowButtonStates()
            return
        }
        // 与截图快捷键一样：不在 UI 层短路「已经就是默认值」。
        if let reason = shortcutHost?.applyPinToggleShortcut(desired) {
            setPinMessage(reason)
            setIntentMessage(reason)
            refreshShortcutRowButtonStates()
            return
        }
        pinToggleRecorder?.shortcut = desired
        shortcutsPagePinToggleRecorder?.shortcut = desired
        setPinMessage(nil)
        setIntentMessage(nil)
        refreshShortcutRowButtonStates()
    }

    // MARK: 启动开关

    /// 开关被拨动。
    ///
    /// 失败时**把开关拨回真实状态**：只显示一句错误、却让开关停在用户拨到的
    /// 位置上，界面会从此显示一个系统里并不存在的状态。
    @objc func launchAtLoginChanged(_ sender: NSSwitch) {
        let desired = sender.state == .on
        if let failure = LaunchAtLogin.setEnabled(desired) {
            // 先回真实状态，再补上原因；顺序反过来会被 `refresh` 覆盖掉提示。
            refreshLaunchAtLoginState()
            launchAtLoginRow.setNotice("无法修改：\(failure)")
            return
        }
        refreshLaunchAtLoginState()
    }

    /// 把开关与提示同步到系统当前的真实状态。
    func refreshLaunchAtLoginState() {
        guard launchAtLoginRow != nil else { return }
        launchAtLoginRow.isOn = LaunchAtLogin.isEnabled
        launchAtLoginRow.setNotice(LaunchAtLogin.notice)
    }

    /// 供窗口激活时同步系统登录项状态。
    func refreshLaunchAtLoginStateFromSystem() {
        refreshLaunchAtLoginState()
    }

    @objc func saveModeChanged(_ sender: NSButton) {
        if sender === askOption {
            settings.setSaveDestinationToAsk()
            refreshSaveControls()
            return
        }
        // 选「保存到文件夹」：有记住的目录就直接启用它，没有才弹面板。
        // 这一步不能省——没有它，用户切不回文件夹模式。
        if settings.rememberedSaveFolder != nil {
            settings.activateRememberedSaveFolder()
            refreshSaveControls()
        } else {
            chooseFolder()
        }
    }

    @objc func chooseFolder() {
        guard let window = view.window else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "选择"
        panel.message = "选择截图的保存文件夹"

        // 以 sheet 形式出现而非独立模态窗口：它是从设置窗口发起的，
        // 归属关系应当表现为「挂在这个窗口上」。
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else {
                // 取消不做任何事——保留原有偏好。
                return
            }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.settings.setSaveFolder(url)
                self.refreshSaveControls()
            }
        }
    }

    @objc func revealFolder() {
        guard let folder = settings.rememberedSaveFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    // MARK: 键盘

    /// 汇总当前页面全部快捷键录制器，确保取消、失焦、切页、关窗时统一恢复系统热键。
    var allRecorders: [ShortcutRecorderView] {
        var result: [ShortcutRecorderView] = []
        if let recorder {
            result.append(recorder)
        }
        if let pinToggleRecorder {
            result.append(pinToggleRecorder)
        }
        if let shortcutsPagePinToggleRecorder {
            result.append(shortcutsPagePinToggleRecorder)
        }
        for action in Self.intentShortcutActions {
            if let intentRecorder = intentRecorders[action] {
                result.append(intentRecorder)
            }
        }
        return result
    }

    /// Escape 先取消录制，没有录制时才关窗。
    ///
    /// `cancelOperation(_:)` 是 `NSResponder` 的隐式动作，AppKit 在按 Esc 时
    /// 沿响应链派发。不实现它，HIG 要求的「设置窗口可按 Esc 关闭」就是空的。
    override func cancelOperation(_ sender: Any?) {
        // 与失焦/关闭/切页走同一条收尾路径：所有 5 个热键录制控件都纳入检查，
        // 避免直达入口热键录制期间按 Esc 导致热键静默丢失。
        if allRecorders.contains(where: \.isRecording) {
            cancelRecordingIfNeeded()
            return
        }
        view.window?.close()
    }

    /// 接住 `⌘W`（关闭窗口）与 `⌘F`（快速聚焦侧边栏跨分类搜索框）。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers == "w" {
            view.window?.performClose(nil)
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers == "f" {
            view.window?.makeFirstResponder(searchField)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: 诊断支持

    /// 把界面重新同步到当前设置。仅供诊断使用。
    func reloadFromSettings() {
        recorder.shortcut = settings.optionalShortcut(for: .capture)
        pinLimitStepper.integerValue = settings.pinMaximumCount
        pinLimitValueLabel.stringValue = Self.pinLimitText(settings.pinMaximumCount)
        let pinShortcut = settings.optionalShortcut(for: .pinToggle)
        pinToggleRecorder.shortcut = pinShortcut
        shortcutsPagePinToggleRecorder?.shortcut = pinShortcut
        pinShowBorderRow?.isOn = settings.pinShowBorder
        longshotAutoScrollRow?.isOn = settings.longshotAutoScrollEnabled
        if let speedIdx = AutoScrollSpeed.allCases.firstIndex(of: settings.longshotAutoScrollSpeed) {
            longshotSpeedPopUp?.selectItem(at: speedIdx)
        }
        refreshLongshotControls()
        toolbarSlotGrid?.update(hiddenSlots: settings.toolbarHiddenSlots)
        for action in Self.intentShortcutActions {
            intentRecorders[action]?.shortcut = settings.optionalShortcut(for: action)
        }
        appearancePicker?.selectedMode = settings.appearanceMode
        refreshAutomationControls()
        refreshNotificationControls()
        refreshPermissionStatusLabels()
        refreshSaveControls()
        refreshExportFormatControls()
        refreshOCRControls()
        refreshTranslationControls()
        refreshLaunchAtLoginState()
        refreshAboutPage()
        refreshShelfStorageSummaryIfLoaded()
        refreshShortcutRowButtonStates()
        setMessage(nil)
    }

    /// 切换到指定设置分页。
    func selectPage(_ page: SettingsPage) {
        showPage(page)
    }

    #if DEBUG
    /// 切到某一页（含刷新，测试用）。
    func showPageForDiagnostics(_ page: SettingsPage) {
        selectPage(page)
    }
    #endif

    /// 取消进行中的快捷键录制并恢复热键。窗口失焦、关闭、切页或按 Esc 时调用。
    ///
    /// **全部 5 个录制控件都必须收尾**：包含主截图热键、贴图开关热键及全部直达入口热键。
    func cancelRecordingIfNeeded() {
        for item in allRecorders where item.isRecording {
            item.cancelRecordingExternally()
        }
    }
}

/// 滚动区文档视图：采用从上向下的翻转坐标系，确保不足一屏时内容顶部对齐。
private final class SettingsScrollDocumentView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 窗口背景

/// 窗口底色。
///
/// 单独一层而不是靠 `NSWindow.backgroundColor`：卡片是 `controlBackgroundColor`，
/// 需要一个比它低一档的底色才能「浮起」。
/// 侧边栏底。
///
/// 只填一层底色：与内容区的明度差本身就划出了边界，
/// 再加一条分隔线反而会让侧边栏显得比内容区「重」。
/// 现代 macOS 毛玻璃侧边栏：底层 `NSVisualEffectView(.sidebar)` + 右侧 1pt 极细分割线。
private final class SettingsSidebarView: NSView {

    private let effectView = NSVisualEffectView()
    private let dividerView = NSView()

    init() {
        super.init(frame: .zero)
        wantsLayer = true

        effectView.material = .sidebar
        effectView.blendingMode = .behindWindow
        effectView.state = .followsWindowActiveState
        effectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)

        dividerView.wantsLayer = true
        dividerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dividerView)

        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),

            dividerView.topAnchor.constraint(equalTo: topAnchor),
            dividerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            dividerView.bottomAnchor.constraint(equalTo: bottomAnchor),
            dividerView.widthAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = SettingsTheme.sidebarBackground.cgColor
        dividerView.layer?.backgroundColor = SettingsTheme.sidebarDivider.cgColor
    }
}

private final class SettingsBackgroundView: NSView {

    init() {
        super.init(frame: .zero)
        // `wantsUpdateLayer` 只在 view 确实是 layer-backed 时才生效；
        // 少了这一行，`updateLayer()` 里对 `layer?` 的赋值会被静默丢弃，
        // 表现为「声明了颜色但什么都没画出来」——窗口会是一片默认白。
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        // 窗口底层用侧栏同色作为「承托」的沟槽；右侧舞台以更深（深色模式）/
        // 更亮（浅色模式）的一档浮在其上，形成清晰的内凹层次。
        layer?.backgroundColor = SettingsTheme.sidebarBackground.cgColor
    }
}

// MARK: - 便利访问

extension AppSettings {
    /// 当前生效的固定文件夹；`.ask` 时为 `nil`。与 `rememberedSaveFolder` 不同：
    /// 后者在「每次询问」模式下仍然有值。
    var activeSaveFolder: URL? {
        if case .folder(let url) = saveDestination {
            return url
        }
        return nil
    }
}

// MARK: - 识别配置：失焦保存

extension SettingsViewController: NSTextFieldDelegate {

    /// 输入框失焦时保存识别配置。
    ///
    /// 不只依赖回车（`NSTextField.action`）：用户填完密钥直接关窗口是最常见的收尾动作，
    /// 那种情况下 `controlTextDidEndEditing` 会触发，而 `action` 不一定。
    ///
    /// 只处理识别卡片自己的三个输入框——别处的输入框（例如快捷键录制）
    /// 不该因为一次失焦就被牵扯进配置存储。
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let edited = obj.object as? NSTextField else { return }
        if edited === shelfBlacklistRow?.field {
            shelfBlacklistEdited()
            return
        }
        let syncFields: [NSTextField?] = [
            syncLANPortRow?.field, syncTailscaleHostRow?.field, syncServerURLRow?.field,
            syncPassphraseRow?.field, syncAccessKeyRow?.field, syncDeviceNameRow?.field,
        ]
        if syncFields.contains(where: { $0 === edited }) {
            persistSyncTextFields(restartIfChanged: false)
            return
        }
        let ocrFields: [NSTextField?] = [
            ocrEndpointRow?.field, ocrModelRow?.field, ocrKeyRow?.field, ocrSecretRow?.field,
        ]
        if ocrFields.contains(where: { $0 === edited }) {
            persistOCRFields()
            return
        }
        let translationFields: [NSTextField?] = [
            translationEndpointRow?.field, translationModelRow?.field, translationKeyRow?.field,
        ]
        if translationFields.contains(where: { $0 === edited }) {
            persistTranslationFields()
        }
    }

    /// 隐藏态的密钥框拒绝粘贴。
    ///
    /// ── 为什么要有这条限制 ────────────────────────────────
    ///
    /// 密钥以圆点回显时，粘进来的内容**既看不见也无法核对**：
    /// 一次误粘贴（比如把刚复制的别的东西贴进去）不会有任何视觉反馈，
    /// 只有在下次识别失败时才会发现——而那时已经很难联想到是粘贴错了。
    ///
    /// 要求先切到明文再粘贴，等于强制用户确认一次「贴进来的确实是密钥」。
    ///
    /// 返回 `true` 表示「这条命令我处理了」，field editor 就不再执行粘贴。
    /// 顺带响一声，让用户知道刚才那下不是没反应，而是被拒绝。
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSText.paste(_:)) else { return false }
        guard let row = secureRows.first(where: { $0.field === control }), !row.isContentVisible else {
            return false
        }
        NSSound.beep()
        presentFeedback("请先点右侧「显示」再粘贴密钥", style: .info)
        return true
    }
}
