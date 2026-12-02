//
//  ToolbarCustomizerUITests.swift
//  AnShotUITests
//
//  P2：工具栏可视化定制窗口（拖拽排序 + 自由分割线 + 单工具初始默认属性）的
//  模型层与生命周期测试。
//
//  ── 测试策略 ────────────────────────────────────────────────
//
//  1. **绝不污染真实偏好**：每个用例都新建独立 `UserDefaults` suite 与独立
//     `NotificationCenter`，结束后删除持久化域；
//  2. **结构操作必须精确落盘**：移动 / 插入 / 删除 / 隐藏 / 恢复 / 编辑默认属性
//     的每一步都断言「存储里的值」与「变更通知次数 + 场景」完全同步；
//  3. **跨实例可复现**：关键用例会用同一个 defaults 重新构造存储，
//     验证配置确实经 JSON 往返，而不是只活在内存里；
//  4. **P0 内存纪律**：`init` 零窗口、`show()` 才建窗、`discard()` / 关闭后
//     回调只触发一次，且控制器在最后一次引用释放后能真正 deinit。
//

import AnShotCore
import AppKit
import Testing

@testable import AnShotUI

// MARK: - 测试夹具

/// 通知记录器（观察闭包在非隔离队列同步执行，沿用既有测试的 `@unchecked Sendable` 约定）。
private final class ToolbarCustomizerNotificationRecorder: @unchecked Sendable {
    var count = 0
    var scenes: [String] = []
}

/// 一份隔离的存储 + 控制器夹具。
@MainActor
private struct ToolbarCustomizerFixture {

    let suiteName: String
    let defaults: UserDefaults
    let notificationCenter: NotificationCenter
    let store: ToolbarCustomizationStore
    let controller: ToolbarCustomizerWindowController

    init(scene: ToolbarSceneKind = .screenshot) {
        suiteName = "com.anshot.tests.toolbar.customizer.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        notificationCenter = NotificationCenter()
        store = ToolbarCustomizationStore(
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        controller = ToolbarCustomizerWindowController(store: store, initialScene: scene)
    }

    /// 用同一份偏好构造全新存储，验证持久化确实落盘。
    func reloadedStore() -> ToolbarCustomizationStore {
        ToolbarCustomizationStore(
            defaults: defaults,
            notificationCenter: NotificationCenter()
        )
    }

    func startObserving(_ recorder: ToolbarCustomizerNotificationRecorder) -> NSObjectProtocol {
        notificationCenter.addObserver(
            forName: ToolbarCustomizationStore.didChangeNotification,
            object: store,
            queue: nil
        ) { notification in
            recorder.count += 1
            if let scene = notification.userInfo?[
                ToolbarCustomizationStore.sceneUserInfoKey
            ] as? String {
                recorder.scenes.append(scene)
            }
        }
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

/// 默认工具标识（顺序即出厂顺序）。
private let toolbarCustomizerDefaultTools = AnnotationToolbarLayout.defaultToolSlotIdentifiers

/// 默认槽位（全部工具、无分割线）。
private let toolbarCustomizerDefaultSlots = toolbarCustomizerDefaultTools.map {
    ToolbarSlot.tool($0)
}

/// 让 AppKit 的延迟释放与 autorelease 池清空，weak 归零才具有确定性。
private func settleToolbarCustomizer() async {
    for _ in 0..<3 {
        await Task.yield()
    }
    try? await Task.sleep(for: .milliseconds(30))
    for _ in 0..<3 {
        await Task.yield()
    }
}

// MARK: - 槽位排序与分割线

@MainActor
@Suite("工具栏定制窗口 · 槽位排序与分割线")
struct ToolbarCustomizerOrderingTests {

    @Test("初始状态沿用出厂顺序，且 init 不创建任何窗口")
    func initialProfileUsesDefaultOrderWithoutWindow() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }

        #expect(fixture.controller.window == nil, "init 阶段必须保持空闲期零窗口")
        let entries = fixture.controller.displayEntries
        #expect(entries.map(\.slot) == toolbarCustomizerDefaultSlots)
        #expect(entries.allSatisfy { !$0.slot.isSeparator })
        #expect(fixture.controller.hiddenToolIdentifiers.isEmpty)
        #expect(fixture.controller.selectedDisplayIndex == nil)
    }

    @Test("程序化移动把第 0 项插到第 3 个间隙，落盘顺序与通知同步")
    func moveDisplaySlotPersistsOrderAndNotifiesOnce() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }
        let recorder = ToolbarCustomizerNotificationRecorder()
        let token = fixture.startObserving(recorder)
        defer { fixture.notificationCenter.removeObserver(token) }

        #expect(fixture.controller.moveDisplaySlot(from: 0, toInsertionIndex: 3))

        let expectedPrefix: [ToolbarSlot] = [
            .tool("rectangle"), .tool("ellipse"), .tool("pointer"), .tool("arrow"),
        ]
        let entriesAfterMove = fixture.controller.displayEntries
        #expect(Array(entriesAfterMove.prefix(4).map(\.slot)) == expectedPrefix)
        #expect(entriesAfterMove.count == toolbarCustomizerDefaultTools.count)

        // 落盘值必须是同一顺序；重新打开存储也能读到。
        let persisted = fixture.store.profile(for: .screenshot)
        #expect(Array(persisted.slots.prefix(4)) == expectedPrefix)
        let reloaded = fixture.reloadedStore().profile(for: .screenshot)
        #expect(reloaded.slots == persisted.slots)

        #expect(recorder.count == 1, "一次移动只允许一次存储写入")
        #expect(recorder.scenes == [ToolbarSceneKind.screenshot.rawValue])
    }

    @Test("拖到末尾（插入间隙 = count）落在最后一个可见工具之后")
    func moveDisplaySlotToEndPlacesLast() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }

        let entriesBeforeMove = fixture.controller.displayEntries
        #expect(
            fixture.controller.moveDisplaySlot(
                from: 0,
                toInsertionIndex: entriesBeforeMove.count
            )
        )

        let slots = fixture.controller.displayEntries.map(\.slot)
        #expect(slots.last == .tool("pointer"))
        #expect(slots.first == .tool("rectangle"))
    }

    @Test("← / → 微调交换相邻槽位，并让选中项跟随移动")
    func moveSelectedSlotSwapsNeighboursAndKeepsSelection() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }

        fixture.controller.selectDisplaySlot(at: 1)
        #expect(fixture.controller.selectedToolIdentifier == "rectangle")

        #expect(fixture.controller.moveSelectedSlot(by: -1))
        #expect(fixture.controller.displayEntries.prefix(2).map(\.slot) == [
            .tool("rectangle"), .tool("pointer"),
        ])
        #expect(fixture.controller.selectedDisplayIndex == 0)
        #expect(fixture.controller.selectedToolIdentifier == "rectangle")

        #expect(fixture.controller.moveSelectedSlot(by: 1))
        #expect(fixture.controller.displayEntries.prefix(2).map(\.slot) == [
            .tool("pointer"), .tool("rectangle"),
        ])
        #expect(fixture.controller.selectedDisplayIndex == 1)

        // 首项不能再左移、末项不能再右移。
        fixture.controller.selectDisplaySlot(at: 0)
        #expect(!fixture.controller.moveSelectedSlot(by: -1))
        fixture.controller.selectDisplaySlot(at: fixture.controller.displayEntries.count - 1)
        #expect(!fixture.controller.moveSelectedSlot(by: 1))
    }

    @Test("选中工具后插入分割线落点准确，删除分割线后顺序完全复原")
    func insertAndRemoveSeparatorRoundTrips() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }
        let recorder = ToolbarCustomizerNotificationRecorder()
        let token = fixture.startObserving(recorder)
        defer { fixture.notificationCenter.removeObserver(token) }

        fixture.controller.selectDisplaySlot(at: 2) // ellipse
        #expect(fixture.controller.insertSeparatorNearSelection())

        let entriesWithSeparator = fixture.controller.displayEntries
        #expect(entriesWithSeparator.count == toolbarCustomizerDefaultTools.count + 1)
        #expect(entriesWithSeparator[3].slot == .separator)
        #expect(entriesWithSeparator[2].slot == .tool("ellipse"))
        #expect(entriesWithSeparator[4].slot == .tool("arrow"))
        #expect(fixture.controller.selectedDisplayIndex == 3, "插入后应选中新分割线")

        // 落盘原始数组同样在 ellipse 之后有一条分割线。
        let persistedSlots = fixture.store.profile(for: .screenshot).slots
        #expect(Array(persistedSlots.prefix(5)) == [
            .tool("pointer"), .tool("rectangle"), .tool("ellipse"),
            .separator, .tool("arrow"),
        ])
        #expect(recorder.count == 1)

        #expect(fixture.controller.removeSeparator(atDisplayIndex: 3))
        #expect(fixture.controller.displayEntries.map(\.slot) == toolbarCustomizerDefaultSlots)
        #expect(!fixture.store.profile(for: .screenshot).slots.contains(.separator))
        #expect(recorder.count == 2)
    }

    @Test("首尾间隙与相邻分割线都被拒绝，不会产生悬空竖线")
    func separatorInsertionValidationRejectsInvalidGaps() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }
        let recorder = ToolbarCustomizerNotificationRecorder()
        let token = fixture.startObserving(recorder)
        defer { fixture.notificationCenter.removeObserver(token) }

        let entryCount = fixture.controller.displayEntries.count
        #expect(!fixture.controller.insertSeparator(atDisplayIndex: 0), "首部不能有分割线")
        #expect(!fixture.controller.insertSeparator(atDisplayIndex: entryCount), "尾部不能有分割线")
        #expect(recorder.count == 0, "非法插入不得写盘或发通知")

        #expect(fixture.controller.insertSeparator(atDisplayIndex: 1))
        #expect(!fixture.controller.insertSeparator(atDisplayIndex: 1), "同一间隙不能插两条")
        #expect(!fixture.controller.insertSeparator(atDisplayIndex: 2), "相邻位置也不能再插")
        #expect(recorder.count == 1)

        // 删除分割线只能作用于分割线本身。
        #expect(!fixture.controller.removeSeparator(atDisplayIndex: 0))
        #expect(fixture.controller.removeSeparator(atDisplayIndex: 1))
    }

    @Test("分割线可被拖动，但不能落在首尾")
    func separatorMoveClampsInsideVisibleRange() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }

        #expect(fixture.controller.insertSeparator(atDisplayIndex: 1))
        // 当前展示：[pointer, |, rectangle, ellipse, ...]
        #expect(fixture.controller.moveDisplaySlot(from: 1, toInsertionIndex: 3))
        let slots = fixture.controller.displayEntries.map(\.slot)
        #expect(slots[2] == .separator)
        #expect(slots[1] == .tool("rectangle"))

        // 试图拖到最前 / 最后：钳回最近合法间隙而不是丢进首尾。
        #expect(fixture.controller.moveDisplaySlot(from: 2, toInsertionIndex: 0))
        let clamped = fixture.controller.displayEntries.map(\.slot)
        #expect(clamped.first != .separator, "分割线不能出现在首位")
        #expect(clamped.last != .separator, "分割线不能出现在末位")
        #expect(clamped.contains(.separator))
    }
}

// MARK: - 隐藏 / 恢复与工具默认属性

@MainActor
@Suite("工具栏定制窗口 · 隐藏恢复与默认属性")
struct ToolbarCustomizerToolsAndDefaultsTests {

    @Test("隐藏工具进入回收池、恢复后回到原槽位，通知逐次同步")
    func hideAndRestoreToolKeepsOriginalSlot() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }
        let recorder = ToolbarCustomizerNotificationRecorder()
        let token = fixture.startObserving(recorder)
        defer { fixture.notificationCenter.removeObserver(token) }

        #expect(fixture.controller.hideTool("mosaic"))
        #expect(fixture.controller.hiddenToolIdentifiers == ["mosaic"])
        #expect(!fixture.controller.displayEntries.map(\.slot).contains(.tool("mosaic")))
        #expect(fixture.store.profile(for: .screenshot).hiddenTools.contains("mosaic"))
        #expect(recorder.count == 1)
        #expect(recorder.scenes == [ToolbarSceneKind.screenshot.rawValue])

        #expect(!fixture.controller.hideTool("mosaic"), "重复隐藏必须是无副作用的 no-op")
        #expect(recorder.count == 1)

        #expect(fixture.controller.restoreTool("mosaic"))
        #expect(fixture.controller.hiddenToolIdentifiers.isEmpty)
        #expect(fixture.controller.displayEntries.map(\.slot) == toolbarCustomizerDefaultSlots)
        #expect(fixture.controller.selectedToolIdentifier == "mosaic", "恢复后应选中该工具")
        #expect(recorder.count == 2)

        // 已经可见的工具再次恢复同样是无副作用的 no-op。
        #expect(!fixture.controller.restoreTool("mosaic"))
        #expect(recorder.count == 2)
    }

    @Test("隐藏选中工具会清空属性区选择；隐藏全部工具后画板为空、回收池完整")
    func hidingSelectedAndAllTools() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }

        fixture.controller.selectDisplaySlot(at: 1) // rectangle
        #expect(fixture.controller.hideTool(atDisplayIndex: 1))
        #expect(fixture.controller.selectedDisplayIndex == nil)
        #expect(fixture.controller.hiddenToolIdentifiers == ["rectangle"])

        for identifier in toolbarCustomizerDefaultTools {
            _ = fixture.controller.hideTool(identifier)
        }
        #expect(fixture.controller.displayEntries.isEmpty)
        #expect(
            Set(fixture.controller.hiddenToolIdentifiers) == Set(toolbarCustomizerDefaultTools),
            "回收池必须按完整工具清单展示全部隐藏项"
        )

        // 全部隐藏时恢复任意一个即可继续工作。
        #expect(fixture.controller.restoreTool("arrow"))
        #expect(fixture.controller.displayEntries.map(\.slot) == [.tool("arrow")])
    }

    @Test("编辑颜色 / 线宽 / 不透明度即时落盘并夹取，清除后覆盖完全消失")
    func editingToolDefaultsPersistsClampsAndClears() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }
        let recorder = ToolbarCustomizerNotificationRecorder()
        let token = fixture.startObserving(recorder)
        defer { fixture.notificationCenter.removeObserver(token) }

        fixture.controller.selectDisplaySlot(at: 1) // rectangle
        #expect(fixture.controller.selectedTool == .rectangle)

        let red = RGBAColor(r: 1, g: 0.2, b: 0.1, a: 1)
        #expect(fixture.controller.setSelectedToolColor(red))
        #expect(fixture.controller.setSelectedToolLineWidth(99))       // 夹到 16
        #expect(fixture.controller.setSelectedToolLineWidth(5.26))     // 0.5 取整 → 5.5
        #expect(fixture.controller.setSelectedToolOpacity(2))          // 夹到 1
        #expect(recorder.count == 4, "每次编辑只允许一次存储写入")
        #expect(recorder.scenes.allSatisfy { $0 == ToolbarSceneKind.screenshot.rawValue })

        let defaults = try #require(fixture.store.toolDefaults(for: "rectangle"))
        #expect(defaults.color == red)
        #expect(defaults.lineWidth == 5.5)
        #expect(defaults.opacity == 1)

        // 跨实例读取：配置确实经 JSON 落盘。
        let reloaded = try #require(fixture.reloadedStore().toolDefaults(for: "rectangle"))
        #expect(reloaded.color == red)
        #expect(reloaded.lineWidth == 5.5)
        #expect(reloaded.opacity == 1)

        // 落盘后直接应用到编辑器时，矩形样式槽确实被覆盖。
        let editor = AnnotationEditorState(
            selection: PixelRect(
                origin: PixelPoint(x: 0, y: 0),
                size: PixelSize(width: 100, height: 80)
            )
        )
        editor.style = .default
        #expect(fixture.store.applyToolDefaults(for: .rectangle, to: editor))
        #expect(editor.style.shapeLineWidth == 5.5)
        #expect(editor.style.shapeColor == red)

        #expect(fixture.controller.clearSelectedToolDefaults())
        #expect(fixture.store.toolDefaults(for: "rectangle") == nil)
        #expect(fixture.reloadedStore().toolDefaults(for: "rectangle") == nil)
        #expect(recorder.count == 5)
    }

    @Test("文字字号与马赛克强度只接受对应工具，并吸附到最近档位")
    func fontSizeAndMosaicIntensityTargetOnlyTheirTools() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }
        let recorder = ToolbarCustomizerNotificationRecorder()
        let token = fixture.startObserving(recorder)
        defer { fixture.notificationCenter.removeObserver(token) }

        // 文字：33 点离 28 比离 40 更近。
        fixture.controller.selectDisplaySlot(at: 6) // text
        #expect(fixture.controller.selectedTool == .text)
        #expect(fixture.controller.setSelectedToolFontSize(33))
        #expect(fixture.store.toolDefaults(for: "text")?.fontSize == 28)
        #expect(!fixture.controller.setSelectedToolMosaicIntensity(20), "文字工具不接受马赛克强度")

        let textStyle = EditorStyleStore.mergedStyle(
            .default,
            applying: fixture.store.toolDefaults(for: "text") ?? ToolbarToolDefaults(),
            for: .text
        )
        #expect(textStyle.textFontSize == 28)

        // 马赛克：100 夹到 32，落盘原值由合并样式再吸附到 28 档。
        fixture.controller.selectDisplaySlot(at: 7) // mosaic
        #expect(fixture.controller.selectedTool == .mosaic)
        #expect(fixture.controller.setSelectedToolMosaicIntensity(100))
        #expect(fixture.store.toolDefaults(for: "mosaic")?.mosaicIntensity == 32)
        #expect(!fixture.controller.setSelectedToolFontSize(20), "马赛克工具不接受字号")
        #expect(recorder.count == 2)

        let mosaicStyle = EditorStyleStore.mergedStyle(
            .default,
            applying: fixture.store.toolDefaults(for: "mosaic") ?? ToolbarToolDefaults(),
            for: .mosaic
        )
        #expect(mosaicStyle.mosaicBlockSize == 28)
    }

    @Test("选中分割线时属性区为空，编辑默认属性会被拒绝且不发通知")
    func separatorSelectionCannotEditDefaults() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }
        let recorder = ToolbarCustomizerNotificationRecorder()
        let token = fixture.startObserving(recorder)
        defer { fixture.notificationCenter.removeObserver(token) }

        #expect(fixture.controller.insertSeparator(atDisplayIndex: 1))
        fixture.controller.selectDisplaySlot(at: 1)
        #expect(fixture.controller.displayEntries[1].slot == .separator)
        #expect(fixture.controller.selectedTool == nil)
        #expect(!fixture.controller.setSelectedToolColor(AnnotationStyle.palette[0]))
        #expect(!fixture.controller.clearSelectedToolDefaults())
        #expect(recorder.count == 1, "只有插入分割线那一次写入")

        // 清除选择后同样拒绝。
        fixture.controller.selectDisplaySlot(at: nil)
        #expect(!fixture.controller.setSelectedToolLineWidth(3))
        #expect(recorder.count == 1)
    }
}

// MARK: - 场景隔离与恢复默认

@MainActor
@Suite("工具栏定制窗口 · 场景隔离与恢复默认")
struct ToolbarCustomizerScenesAndResetTests {

    @Test("截图 / 录屏 / 贴图三套配置互相隔离")
    func scenesAreIsolated() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }

        // 截图场景：调整顺序 + 写一个矩形的默认线宽。
        fixture.controller.selectDisplaySlot(at: 1)
        #expect(fixture.controller.setSelectedToolLineWidth(9))
        #expect(fixture.controller.moveDisplaySlot(from: 0, toInsertionIndex: 3))
        let screenshotSlots = fixture.controller.displayEntries.map(\.slot)

        // 切到录屏：必须是完整默认配置，不受截图影响。
        fixture.controller.switchScene(.recording)
        #expect(fixture.controller.scene == .recording)
        #expect(fixture.controller.selectedDisplayIndex == nil)
        #expect(fixture.controller.displayEntries.map(\.slot) == toolbarCustomizerDefaultSlots)
        #expect(fixture.controller.hiddenToolIdentifiers.isEmpty)
        #expect(fixture.store.toolDefaults(for: "rectangle", scene: .recording) == nil)

        // 录屏场景独立改动：插一条分割线后，索引 2 仍是矩形。
        #expect(fixture.controller.insertSeparator(atDisplayIndex: 1))
        fixture.controller.selectDisplaySlot(at: 2)
        #expect(fixture.controller.selectedTool == .rectangle)
        #expect(fixture.controller.setSelectedToolOpacity(0.4))
        #expect(fixture.store.toolDefaults(for: "rectangle", scene: .recording)?.opacity == 0.4)

        // 贴图场景仍然全新。
        fixture.controller.switchScene(.pin)
        #expect(fixture.controller.displayEntries.map(\.slot) == toolbarCustomizerDefaultSlots)
        #expect(fixture.store.toolDefaults(for: "rectangle", scene: .pin) == nil)

        // 切回截图：原有的顺序与默认属性都还在。
        fixture.controller.switchScene(.screenshot)
        #expect(fixture.controller.displayEntries.map(\.slot) == screenshotSlots)
        #expect(fixture.store.toolDefaults(for: "rectangle", scene: .screenshot)?.lineWidth == 9)

        // 三套配置分别持久化。
        let reloaded = fixture.reloadedStore()
        #expect(reloaded.profile(for: .screenshot).slots.first == screenshotSlots.first)
        #expect(reloaded.profile(for: .recording).slots.contains(.separator))
        #expect(reloaded.profile(for: .pin) == ToolbarCustomizationProfile.defaultProfile(
            for: toolbarCustomizerDefaultTools
        ))
    }

    @Test("初始场景由构造参数决定")
    func initialSceneIsHonored() {
        let fixture = ToolbarCustomizerFixture(scene: .pin)
        defer { fixture.cleanup() }
        #expect(fixture.controller.scene == .pin)

        fixture.controller.switchScene(.pin)
        #expect(fixture.controller.scene == .pin, "切换同一场景不应产生任何副作用")
    }

    @Test("一键恢复默认清空顺序 / 分割线 / 隐藏 / 默认属性，并只通知一次")
    func resetRestoresFactoryProfile() throws {
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }
        let recorder = ToolbarCustomizerNotificationRecorder()
        let token = fixture.startObserving(recorder)
        defer { fixture.notificationCenter.removeObserver(token) }

        // 制造一份「面目全非」的配置。
        fixture.controller.selectDisplaySlot(at: 2)
        #expect(fixture.controller.insertSeparatorNearSelection())
        fixture.controller.selectDisplaySlot(at: 0)
        #expect(fixture.controller.setSelectedToolColor(AnnotationStyle.palette[1]))
        #expect(fixture.controller.setSelectedToolLineWidth(7))
        #expect(fixture.controller.hideTool("text"))
        let notificationCountBeforeReset = recorder.count

        fixture.controller.resetToDefault()

        let profile = fixture.store.profile(for: .screenshot)
        #expect(profile == ToolbarCustomizationProfile.defaultProfile(
            for: toolbarCustomizerDefaultTools
        ))
        #expect(fixture.controller.displayEntries.map(\.slot) == toolbarCustomizerDefaultSlots)
        #expect(fixture.controller.hiddenToolIdentifiers.isEmpty)
        #expect(fixture.store.toolDefaults(for: "pointer") == nil)
        #expect(fixture.controller.selectedDisplayIndex == nil)
        #expect(recorder.count == notificationCountBeforeReset + 1)

        // 新实例读到的是默认配置。
        #expect(
            fixture.reloadedStore().profile(for: .screenshot)
                == ToolbarCustomizationProfile.defaultProfile(for: toolbarCustomizerDefaultTools)
        )
    }
}

// MARK: - 生命周期与内存

@MainActor
@Suite("工具栏定制窗口 · 生命周期与内存")
struct ToolbarCustomizerLifecycleTests {

    @Test("init 不建窗，show() 才创建带透明标题栏的窗口")
    func showCreatesWindowLazily() throws {
        _ = NSApplication.shared
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }

        #expect(fixture.controller.window == nil)
        fixture.controller.show()

        let window = try #require(fixture.controller.window)
        #expect(window.title == "工具栏定制")
        #expect(window.isReleasedWhenClosed == false, "窗口必须由控制器持有，避免 AppKit 二次释放")
        #expect(window.titlebarAppearsTransparent)
        #expect(window.contentView != nil)

        fixture.controller.discard()
    }

    @Test("discard() 关窗且 onClose 只回调一次，重复调用无副作用")
    func discardClosesOnceAndIsIdempotent() throws {
        _ = NSApplication.shared
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }

        var closeCount = 0
        fixture.controller.onClose = { closeCount += 1 }

        fixture.controller.show()
        #expect(fixture.controller.window != nil)

        fixture.controller.discard()
        #expect(closeCount == 1)
        #expect(fixture.controller.window == nil)

        fixture.controller.discard()
        #expect(closeCount == 1, "重复 discard 绝不能重复回调或重复关窗")

        // 收尾后再 show 必须无效，避免宿主释放后又被悄悄建窗。
        fixture.controller.show()
        #expect(fixture.controller.window == nil)
    }

    @Test("用户点关闭按钮走同一收尾路径：onClose 一次且控制器不再持有窗口")
    func userClosingWindowTriggersSingleCallback() throws {
        _ = NSApplication.shared
        let fixture = ToolbarCustomizerFixture()
        defer { fixture.cleanup() }

        var closeCount = 0
        fixture.controller.onClose = { closeCount += 1 }
        fixture.controller.show()

        // 模拟用户点红色关闭按钮：直接关闭窗口，`windowWillClose` 应接管收尾。
        fixture.controller.window?.close()
        #expect(closeCount == 1)
        #expect(fixture.controller.window == nil)

        fixture.controller.discard()
        #expect(closeCount == 1, "窗口已关闭后 discard 不得再次回调")
    }

    @Test("show() → discard() 后控制器与整棵视图树可被释放（weak 归零）")
    func discardReleasesControllerAndViewTree() async {
        _ = NSApplication.shared
        let suiteName = "com.anshot.tests.toolbar.customizer.deinit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ToolbarCustomizationStore(
            defaults: defaults,
            notificationCenter: NotificationCenter()
        )

        weak var weakController: ToolbarCustomizerWindowController?
        autoreleasepool {
            let controller = ToolbarCustomizerWindowController(store: store)
            weakController = controller
            controller.show()
            #expect(controller.window != nil)
            controller.discard()
            #expect(controller.window == nil)
        }

        await settleToolbarCustomizer()
        #expect(weakController == nil, "discard 后最后一个引用释放，控制器必须能 deinit")
    }

    @Test("窗口关闭后未 discard 的控制器同样能释放")
    func userCloseAloneAllowsDeinit() async {
        _ = NSApplication.shared
        let suiteName = "com.anshot.tests.toolbar.customizer.close.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ToolbarCustomizationStore(
            defaults: defaults,
            notificationCenter: NotificationCenter()
        )

        weak var weakController: ToolbarCustomizerWindowController?
        autoreleasepool {
            let controller = ToolbarCustomizerWindowController(store: store)
            weakController = controller
            controller.show()
            controller.window?.close()
        }

        await settleToolbarCustomizer()
        #expect(weakController == nil, "用户关窗后控制器不得被窗口或视图闭包留住")
    }
}
