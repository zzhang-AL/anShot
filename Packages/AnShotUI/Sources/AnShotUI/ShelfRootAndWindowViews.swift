//
//  ShelfRootAndWindowViews.swift
//  AnShotUI
//
//  灵动暂存坞面板根视图、120Hz 刘海形变动画、面板窗口与触发条窗口。
//

import AnShotCore
import AppKit
import ApplicationServices
import QuartzCore

// MARK: - 面板根视图

/// 轻量 `CADisplayLink` 弱引用桥接器：避免 `CADisplayLink` 强持有 `ShelfRootView` 形成保留环。
@MainActor
private final class ShelfDisplayLinkProxy: NSObject {
    weak var owner: ShelfRootView?

    init(owner: ShelfRootView) {
        self.owner = owner
    }

    @available(macOS 14.0, *)
    @objc func onDisplayLink(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.handleMorphDisplayLink(link)
    }
}

/// 轻量翻转坐标系容器，保证壳体遮罩、刘海耳翼、顶栏与卡片全程严格使用左上原点（`y = 0` 紧贴屏幕最顶缘）。
private final class ShelfFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 暂存坞纯键盘导航的专用第一响应者宿主：
/// - 声明 `needsPanelToBecomeKey = true` 使 `becomesKeyOnlyIfNeeded == true` 的非激活 `NSPanel`
///   在后台按 `⌥V` 呼出时也能 100% 稳定接管系统键盘事件，同时完全不激活 `NSApp`、不抢顶部菜单栏；
/// - 自身并非 `NSText`，彻底杜绝 `searchField` 抢焦点吞掉 `← / →` 方向键与 `Space` 快速预览键。
private final class ShelfKeyboardFocusHostView: NSView {
    var onKeyEvent: ((NSEvent) -> Bool)?
    var onKeyEquivalent: ((NSEvent) -> Bool)?

    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onKeyEquivalent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if onKeyEvent?(event) == true { return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        window?.cancelOperation(sender)
    }
}

/// 暂存坞面板内容：透明阴影宿主 + 刘海一体灵动岛壳体（GPU 120Hz 弹簧生长/收回）+ 内容层。
final class ShelfRootView: NSView, NSSearchFieldDelegate {

    // MARK: 回调

    /// 鼠标进入 / 离开面板（控制器据此调度 350ms 自动收起）。
    var onHoverChanged: ((Bool) -> Void)?

    // MARK: 几何常量

    /// 为 GPU 形状投影预留的透明留白（顶边为 0，使壳体严丝合缝贴齐屏幕顶部/物理刘海）。
    static let horizontalShadowPad: CGFloat = 18
    static let bottomShadowPad: CGFloat = 22
    /// 刘海耳翼外翻凹弧半径。
    static let earRadius: CGFloat = 12

    // MARK: 状态

    private(set) var theme: TopDockShelfTheme
    private(set) var placement: TopDockShelfPlacement
    private weak var controller: TopDockShelfController?

    /// 当前顶部物理刘海预留高度（仅 `.topNotch` 刘海屏 ≈ 32~38pt，其余形态与无刘海屏 = 0）。
    private(set) var notchTopInset: CGFloat = 0

    /// 顶栏三种编排模式：顶部物理刘海双行避让 / 紧凑单行横排 / 左右侧边竖向抽屉。
    private enum HeaderLayoutMode: Equatable {
        case notch
        case horizontalCompact
        case verticalDrawer
    }

    private var headerLayoutMode: HeaderLayoutMode?

    /// 负责承载 GPU 120Hz 变形与实时形状投影的灵动岛壳体宿主（与 `stageClipView` 同步缩放）。
    private let stageShadowView = ShelfFlippedView()
    /// 裁剪成刘海耳翼轮廓的壳体内容容器（毛玻璃 + 染色膜 + 装饰 + 前景控件）。
    private let stageClipView = ShelfFlippedView()
    private let stageMaskLayer = CAShapeLayer()
    private let stageBorderLayer = CAShapeLayer()
    /// 顶栏与卡片等前景内容容器：独立做错峰淡入/先淡出，缩放进出刘海时绝不被压扁变形。
    private let contentOverlayView = ShelfFlippedView()
    /// 专用键盘导航第一响应者宿主（零尺寸不拦截鼠标命中，仅在显式呼出时承载纯键盘焦点）。
    private let keyboardFocusHost = ShelfKeyboardFocusHostView(frame: .zero)

    // MARK: 120Hz 实时几何形变弹簧引擎状态

    private var morphWidthSpring = ShelfSpring1D(value: 1)
    private var morphHeightSpring = ShelfSpring1D(value: 1)
    private var morphTarget: CGFloat = 1
    private var morphNotchSize = CGSize(width: 196, height: 34)
    private var isMorphAnimating = false
    private var isFadeCollapsing = false
    private var fadeCollapseGeneration: Int = 0
    private var morphLastTimestamp: CFTimeInterval = 0
    private var morphCompletion: (@MainActor () -> Void)?
    private var morphDisplayLinkObj: AnyObject?
    private var morphFallbackTimer: Timer?
    /// 当前外观下的阴影基准参数（动画中随形变平滑呼吸缩放）。
    private var baseShadowOpacity: Float = 0.18
    private var baseShadowRadius: CGFloat = 14
    private var baseShadowOffsetX: CGFloat = 0
    private var baseShadowOffsetY: CGFloat = -5

    private let effectView = NSVisualEffectView()
    private let fillView = ShelfFillView()
    private let decorationView = ShelfDecorationView()
    /// 刘海屏双行顶栏模式：刘海左右眉区（左标题+防误触微标 / 中留空给物理刘海 / 右主题+操作）+ 下方筛选搜索栏。
    private let notchLeadingRow = NSStackView()
    private let notchTrailingRow = NSStackView()
    private let notchFilterRow = NSStackView()
    private let antiTouchBadgeLabel = NSTextField(labelWithString: "")
    private let topBar = NSStackView()
    private let titleLabel = NSTextField(labelWithString: "暂存坞")
    private let searchField = NSSearchField()
    private lazy var searchCapsule = ShelfSearchCapsuleView(searchField: searchField)
    private var searchCapsuleWidthConstraint: NSLayoutConstraint?
    private let divider = ShelfDividerView()
    private let actionDivider = ShelfDividerView()
    private let themeStack = NSStackView()
    private let actionStack = NSStackView()
    private let filterBar = ShelfFilterBarView()
    private let collectionBar = ShelfCollectionBarView()
    private let composer = ShelfNoteComposerView()
    private let scrollView = ShelfHorizontalScrollView()
    private let cardsContainer = ShelfCardsContainerView()
    private let emptyStateView = ShelfEmptyStateView()

    private var placementMenuButton: ShelfPillButton?
    private var themeMenuButton: ShelfPillButton?
    private var pinButton: ShelfPillButton?
    private var clearButton: ShelfPillButton?
    private var noteButton: ShelfPillButton?
    private var settingsButton: ShelfPillButton?
    private var tracking: NSTrackingArea?
    private var lastTrackedStageFrame: NSRect = .zero
    private var lastRenderedSnapshotKey: String?
    private nonisolated(unsafe) var clipBoundsObserver: NSObjectProtocol?

    /// 可见刘海壳体在本视图坐标系下的真实矩形（不含外圈透明阴影边距）。
    var visibleStageFrame: NSRect {
        stageShadowView.bounds.width > 1 ? stageShadowView.frame : bounds
    }

    override var isFlipped: Bool { true }

    // MARK: 初始化

    init(theme: TopDockShelfTheme, placement: TopDockShelfPlacement = .topNotch) {
        self.theme = theme
        self.placement = placement
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        stageShadowView.wantsLayer = true
        stageShadowView.layer?.masksToBounds = false
        addSubview(stageShadowView)

        stageClipView.wantsLayer = true
        stageClipView.layer?.mask = stageMaskLayer
        stageShadowView.addSubview(stageClipView)

        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        stageClipView.addSubview(effectView)

        stageClipView.addSubview(fillView)
        decorationView.wantsLayer = true
        stageClipView.addSubview(decorationView)

        contentOverlayView.wantsLayer = true
        stageClipView.addSubview(contentOverlayView)

        keyboardFocusHost.onKeyEvent = { [weak self] event in
            guard let panel = self?.window as? ShelfPanelWindow else { return false }
            return panel.dispatchShelfKeyDown(event)
        }
        keyboardFocusHost.onKeyEquivalent = { [weak self] event in
            guard let panel = self?.window as? ShelfPanelWindow else { return false }
            return panel.dispatchShelfKeyEquivalent(event)
        }
        addSubview(keyboardFocusHost)

        configureTopBar()
        contentOverlayView.addSubview(topBar)
        contentOverlayView.addSubview(notchLeadingRow)
        contentOverlayView.addSubview(notchTrailingRow)
        contentOverlayView.addSubview(notchFilterRow)

        collectionBar.onSelectScope = { [weak self] scope in
            self?.controller?.selectScope(scope)
        }
        collectionBar.onCreateCollection = { [weak self] in
            self?.controller?.createCollectionImmediately(addingItem: nil)
        }
        collectionBar.onEditCollection = { [weak self] collection, anchor in
            self?.controller?.presentCollectionEditor(for: collection, anchorView: anchor)
        }
        collectionBar.onDeleteCollection = { [weak self] collection in
            self?.controller?.deleteCollection(collection)
        }
        collectionBar.onContextMenuLock = { [weak self] locked in
            if locked {
                self?.controller?.pushInteractionLock()
            } else {
                self?.controller?.popInteractionLock()
            }
        }
        contentOverlayView.addSubview(collectionBar)

        composer.isHidden = true
        composer.onCommit = { [weak self] text in
            self?.controller?.commitNote(text)
        }
        composer.onCancel = { [weak self] in
            self?.controller?.cancelNoteComposition()
        }
        contentOverlayView.addSubview(composer)

        scrollView.wantsLayer = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.contentView.wantsLayer = true
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = cardsContainer
        scrollView.onDidScroll = { [weak self] in
            guard let self else { return }
            self.cardsContainer.clearActiveHoverIfNeeded()
            self.cardsContainer.syncVisibleCards(for: self.scrollView.contentView.bounds)
        }
        scrollView.onScrollActivityChanged = { [weak self] scrolling in
            self?.cardsContainer.isHoverSuspendedForScrolling = scrolling
        }
        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.scrollView.isApplyingInternalScroll else { return }
                self.cardsContainer.syncVisibleCards(for: self.scrollView.contentView.bounds)
            }
        }
        contentOverlayView.addSubview(scrollView)

        emptyStateView.theme = theme
        contentOverlayView.addSubview(emptyStateView)

        stageBorderLayer.fillColor = nil
        stageBorderLayer.lineWidth = 0.85
        stageClipView.layer?.addSublayer(stageBorderLayer)

        applyPlacementConfiguration(placement)
        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    deinit {
        if let observer = clipBoundsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 切换停靠形态并立即同步滚动方向、卡片网格与壳体布局。
    func applyPlacement(_ newPlacement: TopDockShelfPlacement, notchTopInset newNotchInset: CGFloat) {
        let resolvedNotch = newPlacement == .topNotch ? max(0, newNotchInset) : 0
        let changed = (newPlacement != placement) || (abs(notchTopInset - resolvedNotch) > 0.5)
        placement = newPlacement
        notchTopInset = resolvedNotch
        applyPlacementConfiguration(newPlacement)
        updatePlacementSelection()
        if changed {
            lastRenderedSnapshotKey = nil
            needsLayout = true
            needsDisplay = true
        }
    }

    private func applyPlacementConfiguration(_ targetPlacement: TopDockShelfPlacement) {
        decorationView.placement = targetPlacement
        if targetPlacement.isVerticalLayout {
            scrollView.scrollAxis = .vertical
            cardsContainer.layoutMode = .verticalGrid(columns: 2)
        } else {
            scrollView.scrollAxis = .horizontal
            cardsContainer.layoutMode = .horizontal
        }
        updateShadowOffsetForPlacement()
    }

    private func updateShadowOffsetForPlacement() {
        switch placement {
        case .leftEdge:
            baseShadowOffsetX = 5
            baseShadowOffsetY = -5
        case .rightEdge:
            baseShadowOffsetX = -5
            baseShadowOffsetY = -5
        case .topNotch, .bottomDock, .floatingCenter:
            baseShadowOffsetX = 0
            baseShadowOffsetY = -6
        }
        stageShadowView.layer?.shadowOffset = CGSize(width: baseShadowOffsetX, height: baseShadowOffsetY)
    }

    /// 隐身旧帧（供原地切换形态时消除旧尺寸轮廓在窗口 resize 瞬间的 1 帧残影）。
    func hideShellFrameForPlacementTransition() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stageShadowView.layer?.opacity = 0
        CATransaction.commit()
    }

    /// 让纯键盘导航宿主成为第一响应者（绝不落进搜索框，保证 ↑↓←→ / Space / Enter / ⌘1~9 全通）。
    func focusKeyboardNavigationHost() {
        window?.makeFirstResponder(keyboardFocusHost)
    }

    /// 清空搜索栏内容并退回卡片键盘导航模式（供双段 Esc 优先清搜索词使用）。
    func clearSearchField() {
        searchField.stringValue = ""
        searchCapsule.isFocused = false
        if let window, window.firstResponder is NSText {
            window.makeFirstResponder(keyboardFocusHost)
        }
    }

    /// 同步顶部刘海预留高度，确保顶栏与卡片永远避开 MacBook 物理摄像头刘海（仅 `.topNotch` 生效）。
    func updateNotchTopInset(_ inset: CGFloat) {
        let clamped = placement == .topNotch ? max(0, inset) : 0
        guard abs(notchTopInset - clamped) > 0.5 else { return }
        notchTopInset = clamped
        needsLayout = true
    }

    // MARK: GPU 120Hz 刘海实时几何形变（Shape Morph）动画

    /// 停止所有进行中的 120Hz DisplayLink / Timer（窗口移除或销毁时务必调用，保证空闲 0 功耗）。
    func stopMorphDriver() {
        if #available(macOS 14.0, *), let link = morphDisplayLinkObj as? CADisplayLink {
            link.invalidate()
        }
        morphDisplayLinkObj = nil
        morphFallbackTimer?.invalidate()
        morphFallbackTimer = nil
        isMorphAnimating = false
        isFadeCollapsing = false
        fadeCollapseGeneration &+= 1
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopMorphDriver()
            morphCompletion = nil
        }
    }

    /// 取消任何进行中的几何形变并瞬时复位到完整展开终态（用于测试、静态渲染或无动画模式）。
    func resetToExpandedRestingState() {
        stopMorphDriver()
        morphCompletion = nil
        morphWidthSpring = ShelfSpring1D(value: 1, velocity: 0)
        morphHeightSpring = ShelfSpring1D(value: 1, velocity: 0)
        morphTarget = 1
        applyCurrentMorphGeometry(isExpanding: true)
    }

    /// 以 120Hz ProMotion 实时几何形变从物理刘海（严丝合缝 1:1 居中顶缘）丝滑生长展开。
    func playNotchExpandAnimation(
        notchSize: CGSize,
        reducesMotion: Bool
    ) {
        layoutSubtreeIfNeeded()
        morphNotchSize = notchSize
        morphCompletion = nil

        if reducesMotion {
            stopMorphDriver()
            morphWidthSpring = ShelfSpring1D(value: 1, velocity: 0)
            morphHeightSpring = ShelfSpring1D(value: 1, velocity: 0)
            morphTarget = 1
            applyCurrentMorphGeometry(isExpanding: true)
            if let stageLayer = stageShadowView.layer {
                stageLayer.removeAllAnimations()
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.12
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                stageLayer.opacity = 1
                stageLayer.add(fade, forKey: "notch-expand-fade")
            }
            return
        }

        // 若此前未处于运动状态（全新展开），按当前形态的物理主轴精准赋予初速度；
        // 若正在收回中途被打断，保留当前瞬时位置与物理速度无缝反转生长！
        if !isMorphAnimating {
            switch placement {
            case .topNotch, .bottomDock:
                // 宽翼先行、高度液态跟进，呈现舒展呼吸感。
                morphWidthSpring = ShelfSpring1D(value: 0, velocity: 0.9)
                morphHeightSpring = ShelfSpring1D(value: 0, velocity: 0.25)
            case .leftEdge, .rightEdge:
                // 侧边抽屉：纵轴略先舒展、抽屉宽度优雅拉出。
                morphWidthSpring = ShelfSpring1D(value: 0, velocity: 0.45)
                morphHeightSpring = ShelfSpring1D(value: 0, velocity: 0.85)
            case .floatingCenter:
                // 居中独立浮窗：双轴同频干脆弹出，拒绝橡皮泥形变。
                morphWidthSpring = ShelfSpring1D(value: 0, velocity: 0.7)
                morphHeightSpring = ShelfSpring1D(value: 0, velocity: 0.7)
            }
        }
        morphTarget = 1
        applyCurrentMorphGeometry(isExpanding: true)
        startMorphDriver()
    }

    /// 以 120Hz ProMotion 实时几何形变严格居中、贴齐顶缘丝滑吸回物理刘海。
    func playNotchCollapseAnimation(
        notchSize: CGSize,
        reducesMotion: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        layoutSubtreeIfNeeded()
        scrollView.stopAllMomentumAndPhysics()
        morphNotchSize = notchSize

        if reducesMotion {
            stopMorphDriver()
            morphCompletion = nil
            guard let stageLayer = stageShadowView.layer else {
                completion()
                return
            }
            fadeCollapseGeneration &+= 1
            let expectedFadeGen = fadeCollapseGeneration
            isFadeCollapsing = true
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard let self, self.fadeCollapseGeneration == expectedFadeGen else { return }
                    self.isFadeCollapsing = false
                    completion()
                }
            }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = stageLayer.presentation()?.opacity ?? 1
            fade.toValue = 0
            fade.duration = 0.14
            fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
            stageLayer.opacity = 0
            stageLayer.add(fade, forKey: "notch-collapse-fade")
            CATransaction.commit()
            return
        }

        if !isMorphAnimating {
            switch placement {
            case .topNotch, .bottomDock:
                // 下巴先温柔提收，双翼紧随优雅归位；收起比展开快约 28%。
                morphWidthSpring = ShelfSpring1D(value: 1, velocity: -0.35)
                morphHeightSpring = ShelfSpring1D(value: 1, velocity: -0.85)
            case .leftEdge, .rightEdge:
                // 侧边抽屉：宽度率先利落收回侧壁，高度顺势微收，绝不先缩矮再侧移。
                morphWidthSpring = ShelfSpring1D(value: 1, velocity: -0.9)
                morphHeightSpring = ShelfSpring1D(value: 1, velocity: -0.35)
            case .floatingCenter:
                // 居中独立浮窗：双轴同频轻快收敛。
                morphWidthSpring = ShelfSpring1D(value: 1, velocity: -0.85)
                morphHeightSpring = ShelfSpring1D(value: 1, velocity: -0.85)
            }
        }
        morphTarget = 0
        morphCompletion = completion
        applyCurrentMorphGeometry(isExpanding: false)
        startMorphDriver()
    }

    private func startMorphDriver() {
        isMorphAnimating = true
        morphLastTimestamp = CACurrentMediaTime()

        if #available(macOS 14.0, *) {
            if morphDisplayLinkObj == nil {
                let proxy = ShelfDisplayLinkProxy(owner: self)
                let link = displayLink(
                    target: proxy,
                    selector: #selector(ShelfDisplayLinkProxy.onDisplayLink(_:))
                )
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                morphDisplayLinkObj = link
            }
            return
        }

        if morphFallbackTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepMorphFrame(timestamp: CACurrentMediaTime())
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            morphFallbackTimer = timer
        }
    }

    @available(macOS 14.0, *)
    fileprivate func handleMorphDisplayLink(_ link: CADisplayLink) {
        stepMorphFrame(timestamp: link.timestamp)
    }

    /// 当前 120Hz 实时几何形变驱动器或减弱动态效果淡出收起动画是否活跃。
    var isMorphOrCollapseAnimating: Bool { isMorphAnimating || isFadeCollapsing }

    #if DEBUG
    /// 测试观测别名：当前 120Hz 实时几何形变驱动器或减弱动态效果淡出收起动画是否活跃。
    var isMorphAnimatingForTesting: Bool { isMorphOrCollapseAnimating }

    /// 供动画单测与抽帧探针直接推进物理步长（与真实 120Hz DisplayLink 100% 同一条执行路径）。
    func stepMorphForTesting(dt: CGFloat) {
        guard isMorphAnimating else { return }
        advanceMorphPhysics(dt: dt)
    }
    #endif

    private func stepMorphFrame(timestamp: CFTimeInterval) {
        guard isMorphAnimating else {
            stopMorphDriver()
            return
        }
        let dt: CGFloat
        if morphLastTimestamp > 0, timestamp > morphLastTimestamp {
            dt = CGFloat(timestamp - morphLastTimestamp)
        } else {
            dt = 1.0 / 120.0
        }
        morphLastTimestamp = timestamp
        advanceMorphPhysics(dt: dt)
    }

    private func advanceMorphPhysics(dt: CGFloat) {
        let isExpanding = morphTarget > 0.5
        if isExpanding {
            switch placement {
            case .topNotch, .bottomDock:
                // 临界阻尼偏柔张力（ζ≈0.94，零廉价回弹）：双翼先舒展、下巴液态跟进，~290ms 丝滑停泊。
                morphWidthSpring.step(target: 1, stiffness: 380, damping: 37.0, dt: dt)
                morphHeightSpring.step(target: 1, stiffness: 305, damping: 33.5, dt: dt)
            case .leftEdge, .rightEdge:
                // 侧边抽屉：干脆利落贴壁滑出（~215ms 停稳，拒绝迟缓拖沓）。
                morphHeightSpring.step(target: 1, stiffness: 470, damping: 41.0, dt: dt)
                morphWidthSpring.step(target: 1, stiffness: 410, damping: 38.2, dt: dt)
            case .floatingCenter:
                // 居中独立浮窗：双轴同频干脆弹出（~180ms），对齐 Spotlight / Raycast 手感。
                morphWidthSpring.step(target: 1, stiffness: 560, damping: 45.2, dt: dt)
                morphHeightSpring.step(target: 1, stiffness: 560, damping: 45.2, dt: dt)
            }
        } else {
            switch placement {
            case .topNotch, .bottomDock:
                // 退出比进入更快 ~28%（Impeccable 动效铁律）：下巴率先优雅收束，双翼顺势融回边缘，~200ms 干净隐身。
                morphHeightSpring.step(target: 0, stiffness: 560, damping: 45.5, dt: dt)
                morphWidthSpring.step(target: 0, stiffness: 450, damping: 40.5, dt: dt)
            case .leftEdge, .rightEdge:
                // 侧边抽屉收起：宽度率先极速吸回侧壁，高度顺势归位（~160ms，显著快于展开）。
                morphWidthSpring.step(target: 0, stiffness: 680, damping: 50.0, dt: dt)
                morphHeightSpring.step(target: 0, stiffness: 550, damping: 44.8, dt: dt)
            case .floatingCenter:
                // 居中独立浮窗收起：双轴同频极速消隐（~130ms）。
                morphWidthSpring.step(target: 0, stiffness: 760, damping: 53.5, dt: dt)
                morphHeightSpring.step(target: 0, stiffness: 760, damping: 53.5, dt: dt)
            }
        }

        applyCurrentMorphGeometry(isExpanding: isExpanding)

        if morphWidthSpring.isSettled(near: morphTarget)
            && morphHeightSpring.isSettled(near: morphTarget)
        {
            morphWidthSpring = ShelfSpring1D(value: morphTarget, velocity: 0)
            morphHeightSpring = ShelfSpring1D(value: morphTarget, velocity: 0)
            applyCurrentMorphGeometry(isExpanding: isExpanding)
            let done = morphCompletion
            morphCompletion = nil
            stopMorphDriver()
            done?()
        }
    }

    /// 四层同频 GPU 编排：壳体轮廓 + 动态投影光晕 + 顶栏与装饰 + 可见卡片中心向外微涟漪（零 Layout 触发、零卡片重绘）。
    private func applyCurrentMorphGeometry(isExpanding: Bool) {
        let stageBounds = stageShadowView.bounds
        guard stageBounds.width > 1, stageBounds.height > 1 else { return }

        let wp = max(0, min(1, morphWidthSpring.value))
        let hp = max(0, min(1, morphHeightSpring.value))
        let morphed = TopDockNotchGeometry.morphedSilhouette(
            for: placement,
            stageSize: stageBounds.size,
            notchSize: morphNotchSize,
            widthProgress: wp,
            heightProgress: hp,
            expandedEarRadius: Self.earRadius,
            expandedBottomRadius: 20
        )

        func smoothstep(_ x: CGFloat) -> CGFloat {
            let t = max(0, min(1, x))
            return t * t * (3 - 2 * t)
        }

        func easeOutCubic(_ x: CGFloat) -> CGFloat {
            let t = max(0, min(1, x))
            let inv = 1 - t
            return 1 - inv * inv * inv
        }

        // Layer 1：壳体透明度与动态环境阴影（随浮出高度自然呼吸铺开；居中浮窗采用全程柔顺淡入淡出避免末帧闪断）。
        let maxAxis = max(wp, hp)
        let minAxis = min(wp, hp)
        let shellOpacity: Float
        if placement == .floatingCenter {
            shellOpacity = isExpanding
                ? Float(easeOutCubic(min(1, maxAxis / 0.55)))
                : Float(smoothstep(maxAxis / 0.72))
        } else {
            shellOpacity = isExpanding
                ? Float(smoothstep(maxAxis / 0.16))
                : Float(smoothstep(maxAxis / 0.22))
        }
        let depthEase = easeOutCubic(minAxis)
        let dynamicShadowOpacity = baseShadowOpacity * Float(depthEase)
        let borderOpacity = placement == .floatingCenter
            ? shellOpacity
            : Float(smoothstep((maxAxis - 0.08) / 0.35))

        // Layer 2：顶部折射光带与晾衣绳装饰随舒展柔润浮现。
        let primaryRevealAxis = placement.isVerticalLayout ? wp : hp
        let decorationOpacity: Float = isExpanding
            ? Float(smoothstep((primaryRevealAxis - 0.22) / 0.48))
            : Float(smoothstep((primaryRevealAxis - 0.42) / 0.50))

        // Layer 3：前景顶栏与导航层先于卡片优雅就位，关闭时顺势微提收束（不生硬熄灯）。
        let chromeProgress: CGFloat = isExpanding
            ? easeOutCubic((minAxis - 0.14) / 0.50)
            : smoothstep((primaryRevealAxis - 0.46) / 0.54)
        let contentScale: CGFloat = isExpanding
            ? (0.986 + 0.014 * chromeProgress)
            : (0.982 + 0.018 * chromeProgress)

        let anchorX: CGFloat
        let anchorY: CGFloat
        let contentOffsetX: CGFloat
        let contentOffsetY: CGFloat
        switch placement {
        case .topNotch:
            anchorX = stageBounds.midX
            anchorY = 0
            contentOffsetX = 0
            contentOffsetY = (isExpanding ? -7.0 : -6.0) * (1 - chromeProgress)
        case .bottomDock:
            anchorX = stageBounds.midX
            anchorY = stageBounds.maxY
            contentOffsetX = 0
            contentOffsetY = (isExpanding ? 7.0 : 6.0) * (1 - chromeProgress)
        case .floatingCenter:
            anchorX = stageBounds.midX
            anchorY = stageBounds.midY
            contentOffsetX = 0
            contentOffsetY = (isExpanding ? 4.0 : 3.0) * (1 - chromeProgress)
        case .leftEdge:
            anchorX = 0
            anchorY = stageBounds.midY
            contentOffsetX = (isExpanding ? -10.0 : -8.0) * (1 - chromeProgress)
            contentOffsetY = 0
        case .rightEdge:
            anchorX = stageBounds.maxX
            anchorY = stageBounds.midY
            contentOffsetX = (isExpanding ? 10.0 : 8.0) * (1 - chromeProgress)
            contentOffsetY = 0
        }

        var contentTransform = CATransform3DIdentity
        contentTransform = CATransform3DTranslate(
            contentTransform,
            anchorX * (1 - contentScale) + contentOffsetX,
            anchorY * (1 - contentScale) + contentOffsetY,
            0
        )
        contentTransform = CATransform3DScale(contentTransform, contentScale, contentScale, 1)

        // Layer 4：可见卡片中心向外对称微涟漪揭幕 / 反向柔润聚合。
        let cardsRevealProgress: CGFloat = isExpanding
            ? max(0, min(1, (primaryRevealAxis - 0.24) / 0.68))
            : max(0, min(1, (primaryRevealAxis - 0.52) / 0.48))
        let isRestingExpanded = wp >= 0.999 && hp >= 0.999

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stageMaskLayer.frame = stageBounds
        stageMaskLayer.path = morphed.path
        stageBorderLayer.frame = stageBounds
        stageBorderLayer.path = morphed.path
        stageBorderLayer.opacity = borderOpacity
        stageShadowView.layer?.shadowPath = morphed.path
        stageShadowView.layer?.shadowOpacity = dynamicShadowOpacity
        // 形变期固定 shadowRadius 与 shadowOffset，仅驱动透明度：避免 120Hz 每帧重算高斯阴影离屏面。
        if stageShadowView.layer?.shadowRadius != baseShadowRadius {
            stageShadowView.layer?.shadowRadius = baseShadowRadius
        }
        let targetShadowOffset = CGSize(width: baseShadowOffsetX, height: baseShadowOffsetY)
        if stageShadowView.layer?.shadowOffset != targetShadowOffset {
            stageShadowView.layer?.shadowOffset = targetShadowOffset
        }
        stageShadowView.layer?.transform = CATransform3DIdentity
        stageShadowView.layer?.opacity = shellOpacity
        decorationView.layer?.opacity = decorationOpacity
        contentOverlayView.layer?.opacity = Float(chromeProgress)
        contentOverlayView.layer?.transform = isRestingExpanded ? CATransform3DIdentity : contentTransform

        if isRestingExpanded {
            cardsContainer.resetRevealChoreography()
        } else {
            let visibleBounds = scrollView.contentView.bounds
            cardsContainer.applyRevealChoreography(
                progress: cardsRevealProgress,
                isExpanding: isExpanding,
                viewportCenterX: visibleBounds.midX,
                viewportCenterY: visibleBounds.midY,
                placement: placement
            )
        }
        CATransaction.commit()
    }

    // MARK: 绑定与主题

    func bind(controller: TopDockShelfController) {
        self.controller = controller
        reloadContent(preserveScroll: false)
    }

    func applyTheme(_ newTheme: TopDockShelfTheme, reload: Bool = true) {
        let shouldAnimate =
            newTheme != theme
            && window != nil
            && !AnShotMotion.prefersReducedMotion
        if shouldAnimate, let layer {
            // 三套主题之间用 0.18s 柔和淡变过渡，绝不生硬跳变。
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.18
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(transition, forKey: "shelf-theme-fade")
        }

        theme = newTheme
        lastRenderedSnapshotKey = nil
        appearance = newTheme == .obsidian ? NSAppearance(named: .darkAqua) : nil
        effectView.isHidden = newTheme != .liquidGlass
        // 液态玻璃主题保留真实 NSVisualEffectView 作为实时模糊底，
        // 上层 fillView 叠一层清透液态玻璃染色膜（同源 AnShotTheme.GlassPalette），彻底消除浑浊发灰。
        fillView.isHidden = false
        fillView.theme = newTheme
        decorationView.theme = newTheme
        emptyStateView.theme = newTheme
        updateChromeInk()
        if reload {
            reloadContent(preserveScroll: false)
        }
        needsLayout = true
        needsDisplay = true
    }

    private func updateChromeInk() {
        let palette = currentPalette()
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        titleLabel.textColor = palette.secondaryInk
        antiTouchBadgeLabel.textColor = palette.tertiaryInk
        divider.theme = theme
        actionDivider.theme = theme
        stageBorderLayer.strokeColor = palette.panelBorder.cgColor
        baseShadowOpacity = dark ? 0.48 : 0.18
        baseShadowRadius = dark ? 18 : 15
        stageShadowView.layer?.shadowColor = NSColor.black.cgColor
        stageShadowView.layer?.shadowOpacity = baseShadowOpacity
        stageShadowView.layer?.shadowRadius = baseShadowRadius
        updateShadowOffsetForPlacement()
        searchCapsule.appearance = theme == .obsidian ? NSAppearance(named: .darkAqua) : nil
        searchCapsule.refreshColors()
        emptyStateView.needsDisplay = true
        placementMenuButton?.needsDisplay = true
        placementMenuButton?.needsLayout = true
        themeMenuButton?.needsDisplay = true
        themeMenuButton?.needsLayout = true
        filterBar.needsDisplay = true
        needsDisplay = true
    }

    private func currentPalette() -> ShelfPalette {
        ShelfPalette.resolve(
            theme: theme,
            isDark: AnShotTheme.isDark(for: effectiveAppearance)
        )
    }

    // MARK: 顶栏

    private func configureTopBar() {
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8

        notchLeadingRow.orientation = .horizontal
        notchLeadingRow.alignment = .centerY
        notchLeadingRow.spacing = 8
        notchLeadingRow.isHidden = true

        notchTrailingRow.orientation = .horizontal
        notchTrailingRow.alignment = .centerY
        notchTrailingRow.spacing = 6
        notchTrailingRow.isHidden = true

        notchFilterRow.orientation = .horizontal
        notchFilterRow.alignment = .centerY
        notchFilterRow.spacing = 8
        notchFilterRow.isHidden = true

        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        antiTouchBadgeLabel.font = .systemFont(ofSize: 10, weight: .medium)
        antiTouchBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        antiTouchBadgeLabel.isHidden = true

        filterBar.onSelect = { [weak self] kind in
            self?.controller?.selectKind(kind)
        }

        searchField.placeholderString = "搜索"
        searchField.font = .systemFont(ofSize: 11)
        searchField.controlSize = .small
        // 只走 delegate 的 controlTextDidChange：再叠一层 action 会让每个
        // 字符重建两遍卡片列表。
        searchField.delegate = self
        searchCapsule.translatesAutoresizingMaskIntoConstraints = false
        let widthConstraint = searchCapsule.widthAnchor.constraint(equalToConstant: 126)
        widthConstraint.isActive = true
        searchCapsuleWidthConstraint = widthConstraint
        searchCapsule.heightAnchor.constraint(equalToConstant: 24).isActive = true

        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 14).isActive = true

        actionDivider.translatesAutoresizingMaskIntoConstraints = false
        actionDivider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        actionDivider.heightAnchor.constraint(equalToConstant: 14).isActive = true

        // 形态/位置切换 + 外观主题切换双快捷菜单图标（点击弹出中文勾选菜单，实时切换不离手）。
        themeStack.orientation = .horizontal
        themeStack.alignment = .centerY
        themeStack.spacing = 2
        let placementPicker = ShelfPillButton(title: "", symbolName: placement.symbolName, style: .icon)
        placementPicker.toolTip = "切换显示位置（当前：\(placement.displayName)）"
        placementPicker.onPress = { [weak self, weak placementPicker] in
            guard let self, let anchor = placementPicker else { return }
            self.presentPlacementPickerMenu(from: anchor)
        }
        placementMenuButton = placementPicker
        themeStack.addArrangedSubview(placementPicker)

        let themePicker = ShelfPillButton(title: "", symbolName: theme.symbolName, style: .icon)
        themePicker.toolTip = "切换外观主题（当前：\(theme.displayName)）"
        themePicker.onPress = { [weak self, weak themePicker] in
            guard let self, let anchor = themePicker else { return }
            self.presentThemePickerMenu(from: anchor)
        }
        themeMenuButton = themePicker
        themeStack.addArrangedSubview(themePicker)

        actionStack.orientation = .horizontal
        actionStack.alignment = .centerY
        actionStack.spacing = 2

        let note = ShelfPillButton(title: "", symbolName: "plus", style: .icon)
        note.toolTip = "新建便签"
        note.onPress = { [weak self] in
            self?.controller?.beginNoteComposition()
        }
        noteButton = note
        actionStack.addArrangedSubview(note)

        let pin = ShelfPillButton(title: "", symbolName: "pin", style: .icon)
        pin.toolTip = "锁住常开"
        pin.onPress = { [weak self] in
            self?.controller?.togglePinnedOpen()
        }
        pinButton = pin
        actionStack.addArrangedSubview(pin)

        let clear = ShelfPillButton(title: "", symbolName: "trash", style: .icon)
        clear.toolTip = "清空未置顶条目…"
        clear.onPress = { [weak self] in
            self?.controller?.confirmAndClearShelf()
        }
        clearButton = clear
        actionStack.addArrangedSubview(clear)

        let settings = ShelfPillButton(title: "", symbolName: "gearshape", style: .icon)
        settings.toolTip = "暂存坞设置"
        settings.onPress = { [weak self] in
            self?.controller?.openShelfSettings()
        }
        settingsButton = settings
        actionStack.addArrangedSubview(settings)

        applyHeaderLayoutMode(resolvedHeaderLayoutMode())
    }

    private func resolvedHeaderLayoutMode() -> HeaderLayoutMode {
        if placement.isVerticalLayout {
            return .verticalDrawer
        }
        if placement == .topNotch && notchTopInset > 0 {
            return .notch
        }
        return .horizontalCompact
    }

    /// 根据当前停靠形态与物理刘海动态切换顶栏编排：
    /// - `.notch`：顶部刘海屏双行避让眉区（左标题+防误触 / 中空给物理刘海 / 右位置+主题+快捷操作 / 下方筛选搜索）；
    /// - `.horizontalCompact`：紧凑单行一体化顶栏（无刘海顶边 / 底部悬浮托盘 / 居中浮窗）；
    /// - `.verticalDrawer`：左/右侧边竖向双列抽屉三层顶栏（标题+操作行 / 全宽搜索 / 全宽类型筛选）。
    private func applyHeaderLayoutMode(_ mode: HeaderLayoutMode) {
        if headerLayoutMode == mode {
            return
        }
        headerLayoutMode = mode

        for stack in [topBar, notchLeadingRow, notchTrailingRow, notchFilterRow] {
            for view in stack.arrangedSubviews {
                stack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
        }
        searchCapsule.removeFromSuperview()
        filterBar.removeFromSuperview()

        switch mode {
        case .notch:
            topBar.isHidden = true
            notchLeadingRow.isHidden = false
            notchTrailingRow.isHidden = false
            notchFilterRow.isHidden = false

            searchCapsule.translatesAutoresizingMaskIntoConstraints = false
            searchCapsuleWidthConstraint?.isActive = true
            filterBar.translatesAutoresizingMaskIntoConstraints = false

            notchLeadingRow.addArrangedSubview(titleLabel)
            notchLeadingRow.addArrangedSubview(antiTouchBadgeLabel)

            notchTrailingRow.addArrangedSubview(themeStack)
            notchTrailingRow.addArrangedSubview(actionDivider)
            notchTrailingRow.addArrangedSubview(actionStack)

            let filterSpacer = NSView()
            filterSpacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            filterSpacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            notchFilterRow.addArrangedSubview(filterBar)
            notchFilterRow.addArrangedSubview(filterSpacer)
            notchFilterRow.addArrangedSubview(searchCapsule)

        case .horizontalCompact:
            topBar.isHidden = false
            notchLeadingRow.isHidden = true
            notchTrailingRow.isHidden = true
            notchFilterRow.isHidden = true

            searchCapsule.translatesAutoresizingMaskIntoConstraints = false
            searchCapsuleWidthConstraint?.isActive = true
            filterBar.translatesAutoresizingMaskIntoConstraints = false

            let spacer = NSView()
            spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

            topBar.addArrangedSubview(titleLabel)
            topBar.addArrangedSubview(filterBar)
            topBar.addArrangedSubview(spacer)
            topBar.addArrangedSubview(searchCapsule)
            topBar.addArrangedSubview(divider)
            topBar.addArrangedSubview(themeStack)
            topBar.addArrangedSubview(actionDivider)
            topBar.addArrangedSubview(actionStack)
            topBar.setCustomSpacing(10, after: titleLabel)
            topBar.setCustomSpacing(8, after: searchCapsule)
            topBar.setCustomSpacing(6, after: divider)
            topBar.setCustomSpacing(6, after: themeStack)
            topBar.setCustomSpacing(6, after: actionDivider)

        case .verticalDrawer:
            topBar.isHidden = true
            notchLeadingRow.isHidden = false
            notchTrailingRow.isHidden = false
            notchFilterRow.isHidden = true

            notchLeadingRow.addArrangedSubview(titleLabel)
            notchLeadingRow.addArrangedSubview(antiTouchBadgeLabel)

            notchTrailingRow.addArrangedSubview(themeStack)
            notchTrailingRow.addArrangedSubview(actionDivider)
            notchTrailingRow.addArrangedSubview(actionStack)

            // 侧边抽屉模式下，搜索胶囊与 7 分段筛选条各自独立占行，使用直接 frame 精准布局。
            searchCapsuleWidthConstraint?.isActive = false
            searchCapsule.translatesAutoresizingMaskIntoConstraints = true
            filterBar.translatesAutoresizingMaskIntoConstraints = true
            contentOverlayView.addSubview(searchCapsule)
            contentOverlayView.addSubview(filterBar)
        }
    }

    /// 供键盘方向键或搜索时聚焦搜索框，并可选注入首字符实现「呼出后直接打字即搜」。
    func focusSearchField(initialText: String? = nil) {
        if let initialText, !initialText.isEmpty {
            searchField.stringValue += initialText
            controller?.updateSearchQuery(searchField.stringValue)
        }
        window?.makeKey()
        window?.makeFirstResponder(searchField)
        if let editor = searchField.currentEditor() {
            let end = (searchField.stringValue as NSString).length
            editor.selectedRange = NSRange(location: end, length: 0)
        }
    }

    /// 供键盘方向键在卡片间移动高亮焦点并平滑滚入视口（同步清理旧鼠标 hover，避免双焦点分裂）。
    @discardableResult
    func moveKeyboardSelection(dx: Int, dy: Int) -> Int? {
        cardsContainer.clearAllHoverStates()
        guard let target = cardsContainer.moveSelection(dx: dx, dy: dy) else { return nil }
        ensureCardVisible(at: target)
        return target
    }

    /// 显式设置或清除键盘选中卡片，并按需滚动至视口内。
    func setKeyboardSelection(index: Int?, scrollToVisible: Bool) {
        cardsContainer.setSelectedIndex(index)
        if scrollToVisible, let idx = cardsContainer.selectedIndex {
            ensureCardVisible(at: idx)
        }
    }

    /// 当前键盘选中的卡片序号。
    var selectedCardIndex: Int? { cardsContainer.selectedIndex }

    /// 当前键盘选中的条目（若未显式选中且允许回退，则返回第 0 条）。
    func resolvedSelectedItem(fallbackToFirst: Bool = false) -> ShelfClipboardItem? {
        if let selected = cardsContainer.selectedItem {
            return selected
        }
        return fallbackToFirst ? cardsContainer.item(at: 0) : nil
    }

    /// 获取用于快速预览的条目与屏幕锚点（优先键盘选中，其次鼠标悬停，最后回退首卡）。
    func resolvedPreviewTarget() -> (item: ShelfClipboardItem, anchorScreenRect: NSRect)? {
        if let idx = cardsContainer.selectedIndex, let item = cardsContainer.item(at: idx) {
            ensureCardVisible(at: idx)
            return (item, screenRectForCard(at: idx))
        }
        if let hovered = cardsContainer.activeHoveredCardView, let window {
            let inWin = hovered.convert(hovered.bounds, to: nil)
            return (hovered.item, window.convertToScreen(inWin))
        }
        if let first = cardsContainer.item(at: 0) {
            return (first, screenRectForCard(at: 0))
        }
        return nil
    }

    /// 将指定索引的卡片矩形转换为屏幕坐标，用于就近弹出快速预览浮层。
    func screenRectForCard(at index: Int) -> NSRect {
        guard let window else { return .zero }
        let frameInContainer = cardsContainer.frameForCard(at: index)
        let inWindow = cardsContainer.convert(frameInContainer, to: nil)
        return window.convertToScreen(inWindow)
    }

    /// 播放指定卡片的轻量操作反馈胶囊（供键盘回车 / ⌘1~9 触发）。
    func showCardFeedbackBadge(for itemID: UUID, text: String) {
        for index in cardsContainer.mountedIndexRange {
            if let card = cardsContainer.mountedCardView(at: index), card.item.id == itemID {
                card.showCopiedBadge(text: text)
                break
            }
        }
    }

    /// 按需平滑滚入指定序号的卡片，确保键盘上下左右翻选始终清晰可见。
    private func ensureCardVisible(at index: Int) {
        let cardFrame = cardsContainer.frameForCard(at: index)
        let visible = scrollView.contentView.bounds
        let pad: CGFloat = 14
        if placement.isVerticalLayout {
            let maxY = max(0, cardsContainer.frame.height - visible.height)
            var targetY = visible.origin.y
            if cardFrame.minY - pad < visible.minY {
                targetY = max(0, cardFrame.minY - pad)
            } else if cardFrame.maxY + pad > visible.maxY {
                targetY = min(maxY, cardFrame.maxY + pad - visible.height)
            }
            if abs(targetY - visible.origin.y) > 0.5 {
                scrollView.stopAllMomentumAndPhysics()
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                cardsContainer.syncVisibleCards(for: scrollView.contentView.bounds)
            }
        } else {
            let maxX = max(0, cardsContainer.frame.width - visible.width)
            var targetX = visible.origin.x
            if cardFrame.minX - pad < visible.minX {
                targetX = max(0, cardFrame.minX - pad)
            } else if cardFrame.maxX + pad > visible.maxX {
                targetX = min(maxX, cardFrame.maxX + pad - visible.width)
            }
            if abs(targetX - visible.origin.x) > 0.5 {
                scrollView.stopAllMomentumAndPhysics()
                scrollView.contentView.scroll(to: NSPoint(x: targetX, y: 0))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                cardsContainer.syncVisibleCards(for: scrollView.contentView.bounds)
            }
        }
    }

    /// 搜索栏内连贯键盘操作（Raycast / Spotlight 手感）：
    /// - `Esc` 走分层关闭；
    /// - `Enter` 直接粘贴当前选中/首条命中项（`⌥+Enter` 仅复制）；
    /// - `↑ / ↓` 随时在卡片间移动高亮；
    /// - `← / →` 在搜索框为空或光标已到文本首/尾边界时无缝左右切卡，编辑中途保留正常移动文字光标；
    /// - `Tab` 退回纯卡片导航模式。
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard (control as? NSSearchField) === searchField else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            controller?.handleEscapeKey()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let copyOnly = NSEvent.modifierFlags.contains(.option)
            return controller?.activateSelectedOrFirstCard(forceCopyOnly: copyOnly) ?? false
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            return moveKeyboardSelection(dx: 0, dy: 1) != nil
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            return moveKeyboardSelection(dx: 0, dy: -1) != nil
        }
        if commandSelector == #selector(NSResponder.moveLeft(_:)) {
            let textLen = (textView.string as NSString).length
            let sel = textView.selectedRange()
            if textLen == 0 || (sel.location == 0 && sel.length == 0) {
                return moveKeyboardSelection(dx: -1, dy: 0) != nil
            }
            return false
        }
        if commandSelector == #selector(NSResponder.moveRight(_:)) {
            let textLen = (textView.string as NSString).length
            let sel = textView.selectedRange()
            if textLen == 0 || (sel.location >= textLen && sel.length == 0) {
                return moveKeyboardSelection(dx: 1, dy: 0) != nil
            }
            return false
        }
        if commandSelector == #selector(NSResponder.insertTab(_:)) {
            focusKeyboardNavigationHost()
            return true
        }
        return false
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === searchField else { return }
        searchCapsule.isFocused = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === searchField else { return }
        searchCapsule.isFocused = false
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === searchField else { return }
        controller?.updateSearchQuery(searchField.stringValue)
        if !searchField.stringValue.isEmpty, cardsContainer.totalCardCount > 0 {
            setKeyboardSelection(index: 0, scrollToVisible: false)
        }
    }

    // MARK: 布局

    private func effectiveShadowInsets() -> ShelfShadowInsets {
        let base = ShelfShadowInsets.forPlacement(placement)
        let allowX = bounds.width > 360
        let allowY = bounds.height > 200
        return ShelfShadowInsets(
            top: allowY ? base.top : 0,
            left: allowX ? base.left : 0,
            bottom: allowY ? base.bottom : 0,
            right: allowX ? base.right : 0
        )
    }

    override func layout() {
        super.layout()

        // 仅当视图外框足以容纳投影边距时才留白，兼容离屏渲染单视图尺寸。
        let insets = effectiveShadowInsets()
        let stageFrame = NSRect(
            x: insets.left,
            y: insets.top,
            width: max(0, bounds.width - insets.left - insets.right),
            height: max(0, bounds.height - insets.top - insets.bottom)
        )
        // 注意：动画期间 `stageShadowView.layer.transform` 可能非单位矩阵，
        // 只在尺寸变更时重设 bounds/position，避免打断进行中的 GPU 弹簧动画。
        if stageShadowView.bounds.size != stageFrame.size
            || stageShadowView.frame.origin != stageFrame.origin
        {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let savedTransform = stageShadowView.layer?.transform ?? CATransform3DIdentity
            stageShadowView.layer?.transform = CATransform3DIdentity
            stageShadowView.frame = stageFrame
            stageShadowView.layer?.transform = savedTransform
            CATransaction.commit()
        }

        if stageShadowView.frame != lastTrackedStageFrame {
            lastTrackedStageFrame = stageShadowView.frame
            updateTrackingAreas()
        }

        let stageBounds = NSRect(origin: .zero, size: stageFrame.size)
        stageClipView.frame = stageBounds
        effectView.frame = stageBounds
        fillView.frame = stageBounds
        decorationView.frame = stageBounds
        contentOverlayView.frame = stageBounds

        if !isMorphAnimating {
            applyCurrentMorphGeometry(isExpanding: morphTarget > 0.5)
        }

        let layoutMode = resolvedHeaderLayoutMode()
        applyHeaderLayoutMode(layoutMode)

        let horizontalInset: CGFloat = (placement == .topNotch ? Self.earRadius : 0) + 14
        var contentTop: CGFloat
        switch layoutMode {
        case .notch:
            // 刘海左右对称眉区：严格避开居中 ~220pt 物理刘海摄像头区
            let wingGap: CGFloat = 120 // 距中轴线左右各留 120pt（总 240pt 绝对净空覆盖一切 MacBook 刘海）
            let leadingWidth = max(60, stageBounds.midX - wingGap - horizontalInset)
            let notchRowY = max(2, (notchTopInset - 26) / 2)
            notchLeadingRow.frame = NSRect(
                x: horizontalInset,
                y: notchRowY,
                width: leadingWidth,
                height: 26
            )
            notchLeadingRow.layoutSubtreeIfNeeded()

            let trailingSize = notchTrailingRow.fittingSize
            let trailingWidth = min(max(120, trailingSize.width), max(120, stageBounds.midX - wingGap - horizontalInset))
            notchTrailingRow.frame = NSRect(
                x: stageBounds.width - horizontalInset - trailingWidth,
                y: notchRowY,
                width: trailingWidth,
                height: 26
            )
            notchTrailingRow.layoutSubtreeIfNeeded()

            let filterY = notchTopInset + 4
            filterBar.distributesEqually = false
            notchFilterRow.frame = NSRect(
                x: horizontalInset,
                y: filterY,
                width: max(0, stageBounds.width - horizontalInset * 2),
                height: 26
            )
            notchFilterRow.layoutSubtreeIfNeeded()
            contentTop = filterY + 32

        case .horizontalCompact:
            filterBar.distributesEqually = false
            topBar.frame = NSRect(
                x: horizontalInset,
                y: 10,
                width: max(0, stageBounds.width - horizontalInset * 2),
                height: 28
            )
            topBar.layoutSubtreeIfNeeded()
            contentTop = 44

        case .verticalDrawer:
            let innerWidth = max(0, stageBounds.width - horizontalInset * 2)
            let trailingSize = notchTrailingRow.fittingSize
            let trailingWidth = min(max(136, trailingSize.width), max(136, innerWidth - 74))
            let leadingWidth = max(64, innerWidth - trailingWidth - 8)
            notchLeadingRow.frame = NSRect(
                x: horizontalInset,
                y: 12,
                width: leadingWidth,
                height: 26
            )
            notchLeadingRow.layoutSubtreeIfNeeded()

            notchTrailingRow.frame = NSRect(
                x: stageBounds.width - horizontalInset - trailingWidth,
                y: 12,
                width: trailingWidth,
                height: 26
            )
            notchTrailingRow.layoutSubtreeIfNeeded()

            searchCapsule.frame = NSRect(
                x: horizontalInset,
                y: 44,
                width: innerWidth,
                height: 24
            )
            searchCapsule.layoutSubtreeIfNeeded()

            filterBar.distributesEqually = true
            filterBar.frame = NSRect(
                x: horizontalInset,
                y: 74,
                width: innerWidth,
                height: ShelfFilterBarView.controlHeight
            )
            filterBar.layoutSubtreeIfNeeded()
            contentTop = 106
        }

        collectionBar.frame = NSRect(
            x: horizontalInset,
            y: contentTop,
            width: max(0, stageBounds.width - horizontalInset * 2),
            height: 24
        )
        collectionBar.layoutSubtreeIfNeeded()
        contentTop += 28

        if !composer.isHidden {
            composer.frame = NSRect(
                x: horizontalInset,
                y: contentTop,
                width: max(0, stageBounds.width - horizontalInset * 2),
                height: 30
            )
            contentTop += 36
        }

        let scrollSidePad: CGFloat = (placement == .topNotch ? Self.earRadius : 0) + 6
        scrollView.frame = NSRect(
            x: scrollSidePad,
            y: contentTop,
            width: max(0, stageBounds.width - scrollSidePad * 2),
            height: max(0, stageBounds.height - contentTop - 8)
        )
        scrollView.layoutSubtreeIfNeeded()
        decorationView.ropeY = contentTop + 12

        let emptySidePad: CGFloat = (placement == .topNotch ? Self.earRadius : 0) + 24
        emptyStateView.frame = NSRect(
            x: emptySidePad,
            y: contentTop,
            width: max(0, stageBounds.width - emptySidePad * 2),
            height: max(0, stageBounds.height - contentTop - 10)
        )

        layoutDocument()
    }

    private func layoutDocument() {
        let clipSize = scrollView.contentSize
        let targetFrame: NSRect
        if placement.isVerticalLayout {
            let contentWidth = clipSize.width
            let contentHeight = max(cardsContainer.requiredHeight(), clipSize.height)
            targetFrame = NSRect(
                x: 0,
                y: 0,
                width: contentWidth,
                height: contentHeight
            )
        } else {
            let contentWidth = max(cardsContainer.requiredWidth(), clipSize.width)
            let contentHeight = clipSize.height
            targetFrame = NSRect(
                x: 0,
                y: 0,
                width: contentWidth,
                height: contentHeight
            )
        }
        if cardsContainer.frame != targetFrame {
            cardsContainer.frame = targetFrame
            cardsContainer.needsLayout = true
        }
        if cardsContainer.needsLayout {
            cardsContainer.layoutSubtreeIfNeeded()
        }
        if placement.isVerticalLayout {
            let maxY = max(0, targetFrame.height - scrollView.contentView.bounds.height)
            if scrollView.contentView.bounds.origin.y > maxY {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        } else {
            let maxX = max(0, targetFrame.width - scrollView.contentView.bounds.width)
            if scrollView.contentView.bounds.origin.x > maxX {
                scrollView.contentView.scroll(to: NSPoint(x: maxX, y: 0))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
        cardsContainer.syncVisibleCards(for: scrollView.contentView.bounds)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChromeInk()
        needsDisplay = true
        cardsContainer.invalidateAllCardVisuals()
    }

    // MARK: 内容刷新

    func reloadContent(preserveScroll: Bool = true, animateFilterChange: Bool = false) {
        guard let controller else { return }
        let previousX = scrollView.contentView.bounds.origin.x
        let previousY = scrollView.contentView.bounds.origin.y
        let items = controller.filteredItemsForDisplay()
        let totalCount = controller.store.items.count
        let pinnedCount = controller.store.items.filter(\.isPinned).count
        let favoritesCount = controller.store.items.filter(\.isFavorite).count
        let collectionsWithCount = controller.store.collections.map {
            (collection: $0, count: controller.store.itemCount(inCollection: $0.id))
        }

        // 计算 O(1) 轻量状态指纹：直接复用 store.revision 单调版本号，避免每次悬停/展开全量拼接多 MB 的 item.contentSignature。
        let scopeDigest: String
        switch controller.selectedScope {
        case .all: scopeDigest = "all"
        case .favorites: scopeDigest = "fav"
        case .pinned: scopeDigest = "pin"
        case .collection(let id): scopeDigest = "col:\(id.uuidString)"
        }
        let snapshotKey = [
            placement.rawValue,
            theme.rawValue,
            scopeDigest,
            controller.selectedKind?.rawValue ?? "all",
            controller.searchQuery,
            "\(controller.store.revision):\(items.count):\(items.first?.id.uuidString ?? "")",
            "\(totalCount):\(pinnedCount):\(favoritesCount)",
            controller.isPinnedOpen ? "1" : "0",
            controller.preferences.antiAccidentalTouch ? "1" : "0",
            controller.preferences.antiAccidentalModifier.rawValue,
        ].joined(separator: "#")

        // 确保搜索框显示与控制器 searchQuery 严格同源，防止视图重建或状态切换后出现「空框隐形过滤」。
        let isEditingSearchField = (window?.firstResponder as? NSText).map { $0 === searchField.currentEditor() } ?? false
        if !isEditingSearchField, searchField.stringValue != controller.searchQuery {
            searchField.stringValue = controller.searchQuery
        }

        if !animateFilterChange, snapshotKey == lastRenderedSnapshotKey {
            if !preserveScroll {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            cardsContainer.syncVisibleCards(for: scrollView.contentView.bounds)
            cardsContainer.alphaValue = 1
            return
        }
        lastRenderedSnapshotKey = snapshotKey

        cardsContainer.topInset = theme == .clothesline ? 10 : 6
        cardsContainer.setItems(items, theme: theme, controller: controller) { [weak self] index in
            self?.rotationDegrees(for: index) ?? 0
        }
        let trimmedQuery = controller.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasActiveFilter = !trimmedQuery.isEmpty
            || controller.selectedKind != nil
            || controller.selectedScope != .all
        emptyStateView.isHidden = !items.isEmpty
        emptyStateView.update(
            hasActiveFilter: hasActiveFilter,
            totalStoredCount: totalCount
        )
        if !trimmedQuery.isEmpty {
            titleLabel.stringValue = "暂存坞 · 搜索 \(items.count)"
        } else if let activeKind = controller.selectedKind {
            titleLabel.stringValue = "暂存坞 · \(activeKind.displayName) \(items.count)"
        } else if controller.selectedScope != .all {
            titleLabel.stringValue = "暂存坞 · \(items.count)/\(totalCount)"
        } else {
            titleLabel.stringValue = totalCount > 0 ? "暂存坞 · \(totalCount)" : "暂存坞"
        }
        if placement.supportsEdgeHover && controller.preferences.antiAccidentalTouch {
            antiTouchBadgeLabel.stringValue = "\(controller.preferences.antiAccidentalModifier.symbol) 防误触"
            antiTouchBadgeLabel.isHidden = false
        } else {
            antiTouchBadgeLabel.isHidden = true
        }

        updateFilterSelection(animated: animateFilterChange)
        collectionBar.update(
            selectedScope: controller.selectedScope,
            favoritesCount: favoritesCount,
            pinnedCount: pinnedCount,
            collections: collectionsWithCount
        )
        updatePlacementSelection()
        updateThemeSelection()
        updatePinAppearance()

        needsLayout = true
        layoutSubtreeIfNeeded()

        scrollView.stopAllMomentumAndPhysics()
        if placement.isVerticalLayout {
            let maxY = max(0, cardsContainer.frame.height - scrollView.contentView.bounds.height)
            let targetY = preserveScroll ? min(previousY, maxY) : 0
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        } else {
            let maxX = max(0, cardsContainer.frame.width - scrollView.contentView.bounds.width)
            let targetX = preserveScroll ? min(previousX, maxX) : 0
            scrollView.contentView.scroll(to: NSPoint(x: targetX, y: 0))
        }
        scrollView.reflectScrolledClipView(scrollView.contentView)
        cardsContainer.syncVisibleCards(for: scrollView.contentView.bounds)

        // 切换分类时卡片区从极淡状态交叉浮现，避免整排卡片瞬间闪跳。
        if animateFilterChange, !AnShotMotion.prefersReducedMotion, window != nil {
            cardsContainer.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = AnShotMotion.snappyEaseOut
                cardsContainer.animator().alphaValue = 1
            }
        } else {
            cardsContainer.alphaValue = 1
        }
    }

    private func rotationDegrees(for index: Int) -> CGFloat {
        guard theme == .clothesline else { return 0 }
        let pattern: [CGFloat] = [-1.0, 0.8, -0.5, 1.1, -0.7, 0.6]
        return pattern[index % pattern.count]
    }

    func updateFilterSelection(animated: Bool = false) {
        filterBar.apply(selectedKind: controller?.selectedKind, animated: animated)
    }

    private func updatePlacementSelection() {
        placementMenuButton?.update(title: "", symbolName: placement.symbolName)
        placementMenuButton?.toolTip = "切换显示位置（当前：\(placement.displayName)）"
    }

    private func presentPlacementPickerMenu(from anchor: NSView) {
        let menu = NSMenu(title: "暂存坞显示位置")
        for option in TopDockShelfPlacement.allCases {
            let item = ShelfMenuAction(title: option.displayName, symbolName: option.symbolName) { [weak self] in
                self?.controller?.selectPlacement(option)
            }
            item.state = (option == self.placement) ? .on : .off
            menu.addItem(item)
        }
        controller?.pushInteractionLock()
        defer { controller?.popInteractionLock() }
        let popY: CGFloat = (placement == .bottomDock) ? -4 : (anchor.bounds.height + 4)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: popY), in: anchor)
    }

    /// 供键盘方向键在主轴上平滑翻页。
    func scrollCardsByKeyboard(step: CGFloat) {
        if placement.isVerticalLayout {
            _ = scrollView.scrollVertically(by: step, revealScroller: true)
        } else {
            _ = scrollView.scrollHorizontally(by: step, revealScroller: true)
        }
    }

    private func updateThemeSelection() {
        themeMenuButton?.update(title: "", symbolName: theme.symbolName)
        themeMenuButton?.toolTip = "切换外观主题（当前：\(theme.displayName)）"
    }

    private func presentThemePickerMenu(from anchor: NSView) {
        let menu = NSMenu(title: "暂存坞外观主题")
        for option in TopDockShelfTheme.allCases {
            let item = ShelfMenuAction(title: option.displayName, symbolName: option.symbolName) { [weak self] in
                self?.controller?.selectTheme(option)
            }
            item.state = (option == self.theme) ? .on : .off
            menu.addItem(item)
        }
        controller?.pushInteractionLock()
        defer { controller?.popInteractionLock() }
        let popY: CGFloat = (placement == .bottomDock) ? -4 : (anchor.bounds.height + 4)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: popY), in: anchor)
    }

    func updatePinAppearance() {
        let pinned = controller?.isPinnedOpen ?? false
        pinButton?.isSelectedStyle = pinned
        pinButton?.update(title: "", symbolName: pinned ? "pin.fill" : "pin")
    }

    // MARK: 便签输入

    var isNoteComposerVisible: Bool { !composer.isHidden }

    func showNoteComposer() {
        if composer.isHidden {
            composer.isHidden = false
            composer.reset()
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        composer.focus(in: window)
    }

    func hideNoteComposer() {
        guard !composer.isHidden else { return }
        composer.isHidden = true
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    // MARK: 居中浮窗顶部空白区拖拽微调位置

    private var floatingDragStartMouse: NSPoint?
    private var floatingDragStartOrigin: NSPoint?

    override func mouseDown(with event: NSEvent) {
        // 点击面板空白处时若搜索框正持有焦点，顺手退出搜索输入态回到卡片导航模式。
        if let window, window.firstResponder is NSText {
            focusKeyboardNavigationHost()
            searchCapsule.isFocused = false
        }
        guard placement == .floatingCenter, let window else {
            super.mouseDown(with: event)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        guard stageShadowView.frame.contains(local) else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            // 双击居中浮窗空白顶栏一键还原居中位置。
            controller?.resetFloatingCenterPosition()
            return
        }
        floatingDragStartMouse = NSEvent.mouseLocation
        floatingDragStartOrigin = window.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard placement == .floatingCenter,
              let startMouse = floatingDragStartMouse,
              let startOrigin = floatingDragStartOrigin,
              let window
        else {
            super.mouseDragged(with: event)
            return
        }
        let current = NSEvent.mouseLocation
        let proposed = NSPoint(
            x: startOrigin.x + (current.x - startMouse.x),
            y: startOrigin.y + (current.y - startMouse.y)
        )
        let clamped = controller?.clampedFloatingOrigin(for: proposed, windowSize: window.frame.size) ?? proposed
        window.setFrameOrigin(clamped)
    }

    override func mouseUp(with event: NSEvent) {
        floatingDragStartMouse = nil
        floatingDragStartOrigin = nil
        super.mouseUp(with: event)
    }

    // MARK: 面板悬停与命中穿透

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard stageShadowView.frame.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        // 光标位于面板壳体空白边距处滚动时同样转发到卡片横向滚动区，消除滑动死角。
        scrollView.scrollWheel(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        // 注意：绝不传 `.inVisibleRect`（否则 AppKit 会忽略 rect 参数，把左右 18pt / 底部 22pt 透明阴影留白也误算成悬停区）。
        let trackRect = visibleStageFrame
        let area = NSTrackingArea(
            rect: trackRect,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        cardsContainer.clearAllHoverStates()
        onHoverChanged?(false)
    }

    #if DEBUG
    /// 供测试观测：当前面板卡片容器中实际在内存里创建的卡片视图数。
    var liveCardViewCountForTesting: Int {
        cardsContainer.liveCardViewCountForTesting
    }
    #endif

    /// 休眠释放前卸载全部可见卡片纹理与视图，防止离屏位图延迟回收。
    func releaseCardSurfacesForIdle() {
        scrollView.stopAllMomentumAndPhysics()
        cardsContainer.releaseAllMountedCards()
        lastRenderedSnapshotKey = nil
    }

    /// 清空卡片区全部悬停态（面板收起或鼠标滑离时调用；绝不在此处强杀进行中的滚动惯性）。
    func clearCardHoverStates() {
        cardsContainer.clearAllHoverStates()
    }

    /// 查找指定分组在顶部胶囊条中的芯片视图（用于弹出轻量内联编辑气泡）。
    func collectionChipView(for id: UUID) -> NSView? {
        collectionBar.chipView(forCollectionID: id)
    }
}

/// 顶栏的极细竖分割线。
final class ShelfDividerView: NSView {
    var theme: TopDockShelfTheme = .liquidGlass {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: theme, isDark: dark)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: bounds.midX, y: 1))
        path.line(to: NSPoint(x: bounds.midX, y: bounds.height - 1))
        path.lineWidth = 1
        palette.panelBorder.withAlphaComponent(0.7).setStroke()
        path.stroke()
    }
}

// MARK: - 窗口

/// 暂存坞面板的统一键盘指令模型。
enum ShelfKeyboardAction: Equatable {
    case escape
    case moveSelection(dx: Int, dy: Int)
    case activateSelected(forceCopyOnly: Bool)
    case quickActivate(slot: Int, forceCopyOnly: Bool)
    case toggleQuickPreview
    case focusSearch(initialText: String?)
}

/// 暂存坞面板窗口：非激活浮层，支持纯键盘秒贴流（方向键选卡 / Enter 粘贴 / ⌘1~9 秒贴 / Space 快速预览 / ⌘F 与直接打字搜索），
/// 并在自动粘贴 ⌘V 投递窗口期内严格交还焦点，绝不抢夺用户输入框焦点。
final class ShelfPanelWindow: NSPanel {

    var onEscape: (() -> Void)?
    /// 结构化键盘指令回调（返回 true 表示已消费）。
    var onKeyAction: ((ShelfKeyboardAction) -> Bool)?
    /// 非文本输入焦点的方向键翻滚回调（保留测试兼容）。
    var onKeyboardScrollStep: ((CGFloat) -> Void)?

    /// 自动粘贴 `⌘V` 投递窗口期内临时禁止成为 keyWindow，杜绝刚交还焦点又被面板截胡。
    var suppressKeyWindow: Bool = false

    override var canBecomeKey: Bool { !suppressKeyWindow }
    override var canBecomeMain: Bool { false }

    /// 拦截 `⌘F` 与 `⌘1~9` 快捷组合键（在 macOS 下带 Command 修饰键会优先走 `performKeyEquivalent`）。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if dispatchShelfKeyEquivalent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    func dispatchShelfKeyEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), !flags.contains(.control) {
            // ⌘F：随时聚焦搜索框
            if event.keyCode == 3 {
                if onKeyAction?(.focusSearch(initialText: nil)) == true {
                    return true
                }
            }
            // ⌘1 ~ ⌘9（按住 ⌥ 时仅复制）
            if let slot = Self.numberSlot(forKeyCode: event.keyCode) {
                if onKeyAction?(.quickActivate(slot: slot, forceCopyOnly: flags.contains(.option))) == true {
                    return true
                }
            }
        }
        return false
    }

    override func keyDown(with event: NSEvent) {
        if dispatchShelfKeyDown(event) { return }
        super.keyDown(with: event)
    }

    func dispatchShelfKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 {
            if onKeyAction?(.escape) != true {
                onEscape?()
            }
            return true
        }
        if !(firstResponder is NSText) {
            switch event.keyCode {
            case 123: // Left
                if onKeyAction?(.moveSelection(dx: -1, dy: 0)) == true { return true }
                onKeyboardScrollStep?(-180)
                return true
            case 124: // Right
                if onKeyAction?(.moveSelection(dx: 1, dy: 0)) == true { return true }
                onKeyboardScrollStep?(180)
                return true
            case 126: // Up
                if onKeyAction?(.moveSelection(dx: 0, dy: -1)) == true { return true }
                onKeyboardScrollStep?(-180)
                return true
            case 125: // Down
                if onKeyAction?(.moveSelection(dx: 0, dy: 1)) == true { return true }
                onKeyboardScrollStep?(180)
                return true
            case 36, 76: // Return / Keypad Enter
                if onKeyAction?(.activateSelected(forceCopyOnly: flags.contains(.option))) == true { return true }
            case 48: // Tab：快速切入搜索框
                if onKeyAction?(.focusSearch(initialText: nil)) == true { return true }
            case 49: // Space
                if onKeyAction?(.toggleQuickPreview) == true { return true }
            default:
                // 呼出后未点搜索框时，直接敲可打印字符即可无缝进入搜索，实现纯键盘流体验。
                if !flags.contains(.command),
                   !flags.contains(.control),
                   !flags.contains(.option),
                   let chars = event.characters,
                   chars.count == 1,
                   let scalar = chars.unicodeScalars.first,
                   !CharacterSet.controlCharacters.contains(scalar),
                   !CharacterSet.whitespacesAndNewlines.contains(scalar)
                {
                    if onKeyAction?(.focusSearch(initialText: chars)) == true {
                        return true
                    }
                }
            }
        }
        return false
    }

    override func cancelOperation(_ sender: Any?) {
        if onKeyAction?(.escape) != true {
            onEscape?()
        }
    }

    /// 将 macOS 硬件键码映射到 1...9 数字槽位（兼容数字主键盘与小键盘）。
    static func numberSlot(forKeyCode keyCode: UInt16) -> Int? {
        switch keyCode {
        case 18, 83: return 1
        case 19, 84: return 2
        case 20, 85: return 3
        case 21, 86: return 4
        case 23, 87: return 5
        case 22, 88: return 6
        case 26, 89: return 7
        case 28, 91: return 8
        case 25, 92: return 9
        default: return nil
        }
    }
}

/// 顶边触发条窗口：永远不成为 key，只负责把悬停事件交给视图。
final class ShelfTriggerWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

