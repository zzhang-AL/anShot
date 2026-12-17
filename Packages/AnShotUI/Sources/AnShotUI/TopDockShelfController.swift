//
//  TopDockShelfController.swift
//  AnShotUI
//
//  macOS 原生顶边「灵动暂存坞」：贴屏幕顶边悬停拉下的横向卡片架。
//
//  ── 设计目标（macOS 原生顶边暂存交互）──────────────────────────
//
//  1. **顶边即入口**：屏幕顶部一条 6pt 高的极薄透明触发条，鼠标停留
//     180ms 才展开（滑过菜单栏不会误触），移出面板 350ms 自动收起。
//     关掉总开关时窗口与定时器数量必须严格为 0。
//  2. **三套性格**：
//     * `liquidGlass`：真 `NSVisualEffectView` 毛玻璃 + 12pt 连续曲率圆角；
//     * `clothesline`：暖意晾衣绳——微垂细绳、银灰衣夹、卡片 ±1.5° 自然
//       微偏转、便签右下卷角、右侧收纳角标；
//     * `obsidian`：炭黑 `#141415` 面板 + 1px 高光描边。
//  3. **直接动作**：单击卡片复制回剪贴板并 Toast；图片 / 文件 / 文本可
//     直接拖出到 Finder、聊天或设计等任意目标应用；右键支持钉屏、置顶、标签、删除。
//  4. **极致内存纪律**：面板收起后 15s 防抖清空缩略图缓存并调度
//     `IdleMemoryReclaimer`；`discard()` 立即销毁全部窗口 / Timer 并释放。
//
//  ── 为什么触发条只存在于「顶边悬停」开启时 ──────────────────────
//
//  6pt 触发条在系统层面也占鼠标事件。快捷键直接 `toggleShelf()` 的用户
//  不需要它；总开关关闭时更不该在屏幕顶部留一块看不见的点击区。
//  因此触发条与 `autoHoverExpand` 严格同生共死。
//
//  ── 为什么收起后还要等 15 秒才清缓存 ────────────────────────
//
//  收起往往是「复制完就切走」的瞬间，用户 2 秒后又拉下来是高频路径。
//  立刻清空会让重新展开时不必要地重新解码整排缩略图；15 秒既能覆盖
//  短暂回看，又保证真正的空闲期把 NSImage 全部还给系统。
//

import AnShotCore
import AppKit
import ApplicationServices
import QuartzCore


// MARK: - 控制器

/// 顶边灵动暂存坞控制器。
///
/// 公开接入面：
/// ```swift
/// let preferences = TopDockShelfPreferences()
/// let controller = TopDockShelfController(store: store, preferences: preferences)
/// controller.onPinImage = { image, url in /* 交给贴图流程 */ }
/// controller.syncWithPreferences()          // 启动 / 设置变更后调用
/// controller.pushScreenshot(fileURL: url, title: "截图")
/// controller.toggleShelf()                  // 快捷键入口
/// controller.discard()                      // 停用 / 退出时调用
/// ```
@MainActor
public final class TopDockShelfController {

    // MARK: 公开回调

    /// 「钉在屏幕上」回调：把图片交给主程序的贴图流程。
    public var onPinImage: ((CGImage, URL?) -> Void)?

    /// 点击顶栏设置图标时的回调（打开设置窗口并定位至「暂存坞」页）。
    public var onOpenSettings: (() -> Void)?

    /// 用户在暂存坞顶栏菜单切换停靠形态时的回调（用于同步设置页与状态栏面板）。
    public var onPlacementChanged: ((TopDockShelfPlacement) -> Void)?

    /// 用户在暂存坞顶栏菜单切换外观主题时的回调（用于同步设置页外观主题可视化选择器）。
    public var onThemeChanged: ((TopDockShelfTheme) -> Void)?

    /// 右键「局域网直传给手机」回调：把原图或本地文件/文件夹登记到局域网流式下载列表。
    public var onShareToLANTransfer: ((ShelfClipboardItem) -> Void)?

    /// 右键「发送到附近 LocalSend 设备…」回调：按需扫描并发送到局域网 LocalSend 设备。
    public var onSendViaLocalSend: ((ShelfClipboardItem) -> Void)?

    /// 辅助功能权限提供器（测试可注入）。
    var accessibilityTrustProvider: @MainActor () -> Bool = { AXIsProcessTrusted() }

    /// 自动粘贴 `⌘V` 派发注入点（为 `nil` 时走真实 CGEvent 派发；测试注入后不向宿主机发按键）。
    var pasteCommandDispatcher: (@MainActor (_ targetApp: NSRunningApplication?) -> Bool)?

    // MARK: 依赖

    public let store: ClipboardHistoryStore
    public let preferences: TopDockShelfPreferences

    // MARK: 节拍参数（测试可注入）

    let hoverExpandDelay: TimeInterval
    let hoverCollapseDelay: TimeInterval
    let thumbnailPurgeDelay: TimeInterval

    /// 展开动画时长（Apple snappy 缓出）；测试置 0 以获得同步生命周期。
    var shelfAnimationDuration: TimeInterval = 0.26

    /// 收起动画时长：比展开更利落，形成「拉下柔、收回脆」的节奏对比。
    var shelfCollapseDuration: TimeInterval {
        shelfAnimationDuration > 0 ? 0.19 : 0
    }

    // MARK: 状态

    /// 当前类型筛选（nil = 全部）。
    var selectedKind: ClipboardItemKind?

    /// 当前收藏 / 置顶 / 自定义分组筛选范围。
    var selectedScope: ShelfScopeFilter = .all

    /// 当前搜索关键词。
    var searchQuery = ""

    /// 面板是否可见（逻辑状态；动画结束时与窗口可见性一致）。
    public internal(set) var isShelfVisible = false

    /// 是否锁住常开（图钉）。
    public internal(set) var isPinnedOpen = false

    /// 缩略图缓存（面板收起 15s 后整体清空）。
    let thumbnailCache = NSCache<NSString, NSImage>()
    /// 已缓存缩略图键集合（防止同一键重复自增导致诊断计数漂移）。
    var cachedThumbnailKeySet: Set<String> = []
    /// 受控缩略图解码队列：最大并发严格限制为 2，彻底杜绝全局并发队列线程暴涨与多路原图解码堆膨胀。
    let thumbnailOperationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.anshot.shelf.thumbnail"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()
    /// 在途缩略图任务记录（用于卡片滑出视口或休眠时立即取消，避免浪费线程与内存）。
    struct InFlightThumbnailTask {
        let operation: Operation
        let cancelFlag: ShelfAtomicCancelFlag
        var callbacks: [@MainActor (Bool) -> Void]
    }
    var inFlightThumbnailTasks: [UUID: InFlightThumbnailTask] = [:]

    var thumbnailCacheCount = 0
    var purgeCount = 0
    var didRequestIdleReclaim = false

    /// 测试期间静音 Toast，避免复制断言时创建额外浮窗。
    var suppressesToast = false

    // MARK: 窗口与定时器

    var triggerWindow: ShelfTriggerWindow?
    var panelWindow: ShelfPanelWindow?
    var rootView: ShelfRootView?
    var collectionEditorPopover: NSPopover?
    var collectionEditorDelegateProxy: ShelfPopoverCloseProxy?
    let quickPreviewController = ShelfQuickPreviewController()
    var hasQuickPreviewLock = false

    var hoverExpandTimer: Timer?
    var collapseTimer: Timer?
    var purgeTimer: Timer?
    var globalFlagsMonitor: Any?
    var localFlagsMonitor: Any?
    var globalMouseMoveMonitor: Any?
    var localMouseMoveMonitor: Any?
    var globalExternalClickMonitor: Any?
    var globalEscapeKeyMonitor: Any?
    var screenParametersObserver: NSObjectProtocol?
    var workspaceActivationObserver: NSObjectProtocol?
    /// 展开暂存坞之前的最近一个外部活跃应用（用于点击卡片后自动归还焦点并输入粘贴）。
    weak var previousTargetApplication: NSRunningApplication?

    /// 交互锁：右键菜单 / 便签输入 / 模态标签框期间不允许自动收起。
    var interactionLockCount = 0
    var isMouseInsidePanel = false
    var isMouseInsideTrigger = false
    /// 本次展开是否由快捷键 / 菜单栏 / 形态切换主动触发（在光标首次进入面板前避免因鼠标原本在远处而误收）。
    var openedByExplicitAction = false
    /// 缓存当前边缘触发热区包围盒（含 12pt 缓冲）：面板未展开时鼠标在其余 95% 屏幕区 1 次矩形判定直接早退。
    var cachedTriggerHotRect: NSRect = .null

    /// 动画代数令牌：展开/收起中途打断时让旧完成回调自动失效，彻底消除闪烁和迟到 orderOut。
    var animationGeneration: UInt64 = 0
    /// 是否允许在收起动画途中鼠标移回时无缝打断反弹出（仅自动滑离收起允许；按 Esc/快捷键主动关闭不允许）。
    var allowsMorphHoverReopen = false

    /// 最近一次展开所对齐的刘海几何（收起时精确缩回同一刘海位置）。
    var activeNotchGeometry: TopDockNotchGeometry = .fallback(
        in: CGRect(x: 0, y: 0, width: 1440, height: 900)
    )

    /// 当前修饰键提供器（默认读取真实 `NSEvent.modifierFlags`，测试可注入以断言防误触）。
    var modifierFlagsProvider: @MainActor () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }

    /// `discard()` 之后的最终态：任何迟到的动画完成回调都不得再建 Timer。
    var isDiscarded = false

    // MARK: 常量

    /// 壳体内容基础尺寸（不含左右 12pt 刘海耳翼、不含顶部物理刘海预留高度、不含外圈投影留白）。
    static let panelContentSize = NSSize(width: 860, height: 266)
    /// 左 / 右侧边竖向双列抽屉壳体基础宽度（舒展容纳 2 列 158pt 卡片 + 7 分段图标筛选条与顶栏按钮）。
    static let drawerContentWidth: CGFloat = 376
    static let fallbackTriggerSize = NSSize(width: 220, height: 8)
    /// 底部悬浮托盘距屏幕底沿 / 系统常驻 Dock 上沿的呼吸留白。
    static let bottomDockLiftMargin: CGFloat = 10
    /// 面板可见壳体边缘微容错（剔除透明阴影留白后，仅留 4pt 防止操作边缘按钮误收）。
    static let panelHitEdgeGrace: CGFloat = 4
    /// 光标明确甩离可见壳体超过此距离（pt）时，零等待立刻收回，手感干净利落。
    static let quickCollapseDistance: CGFloat = 28

    /// 浮层等级：状态栏之上、非激活；不抢菜单栏焦点。
    static var shelfLevel: NSWindow.Level {
        NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    }

    // MARK: 初始化

    /// - Parameters:
    ///   - store: 剪贴板历史存储（注入后可与其他模块共享）。
    ///   - preferences: 持久化偏好。
    ///   - hoverExpandDelay: 悬停展开延时（默认 60ms，既过滤快速滑过菜单栏又几乎瞬时跟手）。
    ///   - hoverCollapseDelay: 移出面板微距缓冲延时（默认 100ms；移出超 28pt 则 0ms 瞬收）。
    ///   - thumbnailPurgeDelay: 收起后缩略图缓存清理延时（默认 15s）。
    public init(
        store: ClipboardHistoryStore,
        preferences: TopDockShelfPreferences,
        hoverExpandDelay: TimeInterval = 0.06,
        hoverCollapseDelay: TimeInterval = 0.10,
        thumbnailPurgeDelay: TimeInterval = 15
    ) {
        self.store = store
        self.preferences = preferences
        self.hoverExpandDelay = max(0, hoverExpandDelay)
        self.hoverCollapseDelay = max(0, hoverCollapseDelay)
        self.thumbnailPurgeDelay = max(0, thumbnailPurgeDelay)

        thumbnailCache.countLimit = 48
        // 缩略图已降采样至 320px，18 MB 上限足够容纳全部 48 张缓存并严格封顶峰值内存。
        thumbnailCache.totalCostLimit = 18 * 1024 * 1024

        store.blacklistMatcher = ClipboardBlacklistMatcher(
            customKeywords: preferences.blacklistKeywords
        )
        store.onChange = { [weak self] in
            self?.handleStoreChange()
        }
    }

    isolated deinit {
        hoverExpandTimer?.invalidate()
        collapseTimer?.invalidate()
        purgeTimer?.invalidate()
        stopModifierMonitors()
        stopMouseMoveMonitors()
        stopExternalClickMonitor()
        stopGlobalEscapeMonitor()
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }
        if let observer = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceActivationObserver = nil
        }
    }

    // MARK: 公开生命周期

    /// 按偏好同步窗口、轮询与主题。启动与设置变更后调用。
    ///
    /// 总开关关闭时严格保证 0 窗口、0 Timer：触发条、面板、剪贴板轮询
    /// 与缩略图清理定时器全部停止。
    public func syncWithPreferences() {
        isDiscarded = false
        store.blacklistMatcher = ClipboardBlacklistMatcher(
            customKeywords: preferences.blacklistKeywords
        )
        store.updatePolicy(preferences.retentionPolicy)

        guard preferences.isEnabled else {
            teardownWindowsAndTimers()
            return
        }

        store.onChange = { [weak self] in
            self?.handleStoreChange()
        }
        if preferences.monitorClipboard {
            store.startMonitoring()
        } else {
            store.stopMonitoring()
        }
        installScreenParametersObserverIfNeeded()
        installWorkspaceActivationObserverIfNeeded()
        syncTriggerWindow()
        if let rootView {
            let willReloadVisible = (panelWindow != nil && isShelfVisible)
            rootView.applyTheme(preferences.theme, reload: !willReloadVisible)
            let placement = preferences.placement
            let geometry = TopDockNotchGeometry.resolve(for: Self.targetScreen())
            activeNotchGeometry = geometry
            rootView.applyPlacement(placement, notchTopInset: geometry.notchSafeTopInset)
            if let panel = panelWindow, isShelfVisible {
                rootView.reloadContent(preserveScroll: true)
                positionPanel(panel, geometry: geometry, placement: placement)
                rootView.resetToExpandedRestingState()
            }
        }
    }

    func installWorkspaceActivationObserverIfNeeded() {
        guard workspaceActivationObserver == nil else { return }
        captureCurrentExternalFrontmostApp()
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, let app else { return }
                if app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                    self.previousTargetApplication = app
                }
            }
        }
    }

    func captureCurrentExternalFrontmostApp() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier
        {
            previousTargetApplication = front
        }
    }

    func installScreenParametersObserverIfNeeded() {
        guard screenParametersObserver == nil else { return }
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.preferences.isEnabled else { return }
                self.positionTriggerWindow()
                if let panel = self.panelWindow, self.isShelfVisible {
                    let placement = self.preferences.placement
                    let geometry = TopDockNotchGeometry.resolve(for: Self.targetScreen())
                    self.activeNotchGeometry = geometry
                    self.rootView?.applyPlacement(placement, notchTopInset: geometry.notchSafeTopInset)
                    self.positionPanel(panel, geometry: geometry, placement: placement)
                }
            }
        }
    }

    /// 快捷键 / 菜单栏入口：立即展开或收起（不受悬停延时影响）。
    public func toggleShelf() {
        guard preferences.isEnabled else { return }
        hoverExpandTimer?.invalidate()
        hoverExpandTimer = nil
        if isShelfVisible {
            hideShelf(allowHoverReopen: false)
        } else {
            showShelf(explicit: true)
        }
    }

    /// 幂等展开入口（供设置页「立即展开暂存坞」按钮调用：未展开时展开，已展开时刷新前置而绝不反手关掉）。
    public func expandShelf() {
        guard preferences.isEnabled else { return }
        hoverExpandTimer?.invalidate()
        hoverExpandTimer = nil
        if !isShelfVisible {
            showShelf(explicit: true)
        } else if let panel = panelWindow {
            let placement = preferences.placement
            let geometry = TopDockNotchGeometry.resolve(for: Self.targetScreen())
            activeNotchGeometry = geometry
            rootView?.applyPlacement(placement, notchTopInset: geometry.notchSafeTopInset)
            rootView?.reloadContent(preserveScroll: true)
            positionPanel(panel, geometry: geometry, placement: placement)
            openedByExplicitAction = true
            panel.orderFrontRegardless()
        }
    }

    /// 截图产物回调：按偏好自动挂进暂存坞。
    ///
    /// 只引用文件路径并透传可读标题与来源应用名，通过内容哈希与剪贴板轮询无缝去重合并。
    public func pushScreenshot(
        fileURL: URL,
        title: String?,
        sourceAppName: String? = nil
    ) {
        guard preferences.autoAddScreenshots else { return }
        // addImage 内部会触发 onChange；可见面板由 handleStoreChange 统一刷新。
        store.addImage(filePath: fileURL.path, title: title, sourceAppName: sourceAppName)
    }

    /// 停用 / 退出：立即销毁全部窗口与定时器，清空缓存并触发堆回收。
    public func discard() {
        isDiscarded = true
        store.onChange = nil
        teardownWindowsAndTimers()
    }

    // MARK: 面板展开 / 收起

    func showShelf(explicit: Bool = false) {
        guard preferences.isEnabled, !isDiscarded, !isShelfVisible else { return }
        captureCurrentExternalFrontmostApp()
        purgeTimer?.invalidate()
        purgeTimer = nil
        stopModifierMonitors()

        let placement = preferences.placement
        let window = makePanelWindowIfNeeded()
        let geometry = TopDockNotchGeometry.resolve(for: Self.targetScreen())
        activeNotchGeometry = geometry
        rootView?.applyPlacement(placement, notchTopInset: geometry.notchSafeTopInset)
        rootView?.reloadContent(preserveScroll: false)
        positionPanel(window, geometry: geometry, placement: placement)

        isShelfVisible = true
        openedByExplicitAction = explicit
        animationGeneration &+= 1
        // 按当前形态真实可见壳体（不含透明阴影留白，含靠边包容判定）同步悬停态。
        if let hitRect = visiblePanelHitRect(),
            Self.rectContainsInclusiveEdge(hitRect, point: NSEvent.mouseLocation, placement: placement)
        {
            isMouseInsidePanel = true
            openedByExplicitAction = false
        }
        startExternalClickMonitor()
        startGlobalEscapeMonitorIfTrusted()

        guard shelfAnimationDuration > 0 else {
            rootView?.resetToExpandedRestingState()
            window.alphaValue = 1
            window.orderFrontRegardless()
            if explicit {
                prepareKeyboardReadyState(for: window)
            } else {
                rootView?.setKeyboardSelection(index: nil, scrollToVisible: false)
            }
            return
        }

        // 先应用形变第 0 帧再 orderFrontRegardless，彻底消除窗口首次浮出时的 1 帧完整尺寸闪烁。
        window.alphaValue = 1
        rootView?.playNotchExpandAnimation(
            notchSize: geometry.notchRect.size,
            reducesMotion: AnShotMotion.prefersReducedMotion
        )
        window.orderFrontRegardless()
        if explicit {
            prepareKeyboardReadyState(for: window)
        } else {
            rootView?.setKeyboardSelection(index: nil, scrollToVisible: false)
        }
    }

    /// 显式呼出（快捷键 ⌥V / 菜单栏）后让非激活浮层就绪接收纯键盘流（↑↓←→ / Enter / Space / ⌘1~9 / ⌘F / 直接打字）：
    /// - 全程保持 `becomesKeyOnlyIfNeeded == true`（点击卡片绝不误聚焦搜索框）；
    /// - 通过 `needsPanelToBecomeKey == true` 的专用无文本键盘宿主作为第一响应者，既稳定接管系统键盘路由，
    ///   又绝不偷偷把焦点塞进 `searchField` 吞掉左右方向键与空格快速预览键。
    func prepareKeyboardReadyState(for window: ShelfPanelWindow) {
        window.suppressKeyWindow = false
        window.makeKey()
        rootView?.focusKeyboardNavigationHost()
        if !filteredItemsForDisplay().isEmpty {
            rootView?.setKeyboardSelection(index: 0, scrollToVisible: false)
        } else {
            rootView?.setKeyboardSelection(index: nil, scrollToVisible: false)
        }
    }

    func hideShelf(allowHoverReopen: Bool = true, immediately: Bool = false) {
        guard isShelfVisible else { return }
        dismissQuickPreview(restorePanelKey: false)
        closeCollectionEditorPopover()
        // 收起时清理临时搜索词，避免窗口休眠销毁重建后残留幽灵过滤条件导致「搜索框为空却看不到新复制内容」。
        if !searchQuery.isEmpty {
            searchQuery = ""
            rootView?.clearSearchField()
        }
        rootView?.clearCardHoverStates()
        rootView?.setKeyboardSelection(index: nil, scrollToVisible: false)
        isShelfVisible = false
        isMouseInsidePanel = false
        openedByExplicitAction = false
        allowsMorphHoverReopen = allowHoverReopen && preferences.placement.supportsEdgeHover
        collapseTimer?.invalidate()
        collapseTimer = nil
        stopExternalClickMonitor()
        stopGlobalEscapeMonitor()

        guard let window = panelWindow else {
            scheduleThumbnailPurge()
            return
        }

        // 收起瞬间立刻恢复仅按需获焦并释放焦点退出 keyWindow，防止收起动画期间拦截键盘事件
        window.becomesKeyOnlyIfNeeded = true
        window.makeFirstResponder(nil)
        if window.isKeyWindow {
            window.resignKey()
        }

        animationGeneration &+= 1
        let expectedGeneration = animationGeneration

        guard !immediately, shelfCollapseDuration > 0, let rootView else {
            rootView?.resetToExpandedRestingState()
            window.orderOut(nil)
            window.alphaValue = 1
            scheduleThumbnailPurge()
            return
        }

        let notchSize = activeNotchGeometry.notchRect.size
        rootView.playNotchCollapseAnimation(
            notchSize: notchSize,
            reducesMotion: AnShotMotion.prefersReducedMotion
        ) { [weak self, weak window] in
            guard let self, let window, !self.isDiscarded else { return }
            guard !self.isShelfVisible, self.animationGeneration == expectedGeneration else { return }
            window.orderOut(nil)
            self.allowsMorphHoverReopen = false
            self.rootView?.resetToExpandedRestingState()
            self.scheduleThumbnailPurge()
        }
    }

    // MARK: 收藏级交互

    /// 单击卡片：默认直接输入到用户当前的焦点输入框（自动写剪贴板 + 最近使用置前 + 收起并投递 ⌘V）；
    /// 按住 `⌥` 单击或关闭自动粘贴开关时仅复制到剪贴板。返回是否成功（兼容旧调用点）。
    @discardableResult
    func activateCard(_ item: ShelfClipboardItem, forceCopyOnly: Bool = false) -> Bool {
        activateCardWithOutcome(item, forceCopyOnly: forceCopyOnly) != .failed
    }

    /// 单击卡片并返回精确执行结果（直接输入 / 仅复制 / 缺少辅助功能降级复制 / 失败）。
    @discardableResult
    func activateCardWithOutcome(
        _ item: ShelfClipboardItem,
        forceCopyOnly: Bool = false
    ) -> ShelfCardActivationOutcome {
        guard store.copyItemToPasteboard(item) else {
            presentToast("复制失败，来源文件可能已被移动", tone: .warning)
            return .failed
        }

        // 所有类型条目被点击使用后均更新最近使用时间并自动排到最前（置顶项仍在置顶区最前）。
        store.markItemUsed(id: item.id)

        let shouldAutoPaste = preferences.autoPasteOnClick && !forceCopyOnly
        guard shouldAutoPaste else {
            presentToast("已复制到剪贴板", tone: .success)
            return .copiedOnly
        }

        guard accessibilityTrustProvider() else {
            presentToast("已复制到剪贴板（在设置中开启辅助功能后点击即可直接输入）", tone: .info)
            return .copiedNeedsAccessibility
        }

        let targetApp = resolvePasteTargetApplication()
        // 记录本次点击前暂存坞是否持有键盘焦点（如刚使用过搜索框）或本进程处于激活态
        let panelWasKey = (panelWindow?.isKeyWindow == true)
            || (panelWindow?.firstResponder is NSText)
            || NSApp.isActive

        // 立刻解除搜索框/便签框焦点并封锁面板再次抢 keyWindow，杜绝 ⌘V 被暂存坞搜索框截胡
        panelWindow?.becomesKeyOnlyIfNeeded = true
        panelWindow?.makeFirstResponder(nil)
        panelWindow?.suppressKeyWindow = true
        if panelWindow?.isKeyWindow == true {
            panelWindow?.resignKey()
        }

        let restorePinnedPanelAfterPaste: Bool
        if isShelfVisible, !isPinnedOpen {
            // 自动粘贴场景必须立刻 orderOut 交还 WindowServer 键盘焦点，绝不能等 190ms 收起动画结束
            hideShelf(allowHoverReopen: false, immediately: true)
            restorePinnedPanelAfterPaste = false
        } else if isShelfVisible, isPinnedOpen, panelWasKey {
            // 钉住模式下若刚用过搜索框，瞬时 orderOut 强迫 WindowServer 将键盘路由还给下层目标输入框
            panelWindow?.orderOut(nil)
            restorePinnedPanelAfterPaste = true
        } else {
            restorePinnedPanelAfterPaste = false
        }

        if let dispatcher = pasteCommandDispatcher {
            let ok = dispatcher(targetApp)
            panelWindow?.suppressKeyWindow = false
            if restorePinnedPanelAfterPaste, isShelfVisible, isPinnedOpen {
                panelWindow?.orderFrontRegardless()
            }
            let outcome: ShelfCardActivationOutcome = ok ? .pastedDirectly : .copiedOnly
            // 直接输入到光标处时内容已立即可见，不再弹「已输入到当前位置」打扰；仅回退为仅复制时告知。
            if !ok {
                presentToast("已复制到剪贴板", tone: .success)
            }
            return outcome
        }

        dispatchDirectPaste(
            to: targetApp,
            panelWasKey: panelWasKey,
            restorePinnedPanel: restorePinnedPanelAfterPaste
        )
        return .pastedDirectly
    }

    func resolvePasteTargetApplication() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier
        {
            previousTargetApplication = front
            return front
        }
        if let prev = previousTargetApplication, !prev.isTerminated {
            return prev
        }
        return nil
    }

    /// 将焦点平滑交还给目标输入框所在应用并投递标准 `⌘V` 快捷键。
    func dispatchDirectPaste(
        to targetApp: NSRunningApplication?,
        panelWasKey: Bool,
        restorePinnedPanel: Bool
    ) {
        if let targetApp, !targetApp.isTerminated {
            // 若本进程激活过或非激活面板曾抢过 keyWindow，主动把目标应用拉回键盘焦点
            if NSApp.isActive || panelWasKey {
                targetApp.activate(options: [])
            }
        }
        // 非激活且从未抢焦点时仅等 40ms 等剪贴板同步；曾聚焦过搜索框/便签框时等 95ms 让 WindowServer 稳定切回原输入框
        let delayMs: Int = (NSApp.isActive || panelWasKey) ? 95 : 40
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
            if let self, let panel = self.panelWindow, panel.isKeyWindow {
                panel.makeFirstResponder(nil)
                panel.resignKey()
            }
            Self.postCommandVKeystroke()
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(70)) { [weak self] in
                guard let self else { return }
                self.panelWindow?.suppressKeyWindow = false
                if restorePinnedPanel, self.isShelfVisible, self.isPinnedOpen {
                    self.panelWindow?.orderFrontRegardless()
                }
            }
        }
    }

    static func postCommandVKeystroke() {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        let vKeyCode: CGKeyCode = 9 // kVK_ANSI_V
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        else { return }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cgSessionEventTap)
        keyUp.post(tap: .cgSessionEventTap)
    }

    /// 标记条目已被使用（如拖出或贴图后刷新最近使用顺序）。
    func markUsed(_ item: ShelfClipboardItem) {
        store.markItemUsed(id: item.id)
    }

    /// 右键「钉在屏幕上」：读图后交给 `onPinImage` 回调并记为最近使用。
    func pinImageOnScreen(_ item: ShelfClipboardItem) {
        guard item.kind == .image,
            let path = item.imagePath,
            let image = NSImage(contentsOfFile: path)
        else {
            presentToast("无法读取图片，文件可能已被移动", tone: .warning)
            return
        }
        var proposedRect = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            presentToast("无法读取图片像素", tone: .warning)
            return
        }
        store.markItemUsed(id: item.id)
        onPinImage?(cgImage, URL(fileURLWithPath: path))
    }

    func togglePin(_ item: ShelfClipboardItem) {
        store.togglePin(id: item.id)
    }

    func toggleFavorite(_ item: ShelfClipboardItem) {
        store.toggleFavorite(id: item.id)
    }

    func toggleItem(_ item: ShelfClipboardItem, inCollection collectionID: UUID) {
        store.toggleItem(item.id, inCollection: collectionID)
    }

    func addTag(_ tag: String, to item: ShelfClipboardItem) {
        store.addTag(tag, to: item.id)
    }

    func trash(_ item: ShelfClipboardItem) {
        store.moveToTrash(id: item.id)
    }

    /// 打开设置窗口并定位到「暂存坞」设置页。
    func openShelfSettings() {
        if isShelfVisible, !isPinnedOpen {
            hideShelf(allowHoverReopen: false)
        }
        onOpenSettings?()
    }

    /// 切换分组 / 收藏 / 置顶筛选范围。
    func selectScope(_ scope: ShelfScopeFilter) {
        guard scope != selectedScope else { return }
        selectedScope = scope
        rootView?.reloadContent(preserveScroll: false, animateFilterChange: true)
    }

    /// 一键直接新建自定义分组（不弹填写表单），建好后立即在分组芯片下方弹出轻量内联气泡供随时改名与选色点图标。
    @discardableResult
    func createCollectionImmediately(addingItem item: ShelfClipboardItem? = nil) -> ShelfCollection {
        let created = store.createAutoNamedCollection()
        if let item {
            store.addItem(item.id, toCollection: created.id)
        } else {
            selectedScope = .collection(created.id)
            rootView?.reloadContent(preserveScroll: false, animateFilterChange: true)
            if let anchor = rootView?.collectionChipView(for: created.id) {
                presentCollectionEditor(for: created, anchorView: anchor)
            }
        }
        return created
    }

    /// 在分组芯片正下方弹出轻量级内联编辑气泡：可直接改名、点纯彩色圆点图标换色或删除分组。
    func presentCollectionEditor(for collection: ShelfCollection, anchorView: NSView) {
        closeCollectionEditorPopover()
        guard anchorView.window != nil else { return }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true

        let editor = ShelfCollectionEditorViewController(
            collection: collection,
            onRename: { [weak self] newName in
                guard let self else { return }
                _ = self.store.updateCollection(id: collection.id, name: newName)
            },
            onColorChange: { [weak self] hex in
                guard let self else { return }
                if let latest = self.store.collection(for: collection.id) {
                    _ = self.store.updateCollection(id: latest.id, name: latest.name, colorHex: hex)
                }
            },
            onDelete: { [weak self] in
                guard let self else { return }
                if let latest = self.store.collection(for: collection.id) {
                    self.deleteCollection(latest)
                }
            },
            onClose: { [weak self] in
                self?.closeCollectionEditorPopover()
            }
        )
        popover.contentViewController = editor
        let proxy = ShelfPopoverCloseProxy { [weak self] in
            guard let self else { return }
            self.collectionEditorPopover = nil
            self.collectionEditorDelegateProxy = nil
            self.popInteractionLock()
        }
        popover.delegate = proxy
        collectionEditorPopover = popover
        collectionEditorDelegateProxy = proxy

        pushInteractionLock()
        NSApp.activate(ignoringOtherApps: true)
        panelWindow?.makeKeyAndOrderFront(nil)
        let preferredEdge: NSRectEdge = preferences.placement == .bottomDock ? .minY : .maxY
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: preferredEdge)
    }

    func closeCollectionEditorPopover() {
        guard let popover = collectionEditorPopover else { return }
        collectionEditorPopover = nil
        popover.performClose(nil)
    }

    func updateCollectionColor(_ collection: ShelfCollection, colorHex: String) {
        _ = store.updateCollection(id: collection.id, name: collection.name, colorHex: colorHex)
    }

    func deleteCollection(_ collection: ShelfCollection) {
        if selectedScope == .collection(collection.id) {
            selectedScope = .all
        }
        store.deleteCollection(id: collection.id)
    }

    /// 新建标签输入框（模态；期间锁住自动收起）。
    func promptNewTag(for item: ShelfClipboardItem) {
        pushInteractionLock()
        defer { popInteractionLock() }
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "添加标签"
        alert.informativeText = "为「\(item.displayTitle)」添加一个标签"
        alert.alertStyle = .informational
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "标签名"
        alert.accessoryView = field
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field

        if alert.runModal() == .alertFirstButtonReturn {
            let tag = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { return }
            store.addTag(tag, to: item.id)
        }
    }

    /// 筛选类型（面板顶栏分段胶囊）。重复点击同一分类不产生无谓刷新。
    func selectKind(_ kind: ClipboardItemKind?) {
        guard kind != selectedKind else { return }
        selectedKind = kind
        rootView?.reloadContent(preserveScroll: false, animateFilterChange: true)
    }

    /// 实时搜索。
    func updateSearchQuery(_ query: String) {
        searchQuery = query
        rootView?.reloadContent(preserveScroll: false)
    }

    /// 切换主题并持久化，同时通知设置页可视化选择器实时双向同步。
    func selectTheme(_ theme: TopDockShelfTheme) {
        guard preferences.theme != theme else { return }
        preferences.theme = theme
        rootView?.applyTheme(theme)
        onThemeChanged?(theme)
    }

    /// 切换暂存坞停靠形态并持久化；若当前处于展开态则原地无缝切换至新位置并保持可见。
    public func selectPlacement(_ newPlacement: TopDockShelfPlacement) {
        guard preferences.placement != newPlacement else { return }
        dismissQuickPreview(restorePanelKey: false)
        preferences.placement = newPlacement
        hoverExpandTimer?.invalidate()
        hoverExpandTimer = nil
        collapseTimer?.invalidate()
        collapseTimer = nil
        syncTriggerWindow()

        if let panel = panelWindow, let rootView {
            let geometry = TopDockNotchGeometry.resolve(for: Self.targetScreen())
            activeNotchGeometry = geometry
            rootView.stopMorphDriver()
            if isShelfVisible && shelfAnimationDuration > 0 {
                // 先隐身旧轮廓再变更窗口 frame，杜绝切形态瞬间的 1 帧旧尺寸残影。
                rootView.hideShellFrameForPlacementTransition()
            }
            rootView.applyPlacement(newPlacement, notchTopInset: geometry.notchSafeTopInset)
            rootView.reloadContent(preserveScroll: false)
            positionPanel(panel, geometry: geometry, placement: newPlacement)
            if isShelfVisible {
                // 实时切换位置后，鼠标尚停留在旧位置，进入显式保护避免新面板被秒收。
                openedByExplicitAction = true
                isMouseInsidePanel = visiblePanelHitRect().map {
                    Self.rectContainsInclusiveEdge($0, point: NSEvent.mouseLocation, placement: newPlacement)
                } ?? false
                if isMouseInsidePanel {
                    openedByExplicitAction = false
                }
                if shelfAnimationDuration > 0 {
                    rootView.playNotchExpandAnimation(
                        notchSize: geometry.notchRect.size,
                        reducesMotion: AnShotMotion.prefersReducedMotion
                    )
                } else {
                    rootView.resetToExpandedRestingState()
                }
                panel.orderFrontRegardless()
            }
        }
        onPlacementChanged?(newPlacement)
    }

    /// 图钉：锁住常开 / 解除锁定。
    func togglePinnedOpen() {
        isPinnedOpen.toggle()
        if isPinnedOpen {
            collapseTimer?.invalidate()
            collapseTimer = nil
        } else if !isMouseInsidePanel, interactionLockCount == 0, isShelfVisible {
            scheduleCollapse()
        }
        rootView?.updatePinAppearance()
    }

    /// 带二次确认的清空入口（顶栏垃圾桶按钮调用，防误触一键清空）。
    func confirmAndClearShelf() {
        pushInteractionLock()
        defer { popInteractionLock() }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "清空暂存坞未置顶内容？"
        alert.informativeText = "已置顶条目与便签会被保留，其余记录将移入回收站，可在设置中彻底清理。"
        let confirm = alert.addButton(withTitle: "清空")
        confirm.hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        clearShelf()
    }

    /// 清空暂存坞（保留置顶条目，其余进回收站）。
    func clearShelf() {
        store.clearAllUnpinned()
        rootView?.reloadContent(preserveScroll: false)
    }

    // MARK: 便签

    func beginNoteComposition() {
        guard preferences.isEnabled else { return }
        if rootView?.isNoteComposerVisible == true {
            rootView?.showNoteComposer()
            return
        }
        if !isShelfVisible {
            showShelf(explicit: true)
        }
        pushInteractionLock()
        rootView?.showNoteComposer()
    }

    func commitNote(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            store.addNote(trimmed)
        }
        rootView?.hideNoteComposer()
        popInteractionLock()
    }

    func cancelNoteComposition() {
        rootView?.hideNoteComposer()
        popInteractionLock()
    }

    // MARK: 查询

    /// 面板当前展示的条目（收藏/置顶/分组范围 + 类型筛选 + 关键词，最近点击使用置前）。
    func filteredItemsForDisplay() -> [ShelfClipboardItem] {
        switch selectedScope {
        case .all:
            return store.filteredItems(kind: selectedKind, query: searchQuery)
        case .favorites:
            return store.filteredItems(kind: selectedKind, query: searchQuery, favoritesOnly: true)
        case .pinned:
            return store.filteredItems(kind: selectedKind, query: searchQuery, pinnedOnly: true)
        case .collection(let id):
            return store.filteredItems(kind: selectedKind, query: searchQuery, collectionID: id)
        }
    }

    /// O(1) 读取已命中内存缓存的缩略图（绝不触发磁盘 I/O 或解码，供滚动主线程零阻塞使用）。
    func cachedThumbnail(for item: ShelfClipboardItem) -> NSImage? {
        let key = "thumb-\(item.id.uuidString)" as NSString
        return thumbnailCache.object(forKey: key)
    }

    /// 异步在受控后台队列（最大并发 2）读取磁盘缩略图或降采样解码，全程包在 `autoreleasepool` 内；
    /// 完成后回到主线程写入缓存并通知目标卡片；解码失败或取消时传 `false` 以便卡片后续重试。
    func requestThumbnailAsync(
        for item: ShelfClipboardItem,
        onFinished: @escaping @MainActor (Bool) -> Void
    ) {
        let keyString = "thumb-\(item.id.uuidString)"
        if thumbnailCache.object(forKey: keyString as NSString) != nil {
            onFinished(true)
            return
        }
        guard let url = item.imageURL else {
            onFinished(false)
            return
        }
        if var existing = inFlightThumbnailTasks[item.id] {
            existing.callbacks.append(onFinished)
            inFlightThumbnailTasks[item.id] = existing
            return
        }
        let itemID = item.id
        let diskCacheURL = store.diskThumbnailURL(for: itemID)
        let cancelFlag = ShelfAtomicCancelFlag()
        let operation = BlockOperation { [weak self] in
            guard !cancelFlag.isCancelled else { return }
            // 优先读取/懒生成 320px 磁盘轻缩略图（~15-25KB JPEG），全程在 autoreleasepool 内立即排空临时缓冲。
            let cgImage = ClipboardHistoryStore.loadOrCreateDiskThumbnailCGImage(
                sourceURL: url,
                cacheURL: diskCacheURL,
                maxPixelSize: 320
            )
            guard !cancelFlag.isCancelled else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let task = self.inFlightThumbnailTasks.removeValue(forKey: itemID) else {
                    return
                }
                guard !self.isDiscarded, !task.cancelFlag.isCancelled else {
                    for callback in task.callbacks {
                        callback(false)
                    }
                    return
                }
                if let cgImage {
                    let image = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                    let cost = Self.estimatedCost(of: image)
                    self.thumbnailCache.setObject(image, forKey: keyString as NSString, cost: cost)
                    if self.cachedThumbnailKeySet.insert(keyString).inserted {
                        self.thumbnailCacheCount += 1
                    }
                    for callback in task.callbacks {
                        callback(true)
                    }
                } else {
                    for callback in task.callbacks {
                        callback(false)
                    }
                }
            }
        }
        inFlightThumbnailTasks[itemID] = InFlightThumbnailTask(
            operation: operation,
            cancelFlag: cancelFlag,
            callbacks: [onFinished]
        )
        thumbnailOperationQueue.addOperation(operation)
    }

    /// 取消单张卡片的在途缩略图解码（卡片滑出可视缓冲区时调用）。
    func cancelThumbnailRequest(for itemID: UUID) {
        guard let task = inFlightThumbnailTasks.removeValue(forKey: itemID) else { return }
        task.cancelFlag.cancel()
        task.operation.cancel()
    }

    /// 取消全部在途缩略图解码任务（面板休眠或销毁时调用）。
    func cancelAllThumbnailRequests() {
        let tasks = inFlightThumbnailTasks.values
        inFlightThumbnailTasks.removeAll()
        for task in tasks {
            task.cancelFlag.cancel()
            task.operation.cancel()
        }
        thumbnailOperationQueue.cancelAllOperations()
    }

    /// 同步缩略图（供离屏快照、测试或兜底路径使用；按条目 id 缓存，收起 15s 后整体清空）。
    func thumbnail(for item: ShelfClipboardItem) -> NSImage? {
        let keyString = "thumb-\(item.id.uuidString)"
        let key = keyString as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }
        guard let image = store.thumbnail(for: item, maxPixelSize: 320) else { return nil }
        let cost = Self.estimatedCost(of: image)
        thumbnailCache.setObject(image, forKey: key, cost: cost)
        if cachedThumbnailKeySet.insert(keyString).inserted {
            thumbnailCacheCount += 1
        }
        return image
    }

    /// 拖出到其他应用时使用的剪贴板载荷（图片带 PNG + TIFF + 文件 URL）。
    func dragPasteboardItems(for item: ShelfClipboardItem) -> [NSPasteboardItem] {
        switch item.kind {
        case .image:
            if let path = item.imagePath,
                let data = try? Data(contentsOf: URL(fileURLWithPath: path))
            {
                let pasteboardItem = NSPasteboardItem()
                pasteboardItem.setString(
                    URL(fileURLWithPath: path).absoluteString,
                    forType: .fileURL
                )
                pasteboardItem.setData(data, forType: .png)
                if let rep = NSBitmapImageRep(data: data),
                    let tiff = rep.tiffRepresentation
                {
                    pasteboardItem.setData(tiff, forType: .tiff)
                }
                return [pasteboardItem]
            }
            return stringPasteboardItems(item.textContent ?? item.displayTitle)

        case .file:
            let urls = item.fileURLs
                .map { URL(fileURLWithPath: $0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            return urls.map { url in
                let pasteboardItem = NSPasteboardItem()
                pasteboardItem.setString(url.absoluteString, forType: .fileURL)
                return pasteboardItem
            }

        case .text, .link, .note:
            return stringPasteboardItems(item.textContent ?? item.title)

        case .color:
            return stringPasteboardItems(item.colorHex ?? item.textContent ?? item.title)
        }
    }

    func stringPasteboardItems(_ text: String) -> [NSPasteboardItem] {
        guard !text.isEmpty else { return [] }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(text, forType: .string)
        return [pasteboardItem]
    }

}
