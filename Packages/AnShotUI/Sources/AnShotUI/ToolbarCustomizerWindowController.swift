//
//  ToolbarCustomizerWindowController.swift
//  AnShotUI
//
//  工具栏可视化定制窗口（P2：拖拽排序 + 自由分割线 + 单工具初始默认属性）。
//
//  ── 产品定位 ─────────────────────────────────────────────────
//
//  Wave 1 / Wave 2 已经把「工具栏长什么样」沉淀成纯数据（`ToolbarCustomizationProfile`）
//  与可注入的持久化层（`ToolbarCustomizationStore`），但它们此前只服务于设置页里的
//  开关与顺序列表。本窗口把同一份配置变成**所见即所得**的板子：
//
//  - 上方实时预览条直接用 `AnnotationToolbarIcons.drawTool` 绘制真实图标，
//    调序 / 增删 / 隐藏的下一秒就能看到成稿；
//  - 中部画板把每个可见工具与分割线渲染成独立圆角卡片，支持原生拖拽重排、
//    左右微调与「×」移入隐藏池；
//  - 下方回收池以虚线凹槽收纳被隐藏的工具，点击或拖回即恢复；
//  - 右侧属性卡编辑「这个工具第一次被选中时用什么颜色 / 线宽 / 字号 / 强度 / 不透明度」，
//    改动即时写入注入的 `ToolbarCustomizationStore`。
//
//  ── 为什么视图全部手绘而不是 SwiftUI ─────────────────────────
//
//  拖动中的卡片、预览条里的 1px 分割线和选中态细边都要求像素级一致；
//  AppKit 自定义绘制与 `NSDraggingSource` 的组合能在同一个坐标空间里完成
//  「布局 → 绘制 → 命中 → 拖放」，避免 SwiftUI 与 NSView 桥接产生的
//  坐标系与首帧刷新时序问题。图标本身复用 `AnnotationToolbarIcons`，
//  因此这里的预览与覆盖层真实工具栏永远是同一套矢量线条。
//
//  ── P0 空闲内存纪律 ─────────────────────────────────────────
//
//  与 anShot 其它窗口一致：`init` 不建窗，`show()` 才创建整棵视图树；
//  用户关窗（`windowWillClose`）与 `discard()` 走同一条收尾路径：
//  先断开代理与全部闭包、拆掉卡片引用，再 `orderOut` + `close`，
//  `onClose` 只回调一次，最后触发 `IdleMemoryReclaimer.shared.schedule()`。
//

import AnShotCore
import AppKit
import QuartzCore

// MARK: - 动效辅助

/// 定制窗口私有的极简动效工具（不跨文件引用公共动效组件）。
private enum ToolbarCustomizerMotion {

    /// 系统「减弱动态效果」：开启后取消滑行 / 抬升 / 淡变，全部瞬时切换。
    static var reducesMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Apple snappy 缓出 `(0.22, 1.0, 0.36, 1.0)`。
    static var snappy: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }
}

/// 0.16s 悬停微抬的轻量驱动器：缓出三次曲线，到位即注销 Timer。
@MainActor
private final class ToolbarCustomizerHoverDriver {

    private let duration: TimeInterval
    private let step: (CGFloat) -> Void

    /// `nonisolated(unsafe)` 让 deinit 也能注销 Timer。
    private nonisolated(unsafe) var timer: Timer?

    init(duration: TimeInterval = 0.16, step: @escaping (CGFloat) -> Void) {
        self.duration = duration
        self.step = step
    }

    deinit {
        timer?.invalidate()
    }

    func animate(from start: CGFloat, to target: CGFloat) {
        timer?.invalidate()
        timer = nil
        guard !ToolbarCustomizerMotion.reducesMotion, duration > 0, abs(target - start) > 0.001 else {
            step(target)
            return
        }

        let begin = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let progress = min(max((CACurrentMediaTime() - begin) / self.duration, 0), 1)
                // easeOutCubic：起步快、收尾柔，和分段胶囊的弹簧节奏同族。
                let eased = 1 - pow(1 - CGFloat(progress), 3)
                self.step(start + (target - start) * eased)
                if progress >= 1 {
                    self.timer?.invalidate()
                    self.timer = nil
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }
}

// MARK: - 展示模型

/// 画板 / 预览条中的一个可见条目：槽位本体 + 它在原始 `profile.slots` 中的下标。
///
/// 为什么同时带两个值：界面按「隐藏过滤 + 首尾/连续分割线折叠」后的顺序展示，
/// 但真正落盘必须写回原始数组下标；分开保存后，界面永远不必自己重新推导映射。
struct ToolbarCustomizerDisplayEntry: Equatable {
    /// 槽位本体（工具或分割线）。
    let slot: ToolbarSlot
    /// 该槽位在 `ToolbarCustomizationProfile.slots` 中的原始下标。
    let profileIndex: Int
}

/// 槽位展示与隐藏清单的纯计算工具。
///
/// 这些规则只影响「界面怎么排」，不写回存储：
/// - 隐藏工具不展示；
/// - 首部分割线、连续分割线、尾部分割线折叠掉（与 `normalized(against:)` 的落盘规则保持同构），
/// 这样用户隐藏掉两个分割线之间的唯一工具时，画板不会留下一条悬空竖线。
///
/// 读取已知工具清单要经过 `@MainActor` 的存储类型，因此整个工具函数集合也留在主 actor：
/// 它只被界面构造与渲染路径调用，没有跨线程需求。
@MainActor
enum ToolbarCustomizerSlotMath {

    /// 当前配置下应展示的可见条目（按原始顺序，已折叠隐藏与无效分割线）。
    static func displayEntries(
        for profile: ToolbarCustomizationProfile
    ) -> [ToolbarCustomizerDisplayEntry] {
        var entries: [ToolbarCustomizerDisplayEntry] = []
        for (index, slot) in profile.slots.enumerated() {
            switch slot {
            case .separator:
                // 首部分割线没有可分隔的对象；连续分割线只保留一条。
                guard let last = entries.last, !last.slot.isSeparator else { continue }
                entries.append(ToolbarCustomizerDisplayEntry(slot: slot, profileIndex: index))
            case let .tool(identifier):
                guard !profile.hiddenTools.contains(identifier),
                      AnnotationToolbarLayout.tool(forIdentifier: identifier) != nil else {
                    continue
                }
                entries.append(ToolbarCustomizerDisplayEntry(slot: slot, profileIndex: index))
            }
        }
        // 尾部分割线后面已经没有可见工具，展示出来只会像一根多余竖线。
        while let last = entries.last, last.slot.isSeparator {
            entries.removeLast()
        }
        return entries
    }

    /// 当前配置里被隐藏的工具（按默认工具清单顺序，保证回收池顺序稳定）。
    ///
    /// 只列出真正的标注工具：旧版迁移可能把 `record` / `undo` 等动作槽位
    /// 留在 `hiddenTools` 里，它们不属于本窗口的画板，也不该出现在回收池。
    static func hiddenIdentifiers(
        for profile: ToolbarCustomizationProfile,
        scene: ToolbarSceneKind
    ) -> [String] {
        ToolbarCustomizationStore.knownToolIdentifiers(for: scene).filter {
            profile.hiddenTools.contains($0)
        }
    }
}

// MARK: - 场景中文名

extension ToolbarSceneKind {

    /// 定制窗口分段胶囊上的完整名称。
    var customizerDisplayName: String {
        switch self {
        case .screenshot: return "截图工具栏"
        case .recording: return "录屏工具栏"
        case .pin: return "贴图工具栏"
        }
    }

    /// 属性说明句里的短名称。
    var customizerShortName: String {
        switch self {
        case .screenshot: return "截图"
        case .recording: return "录屏"
        case .pin: return "贴图"
        }
    }
}

// MARK: - 窗口控制器

/// 「工具栏定制」独立窗口控制器。
///
/// 访问级别说明：注入的 `ToolbarCustomizationStore` 目前是模块内类型，
/// 因此本控制器保持 `internal`（`final class`）即可；它的真实宿主
/// （设置窗的「截图与标注 → 主工具栏」卡片）与 `AppDelegate` 都在
/// `AnShotUI` 模块内，直接构造即可。
@MainActor
final class ToolbarCustomizerWindowController: NSWindowController, NSWindowDelegate {

    // MARK: - 对外接口（模块内）

    /// 窗口关闭 / `discard()` 时回调一次；宿主通常在此时释放控制器。
    var onClose: (() -> Void)?

    /// 当前正在编辑的场景（截图 / 录屏 / 贴图各自独立）。
    private(set) var scene: ToolbarSceneKind

    /// 当前选中的画板条目下标（`nil` 表示没选中）。
    private(set) var selectedDisplayIndex: Int?

    /// 注入的配置存储；生产环境默认 `.shared`，测试注入独立 suite。
    let store: ToolbarCustomizationStore

    // MARK: - 布局常量

    private static let contentSize = NSSize(width: 760, height: 560)
    private static let minimumSize = NSSize(width: 680, height: 560)
    // 内容视图需要引用这两个几何常量来完成左右分栏约束，
    // 因此保持模块内可见（`private` 仅在类型作用域内有效，跨类型读不到）。
    static let inspectorWidth: CGFloat = 236
    static let sidePadding: CGFloat = 20

    // MARK: - 状态

    /// 首次 `show()` 才创建的整棵视图树。
    private var content: ToolbarCustomizerContentView?

    /// 统一收尾只执行一次；也阻止收尾后再开窗。
    private var isTearingDown = false

    // MARK: - 构造

    /// 创建定制窗口控制器。
    ///
    /// - Parameters:
    ///   - store: 配置存储；默认全局共享实例。
    ///   - initialScene: 打开时聚焦的场景。
    init(
        store: ToolbarCustomizationStore = .shared,
        initialScene: ToolbarSceneKind = .screenshot
    ) {
        self.store = store
        self.scene = initialScene
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    // MARK: - 只读视图模型

    /// 当前场景的规范化配置（每次读取都让存储自愈一次）。
    var currentProfile: ToolbarCustomizationProfile {
        store.profile(for: scene)
    }

    /// 当前应展示在画板 / 预览条中的条目。
    var displayEntries: [ToolbarCustomizerDisplayEntry] {
        ToolbarCustomizerSlotMath.displayEntries(for: currentProfile)
    }

    /// 当前被隐藏的工具标识（回收池顺序）。
    var hiddenToolIdentifiers: [String] {
        ToolbarCustomizerSlotMath.hiddenIdentifiers(for: currentProfile, scene: scene)
    }

    /// 当前选中条目对应的工具标识；未选中或选中分割线时为 `nil`。
    var selectedToolIdentifier: String? {
        guard let index = selectedDisplayIndex else { return nil }
        let entries = displayEntries
        guard entries.indices.contains(index) else { return nil }
        return entries[index].slot.toolIdentifier
    }

    /// 当前选中条目对应的工具；未选中或选中分割线时为 `nil`。
    var selectedTool: AnnotationTool? {
        selectedToolIdentifier.flatMap { AnnotationToolbarLayout.tool(forIdentifier: $0) }
    }

    // MARK: - 显示

    /// 显示窗口；首次调用时才创建 NSWindow 与整棵视图树。
    func show() {
        guard !isTearingDown else { return }
        if window == nil {
            window = makeWindow()
        }
        // 菜单栏应用平时不是活跃应用：不主动激活，窗口会开在后台。
        NSApp?.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - 释放

    /// 立即关闭并释放窗口、卡片与预览引用。
    ///
    /// 可重复调用；与用户点红色关闭按钮走同一条收尾路径。
    func discard() {
        teardown(closeWindow: true)
    }

    func windowWillClose(_ notification: Notification) {
        teardown(closeWindow: false)
    }

    /// 统一收尾：断开代理 → 拆视图 → 关窗 → 单次回调 → 空闲堆回收。
    private func teardown(closeWindow: Bool) {
        guard !isTearingDown else { return }
        isTearingDown = true

        let closingWindow = window
        closingWindow?.delegate = nil
        closingWindow?.windowController = nil

        if let content {
            content.detach()
            self.content = nil
        }

        if closeWindow {
            closingWindow?.orderOut(nil)
            closingWindow?.close()
        }
        self.window = nil

        // 回调先取到本地并置空：宿主通常在 onClose 里释放本控制器，
        // 之后再访问属性就不再安全。
        let notify = onClose
        onClose = nil
        notify?()

        // 关窗后统一归还空闲堆页，维持 P0 内存纪律。
        IdleMemoryReclaimer.shared.schedule()
    }

    // MARK: - 场景切换

    /// 切换到另一个工具栏场景（三个场景的配置互相隔离）。
    func switchScene(_ newScene: ToolbarSceneKind) {
        guard newScene != scene else { return }
        scene = newScene
        selectedDisplayIndex = nil
        refreshUI()
    }

    // MARK: - 选择

    /// 选中某个画板条目；传 `nil` 清空选择。
    ///
    /// 分割线也可以被选中（高亮它在画板中的位置），但属性区会显示
    /// 「点击上方任一工具卡片以预设其初始属性」的提示。
    func selectDisplaySlot(at index: Int?) {
        guard let index else {
            selectedDisplayIndex = nil
            refreshUI()
            return
        }
        let entries = displayEntries
        selectedDisplayIndex = entries.indices.contains(index) ? index : nil
        refreshUI()
    }

    // MARK: - 槽位排序与分割线

    /// 把画板第 `source` 个条目移动到 `destination` 这个**间隙**位置。
    ///
    /// 语义与 `NSCollectionView` / SwiftUI 一致：`destination` 是当前展示序列里
    /// 的插入间隙（0...count），例如把第 0 项拖到第 2、3 项之间应传 `2`。
    /// 隐藏工具与折叠掉的分割线不会参与下标计算。
    @discardableResult
    func moveDisplaySlot(from source: Int, toInsertionIndex destination: Int) -> Bool {
        let profile = currentProfile
        let entries = ToolbarCustomizerSlotMath.displayEntries(for: profile)
        guard entries.indices.contains(source) else { return false }

        let moving = entries[source]
        var clampedDestination = min(max(destination, 0), entries.count)

        // 分割线只能存在于两个可见条目之间：拖到最前/最后直接钳回最近合法间隙。
        if moving.slot.isSeparator {
            clampedDestination = min(max(clampedDestination, 1), max(1, entries.count - 1))
        }

        var slots = profile.slots
        slots.remove(at: moving.profileIndex)

        var insertionIndex = slots.count
        if clampedDestination < entries.count {
            var target = entries[clampedDestination].profileIndex
            // 被移动项原本在目标之前：移除后目标整体左移一格。
            if moving.profileIndex < target {
                target -= 1
            }
            insertionIndex = min(max(target, 0), slots.count)
        }
        slots.insert(moving.slot, at: insertionIndex)

        var updated = profile
        updated.slots = slots
        store.updateProfile(updated, for: scene)

        restoreSelection(afterMoving: moving.slot, towards: clampedDestination)
        refreshUI()
        return true
    }

    /// 选中条目左移 / 右移一位（`offset` 只接受 -1 与 +1）。
    ///
    /// 这是画板头部「← / →」微调按钮的入口：拖拽适合大跨度调整，
    /// 但精确挪一格时拖拽反而难以对准，两个方向键是更稳的补充。
    @discardableResult
    func moveSelectedSlot(by offset: Int) -> Bool {
        guard offset == -1 || offset == 1,
              let index = selectedDisplayIndex else {
            return false
        }
        let entries = displayEntries
        guard entries.indices.contains(index) else { return false }

        if offset < 0 {
            guard index > 0 else { return false }
            return moveDisplaySlot(from: index, toInsertionIndex: index - 1)
        }
        guard index < entries.count - 1 else { return false }
        // 目标间隙在「下一项之后」：插入间隙下标是 index + 2。
        return moveDisplaySlot(from: index, toInsertionIndex: index + 2)
    }

    /// 在展示序列的 `gap` 间隙插入一条分割线。
    ///
    /// `gap` 必须是 1...count-1（即不能出现在首尾）；相邻位置已经有分割线时
    /// 也拒绝，避免落盘规范化把它悄悄吞掉、按钮看起来「点了没反应」。
    @discardableResult
    func insertSeparator(atDisplayIndex gap: Int) -> Bool {
        let profile = currentProfile
        let entries = ToolbarCustomizerSlotMath.displayEntries(for: profile)
        guard entries.count >= 2, gap >= 1, gap < entries.count else { return false }
        guard !entries[gap - 1].slot.isSeparator, !entries[gap].slot.isSeparator else {
            return false
        }

        var slots = profile.slots
        let rawIndex = entries[gap].profileIndex
        slots.insert(.separator, at: rawIndex)

        var updated = profile
        updated.slots = slots
        store.updateProfile(updated, for: scene)

        let newEntries = ToolbarCustomizerSlotMath.displayEntries(for: currentProfile)
        if newEntries.indices.contains(gap), newEntries[gap].slot.isSeparator {
            selectedDisplayIndex = gap
        } else {
            selectedDisplayIndex = newEntries.firstIndex { $0.slot.isSeparator }
        }
        refreshUI()
        return true
    }

    /// 顶栏「插入分割线」按钮的智能落点。
    ///
    /// 优先放在当前选中条目之后（最符合「我在编辑这一组」的心智），
    /// 放不下再试它之前，最后兜底到倒数第二个条目之前——绝不生成悬空分割线。
    @discardableResult
    func insertSeparatorNearSelection() -> Bool {
        let entries = displayEntries
        guard entries.count >= 2 else { return false }
        if let selectedDisplayIndex, entries.indices.contains(selectedDisplayIndex) {
            if insertSeparator(atDisplayIndex: selectedDisplayIndex + 1) { return true }
            if insertSeparator(atDisplayIndex: selectedDisplayIndex) { return true }
        }
        return insertSeparator(atDisplayIndex: entries.count - 1)
    }

    /// 删除指定展示位置上的分割线；选中其它条目时返回 `false`。
    @discardableResult
    func removeSeparator(atDisplayIndex index: Int) -> Bool {
        let profile = currentProfile
        let entries = ToolbarCustomizerSlotMath.displayEntries(for: profile)
        guard entries.indices.contains(index), entries[index].slot.isSeparator else {
            return false
        }

        var slots = profile.slots
        slots.remove(at: entries[index].profileIndex)

        var updated = profile
        updated.slots = slots
        store.updateProfile(updated, for: scene)

        selectedDisplayIndex = nil
        refreshUI()
        return true
    }

    // MARK: - 隐藏与恢复

    /// 把某个工具移入隐藏池（画板不再展示，槽位本身保留在配置里）。
    @discardableResult
    func hideTool(_ identifier: String) -> Bool {
        let known = Set(ToolbarCustomizationStore.knownToolIdentifiers(for: scene))
        guard known.contains(identifier) else { return false }

        var profile = currentProfile
        guard profile.slots.contains(.tool(identifier)),
              !profile.hiddenTools.contains(identifier) else {
            return false
        }
        let previouslySelected = selectedToolIdentifier

        profile.hiddenTools.insert(identifier)
        store.updateProfile(profile, for: scene)

        if previouslySelected == identifier {
            selectedDisplayIndex = nil
        } else if let previouslySelected {
            let entries = ToolbarCustomizerSlotMath.displayEntries(for: currentProfile)
            selectedDisplayIndex = entries.firstIndex { $0.slot == .tool(previouslySelected) }
        }
        refreshUI()
        return true
    }

    /// 隐藏画板某个展示位置上的工具（卡片「×」按钮的入口）。
    @discardableResult
    func hideTool(atDisplayIndex index: Int) -> Bool {
        let entries = displayEntries
        guard entries.indices.contains(index),
              let identifier = entries[index].slot.toolIdentifier else {
            return false
        }
        return hideTool(identifier)
    }

    /// 从隐藏池恢复一个工具（点击卡片，或把它拖回画板）。
    ///
    /// 恢复后工具的槽位仍在它原来的位置：隐藏只是过滤展示，
    /// 从未打乱用户先前排好的顺序。
    @discardableResult
    func restoreTool(_ identifier: String) -> Bool {
        var profile = currentProfile
        guard profile.hiddenTools.contains(identifier) else { return false }

        profile.hiddenTools.remove(identifier)
        store.updateProfile(profile, for: scene)

        let entries = ToolbarCustomizerSlotMath.displayEntries(for: currentProfile)
        selectedDisplayIndex = entries.firstIndex { $0.slot == .tool(identifier) }
        refreshUI()
        return true
    }

    // MARK: - 恢复默认

    /// 当前场景一键恢复默认：默认顺序、无隐藏、无默认属性覆盖。
    func resetToDefault() {
        store.resetToDefault(for: scene)
        selectedDisplayIndex = nil
        refreshUI()
    }

    // MARK: - 工具初始默认属性

    /// 在已有覆盖的基础上修改当前选中工具的初始默认属性。
    ///
    /// 所有字段在写盘前统一夹取 / 取整，避免把滑块的浮点噪声原样存进 JSON。
    @discardableResult
    func updateSelectedToolDefaults(
        _ mutate: (inout ToolbarToolDefaults) -> Void
    ) -> Bool {
        guard let tool = selectedTool else { return false }
        var defaults = store.toolDefaults(for: tool.rawValue, scene: scene)
            ?? ToolbarToolDefaults()
        mutate(&defaults)
        store.setToolDefaults(
            defaults.isEmpty ? nil : defaults,
            for: tool.rawValue,
            scene: scene
        )
        refreshUI()
        return true
    }

    /// 设置当前选中工具的默认颜色。
    @discardableResult
    func setSelectedToolColor(_ color: RGBAColor) -> Bool {
        let clamped = Self.clampedColor(color)
        return updateSelectedToolDefaults { $0.color = clamped }
    }

    /// 设置当前选中工具的默认线宽（窗口内范围 1...16，0.5 取整）。
    @discardableResult
    func setSelectedToolLineWidth(_ width: Double) -> Bool {
        let clamped = Self.clampedLineWidth(width)
        return updateSelectedToolDefaults { $0.lineWidth = clamped }
    }

    /// 设置当前选中工具（文字）的默认字号，自动吸附到最近档位。
    @discardableResult
    func setSelectedToolFontSize(_ fontSize: Double) -> Bool {
        guard selectedTool == .text else { return false }
        let snapped = Self.nearestFontSize(fontSize)
        return updateSelectedToolDefaults { $0.fontSize = snapped }
    }

    /// 设置当前选中工具（马赛克）的默认强度，夹在 8...32 并取整。
    @discardableResult
    func setSelectedToolMosaicIntensity(_ intensity: Double) -> Bool {
        guard selectedTool == .mosaic else { return false }
        let clamped = Self.clampedMosaicIntensity(intensity)
        return updateSelectedToolDefaults { $0.mosaicIntensity = clamped }
    }

    /// 设置当前选中工具的默认不透明度（0...1，两位小数）。
    @discardableResult
    func setSelectedToolOpacity(_ opacity: Double) -> Bool {
        let clamped = Self.clampedOpacity(opacity)
        return updateSelectedToolDefaults { $0.opacity = clamped }
    }

    /// 清除当前选中工具的全部初始默认属性覆盖。
    @discardableResult
    func clearSelectedToolDefaults() -> Bool {
        guard let tool = selectedTool else { return false }
        store.setToolDefaults(nil, for: tool.rawValue, scene: scene)
        refreshUI()
        return true
    }

    // MARK: - 属性夹取

    private static func clampedColor(_ color: RGBAColor) -> RGBAColor {
        RGBAColor(
            r: min(max(color.r, 0), 1),
            g: min(max(color.g, 0), 1),
            b: min(max(color.b, 0), 1),
            a: min(max(color.a, 0), 1)
        )
    }

    private static func clampedLineWidth(_ value: Double) -> Double {
        let clamped = min(max(value, 1), 16)
        return (clamped * 2).rounded() / 2
    }

    private static func nearestFontSize(_ value: Double) -> Double {
        AnnotationStyle.fontSizes.min { abs($0 - value) < abs($1 - value) }
            ?? AnnotationStyle.default.textFontSize
    }

    private static func clampedMosaicIntensity(_ value: Double) -> Double {
        min(max(value.rounded(), 8), 32)
    }

    private static func clampedOpacity(_ value: Double) -> Double {
        (min(max(value, 0), 1) * 100).rounded() / 100
    }

    // MARK: - 选择修复

    /// 移动完成后尽量让同一个条目保持选中，用户才能连续微调。
    private func restoreSelection(afterMoving slot: ToolbarSlot, towards destination: Int) {
        let entries = ToolbarCustomizerSlotMath.displayEntries(for: currentProfile)
        if let identifier = slot.toolIdentifier {
            selectedDisplayIndex = entries.firstIndex { $0.slot == .tool(identifier) }
            return
        }
        // 分割线没有身份：优先选中落点附近的那一条，其次任意一条。
        let candidate = min(max(destination - 1, 0), max(0, entries.count - 1))
        if entries.indices.contains(candidate), entries[candidate].slot.isSeparator {
            selectedDisplayIndex = candidate
        } else {
            selectedDisplayIndex = entries.firstIndex { $0.slot.isSeparator }
        }
    }

    // MARK: - 视图刷新

    private func refreshUI() {
        guard let content else { return }
        content.apply(presentation: makePresentation())
    }

    private func makePresentation() -> ToolbarCustomizerPresentation {
        let profile = store.profile(for: scene)
        let entries = ToolbarCustomizerSlotMath.displayEntries(for: profile)
        if let selectedDisplayIndex, !entries.indices.contains(selectedDisplayIndex) {
            self.selectedDisplayIndex = nil
        }
        return ToolbarCustomizerPresentation(
            scene: scene,
            profile: profile,
            entries: entries,
            hiddenToolIdentifiers: ToolbarCustomizerSlotMath.hiddenIdentifiers(
                for: profile,
                scene: scene
            ),
            selectedDisplayIndex: selectedDisplayIndex
        )
    }

    // MARK: - 窗口构建

    private func makeWindow() -> NSWindow {
        let content = ToolbarCustomizerContentView()
        wireContentCallbacks(content)
        self.content = content

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "工具栏定制"
        // 透明标题栏：窗口顶部只留交通灯，视觉重心交给 17pt 大圆角内容舞台。
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // 窗口由控制器持有，关闭后交给 ARC 统一释放；绝不让 AppKit 二次释放。
        window.isReleasedWhenClosed = false
        // 菜单栏程序切到别的应用时，定制窗口不能跟着消失。
        window.hidesOnDeactivate = false
        window.minSize = Self.minimumSize
        window.backgroundColor = AnShotTheme.windowBackground
        window.contentView = content
        window.delegate = self
        window.center()
        window.tabbingMode = .disallowed

        content.apply(presentation: makePresentation())
        return window
    }

    private func wireContentCallbacks(_ content: ToolbarCustomizerContentView) {
        content.onSceneChange = { [weak self] newScene in
            self?.switchScene(newScene)
        }
        content.onInsertSeparator = { [weak self] in
            guard let self else { return }
            if !self.insertSeparatorNearSelection() {
                // 已没有合法间隙（例如只剩一个工具）：轻提示音代替无反馈。
                NSSound.beep()
            }
        }
        content.onResetDefaults = { [weak self] in
            self?.resetToDefault()
        }
        content.onDone = { [weak self] in
            self?.discard()
        }
        content.onSelectDisplayIndex = { [weak self] index in
            self?.selectDisplaySlot(at: index)
        }
        content.onHideTool = { [weak self] identifier in
            _ = self?.hideTool(identifier)
        }
        content.onRemoveSeparator = { [weak self] index in
            _ = self?.removeSeparator(atDisplayIndex: index)
        }
        content.onMoveSlot = { [weak self] source, destination in
            _ = self?.moveDisplaySlot(from: source, toInsertionIndex: destination)
        }
        content.onRestoreHiddenTool = { [weak self] identifier in
            _ = self?.restoreTool(identifier)
        }
        content.onMoveSelection = { [weak self] offset in
            _ = self?.moveSelectedSlot(by: offset)
        }
        content.onPickColor = { [weak self] color in
            _ = self?.setSelectedToolColor(color)
        }
        content.onLineWidthChange = { [weak self] width in
            _ = self?.setSelectedToolLineWidth(width)
        }
        content.onFontSizeChange = { [weak self] size in
            _ = self?.setSelectedToolFontSize(size)
        }
        content.onMosaicIntensityChange = { [weak self] intensity in
            _ = self?.setSelectedToolMosaicIntensity(intensity)
        }
        content.onOpacityChange = { [weak self] opacity in
            _ = self?.setSelectedToolOpacity(opacity)
        }
        content.onClearDefaults = { [weak self] in
            _ = self?.clearSelectedToolDefaults()
        }
    }
}

// MARK: - 视图展示数据

/// 每次刷新传给整棵视图树的不可变快照。
private struct ToolbarCustomizerPresentation {
    let scene: ToolbarSceneKind
    let profile: ToolbarCustomizationProfile
    let entries: [ToolbarCustomizerDisplayEntry]
    let hiddenToolIdentifiers: [String]
    let selectedDisplayIndex: Int?
}

// MARK: - 拖拽载荷

/// 画板拖拽的私有粘贴板类型。
///
/// 编码成一行字符串（`slot:<下标>` / `hidden:<工具标识>`），
/// 避免为了一个窗口内的拖拽再引入一套 Codable 结构。
private enum ToolbarCustomizerDragPayload {

    static let pasteboardType = NSPasteboard.PasteboardType(
        "com.anshot.toolbar-customizer.slot"
    )

    enum Content {
        /// 画板上的既有条目。
        case existing(Int)
        /// 隐藏池里的工具。
        case hidden(String)
    }

    static func encodeExisting(index: Int) -> String { "slot:\(index)" }

    static func encodeHidden(identifier: String) -> String { "hidden:\(identifier)" }

    static func decode(_ raw: String) -> Content? {
        if raw.hasPrefix("slot:"),
           let index = Int(raw.dropFirst("slot:".count)) {
            return .existing(index)
        }
        if raw.hasPrefix("hidden:") {
            let identifier = String(raw.dropFirst("hidden:".count))
            return identifier.isEmpty ? nil : .hidden(identifier)
        }
        return nil
    }
}

// MARK: - 主内容视图

/// 定制窗口的内容舞台：顶栏 + 实时预览 + 画板/回收池 + 属性卡。
///
/// 视图只负责「显示与转发」：所有结构改动都通过闭包回到控制器，
/// 控制器写存储后再以一份新的 `ToolbarCustomizerPresentation` 回来，
/// 因此界面永远显示的是已落盘、已规范化的真实配置。
@MainActor
private final class ToolbarCustomizerContentView: NSView {

    // MARK: 回调

    var onSceneChange: ((ToolbarSceneKind) -> Void)?
    var onInsertSeparator: (() -> Void)?
    var onResetDefaults: (() -> Void)?
    var onDone: (() -> Void)?
    var onSelectDisplayIndex: ((Int) -> Void)?
    var onHideTool: ((String) -> Void)?
    var onRemoveSeparator: ((Int) -> Void)?
    var onMoveSlot: ((Int, Int) -> Void)?
    var onRestoreHiddenTool: ((String) -> Void)?
    var onMoveSelection: ((Int) -> Void)?
    var onPickColor: ((RGBAColor) -> Void)?
    var onLineWidthChange: ((Double) -> Void)?
    var onFontSizeChange: ((Double) -> Void)?
    var onMosaicIntensityChange: ((Double) -> Void)?
    var onOpacityChange: ((Double) -> Void)?
    var onClearDefaults: (() -> Void)?

    // MARK: 子视图

    private let stage = ThemedSurfaceView(kind: .stage)
    private let sceneControl = ToolbarCustomizerSceneControl(scenes: ToolbarSceneKind.allCases)
    private let insertButton = SettingsPushButton(
        title: "插入分割线", emphasis: .secondary, target: nil, action: nil
    )
    private let resetButton = SettingsPushButton(
        title: "恢复默认", emphasis: .secondary, target: nil, action: nil
    )
    private let doneButton = ToolbarCustomizerPolarButton(title: "完成")

    private let previewCard = ToolbarCustomizerCardSurface(title: "实时预览")
    private let previewBar = ToolbarCustomizerPreviewBarView()

    private let boardCard = ToolbarCustomizerCardSurface(title: "已启用槽位")
    private let boardGroove = ToolbarCustomizerGrooveView(style: .solid)
    private let boardScroll = NSScrollView()
    private let boardView = ToolbarCustomizerBoardView()
    private let moveLeftButton = SettingsPushButton(
        title: "←", emphasis: .secondary, size: .compact, target: nil, action: nil
    )
    private let moveRightButton = SettingsPushButton(
        title: "→", emphasis: .secondary, size: .compact, target: nil, action: nil
    )

    private let hiddenCard = ToolbarCustomizerCardSurface(title: "隐藏工具")
    private let hiddenGroove = ToolbarCustomizerGrooveView(style: .dashed)
    private let hiddenScroll = NSScrollView()
    private let hiddenPool = ToolbarCustomizerHiddenPoolView()
    private let hiddenEmptyLabel = NSTextField(
        wrappingLabelWithString: "拖拽可调整顺序，隐藏的工具会显示在这里"
    )

    private let inspector = ToolbarCustomizerInspectorView()
    private let inspectorCard = ToolbarCustomizerCardSurface(title: "所选工具的初始默认属性")

    /// 上一次真正应用过的场景：用于识别「场景切换」并触发轻交叉淡化。
    private var lastAppliedScene: ToolbarSceneKind?

    // MARK: 初始化

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        buildLayout()
        wireInteractions()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.windowBackground.cgColor
    }

    // MARK: 刷新

    /// 用一份新快照整体刷新界面。
    func apply(presentation: ToolbarCustomizerPresentation) {
        let sceneChanged = lastAppliedScene != nil && lastAppliedScene != presentation.scene
        lastAppliedScene = presentation.scene

        sceneControl.selectedScene = presentation.scene
        previewBar.profile = presentation.profile

        boardCard.titleLabel.stringValue = "已启用槽位 · \(presentation.entries.count)"
        boardView.apply(
            entries: presentation.entries,
            selectedIndex: presentation.selectedDisplayIndex
        )

        let hiddenCount = presentation.hiddenToolIdentifiers.count
        hiddenCard.titleLabel.stringValue = hiddenCount == 0
            ? "隐藏工具"
            : "隐藏工具 · \(hiddenCount)"
        hiddenPool.apply(identifiers: presentation.hiddenToolIdentifiers)
        hiddenEmptyLabel.isHidden = hiddenCount > 0
        hiddenScroll.isHidden = hiddenCount == 0

        let selectedEntry = presentation.selectedDisplayIndex.flatMap { index in
            presentation.entries.indices.contains(index)
                ? presentation.entries[index]
                : nil
        }
        let selectedTool = selectedEntry?.slot.toolIdentifier
            .flatMap { AnnotationToolbarLayout.tool(forIdentifier: $0) }
        let selectedDefaults = selectedTool.flatMap {
            presentation.profile.defaults(for: $0.rawValue)
        }
        inspector.apply(
            tool: selectedTool,
            defaults: selectedDefaults,
            scene: presentation.scene
        )

        insertButton.isEnabled = presentation.entries.count >= 2
        let selection = presentation.selectedDisplayIndex
        moveLeftButton.isEnabled = selection.map { $0 > 0 } ?? false
        moveRightButton.isEnabled = selection.map {
            $0 < presentation.entries.count - 1
        } ?? false

        updateScrollDocuments()
        needsLayout = true

        if sceneChanged {
            crossfadeSceneContent()
        }
    }

    /// 三个场景切换：画板、隐藏池与实时预览一起从浅灰中浮现，避免整块内容硬跳。
    private func crossfadeSceneContent() {
        guard !ToolbarCustomizerMotion.reducesMotion, window != nil else { return }
        let faders: [NSView] = [previewCard, boardCard, hiddenCard]
        for view in faders {
            view.alphaValue = 0.30
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = ToolbarCustomizerMotion.snappy
            for view in faders {
                view.animator().alphaValue = 1
            }
        }
    }

    /// 断开全部闭包与卡片引用（由控制器在收尾时调用）。
    func detach() {
        onSceneChange = nil
        onInsertSeparator = nil
        onResetDefaults = nil
        onDone = nil
        onSelectDisplayIndex = nil
        onHideTool = nil
        onRemoveSeparator = nil
        onMoveSlot = nil
        onRestoreHiddenTool = nil
        onMoveSelection = nil
        onPickColor = nil
        onLineWidthChange = nil
        onFontSizeChange = nil
        onMosaicIntensityChange = nil
        onOpacityChange = nil
        onClearDefaults = nil

        boardView.detach()
        hiddenPool.detach()
        inspector.detach()
        boardScroll.documentView = nil
        hiddenScroll.documentView = nil
        previewBar.profile = nil
    }

    override func layout() {
        super.layout()
        updateScrollDocuments()
    }

    /// 滚动视图使用手动文档尺寸：画板高度随卡片流式布局变化，
    /// 回收池宽度随隐藏工具数量变化，交给 Auto Layout 反而会出现
    /// 「先按旧尺寸布局、再触发一轮滚动」的跳变。
    private func updateScrollDocuments() {
        let boardContentSize = boardScroll.contentSize
        let boardWidth = max(1, boardContentSize.width)
        boardView.frame = NSRect(
            x: 0,
            y: 0,
            width: boardWidth,
            height: max(boardContentSize.height, boardView.requiredHeight(forWidth: boardWidth))
        )

        let hiddenContentSize = hiddenScroll.contentSize
        hiddenPool.frame = NSRect(
            x: 0,
            y: 0,
            width: max(hiddenContentSize.width, hiddenPool.requiredWidth),
            height: max(1, hiddenContentSize.height)
        )
    }

    // MARK: 布局

    private func buildLayout() {
        stage.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stage)
        let stageInset = AnShotTheme.stageInset
        NSLayoutConstraint.activate([
            stage.leadingAnchor.constraint(equalTo: leadingAnchor, constant: stageInset),
            stage.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -stageInset),
            stage.topAnchor.constraint(equalTo: topAnchor, constant: stageInset),
            stage.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -stageInset),
        ])

        buildTopBar()
        buildPreviewCard()
        buildBoardCard()
        buildHiddenCard()
        buildInspectorCard()
    }

    private func buildTopBar() {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let topBar = NSStackView(views: [
            sceneControl, spacer, insertButton, resetButton, doneButton,
        ])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8
        topBar.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(topBar)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: stage.topAnchor, constant: 14),
            topBar.leadingAnchor.constraint(
                equalTo: stage.leadingAnchor,
                constant: ToolbarCustomizerWindowController.sidePadding
            ),
            topBar.trailingAnchor.constraint(
                equalTo: stage.trailingAnchor,
                constant: -ToolbarCustomizerWindowController.sidePadding
            ),
        ])
    }

    private func buildPreviewCard() {
        previewCard.translatesAutoresizingMaskIntoConstraints = false
        previewBar.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(previewCard)
        previewCard.body.addSubview(previewBar)

        NSLayoutConstraint.activate([
            previewCard.topAnchor.constraint(equalTo: stage.topAnchor, constant: 54),
            previewCard.leadingAnchor.constraint(
                equalTo: stage.leadingAnchor,
                constant: ToolbarCustomizerWindowController.sidePadding
            ),
            previewCard.trailingAnchor.constraint(
                equalTo: stage.trailingAnchor,
                constant: -ToolbarCustomizerWindowController.sidePadding
            ),
            previewCard.heightAnchor.constraint(equalToConstant: 86),

            previewBar.topAnchor.constraint(equalTo: previewCard.body.topAnchor),
            previewBar.leadingAnchor.constraint(equalTo: previewCard.body.leadingAnchor),
            previewBar.trailingAnchor.constraint(equalTo: previewCard.body.trailingAnchor),
            previewBar.bottomAnchor.constraint(equalTo: previewCard.body.bottomAnchor),
        ])
    }

    private func buildBoardCard() {
        boardCard.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(boardCard)

        let accessory = NSStackView(views: [moveLeftButton, moveRightButton])
        accessory.orientation = .horizontal
        accessory.alignment = .centerY
        accessory.spacing = 4
        moveLeftButton.toolTip = "选中槽位左移一位"
        moveRightButton.toolTip = "选中槽位右移一位"
        boardCard.setHeaderAccessory(accessory)

        boardGroove.translatesAutoresizingMaskIntoConstraints = false
        boardCard.body.addSubview(boardGroove)

        boardScroll.translatesAutoresizingMaskIntoConstraints = false
        boardScroll.drawsBackground = false
        boardScroll.hasVerticalScroller = true
        boardScroll.hasHorizontalScroller = false
        boardScroll.autohidesScrollers = true
        boardScroll.borderType = .noBorder
        boardScroll.verticalScrollElasticity = .automatic
        boardScroll.horizontalScrollElasticity = .none
        boardScroll.documentView = boardView
        boardGroove.addSubview(boardScroll)

        NSLayoutConstraint.activate([
            boardGroove.topAnchor.constraint(equalTo: boardCard.body.topAnchor),
            boardGroove.leadingAnchor.constraint(equalTo: boardCard.body.leadingAnchor),
            boardGroove.trailingAnchor.constraint(equalTo: boardCard.body.trailingAnchor),
            boardGroove.bottomAnchor.constraint(equalTo: boardCard.body.bottomAnchor),

            boardScroll.topAnchor.constraint(equalTo: boardGroove.topAnchor, constant: 4),
            boardScroll.leadingAnchor.constraint(equalTo: boardGroove.leadingAnchor, constant: 4),
            boardScroll.trailingAnchor.constraint(equalTo: boardGroove.trailingAnchor, constant: -4),
            boardScroll.bottomAnchor.constraint(equalTo: boardGroove.bottomAnchor, constant: -4),
        ])
    }

    private func buildHiddenCard() {
        hiddenCard.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(hiddenCard)

        hiddenGroove.translatesAutoresizingMaskIntoConstraints = false
        hiddenCard.body.addSubview(hiddenGroove)

        hiddenScroll.translatesAutoresizingMaskIntoConstraints = false
        hiddenScroll.drawsBackground = false
        hiddenScroll.hasHorizontalScroller = true
        hiddenScroll.hasVerticalScroller = false
        hiddenScroll.autohidesScrollers = true
        hiddenScroll.borderType = .noBorder
        hiddenScroll.horizontalScrollElasticity = .automatic
        hiddenScroll.verticalScrollElasticity = .none
        hiddenScroll.documentView = hiddenPool
        hiddenGroove.addSubview(hiddenScroll)

        hiddenEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        hiddenEmptyLabel.font = .systemFont(ofSize: 11.5)
        hiddenEmptyLabel.textColor = .tertiaryLabelColor
        hiddenEmptyLabel.alignment = .center
        hiddenEmptyLabel.maximumNumberOfLines = 2
        hiddenGroove.addSubview(hiddenEmptyLabel)

        NSLayoutConstraint.activate([
            hiddenGroove.topAnchor.constraint(equalTo: hiddenCard.body.topAnchor),
            hiddenGroove.leadingAnchor.constraint(equalTo: hiddenCard.body.leadingAnchor),
            hiddenGroove.trailingAnchor.constraint(equalTo: hiddenCard.body.trailingAnchor),
            hiddenGroove.bottomAnchor.constraint(equalTo: hiddenCard.body.bottomAnchor),

            hiddenScroll.topAnchor.constraint(equalTo: hiddenGroove.topAnchor, constant: 5),
            hiddenScroll.leadingAnchor.constraint(equalTo: hiddenGroove.leadingAnchor, constant: 5),
            hiddenScroll.trailingAnchor.constraint(equalTo: hiddenGroove.trailingAnchor, constant: -5),
            hiddenScroll.bottomAnchor.constraint(equalTo: hiddenGroove.bottomAnchor, constant: -5),

            hiddenEmptyLabel.centerXAnchor.constraint(equalTo: hiddenGroove.centerXAnchor),
            hiddenEmptyLabel.centerYAnchor.constraint(equalTo: hiddenGroove.centerYAnchor),
            hiddenEmptyLabel.widthAnchor.constraint(
                lessThanOrEqualTo: hiddenGroove.widthAnchor,
                constant: -24
            ),
        ])
    }

    private func buildInspectorCard() {
        inspectorCard.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(inspectorCard)

        inspector.translatesAutoresizingMaskIntoConstraints = false
        inspectorCard.body.addSubview(inspector)

        let sidePadding = ToolbarCustomizerWindowController.sidePadding
        NSLayoutConstraint.activate([
            inspectorCard.topAnchor.constraint(equalTo: previewCard.bottomAnchor, constant: 12),
            inspectorCard.trailingAnchor.constraint(
                equalTo: stage.trailingAnchor,
                constant: -sidePadding
            ),
            inspectorCard.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -18),
            inspectorCard.widthAnchor.constraint(
                equalToConstant: ToolbarCustomizerWindowController.inspectorWidth
            ),

            inspector.topAnchor.constraint(equalTo: inspectorCard.body.topAnchor),
            inspector.leadingAnchor.constraint(equalTo: inspectorCard.body.leadingAnchor),
            inspector.trailingAnchor.constraint(equalTo: inspectorCard.body.trailingAnchor),
            inspector.bottomAnchor.constraint(equalTo: inspectorCard.body.bottomAnchor),

            boardCard.topAnchor.constraint(equalTo: previewCard.bottomAnchor, constant: 12),
            boardCard.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: sidePadding),
            boardCard.trailingAnchor.constraint(equalTo: inspectorCard.leadingAnchor, constant: -12),
            boardCard.bottomAnchor.constraint(equalTo: hiddenCard.topAnchor, constant: -12),

            hiddenCard.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: sidePadding),
            hiddenCard.trailingAnchor.constraint(equalTo: inspectorCard.leadingAnchor, constant: -12),
            hiddenCard.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -18),
            hiddenCard.heightAnchor.constraint(equalToConstant: 106),
        ])
    }

    // MARK: 交互接线

    private func wireInteractions() {
        sceneControl.onSelectionChanged = { [weak self] scene in
            self?.onSceneChange?(scene)
        }

        insertButton.target = self
        insertButton.action = #selector(insertSeparatorTapped)
        resetButton.target = self
        resetButton.action = #selector(resetDefaultsTapped)
        doneButton.target = self
        doneButton.action = #selector(doneTapped)
        moveLeftButton.target = self
        moveLeftButton.action = #selector(moveLeftTapped)
        moveRightButton.target = self
        moveRightButton.action = #selector(moveRightTapped)

        boardView.onSelect = { [weak self] index in
            self?.onSelectDisplayIndex?(index)
        }
        boardView.onHideTool = { [weak self] identifier in
            self?.onHideTool?(identifier)
        }
        boardView.onRemoveSeparator = { [weak self] index in
            self?.onRemoveSeparator?(index)
        }
        boardView.onMove = { [weak self] source, destination in
            self?.onMoveSlot?(source, destination)
        }
        boardView.onRestoreHiddenTool = { [weak self] identifier in
            self?.onRestoreHiddenTool?(identifier)
        }
        hiddenPool.onRestore = { [weak self] identifier in
            self?.onRestoreHiddenTool?(identifier)
        }

        inspector.onPickColor = { [weak self] color in
            self?.onPickColor?(color)
        }
        inspector.onLineWidthChange = { [weak self] value in
            self?.onLineWidthChange?(value)
        }
        inspector.onFontSizeChange = { [weak self] value in
            self?.onFontSizeChange?(value)
        }
        inspector.onMosaicIntensityChange = { [weak self] value in
            self?.onMosaicIntensityChange?(value)
        }
        inspector.onOpacityChange = { [weak self] value in
            self?.onOpacityChange?(value)
        }
        inspector.onClearDefaults = { [weak self] in
            self?.onClearDefaults?()
        }
    }

    // MARK: 动作

    @objc private func insertSeparatorTapped() { onInsertSeparator?() }
    @objc private func resetDefaultsTapped() { onResetDefaults?() }
    @objc private func doneTapped() { onDone?() }
    @objc private func moveLeftTapped() { onMoveSelection?(-1) }
    @objc private func moveRightTapped() { onMoveSelection?(1) }
}

// MARK: - 圆角卡片容器

/// 设置窗同款「卡片表面 + 小标题 + 内容区」的三段式容器。
///
/// 组合 `ThemedSurfaceView(.card)` 而不是把它做成基类：动态色解析、
/// 连续曲率圆角与描边全部留在主题层，这里只负责标题排布与内容区几何。
@MainActor
private final class ToolbarCustomizerCardSurface: NSView {

    let titleLabel: NSTextField
    let body = NSView()

    private let surface = ThemedSurfaceView(kind: .card)

    init(title: String) {
        titleLabel = NSTextField(labelWithString: title)
        super.init(frame: .zero)

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1

        surface.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false

        addSubview(surface)
        surface.addSubview(titleLabel)
        surface.addSubview(body)

        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),

            titleLabel.topAnchor.constraint(equalTo: surface.topAnchor, constant: 11),
            titleLabel.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 14),

            body.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 7),
            body.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 12),
            body.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -12),
            body.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    /// 把附加按钮（如画板头部的 ← / →）挂在标题右侧。
    func setHeaderAccessory(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(view)
        NSLayoutConstraint.activate([
            view.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -12),
            view.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            view.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8),
        ])
    }
}

// MARK: - 凹槽底

/// 画板 / 回收池的凹槽底：实线代表「可放置的工作区」，
/// 虚线代表「可以把东西拖回来的回收区」，两档描边一眼可辨。
@MainActor
private final class ToolbarCustomizerGrooveView: NSView {

    enum Style {
        case solid
        case dashed
    }

    private let style: Style

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        guard rect.width > 2, rect.height > 2 else { return }
        let radius: CGFloat = 10
        let path = CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )

        AnShotTheme.fillRoundedRect(
            rect,
            radius: radius,
            color: AnShotTheme.insetBackground,
            in: context
        )

        context.saveGState()
        context.addPath(path)
        context.setStrokeColor(AnShotTheme.cardBorder.cgColor)
        context.setLineWidth(1)
        if style == .dashed {
            context.setLineDash(phase: 0, lengths: [4, 4])
        }
        context.strokePath()
        context.restoreGState()
    }
}

// MARK: - 实时预览条

/// 「所见即所得」预览：用真实图标绘制当前可见槽位顺序与极细分割线。
///
/// 尺寸策略：条目太多时按同一比例整体缩小（图标与间距一起缩），
/// 而不是裁掉尾部——用户必须看到自己排的全部槽位。
@MainActor
private final class ToolbarCustomizerPreviewBarView: NSView {

    var profile: ToolbarCustomizationProfile? {
        didSet {
            guard profile != oldValue else { return }
            // 增删 / 调序 / 修改默认颜色时叠一层 0.14s 柔和淡变，
            // 让「改一下、预览马上变」的过程像呼吸而非闪屏。
            if !ToolbarCustomizerMotion.reducesMotion, window != nil, let layer {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.14
                fade.timingFunction = ToolbarCustomizerMotion.snappy
                layer.add(fade, forKey: "preview-bar-fade")
            }
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = AnShotTheme.GlassPalette.resolve(isDark: isDark)
        let entries = profile.map { ToolbarCustomizerSlotMath.displayEntries(for: $0) } ?? []

        let barHeight: CGFloat = 40
        let barY = bounds.midY - barHeight / 2
        let availableWidth = max(60, bounds.width - 32)

        // 先按 1 倍尺度量出自然宽度；超宽时等比缩小全部长度。
        let natural = Self.measure(entries: entries, scale: 1)
        let scale = natural > 0 ? min(1, availableWidth / natural) : 1
        let barWidth = entries.isEmpty
            ? min(220, availableWidth)
            : Self.measure(entries: entries, scale: scale)
        let barRect = CGRect(
            x: bounds.midX - barWidth / 2,
            y: barY,
            width: barWidth,
            height: barHeight
        )

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -2),
            blur: 10,
            color: palette.shadowColor.withAlphaComponent(
                isDark ? 0.55 : 0.30
            ).cgColor
        )
        AnShotTheme.drawGlassRoundedRect(
            barRect,
            radius: AnShotTheme.toolbarRadius,
            palette: palette,
            usesRealBackdropBlur: false,
            isFlipped: true,
            in: context
        )
        context.restoreGState()

        guard !entries.isEmpty else {
            drawEmptyHint(in: barRect, palette: palette)
            return
        }

        let iconStyle = AnnotationToolbarIcons.Style(
            inkColor: palette.primaryInk,
            alpha: 0.92
        )
        var cursorX = barRect.minX + 10 * scale
        let centerY = barRect.midY

        for (index, entry) in entries.enumerated() {
            if index > 0 {
                cursorX += 4 * scale
            }
            switch entry.slot {
            case let .tool(identifier):
                let cell = 26 * scale
                // 图标本身有固定光学网格（18pt），只在极窄时轻微收缩，
                // 避免比单元格还宽；常规宽度下保持与真实工具栏一致的大小编排。
                let iconBox = min(18, max(12, cell - 4 * scale))
                let iconRect = CGRect(
                    x: cursorX + (cell - iconBox) / 2,
                    y: centerY - iconBox / 2,
                    width: iconBox,
                    height: iconBox
                )
                if let tool = AnnotationToolbarLayout.tool(forIdentifier: identifier) {
                    // 与真实工具栏共用同一套精雕双色图标。
                    AnnotationToolbarIcons.drawTool(
                        tool,
                        in: iconRect,
                        style: iconStyle,
                        context: context
                    )
                }
                cursorX += cell
            case .separator:
                let lineHeight = 18 * scale
                let lineX = cursorX + 6.5 * scale
                context.saveGState()
                context.setStrokeColor(palette.separator.cgColor)
                context.setLineWidth(max(0.75, 1 * scale))
                context.move(to: CGPoint(x: lineX, y: centerY - lineHeight / 2))
                context.addLine(to: CGPoint(x: lineX, y: centerY + lineHeight / 2))
                context.strokePath()
                context.restoreGState()
                cursorX += 13 * scale
            }
        }
    }

    /// 计算某缩放尺度下整条预览的自然宽度（含左右各 10pt 内边距与条目间距）。
    private static func measure(entries: [ToolbarCustomizerDisplayEntry], scale: CGFloat) -> CGFloat {
        guard !entries.isEmpty else { return 0 }
        var width: CGFloat = 20 * scale
        for (index, entry) in entries.enumerated() {
            if index > 0 {
                width += 4 * scale
            }
            switch entry.slot {
            case .tool:
                width += 26 * scale
            case .separator:
                width += 13 * scale
            }
        }
        return width
    }

    private func drawEmptyHint(in barRect: CGRect, palette: AnShotTheme.GlassPalette) {
        let text = NSAttributedString(
            string: "当前没有可见工具",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: palette.secondaryInk,
            ]
        )
        let size = text.size()
        text.draw(at: CGPoint(
            x: barRect.midX - size.width / 2,
            y: barRect.midY - size.height / 2
        ))
    }
}

// MARK: - 槽位画板

/// 可视槽位画板：流式排布工具卡与分割线卡，并作为拖放目标。
///
/// `NSView` 本身已遵循 `NSDraggingDestination`，这里的拖放方法全部是父类实现的重写，
/// 只需 `registerForDraggedTypes` 即可接收拖拽。
@MainActor
private final class ToolbarCustomizerBoardView: NSView {

    // MARK: 常量

    static let toolCardSize = CGSize(width: 56, height: 56)
    static let separatorCardSize = CGSize(width: 26, height: 56)
    /// 卡片间距与内边距取得略紧凑：默认 14 个工具正好排成三行、
    /// 不触发滚动条；用户追加分割线后才自然进入滚动。
    private static let gap: CGFloat = 8
    private static let padding: CGFloat = 10

    // MARK: 回调

    var onSelect: ((Int) -> Void)?
    var onHideTool: ((String) -> Void)?
    var onRemoveSeparator: ((Int) -> Void)?
    /// (来源展示下标, 目标插入间隙)
    var onMove: ((Int, Int) -> Void)?
    var onRestoreHiddenTool: ((String) -> Void)?

    // MARK: 状态

    private var entries: [ToolbarCustomizerDisplayEntry] = []
    private var cards: [ToolbarCustomizerSlotCardView] = []
    private var cardFrames: [CGRect] = []
    private var dropInsertionIndex: Int?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([ToolbarCustomizerDragPayload.pasteboardType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    // MARK: 刷新

    func apply(entries newEntries: [ToolbarCustomizerDisplayEntry], selectedIndex: Int?) {
        // 结构没变时只刷新选中态，避免拖动滑块期间反复重建卡片。
        if newEntries == entries {
            for card in cards {
                card.isSelected = card.displayIndex == selectedIndex
            }
            needsDisplay = true
            return
        }

        entries = newEntries
        for card in cards {
            card.removeFromSuperview()
        }
        cards.removeAll()
        cardFrames.removeAll()

        for (index, entry) in newEntries.enumerated() {
            let card = ToolbarCustomizerSlotCardView(
                slot: entry.slot,
                displayIndex: index
            )
            card.isSelected = index == selectedIndex
            card.onSelect = { [weak self] index in self?.onSelect?(index) }
            card.onDelete = { [weak self, weak card] in
                guard let self, let card else { return }
                switch card.slot {
                case .separator:
                    self.onRemoveSeparator?(card.displayIndex)
                case let .tool(identifier):
                    self.onHideTool?(identifier)
                }
            }
            addSubview(card)
            cards.append(card)
        }
        needsDisplay = true
        needsLayout = true
    }

    func detach() {
        onSelect = nil
        onHideTool = nil
        onRemoveSeparator = nil
        onMove = nil
        onRestoreHiddenTool = nil
        dropInsertionIndex = nil
        for card in cards {
            card.removeFromSuperview()
        }
        cards.removeAll()
        entries.removeAll()
        cardFrames.removeAll()
    }

    // MARK: 流式布局

    /// 给定宽度下整块画板需要的高度（内容视图用它决定滚动文档高度）。
    func requiredHeight(forWidth width: CGFloat) -> CGFloat {
        let sizes = entries.map { entry -> CGSize in
            entry.slot.isSeparator ? Self.separatorCardSize : Self.toolCardSize
        }
        return Self.flowHeight(for: sizes, width: max(width, 120))
    }

    private static func cardFrames(for sizes: [CGSize], width: CGFloat) -> [CGRect] {
        let usableWidth = max(120, width)
        var frames: [CGRect] = []
        var x = padding
        var y = padding
        var rowHeight: CGFloat = toolCardSize.height

        for size in sizes {
            if x > padding, x + size.width > usableWidth - padding {
                x = padding
                y += rowHeight + gap
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + gap
            rowHeight = max(rowHeight, size.height)
        }
        return frames
    }

    private static func flowHeight(for sizes: [CGSize], width: CGFloat) -> CGFloat {
        guard !sizes.isEmpty else { return 120 }
        let frames = cardFrames(for: sizes, width: width)
        let bottom = frames.map(\.maxY).max() ?? padding
        return bottom + padding
    }

    override func layout() {
        super.layout()
        let sizes = cards.map { $0.slot.isSeparator ? Self.separatorCardSize : Self.toolCardSize }
        let frames = Self.cardFrames(for: sizes, width: bounds.width)
        cardFrames = frames
        for (card, frame) in zip(cards, frames) {
            card.frame = frame
        }
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if entries.isEmpty {
            drawEmptyHint(in: context)
        }

        if let insertion = dropInsertionIndex {
            drawDropIndicator(at: insertion, in: context)
        }
    }

    private func drawEmptyHint(in context: CGContext) {
        let text = NSAttributedString(
            string: "所有工具都收进了下方回收池\n点击或拖回即可恢复",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
        )
        let size = text.size()
        text.draw(at: CGPoint(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2
        ))
    }

    /// 落点指示：2.5pt 强调蓝圆头竖线 + 上下微端点 + 一圈柔光。
    private func drawDropIndicator(at insertion: Int, in context: CGContext) {
        guard !cardFrames.isEmpty else { return }
        let gap = Self.gap
        let x: CGFloat
        let y: CGFloat
        let height: CGFloat = 48
        if insertion < cardFrames.count {
            let frame = cardFrames[insertion]
            x = frame.minX - gap / 2
            y = frame.minY + 4
        } else {
            let frame = cardFrames[cardFrames.count - 1]
            x = min(frame.maxX + gap / 2, bounds.maxX - Self.padding)
            y = frame.minY + 4
        }

        // ① 柔光：一圈极淡的强调色光晕，竖线在凹槽里轻轻发亮。
        context.saveGState()
        context.setShadow(
            offset: .zero,
            blur: 7,
            color: AnShotTheme.accent.withAlphaComponent(0.45).cgColor
        )
        AnShotTheme.fillRoundedRect(
            CGRect(x: x - 4.5, y: y - 1, width: 9, height: height + 2),
            radius: 4.5,
            color: AnShotTheme.accent.withAlphaComponent(0.10),
            in: context
        )
        context.restoreGState()

        // ② 主体：2.5pt 圆头强调蓝竖线。
        AnShotTheme.fillRoundedRect(
            CGRect(x: x - 1.25, y: y, width: 2.5, height: height),
            radius: 1.25,
            color: AnShotTheme.accent,
            in: context
        )

        // ③ 上下微端点：让落点有「精确卡入」的仪器感。
        let capRadius: CGFloat = 2.0
        for centerY in [y + 1.2, y + height - 1.2] {
            context.saveGState()
            context.setFillColor(AnShotTheme.accent.cgColor)
            context.fillEllipse(
                in: CGRect(
                    x: x - capRadius,
                    y: centerY - capRadius,
                    width: capRadius * 2,
                    height: capRadius * 2
                ))
            context.setFillColor(NSColor.white.withAlphaComponent(0.55).cgColor)
            context.fillEllipse(
                in: CGRect(x: x - 0.65, y: centerY - 0.65, width: 1.3, height: 1.3))
            context.restoreGState()
        }

        // ④ 中轴一道极细高光，避免纯色条看起来发平。
        context.saveGState()
        context.setFillColor(NSColor.white.withAlphaComponent(0.45).cgColor)
        context.fill(CGRect(x: x - 0.35, y: y + 2, width: 0.7, height: height - 4))
        context.restoreGState()
    }

    // MARK: 拖放目标

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard payload(from: sender) != nil else { return [] }
        updateDropTarget(for: sender)
        return .move
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard payload(from: sender) != nil else { return [] }
        updateDropTarget(for: sender)
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        guard dropInsertionIndex != nil else { return }
        dropInsertionIndex = nil
        needsDisplay = true
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        payload(from: sender) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let content = payload(from: sender) else { return false }
        let insertion = insertionIndex(for: convert(sender.draggingLocation, from: nil))
        dropInsertionIndex = nil
        needsDisplay = true

        switch content {
        case let .hidden(identifier):
            // 从回收池拖回：恢复显示即可，落点不改变工具原有位置。
            onRestoreHiddenTool?(identifier)
        case let .existing(source):
            // 落在自己前后等于没动：不写盘、不发通知。
            guard insertion != source, insertion != source + 1 else { return true }
            onMove?(source, insertion)
        }
        return true
    }

    private func payload(from sender: NSDraggingInfo) -> ToolbarCustomizerDragPayload.Content? {
        guard let raw = sender.draggingPasteboard.string(
            forType: ToolbarCustomizerDragPayload.pasteboardType
        ) else {
            return nil
        }
        return ToolbarCustomizerDragPayload.decode(raw)
    }

    private func updateDropTarget(for sender: NSDraggingInfo) {
        let insertion = insertionIndex(for: convert(sender.draggingLocation, from: nil))
        if insertion != dropInsertionIndex {
            dropInsertionIndex = insertion
            needsDisplay = true
        }
    }

    /// 把画板局部坐标换算成展示序列里的插入间隙。
    private func insertionIndex(for point: CGPoint) -> Int {
        guard !cardFrames.isEmpty else { return 0 }
        // 先找同一行：落在某张卡片的纵向范围内，再按卡片中线决定前后。
        for (index, frame) in cardFrames.enumerated()
        where point.y >= frame.minY && point.y <= frame.maxY {
            return point.x < frame.midX ? index : index + 1
        }
        // 不在任何一行里：落到第一张「中线低于指针」的卡片之前，否则到末尾。
        if let index = cardFrames.firstIndex(where: { point.y < $0.midY }) {
            return index
        }
        return cardFrames.count
    }
}

// MARK: - 槽位卡片

/// 单个槽位卡片：工具卡 56×56（图标 + 中文短标），分割线卡 26×56（竖线）。
///
/// 卡片同时承担三件事：单击选中、右上角 × 移入隐藏池、拖拽发起重排。
@MainActor
private final class ToolbarCustomizerSlotCardView: NSView, NSDraggingSource {

    let slot: ToolbarSlot
    let displayIndex: Int

    var isSelected = false {
        didSet { if oldValue != isSelected { needsDisplay = true } }
    }

    var onSelect: ((Int) -> Void)?
    var onDelete: (() -> Void)?

    private var isHovered = false

    /// 悬停进度 0...1：驱动 1.5pt 轻柔抬升、阴影柔扩与边框提亮。
    private var hoverProgress: CGFloat = 0 {
        didSet { if oldValue != hoverProgress { needsDisplay = true } }
    }

    private lazy var hoverDriver = ToolbarCustomizerHoverDriver { [weak self] progress in
        self?.hoverProgress = progress
    }

    private var trackingAreaRef: NSTrackingArea?
    private var dragStartPoint: CGPoint?
    private var didBeginDrag = false

    init(slot: ToolbarSlot, displayIndex: Int) {
        self.slot = slot
        self.displayIndex = displayIndex
        super.init(frame: .zero)
        toolTip = slot.isSeparator
            ? "拖拽调整位置 · 点击 × 删除分割线"
            : "拖拽调整顺序 · 单击预设初始属性 · 点击 × 隐藏"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        hoverDriver.animate(from: hoverProgress, to: 1)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        hoverDriver.animate(from: hoverProgress, to: 0)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        hoverDriver.cancel()
    }

    // MARK: 命中与拖拽

    /// 右上角删除热区（比视觉圆点略大，便于点中）。
    private var deleteRect: CGRect {
        CGRect(x: bounds.maxX - 19, y: 1, width: 18, height: 18)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if deleteRect.contains(point) {
            onDelete?()
            return
        }
        onSelect?(displayIndex)
        dragStartPoint = point
        didBeginDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartPoint, !didBeginDrag else { return }
        let point = convert(event.locationInWindow, from: nil)
        let distance = hypot(point.x - start.x, point.y - start.y)
        guard distance > 4 else { return }
        didBeginDrag = true
        beginDragSession(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartPoint = nil
        didBeginDrag = false
    }

    private func beginDragSession(with event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(
            ToolbarCustomizerDragPayload.encodeExisting(index: displayIndex),
            forType: ToolbarCustomizerDragPayload.pasteboardType
        )
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            let image = NSImage(size: bounds.size)
            image.addRepresentation(rep)
            draggingItem.setDraggingFrame(bounds, contents: image)
        }
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .move
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let radius: CGFloat = 10
        // 预留 1.6pt 的顶部余量，悬停抬升时卡片不会撞上自身裁剪边界。
        let baseRect = bounds.insetBy(dx: 0.5, dy: 1.6)
        let lift = 1.5 * hoverProgress
        let rect = baseRect.offsetBy(dx: 0, dy: -lift)

        context.saveGState()
        context.translateBy(x: 0, y: -lift)

        // 卡片比凹槽再抬升一档（浅色更白、深色更深），
        // 让每张 56pt 方格在凹槽里始终是一张独立可辨的「卡」。
        if hoverProgress > 0.02 {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.16 * hoverProgress)
            shadow.shadowBlurRadius = 7 * hoverProgress
            shadow.shadowOffset = NSSize(width: 0, height: -2 * hoverProgress)
            shadow.set()
            AnShotTheme.fillRoundedRect(
                rect,
                radius: radius,
                color: AnShotTheme.capsuleBackground,
                in: context
            )
            NSGraphicsContext.restoreGraphicsState()
        } else {
            AnShotTheme.fillRoundedRect(
                rect,
                radius: radius,
                color: AnShotTheme.capsuleBackground,
                in: context
            )
        }

        if isSelected {
            AnShotTheme.fillRoundedRect(
                rect,
                radius: radius,
                color: AnShotTheme.accentSoft,
                in: context
            )
        } else if hoverProgress > 0.02 {
            AnShotTheme.fillRoundedRect(
                rect,
                radius: radius,
                color: AnShotTheme.hoverSurface.withAlphaComponent(
                    AnShotTheme.hoverSurface.alphaComponent * hoverProgress
                ),
                in: context
            )
        }

        switch slot {
        case let .tool(identifier):
            drawToolCard(identifier: identifier, in: context, cardRect: rect)
        case .separator:
            drawSeparatorCard(in: context)
        }

        context.saveGState()
        context.addPath(CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        ))
        if isSelected {
            context.setStrokeColor(AnShotTheme.accent.withAlphaComponent(0.85).cgColor)
            context.setLineWidth(1.5)
        } else {
            context.setStrokeColor(AnShotTheme.cardBorder.cgColor)
            context.setLineWidth(1)
            context.strokePath()
            if hoverProgress > 0.02 {
                // 柔和边框提亮：悬停时叠一层 1pt 强调色微边。
                context.setStrokeColor(
                    AnShotTheme.accent.withAlphaComponent(0.32 * hoverProgress).cgColor
                )
                context.setLineWidth(1)
                context.addPath(CGPath(
                    roundedRect: rect,
                    cornerWidth: radius,
                    cornerHeight: radius,
                    transform: nil
                ))
            }
        }
        context.strokePath()
        context.restoreGState()

        drawDeleteBadge(in: context)
        context.restoreGState()
    }

    private func drawToolCard(identifier: String, in context: CGContext, cardRect: CGRect) {
        guard let tool = AnnotationToolbarLayout.tool(forIdentifier: identifier) else { return }
        let iconBox: CGFloat = 24
        let iconRect = CGRect(
            x: cardRect.midX - iconBox / 2,
            y: cardRect.minY + 6.9,
            width: iconBox,
            height: iconBox
        )
        let style = AnnotationToolbarIcons.Style(
            inkColor: isSelected ? AnShotTheme.accent : AnShotTheme.secondaryIcon,
            alpha: 0.96
        )
        AnnotationToolbarIcons.drawTool(tool, in: iconRect, style: style, context: context)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(
            string: tool.displayName,
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                .foregroundColor: isSelected
                    ? AnShotTheme.accent
                    : NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        )
        label.draw(in: CGRect(x: cardRect.minX + 2.5, y: cardRect.maxY - 16.2, width: cardRect.width - 5, height: 14))
    }

    private func drawSeparatorCard(in context: CGContext) {
        let lineX = bounds.midX
        context.saveGState()
        context.setStrokeColor(
            (isSelected ? AnShotTheme.accent : AnShotTheme.secondaryIcon)
                .withAlphaComponent(0.62).cgColor
        )
        context.setLineWidth(1)
        context.move(to: CGPoint(x: lineX, y: 16))
        context.addLine(to: CGPoint(x: lineX, y: bounds.height - 16))
        context.strokePath()
        context.restoreGState()
    }

    /// 右上角小 ×：常态干净留白，仅在悬停该卡片时随 hoverProgress 丝滑淡入，彻底告别满屏 14 个叉号的视觉噪音。
    private func drawDeleteBadge(in context: CGContext) {
        guard hoverProgress > 0.04 else { return }
        let center = CGPoint(x: bounds.maxX - 10, y: 10)
        let radius: CGFloat = 6.8
        let alpha = hoverProgress
        context.saveGState()
        context.setFillColor(
            AnShotTheme.dynamic(
                light: NSColor.black.withAlphaComponent(0.08 * alpha),
                dark: NSColor.white.withAlphaComponent(0.14 * alpha)
            ).cgColor
        )
        context.fillEllipse(in: CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        ))
        context.setStrokeColor(
            AnShotTheme.secondaryIcon.withAlphaComponent(0.88 * alpha).cgColor
        )
        context.setLineWidth(1.15)
        context.setLineCap(.round)
        let arm: CGFloat = 2.4
        context.move(to: CGPoint(x: center.x - arm, y: center.y - arm))
        context.addLine(to: CGPoint(x: center.x + arm, y: center.y + arm))
        context.move(to: CGPoint(x: center.x + arm, y: center.y - arm))
        context.addLine(to: CGPoint(x: center.x - arm, y: center.y + arm))
        context.strokePath()
        context.restoreGState()
    }
}

// MARK: - 隐藏工具回收池

/// 回收池：横向排列所有被隐藏的工具卡片；单击或拖回画板即恢复。
///
/// 真正的拖拽由每张卡片自己发起（`NSDraggingSource`），回收池本身
/// 只负责横向排布与尺寸计算。
@MainActor
private final class ToolbarCustomizerHiddenPoolView: NSView {

    static let chipSize = CGSize(width: 46, height: 46)
    private static let gap: CGFloat = 8
    private static let padding: CGFloat = 6

    var onRestore: ((String) -> Void)?

    private var identifiers: [String] = []
    private var chips: [ToolbarCustomizerHiddenChipView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    func apply(identifiers newIdentifiers: [String]) {
        guard newIdentifiers != identifiers else { return }
        identifiers = newIdentifiers
        for chip in chips {
            chip.removeFromSuperview()
        }
        chips.removeAll()

        for identifier in newIdentifiers {
            let chip = ToolbarCustomizerHiddenChipView(
                toolIdentifier: identifier,
                onRestore: { [weak self] identifier in self?.onRestore?(identifier) }
            )
            addSubview(chip)
            chips.append(chip)
        }
        needsLayout = true
    }

    func detach() {
        onRestore = nil
        for chip in chips {
            chip.removeFromSuperview()
        }
        chips.removeAll()
        identifiers.removeAll()
    }

    /// 回收池滚动文档需要的宽度。
    var requiredWidth: CGFloat {
        guard !chips.isEmpty else { return 1 }
        let count = CGFloat(chips.count)
        return Self.padding * 2
            + count * Self.chipSize.width
            + (count - 1) * Self.gap
    }

    override func layout() {
        super.layout()
        let chipHeight = Self.chipSize.height
        let y = max(0, (bounds.height - chipHeight) / 2)
        var x = Self.padding
        for chip in chips {
            chip.frame = CGRect(
                x: x,
                y: y,
                width: Self.chipSize.width,
                height: chipHeight
            )
            x += Self.chipSize.width + Self.gap
        }
    }
}

/// 回收池中的单张工具卡：小尺寸图标 + 微缩中文名，可点击恢复、可拖回画板。
@MainActor
private final class ToolbarCustomizerHiddenChipView: NSView, NSDraggingSource {

    /// 工具标识。刻意不叫 `identifier`：`NSView.identifier` 是
    /// `NSUserInterfaceItemIdentifier?`，同名会被编译器当作非法重写。
    let toolIdentifier: String
    private let onRestore: (String) -> Void

    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }
    private var trackingAreaRef: NSTrackingArea?
    private var dragStartPoint: CGPoint?
    private var didBeginDrag = false

    init(toolIdentifier: String, onRestore: @escaping (String) -> Void) {
        self.toolIdentifier = toolIdentifier
        self.onRestore = onRestore
        super.init(frame: .zero)
        let name = AnnotationToolbarLayout.tool(forIdentifier: toolIdentifier)?.displayName
            ?? toolIdentifier
        toolTip = "点击恢复「\(name)」· 也可拖回上方画板"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func mouseDown(with event: NSEvent) {
        // 单击与拖拽共用一次按下：先记录起点，真正松手（且没拖动）时才恢复，
        // 这样把卡片拖回画板的过程中不会先闪一下恢复。
        dragStartPoint = convert(event.locationInWindow, from: nil)
        didBeginDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartPoint, !didBeginDrag else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - start.x, point.y - start.y) > 4 else { return }
        didBeginDrag = true

        let item = NSPasteboardItem()
        item.setString(
            ToolbarCustomizerDragPayload.encodeHidden(identifier: toolIdentifier),
            forType: ToolbarCustomizerDragPayload.pasteboardType
        )
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            let image = NSImage(size: bounds.size)
            image.addRepresentation(rep)
            draggingItem.setDraggingFrame(bounds, contents: image)
        }
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        let shouldRestore = dragStartPoint != nil && !didBeginDrag
        dragStartPoint = nil
        didBeginDrag = false
        if shouldRestore {
            onRestore(toolIdentifier)
        }
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .move
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let radius: CGFloat = 9
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)

        AnShotTheme.fillRoundedRect(
            rect,
            radius: radius,
            color: isHovered ? AnShotTheme.hoverSurface : AnShotTheme.cardBackground,
            in: context
        )
        context.saveGState()
        context.addPath(CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        ))
        context.setStrokeColor(AnShotTheme.cardBorder.cgColor)
        context.setLineWidth(1)
        context.strokePath()
        context.restoreGState()

        guard let tool = AnnotationToolbarLayout.tool(forIdentifier: toolIdentifier) else {
            return
        }
        let iconBox: CGFloat = 18
        let iconRect = CGRect(
            x: bounds.midX - iconBox / 2,
            y: 6,
            width: iconBox,
            height: iconBox
        )
        AnnotationToolbarIcons.drawTool(
            tool,
            in: iconRect,
            style: AnnotationToolbarIcons.Style(
                inkColor: AnShotTheme.secondaryIcon,
                alpha: 0.92
            ),
            context: context
        )

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(
            string: tool.displayName,
            attributes: [
                .font: NSFont.systemFont(ofSize: 8.5, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        )
        label.draw(in: CGRect(x: 2, y: 27, width: bounds.width - 4, height: 12))
    }
}

// MARK: - 场景分段胶囊

/// 极性反色分段胶囊：选中段用「深炭底 / 柔白字」或「柔白底 / 深炭字」，
/// 与 Wave 2 设置窗的焦点语言完全一致。
@MainActor
private final class ToolbarCustomizerSceneControl: NSView {

    var onSelectionChanged: ((ToolbarSceneKind) -> Void)?

    var selectedScene: ToolbarSceneKind {
        didSet {
            guard oldValue != selectedScene else { return }
            needsDisplay = true
            labelOverlay.selectedIndex = selectedIndex
            labelOverlay.needsDisplay = true
            updateSelectionLayer(animated: true)
        }
    }

    private let scenes: [ToolbarSceneKind]
    private var hoveredIndex: Int? {
        didSet {
            guard oldValue != hoveredIndex else { return }
            needsDisplay = true
            labelOverlay.hoveredIndex = hoveredIndex
        }
    }

    /// 极性反色选中胶囊：独立图层承载，切换场景时按弹簧曲线滑行。
    private let selectionLayer = CALayer()
    private let labelOverlay = ToolbarCustomizerSceneLabelOverlay()

    private static let controlHeight: CGFloat = 28
    private static let outerRadius: CGFloat = 9
    private static let innerInset: CGFloat = 2

    init(scenes: [ToolbarSceneKind]) {
        self.scenes = scenes
        self.selectedScene = scenes.first ?? .screenshot
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        selectionLayer.cornerCurve = .continuous
        selectionLayer.masksToBounds = false
        selectionLayer.shadowColor = NSColor.black.cgColor
        selectionLayer.shadowOpacity = 0.22
        selectionLayer.shadowRadius = 3
        selectionLayer.shadowOffset = CGSize(width: 0, height: -1)
        selectionLayer.isHidden = true
        layer?.insertSublayer(selectionLayer, at: 0)

        // 文字单独放在透明覆盖层里，永远压在选中胶囊之上；
        // 覆盖层 `hitTest` 返回 nil，点击与悬停仍由本控件接管。
        labelOverlay.scenes = scenes
        labelOverlay.selectedIndex = selectedIndex
        labelOverlay.font = labelFont
        addSubview(labelOverlay)

        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.controlHeight).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    private var labelFont: NSFont {
        .systemFont(ofSize: 11.5, weight: .medium)
    }

    override var intrinsicContentSize: NSSize {
        let widths = scenes.map { scene in
            (scene.customizerDisplayName as NSString)
                .size(withAttributes: [.font: labelFont]).width
        }
        let perSegment = ceil(widths.max() ?? 56) + 28
        return NSSize(
            width: perSegment * CGFloat(max(1, scenes.count)) + 4,
            height: Self.controlHeight
        )
    }

    private var selectedIndex: Int {
        scenes.firstIndex(of: selectedScene) ?? 0
    }

    private func segmentRects() -> [CGRect] {
        guard !scenes.isEmpty else { return [] }
        let inner = bounds.insetBy(dx: Self.innerInset, dy: Self.innerInset)
        guard inner.width > 0, inner.height > 0 else { return [] }
        let width = inner.width / CGFloat(scenes.count)
        return scenes.indices.map { index in
            CGRect(
                x: inner.minX + CGFloat(index) * width,
                y: inner.minY,
                width: index == scenes.count - 1
                    ? inner.maxX - (inner.minX + CGFloat(index) * width)
                    : width,
                height: inner.height
            )
        }
    }

    override func layout() {
        super.layout()
        labelOverlay.frame = bounds
        labelOverlay.selectedIndex = selectedIndex
        updateSelectionLayer(animated: false)
    }

    private func updateSelectionLayer(animated: Bool) {
        let rects = segmentRects()
        guard scenes.indices.contains(selectedIndex), rects.indices.contains(selectedIndex) else {
            selectionLayer.isHidden = true
            return
        }
        let target = rects[selectedIndex]
        let wasHidden = selectionLayer.isHidden
        selectionLayer.isHidden = false
        selectionLayer.cornerRadius = Self.outerRadius - Self.innerInset
        selectionLayer.backgroundColor = resolvedSelectionColor()

        let targetBounds = CGRect(origin: .zero, size: target.size)
        let targetPosition = CGPoint(x: target.midX, y: target.midY)
        let canAnimate =
            animated
            && !ToolbarCustomizerMotion.reducesMotion
            && !wasHidden
            && selectionLayer.bounds.width > 1

        if canAnimate {
            if abs(selectionLayer.position.x - targetPosition.x) > 0.25 {
                let slide = CASpringAnimation(keyPath: "position.x")
                slide.fromValue = selectionLayer.position.x
                slide.toValue = targetPosition.x
                slide.stiffness = 430
                slide.damping = 32
                slide.mass = 0.8
                slide.duration = slide.settlingDuration
                slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
                selectionLayer.add(slide, forKey: "scene-selection-slide")
            }
            if abs(selectionLayer.bounds.width - targetBounds.width) > 0.5 {
                let resize = CASpringAnimation(keyPath: "bounds")
                resize.fromValue = NSValue(rect: selectionLayer.bounds)
                resize.toValue = NSValue(rect: targetBounds)
                resize.stiffness = 430
                resize.damping = 32
                resize.mass = 0.8
                resize.duration = resize.settlingDuration
                selectionLayer.add(resize, forKey: "scene-selection-resize")
            }
        }

        selectionLayer.bounds = targetBounds
        selectionLayer.position = targetPosition
    }

    private func resolvedSelectionColor() -> CGColor {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        // 原生 macOS 浮起分段胶囊：浅色晶白带微影、深色亮灰磨砂，告别刺眼黑白块。
        if dark {
            selectionLayer.borderWidth = 0.6
            selectionLayer.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
            selectionLayer.shadowOpacity = 0.28
            return NSColor(white: 1, alpha: 0.16).cgColor
        } else {
            selectionLayer.borderWidth = 0.5
            selectionLayer.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
            selectionLayer.shadowOpacity = 0.12
            return NSColor(white: 1, alpha: 0.98).cgColor
        }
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
              scenes.indices.contains(index),
              index != selectedIndex else {
            return
        }
        selectedScene = scenes[index]
        onSelectionChanged?(scenes[index])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelectionLayer(animated: false)
        labelOverlay.needsDisplay = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        // 轨道底：与设置窗分段胶囊同源的凹槽 + 0.8pt 细边。
        AnShotTheme.fillRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.polarTrackBackground,
            in: context
        )
        AnShotTheme.strokeRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.cardBorder,
            lineWidth: 0.8,
            in: context
        )
    }
}

/// 场景分段胶囊的文字覆盖层：只负责绘制，不参与命中。
@MainActor
private final class ToolbarCustomizerSceneLabelOverlay: NSView {

    var scenes: [ToolbarSceneKind] = [] {
        didSet { needsDisplay = true }
    }
    var selectedIndex = 0 {
        didSet { if oldValue != selectedIndex { needsDisplay = true } }
    }
    var hoveredIndex: Int? {
        didSet { if oldValue != hoveredIndex { needsDisplay = true } }
    }
    var font: NSFont = .systemFont(ofSize: 11.5, weight: .medium) {
        didSet { needsDisplay = true }
    }

    private static let innerInset: CGFloat = 2
    private static let innerRadius: CGFloat = 7

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, !scenes.isEmpty else { return }
        for (index, scene) in scenes.enumerated() {
            let rect = segmentRect(at: index)
            guard rect.width > 0 else { continue }
            let isSelected = index == selectedIndex

            if !isSelected, hoveredIndex == index {
                AnShotTheme.fillRoundedRect(
                    rect,
                    radius: Self.innerRadius,
                    color: AnShotTheme.hoverSurface,
                    in: context
                )
            }

            let dark = AnShotTheme.isDark(for: effectiveAppearance)
            let foreground: NSColor
            if isSelected {
                foreground = dark ? NSColor(white: 0.98, alpha: 1) : NSColor(white: 0.10, alpha: 1)
            } else {
                foreground = dark ? NSColor(white: 0.68, alpha: 1) : NSColor(white: 0.40, alpha: 1)
            }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: isSelected
                    ? NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                    : font,
                .foregroundColor: foreground,
            ]
            let attributed = NSAttributedString(
                string: scene.customizerDisplayName,
                attributes: attributes
            )
            let size = attributed.size()
            attributed.draw(at: CGPoint(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2
            ))
        }
    }

    private func segmentRect(at index: Int) -> CGRect {
        let inner = bounds.insetBy(dx: Self.innerInset, dy: Self.innerInset)
        guard inner.width > 0, !scenes.isEmpty else { return .zero }
        let width = inner.width / CGFloat(scenes.count)
        return CGRect(
            x: inner.minX + CGFloat(index) * width,
            y: inner.minY,
            width: index == scenes.count - 1
                ? inner.maxX - (inner.minX + CGFloat(index) * width)
                : width,
            height: inner.height
        )
    }
}


// MARK: - 极性反色主按钮

/// 「完成」按钮：反色实底 + 反色字，是窗口里唯一的一级动作。
@MainActor
private final class ToolbarCustomizerPolarButton: NSButton {

    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 28).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isHighlighted: Bool {
        didSet { needsDisplay = true }
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 7.5, yRadius: 7.5).fill()
    }

    override var intrinsicContentSize: NSSize {
        let width = (title as NSString).size(withAttributes: titleAttributes).width
        return NSSize(width: ceil(width) + 28, height: 28)
    }

    private var titleAttributes: [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let alpha: CGFloat = isEnabled ? (isHighlighted ? 0.78 : (isHovered ? 0.90 : 1)) : 0.42
        context.saveGState()
        context.setAlpha(alpha)
        AnShotTheme.fillRoundedRect(
            rect,
            radius: 7.5,
            color: AnShotTheme.accent,
            in: context
        )
        let attributed = NSAttributedString(string: title, attributes: titleAttributes)
        let size = attributed.size()
        context.restoreGState()

        context.saveGState()
        context.setAlpha(alpha)
        attributed.draw(at: CGPoint(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2
        ))
        context.restoreGState()
    }
}

// MARK: - 属性检查器

/// 「所选工具的初始默认属性」编辑器。
///
/// 只有当前场景 + 当前选中工具的组合会被编辑；未选中或选中分割线时
/// 整块属性区换成一句克制的提示，避免出现一组「改了不知道改到哪」的控件。
@MainActor
private final class ToolbarCustomizerInspectorView: NSView {

    // MARK: 回调

    var onPickColor: ((RGBAColor) -> Void)?
    var onLineWidthChange: ((Double) -> Void)?
    var onFontSizeChange: ((Double) -> Void)?
    var onMosaicIntensityChange: ((Double) -> Void)?
    var onOpacityChange: ((Double) -> Void)?
    var onClearDefaults: (() -> Void)?

    // MARK: 子视图

    private let hintLabel = NSTextField(
        wrappingLabelWithString: "点击上方任一工具卡片以预设其初始属性"
    )
    private let editorStack = NSStackView()
    private let headerRow = NSStackView()
    private let iconView = ToolbarCustomizerToolIconView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let colorCaption = NSTextField(labelWithString: "默认颜色")
    private let swatchRow = ToolbarCustomizerSwatchRow()
    private let lineWidthRow = ToolbarCustomizerSliderRow(
        title: "默认线宽",
        range: 1 ... 16,
        formatter: ToolbarCustomizerInspectorView.formatPixels
    )
    private let fontSizeRow = ToolbarCustomizerFontSizeRow()
    private let mosaicRow = ToolbarCustomizerSliderRow(
        title: "马赛克强度",
        range: 8 ... 32,
        formatter: ToolbarCustomizerInspectorView.formatPixels
    )
    private let opacityRow = ToolbarCustomizerSliderRow(
        title: "默认不透明度",
        range: 0 ... 1,
        formatter: ToolbarCustomizerInspectorView.formatPercent
    )
    private let clearButton = SettingsPushButton(
        title: "清除此工具预设",
        emphasis: .destructive,
        size: .compact,
        target: nil,
        action: nil
    )

    /// 上一次展示的工具：只在真正切换选中工具时叠加淡入，滑块拖动不闪屏。
    private var lastAppliedTool: AnnotationTool?
    private var hasAppliedTool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        buildLayout()
        wireControls()
        showHint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    // MARK: 刷新

    /// 用当前选中工具与它的覆盖值刷新整块属性区。
    func apply(tool: AnnotationTool?, defaults: ToolbarToolDefaults?, scene: ToolbarSceneKind) {
        let toolChanged = hasAppliedTool && lastAppliedTool != tool
        hasAppliedTool = true
        lastAppliedTool = tool
        if toolChanged {
            addSelectionFade()
        }

        guard let tool else {
            showHint()
            return
        }

        hintLabel.isHidden = true
        editorStack.isHidden = false

        iconView.tool = tool
        nameLabel.stringValue = tool.displayName
        detailLabel.stringValue = "\(Self.detailText(for: tool)) · 仅首次切到该工具时生效（\(scene.customizerShortName)）"

        swatchRow.apply(color: defaults?.color)
        lineWidthRow.setValue(defaults?.lineWidth ?? AnnotationStyle.default.shapeLineWidth)
        fontSizeRow.setValue(defaults?.fontSize ?? AnnotationStyle.default.textFontSize)
        fontSizeRow.isHidden = tool != .text
        mosaicRow.setValue(defaults?.mosaicIntensity ?? AnnotationStyle.default.mosaicBlockSize)
        mosaicRow.isHidden = tool != .mosaic
        opacityRow.setValue(defaults?.opacity ?? Self.defaultOpacity(for: tool))

        let hasPreset = defaults.map { !$0.isEmpty } ?? false
        clearButton.isEnabled = hasPreset
    }

    /// 切换选中工具：0.15s 柔和淡变，内容整体换代但不闪屏。
    private func addSelectionFade() {
        guard !ToolbarCustomizerMotion.reducesMotion, window != nil, let layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.15
        fade.timingFunction = ToolbarCustomizerMotion.snappy
        layer.add(fade, forKey: "inspector-selection-fade")
    }

    func detach() {
        onPickColor = nil
        onLineWidthChange = nil
        onFontSizeChange = nil
        onMosaicIntensityChange = nil
        onOpacityChange = nil
        onClearDefaults = nil
        swatchRow.detach()
    }

    // MARK: 构建

    private func buildLayout() {
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.maximumNumberOfLines = 0
        updateHintAttributedText()
        addSubview(hintLabel)

        editorStack.translatesAutoresizingMaskIntoConstraints = false
        editorStack.orientation = .vertical
        editorStack.alignment = .leading
        editorStack.spacing = 10
        editorStack.detachesHiddenViews = true
        addSubview(editorStack)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 10.5)
        detailLabel.textColor = .tertiaryLabelColor
        detailLabel.maximumNumberOfLines = 2

        let nameStack = NSStackView(views: [nameLabel, detailLabel])
        nameStack.orientation = .vertical
        nameStack.alignment = .leading
        nameStack.spacing = 2

        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10
        headerRow.setViews([iconView, nameStack], in: .leading)
        iconView.widthAnchor.constraint(equalToConstant: 34).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 34).isActive = true

        colorCaption.font = .systemFont(ofSize: 10.5, weight: .medium)
        colorCaption.textColor = .secondaryLabelColor

        editorStack.setViews([
            headerRow,
            colorCaption,
            swatchRow,
            lineWidthRow,
            fontSizeRow,
            mosaicRow,
            opacityRow,
            clearButton,
        ], in: .leading)

        for view in [headerRow, swatchRow, lineWidthRow, fontSizeRow, mosaicRow, opacityRow] {
            view.widthAnchor.constraint(equalTo: editorStack.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            editorStack.topAnchor.constraint(equalTo: topAnchor),
            editorStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            editorStack.trailingAnchor.constraint(equalTo: trailingAnchor),

            hintLabel.topAnchor.constraint(equalTo: topAnchor, constant: 36),
            hintLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            hintLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    private func wireControls() {
        swatchRow.onPick = { [weak self] color in self?.onPickColor?(color) }
        lineWidthRow.onValueChanged = { [weak self] value in
            self?.onLineWidthChange?(value)
        }
        fontSizeRow.onChange = { [weak self] value in
            self?.onFontSizeChange?(value)
        }
        mosaicRow.onValueChanged = { [weak self] value in
            self?.onMosaicIntensityChange?(value)
        }
        opacityRow.onValueChanged = { [weak self] value in
            self?.onOpacityChange?(value)
        }
        clearButton.target = self
        clearButton.action = #selector(clearTapped)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHintAttributedText()
    }

    /// 按当前有效外观动态构造空态引导文案，避免初始化期静态解析导致浅/深模式隐身。
    private func updateHintAttributedText() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 4
        let hintText = NSMutableAttributedString(
            string: "自定义工具默认属性\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        )
        hintText.append(NSAttributedString(
            string: "点击左侧任意工具卡片\n预设首次切换时的颜色、线宽与字号",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.tertiaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        ))
        hintLabel.attributedStringValue = hintText
    }

    private func showHint() {
        updateHintAttributedText()
        hintLabel.isHidden = false
        editorStack.isHidden = true
    }

    @objc private func clearTapped() {
        onClearDefaults?()
    }

    // MARK: 文案与默认值

    /// 每个工具的一句话说明（属性区头部）。
    private static func detailText(for tool: AnnotationTool) -> String {
        switch tool {
        case .pointer: return "选择、移动与调整已有标注，不创建新标记"
        case .rectangle: return "拖拽绘制矩形框，可填充与手绘风"
        case .ellipse: return "拖拽绘制椭圆圈注"
        case .line: return "两点之间绘制精确直线"
        case .arrow: return "带箭头的方向指引"
        case .text: return "点击画布输入文字，字号按档位切换"
        case .mosaic: return "框选或涂抹，用像素化遮住敏感信息"
        case .numbering: return "圆底自增序号，适合分步说明"
        case .highlight: return "半透明荧光色带，强调但不遮字"
        case .measure: return "两点连线并显示实际距离"
        case .magnifier: return "圆形镜片局部放大细节"
        case .freehand: return "按住拖动绘制自由笔迹"
        case .curvedArrow: return "带弧度的方向指引，适合绕开内容"
        case .spotlight: return "压暗周围、只保留焦点区域"
        }
    }

    /// 未设置覆盖时展示的默认不透明度。
    private static func defaultOpacity(for tool: AnnotationTool) -> Double {
        switch tool {
        case .highlight: return AnnotationStyle.default.highlightColor.a
        case .spotlight: return AnnotationStyle.default.spotlightDimOpacity
        default: return 1
        }
    }

    /// 纯数值格式化不碰 UI 状态，标记 `nonisolated` 才能作为普通的
    /// `(Double) -> String` 值传给滑块行（否则函数值会丢失主 actor 隔离）。
    nonisolated private static func formatPixels(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        if abs(rounded - rounded.rounded()) < 0.001 {
            return "\(Int(rounded.rounded())) px"
        }
        return String(format: "%.1f px", rounded)
    }

    nonisolated private static func formatPercent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    // MARK: 预设色板

    /// 7 色预设：6 个标注调色板色 + 1 个克制的紫罗兰。
    ///
    /// 第 7 色刻意不取系统强调色：macOS 默认强调色与调色板里的蓝几乎同色，
    /// 并排出现两个「蓝色圆点」会让用户分不清选的是哪一个。紫罗兰在浅 / 深
    /// 两种外观下都能与红黄绿蓝黑白清晰区分，同时补齐调色板缺少的冷紫点缀。
    static var presetColors: [RGBAColor] {
        AnnotationStyle.palette + [RGBAColor(r: 0.55, g: 0.36, b: 0.95, a: 1)]
    }
}

// MARK: - 工具图标小徽章

/// 属性区头部的工具图标徽章（强调色柔底 + 真实图标）。
@MainActor
private final class ToolbarCustomizerToolIconView: NSView {

    var tool: AnnotationTool? {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        AnShotTheme.fillRoundedRect(
            rect,
            radius: 9,
            color: AnShotTheme.accentSoft,
            in: context
        )
        AnShotTheme.strokeRoundedRect(
            rect,
            radius: 9,
            color: AnShotTheme.cardBorder,
            lineWidth: 0.8,
            in: context
        )
        guard let tool else { return }
        let iconBox: CGFloat = 20
        AnnotationToolbarIcons.drawTool(
            tool,
            in: CGRect(
                x: bounds.midX - iconBox / 2,
                y: bounds.midY - iconBox / 2,
                width: iconBox,
                height: iconBox
            ),
            style: AnnotationToolbarIcons.Style(
                inkColor: AnShotTheme.accent,
                alpha: 0.96
            ),
            context: context
        )
    }
}

// MARK: - 预设色点行

/// 7 枚圆形预设色点：点击即把该颜色写进所选工具的初始默认属性。
@MainActor
private final class ToolbarCustomizerSwatchRow: NSView {

    var onPick: ((RGBAColor) -> Void)?

    private var swatches: [ToolbarCustomizerSwatchView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fillEqually
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false

        for color in ToolbarCustomizerInspectorView.presetColors {
            let swatch = ToolbarCustomizerSwatchView(color: color)
            swatch.onPick = { [weak self] color in self?.onPick?(color) }
            swatches.append(swatch)
            stack.addArrangedSubview(swatch)
            swatch.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func apply(color: RGBAColor?) {
        // 调色板蓝与系统强调蓝可能非常接近：只点亮第一个命中的色点，
        // 否则用户会看到两枚同时带选中环，无法判断当前到底选了哪个。
        var didMatch = false
        for swatch in swatches {
            let matches = !didMatch
                && color.map { Self.approximatelyEqual($0, swatch.color) } == true
            swatch.isChosen = matches
            if matches {
                didMatch = true
            }
        }
    }

    func detach() {
        onPick = nil
        for swatch in swatches {
            swatch.onPick = nil
        }
        swatches.removeAll()
    }

    /// 颜色比较忽略 alpha（调色板色的 alpha 固定，覆盖值可能来自高亮半透明色）。
    private static func approximatelyEqual(_ lhs: RGBAColor, _ rhs: RGBAColor) -> Bool {
        abs(lhs.r - rhs.r) < 0.02
            && abs(lhs.g - rhs.g) < 0.02
            && abs(lhs.b - rhs.b) < 0.02
    }
}

/// 单枚圆形色点，选中时以强调色细环标记。
@MainActor
private final class ToolbarCustomizerSwatchView: NSView {

    let color: RGBAColor
    var onPick: ((RGBAColor) -> Void)?

    var isChosen = false {
        didSet { if oldValue != isChosen { needsDisplay = true } }
    }

    init(color: RGBAColor) {
        self.color = color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = Self.hexString(color)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        onPick?(color)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let circle = bounds.insetBy(dx: 3, dy: 3)
        context.saveGState()
        context.setFillColor(color.nsColor.cgColor)
        context.fillEllipse(in: circle)
        context.setStrokeColor(AnShotTheme.cardBorder.cgColor)
        context.setLineWidth(0.8)
        context.strokeEllipse(in: circle)
        if isChosen {
            let ring = bounds.insetBy(dx: 0.75, dy: 0.75)
            context.setStrokeColor(AnShotTheme.accent.cgColor)
            context.setLineWidth(2)
            context.strokeEllipse(in: ring)
        }
        context.restoreGState()
    }

    private static func hexString(_ color: RGBAColor) -> String {
        let r = Int((min(max(color.r, 0), 1) * 255).rounded())
        let g = Int((min(max(color.g, 0), 1) * 255).rounded())
        let b = Int((min(max(color.b, 0), 1) * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

// MARK: - 滑块行

/// 标题 + 读数 + 连续滑块的单行参数控件。
@MainActor
private final class ToolbarCustomizerSliderRow: NSView {

    var onValueChanged: ((Double) -> Void)?

    private let titleLabel: NSTextField
    private let valueLabel = NSTextField(labelWithString: "")
    private let slider: NSSlider
    private let formatter: (Double) -> String

    init(
        title: String,
        range: ClosedRange<Double>,
        formatter: @escaping (Double) -> String
    ) {
        self.titleLabel = NSTextField(labelWithString: title)
        self.slider = NSSlider(
            value: range.lowerBound,
            minValue: range.lowerBound,
            maxValue: range.upperBound,
            target: nil,
            action: nil
        )
        self.formatter = formatter
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        valueLabel.textColor = .tertiaryLabelColor
        valueLabel.alignment = .right
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(sliderChanged)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleRow = NSStackView(views: [titleLabel, spacer, valueLabel])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6

        let stack = NSStackView(views: [titleRow, slider])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            titleRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            slider.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        refreshValueLabel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func setValue(_ value: Double) {
        slider.doubleValue = value
        refreshValueLabel()
    }

    @objc private func sliderChanged() {
        refreshValueLabel()
        onValueChanged?(slider.doubleValue)
    }

    private func refreshValueLabel() {
        valueLabel.stringValue = formatter(slider.doubleValue)
    }
}

// MARK: - 字号档位行

/// 文字工具专属的字号档位（16 / 20 / 28 / 40 / 56）。
@MainActor
private final class ToolbarCustomizerFontSizeRow: NSView {

    var onChange: ((Double) -> Void)?

    private let sizes = AnnotationStyle.fontSizes
    private let control: NSSegmentedControl

    override init(frame frameRect: NSRect) {
        self.control = NSSegmentedControl(
            labels: AnnotationStyle.fontSizes.map { "\(Int($0))" },
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "默认字号")
        titleLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor

        control.controlSize = .small
        control.segmentStyle = .rounded
        control.target = self
        control.action = #selector(selectionChanged)

        let stack = NSStackView(views: [titleLabel, control])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            control.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func setValue(_ value: Double) {
        let nearest = sizes.enumerated().min {
            abs($0.element - value) < abs($1.element - value)
        }?.offset
        control.selectedSegment = nearest ?? -1
    }

    @objc private func selectionChanged() {
        let index = control.selectedSegment
        guard sizes.indices.contains(index) else { return }
        onChange?(sizes[index])
    }
}
