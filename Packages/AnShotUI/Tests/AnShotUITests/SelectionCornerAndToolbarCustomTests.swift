//
//  SelectionCornerAndToolbarCustomTests.swift
//  AnShotUITests
//
//  P1：选区实时连续曲率圆角导出 + 工具栏排序/分割线/初始属性。
//
//  ── 测试策略 ────────────────────────────────────────────────
//
//  1. 圆角是**像素级承诺**：预览半径、导出半径、透明四角必须能被逐像素验证，
//     而不是只看「画出来像不像」；
//  2. 圆角为 0 是**兼容性承诺**：必须原样返回同一 CGImage 对象（零上下文、零拷贝），
//     否则默认为直角的旧路径会悄悄多一次整图重绘；
//  3. 工具栏默认配置必须与改造前 100% 等效（由既有布局测试兜底），
//     新测试只验证「自定义顺序 / 分割线 / 隐藏 / 默认属性」确实生效；
//  4. 持久化与通知使用独立 UserDefaults / NotificationCenter，
//     绝不污染真实偏好或其它测试。
//

import AnShotCore
import AppKit
import CoreGraphics
import Testing

@testable import AnShotUI

// MARK: - 像素辅助

/// 生成纯色不透明 RGBA 图像（像素中心可预期，便于逐点断言 alpha）。
private func makeSolidImage(
    width: Int,
    height: Int,
    red: UInt8 = 220,
    green: UInt8 = 40,
    blue: UInt8 = 40
) -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
    )!
    context.setFillColor(
        CGColor(
            srgbRed: CGFloat(red) / 255,
            green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255,
            alpha: 1
        )
    )
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

/// 把图像重绘到已知 RGBA 布局后读取 alpha（避免依赖源图字节序）。
private func alpha(in image: CGImage, x: Int, y: Int) -> UInt8 {
    let width = image.width
    let height = image.height
    var data = [UInt8](repeating: 0, count: width * height * 4)
    data.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return data[(y * width + x) * 4 + 3]
}

// MARK: - 圆角档位与偏好

@Suite("选区导出圆角 · 档位步进与偏好")
struct SelectionCornerRadiusPreferenceTests {

    @Test("单击徽章按 0 → 8 → 12 → 16 → 24 → 0 循环，非档位值取下一个更大档")
    func presetCyclingWraps() {
        #expect(SelectionCornerRadiusPreference.nextPreset(after: 0) == 8)
        #expect(SelectionCornerRadiusPreference.nextPreset(after: 8) == 12)
        #expect(SelectionCornerRadiusPreference.nextPreset(after: 12) == 16)
        #expect(SelectionCornerRadiusPreference.nextPreset(after: 16) == 24)
        #expect(SelectionCornerRadiusPreference.nextPreset(after: 24) == 0, "最大档位后回到直角")

        // 滚轮微调出的非档位值：继续向前落到下一个预设档。
        #expect(SelectionCornerRadiusPreference.nextPreset(after: 10) == 12)
        #expect(SelectionCornerRadiusPreference.nextPreset(after: 20) == 24)
    }

    @Test("滚轮 2pt 精细步进并夹在 0...48")
    func wheelSteppingClamps() {
        #expect(SelectionCornerRadiusPreference.stepped(0, direction: -1) == 0)
        #expect(SelectionCornerRadiusPreference.stepped(0, direction: 1) == 2)
        #expect(SelectionCornerRadiusPreference.stepped(12, direction: 1) == 14)
        #expect(SelectionCornerRadiusPreference.stepped(12, direction: -1) == 10)
        #expect(SelectionCornerRadiusPreference.stepped(46, direction: 1) == 48)
        #expect(SelectionCornerRadiusPreference.stepped(48, direction: 1) == 48)
        #expect(SelectionCornerRadiusPreference.stepped(48, direction: -1) == 46)
    }

    @Test("夹取按 2pt 网格量化，非法值回退 0")
    func clampingQuantizes() {
        #expect(SelectionCornerRadiusPreference.clamped(-4) == 0)
        #expect(SelectionCornerRadiusPreference.clamped(0) == 0)
        #expect(SelectionCornerRadiusPreference.clamped(12) == 12)
        #expect(SelectionCornerRadiusPreference.clamped(12.6) == 12, "12.6 / 2 = 6.3 → 6 → 12")
        #expect(SelectionCornerRadiusPreference.clamped(13) == 14, "13 / 2 = 6.5 → 7 → 14")
        #expect(SelectionCornerRadiusPreference.clamped(49) == 48)
        #expect(SelectionCornerRadiusPreference.clamped(.nan) == 0)
        #expect(SelectionCornerRadiusPreference.clamped(.infinity) == 0)
    }

    @Test("偏好读写往返；缺失与损坏值回退 0")
    func persistenceRoundTrip() throws {
        let suiteName = "com.anshot.tests.corner.pref.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(SelectionCornerRadiusPreference.load(from: defaults) == 0, "无记录时默认直角")

        SelectionCornerRadiusPreference.save(16, to: defaults)
        #expect(SelectionCornerRadiusPreference.load(from: defaults) == 16)

        // 越界写入会被夹取后保存。
        SelectionCornerRadiusPreference.save(80, to: defaults)
        #expect(SelectionCornerRadiusPreference.load(from: defaults) == 48)

        // 外部写坏（非数字）不能导致读取崩溃或异常值。
        defaults.set("not-a-number", forKey: SelectionCornerRadiusPreference.defaultsKey)
        #expect(SelectionCornerRadiusPreference.load(from: defaults) == 0)
    }
}

// MARK: - 导出透明四角

@MainActor
@Suite("选区导出圆角 · 透明四角与零开销")
struct SelectionCornerExportTests {

    @Test("圆角为 0 时原样返回同一对象（零上下文、零拷贝）")
    func zeroRadiusIsZeroCost() {
        let image = makeSolidImage(width: 80, height: 60)
        #expect(
            SessionExporter.applyExportCornerRadius(
                image,
                exportCornerRadius: 0,
                pixelsPerPoint: 2
            ) === image,
            "默认直角路径必须复用同一 CGImage 对象"
        )
        #expect(
            SessionExporter.applyExportCornerRadius(
                image,
                exportCornerRadius: 12,
                pixelsPerPoint: 0
            ) === image,
            "非法缩放不能悄悄产生新图"
        )
    }

    @Test("2x 屏逻辑 12pt 圆角 → 物理 24px：四角透明、边缘中点与中心不透明")
    func exportRoundingProducesTransparentCorners() throws {
        let image = makeSolidImage(width: 120, height: 80)
        let clipped = SessionExporter.applyExportCornerRadius(
            image,
            exportCornerRadius: 12,
            pixelsPerPoint: 2
        )
        #expect(clipped.width == image.width)
        #expect(clipped.height == image.height)

        for (x, y, label) in [
            (0, 0, "左上"), (119, 0, "右上"), (0, 79, "左下"), (119, 79, "右下"),
        ] {
            #expect(alpha(in: clipped, x: x, y: y) == 0, "\(label)角 alpha 必须为 0")
        }
        for (x, y, label) in [
            (0, 40, "左边中点"), (119, 40, "右边中点"),
            (60, 0, "上边中点"), (60, 79, "下边中点"),
        ] {
            #expect(alpha(in: clipped, x: x, y: y) == 255, "\(label)必须保持不透明")
        }
        #expect(alpha(in: clipped, x: 60, y: 40) == 255, "中心必须保持不透明")
    }

    @Test("遮罩挖空与选框预览与真实导出严格一致：0 为真直角，> 0 为精确 G2 连续曲率")
    func maskPathUsesExplicitExportRadius() {
        let selection = CGRect(x: 100, y: 80, width: 240, height: 160)
        let viewBounds = CGRect(x: 0, y: 0, width: 800, height: 600)

        let zero = SelectionChromeRenderer.selectionMaskPath(
            selection: selection,
            viewBounds: viewBounds,
            displayID: CGMainDisplayID(),
            exportCornerRadius: 0,
            isConfirmed: true
        )
        // 已确认且圆角为 0 时为严格真直角：距角点 1pt 仍在选区内部（与直角导出 100% 重合）。
        let cornerNear = CGPoint(x: selection.minX + 1, y: selection.minY + 1)
        #expect(zero.contains(cornerNear), "半径 0 时已确认选区必须为真直角，角内 1pt 须落在选区内")

        let probe = CGPoint(x: selection.minX + 5, y: selection.minY + 5)
        let rounded = SelectionChromeRenderer.selectionMaskPath(
            selection: selection,
            viewBounds: viewBounds,
            displayID: CGMainDisplayID(),
            exportCornerRadius: 20,
            isConfirmed: true
        )
        #expect(rounded.contains(probe) == false, "显式 20pt 圆角必须把该角落挖空")
        #expect(rounded.contains(CGPoint(x: selection.midX, y: selection.midY)))
        let bounds = rounded.boundingBox
        #expect(abs(bounds.minX - selection.minX) < 0.01)
        #expect(abs(bounds.maxX - selection.maxX) < 0.01)
    }

    @Test("圆角徽章紧贴尺寸胶囊右侧、等高垂直居中且不重叠；文案反映当前半径")
    func cornerBadgeGeometrySitsBesideSizeLabel() {
        let chrome = SelectionChromeRenderer.Chrome(
            selection: CGRect(x: 200, y: 150, width: 300, height: 200),
            viewBounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            displayID: CGMainDisplayID(),
            scaleFactor: 2,
            decoration: .standard,
            isConfirmed: true,
            isCreating: false,
            activeHandle: nil,
            hoveredHandle: nil,
            exportCornerRadius: 12
        )
        let label = SelectionChromeRenderer.sizeLabelRect(for: chrome)
        let badge = SelectionChromeRenderer.cornerBadgeRect(for: chrome)
        #expect(!badge.intersects(label), "圆角徽章绝不能压住尺寸胶囊的拖拽热区")
        #expect(badge.minX == label.maxX + 5, "空间充足时应贴在胶囊右侧 5pt")
        #expect(abs(badge.midY - label.midY) < 0.01, "两者应垂直居中于同一线")
        #expect(badge.height == label.height, "徽章高度应与尺寸胶囊完全一致")
        #expect(SelectionChromeRenderer.cornerBadgeText(for: 12) == "╭12")
        #expect(SelectionChromeRenderer.cornerBadgeText(for: 0) == "╭0")
    }

    @Test("贴右边缘时圆角徽章翻到尺寸胶囊左侧，绝不越出视口")
    func cornerBadgeFlipsAtTrailingEdge() {
        let chrome = SelectionChromeRenderer.Chrome(
            // 选区右缘贴住视口右边缘：尺寸胶囊被钳制在右侧，右侧已没有徽章空间。
            selection: CGRect(x: 650, y: 150, width: 150, height: 200),
            viewBounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            displayID: CGMainDisplayID(),
            scaleFactor: 2,
            decoration: .standard,
            isConfirmed: true,
            isCreating: false,
            activeHandle: nil,
            hoveredHandle: nil,
            exportCornerRadius: 24
        )
        let label = SelectionChromeRenderer.sizeLabelRect(for: chrome)
        let badge = SelectionChromeRenderer.cornerBadgeRect(for: chrome)
        #expect(badge.maxX <= label.minX, "右侧放不下时应翻到胶囊左侧")
        #expect(badge.minX >= 4)
        #expect(badge.maxX <= chrome.viewBounds.maxX - 4)
    }
}

// MARK: - OverlayView 交互与持久化

@MainActor
private struct CornerFixture {
    let window: NSWindow
    let view: OverlayView
    let editor: AnnotationEditorState
    let defaults: UserDefaults
    let suiteName: String

    init(selection: CGRect = CGRect(x: 200, y: 150, width: 300, height: 200)) {
        let suiteName = "com.anshot.tests.corner.overlay.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        self.suiteName = suiteName
        self.defaults = defaults

        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let panel = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let overlay = OverlayView(
            frame: frame,
            displayID: CGMainDisplayID(),
            cornerRadiusDefaults: defaults
        )
        window = panel
        view = overlay
        panel.contentView = overlay

        // 2x 底图：pixelsPerPoint = 2，与真实 Retina 会话一致。
        let context = CGContext(
            data: nil,
            width: 1600,
            height: 1200,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        )!
        context.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1600, height: 1200))
        overlay.backdrop = context.makeImage()

        let pixel = CoordinateConversion.pixelRect(fromLogical: selection, scaleFactor: 2)
        let state = AnnotationEditorState(selection: pixel)
        editor = state
        overlay.editorState = state
        state.confirmSelection()
        overlay.setSelection(selection)
    }

    func send(_ type: NSEvent.EventType, at viewPoint: CGPoint) {
        guard let event = NSEvent.mouseEvent(
            with: type,
            location: view.convert(viewPoint, to: nil),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ) else {
            Issue.record("无法构造鼠标事件：\(type)")
            return
        }
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: break
        }
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

@MainActor
@Suite("选区导出圆角 · OverlayView 交互与持久化")
struct SelectionCornerOverlayInteractionTests {

    @Test("单击圆角徽章逐步进档，且不会触发尺寸胶囊的选区平移")
    func clickingBadgeCyclesWithoutMovingSelection() throws {
        let fixture = CornerFixture()
        defer { fixture.cleanup() }

        let original = try #require(fixture.view.effectiveSelection)
        #expect(fixture.view.exportCornerRadius == 0)

        for expected in [8.0, 12.0, 16.0, 24.0, 0.0] {
            let badge = try #require(fixture.view.cornerBadgeRect(), "已确认选区应存在圆角徽章")
            let center = CGPoint(x: badge.midX, y: badge.midY)
            fixture.send(.leftMouseDown, at: center)
            fixture.send(.leftMouseUp, at: center)
            #expect(fixture.view.exportCornerRadius == expected)
            #expect(fixture.view.effectiveSelection == original, "点徽章只调圆角，绝不能平移选区")
        }
    }

    @Test("首次切换到某工具时应用其初始默认属性，之后不再重复覆盖用户当次调整")
    func firstSwitchAppliesToolDefaultsOnlyOnce() throws {
        let fixture = CornerFixture()
        defer { fixture.cleanup() }

        let store = ToolbarCustomizationStore(
            defaults: fixture.defaults,
            notificationCenter: NotificationCenter()
        )
        store.setToolDefaults(
            ToolbarToolDefaults(color: RGBAColor(r: 0.9, g: 0.1, b: 0.1, a: 1), lineWidth: 9),
            for: AnnotationTool.rectangle.rawValue
        )
        fixture.view.toolbarCustomizationStore = store

        // 模拟键盘/工具栏切到矩形：控制器刷新覆盖层工具栏时应用一次默认属性。
        fixture.editor.select(.rectangle)
        fixture.view.refreshToolbar()
        #expect(fixture.editor.style.shapeLineWidth == 9)
        #expect(fixture.editor.style.shapeColor.r == 0.9)

        // 用户随后手动调细线宽；切走再切回不得把默认值重新盖回来。
        fixture.editor.selectLineWidth(3)
        fixture.editor.select(.arrow)
        fixture.view.refreshToolbar()
        fixture.editor.select(.rectangle)
        fixture.view.refreshToolbar()
        #expect(fixture.editor.style.shapeLineWidth == 3, "默认属性只在首次切换到该工具时应用")
    }

    @Test("导出圆角写入注入偏好并夹在 0...48；新视图自动恢复上次值")
    func propertyPersistsThroughInjectedDefaults() throws {
        let fixture = CornerFixture()
        defer { fixture.cleanup() }

        fixture.view.exportCornerRadius = 100
        #expect(fixture.view.exportCornerRadius == 48, "超上限必须夹到 48")
        #expect(SelectionCornerRadiusPreference.load(from: fixture.defaults) == 48)

        let reloaded = OverlayView(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            displayID: CGMainDisplayID(),
            cornerRadiusDefaults: fixture.defaults
        )
        #expect(reloaded.exportCornerRadius == 48, "新会话应记住上次圆角")

        reloaded.exportCornerRadius = -5
        #expect(reloaded.exportCornerRadius == 0)
        #expect(SelectionCornerRadiusPreference.load(from: fixture.defaults) == 0)
    }
}

// MARK: - 工具栏自定义存储

private final class NotificationRecorder: @unchecked Sendable {
    var count = 0
    var scenes: [String] = []
}

@MainActor
@Suite("工具栏自定义 · 持久化、通知与旧隐藏集合桥接")
struct ToolbarCustomizationStoreTests {

    private func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "com.anshot.tests.toolbar.custom.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test("默认配置与既有布局的工具清单完全一致")
    func defaultProfileMatchesKnownTools() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = ToolbarCustomizationStore(defaults: defaults, notificationCenter: NotificationCenter())

        let profile = store.profile(for: .screenshot)
        #expect(profile.slots == AnnotationToolbarLayout.defaultToolSlotIdentifiers.map {
            ToolbarSlot.tool($0)
        })
        #expect(profile.hiddenTools.isEmpty)
        #expect(profile.toolDefaults.isEmpty)
    }

    @Test("读写往返：自定义顺序、分割线与工具默认属性跨实例持久化")
    func updateProfileRoundTripsThroughJSON() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = ToolbarCustomizationStore(defaults: defaults, notificationCenter: NotificationCenter())

        let custom = ToolbarCustomizationProfile(
            slots: [.tool("arrow"), .separator, .tool("rectangle")],
            hiddenTools: ["mosaic", "record"],
            toolDefaults: ["arrow": ToolbarToolDefaults(lineWidth: 6.5)]
        )
        store.updateProfile(custom, for: .screenshot)

        let read = store.profile(for: .screenshot)
        #expect(Array(read.slots.prefix(3)) == [.tool("arrow"), .separator, .tool("rectangle")])
        #expect(read.hiddenTools.contains("mosaic"), "工具隐藏必须保留")
        #expect(read.hiddenTools.contains("record"), "旧动作槽位隐藏标识必须桥接保留")
        #expect(read.defaults(for: "arrow")?.lineWidth == 6.5)

        let reloaded = ToolbarCustomizationStore(
            defaults: defaults,
            notificationCenter: NotificationCenter()
        )
        #expect(reloaded.profile(for: .screenshot) == read, "整套配置必须经 JSON 无损往返")
    }

    @Test("变更通知携带场景信息；resetToDefault 恢复默认并再次通知")
    func changeNotificationFiresWithScene() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let center = NotificationCenter()
        let store = ToolbarCustomizationStore(defaults: defaults, notificationCenter: center)
        let recorder = NotificationRecorder()

        let token = center.addObserver(
            forName: ToolbarCustomizationStore.didChangeNotification,
            object: store,
            queue: nil
        ) { notification in
            recorder.count += 1
            if let scene = notification.userInfo?[ToolbarCustomizationStore.sceneUserInfoKey] as? String {
                recorder.scenes.append(scene)
            }
        }
        defer { center.removeObserver(token) }

        store.updateProfile(
            ToolbarCustomizationProfile(slots: [.tool("rectangle")]),
            for: .screenshot
        )
        #expect(recorder.count == 1)
        #expect(recorder.scenes == [ToolbarSceneKind.screenshot.rawValue])

        store.resetToDefault(for: .screenshot)
        #expect(recorder.count == 2)
        #expect(store.profile(for: .screenshot).slots
            == AnnotationToolbarLayout.defaultToolSlotIdentifiers.map { ToolbarSlot.tool($0) })
    }

    @Test("旧 toolbarHiddenSlots 首次迁移为 hiddenTools，可替换/合并且不影响工具隐藏")
    func legacyHiddenSlotsBridge() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 迁移前：旧版 AppSettings 写入的隐藏集合。
        defaults.set(["record", "cancel", "unknown"], forKey: "settings.toolbarHiddenSlots")
        let migrated = ToolbarCustomizationStore(defaults: defaults, notificationCenter: NotificationCenter())
        #expect(
            migrated.legacyHiddenSlots(for: .screenshot) == ["record", "cancel"],
            "只迁移可桥接的动作槽位，未知标识应丢弃"
        )

        // 替换动作槽位隐藏：工具自身隐藏保持不变。
        migrated.updateProfile(
            ToolbarCustomizationProfile(
                slots: migrated.profile(for: .screenshot).slots,
                hiddenTools: ["mosaic", "record"]
            ),
            for: .screenshot
        )
        migrated.setLegacyHiddenSlots(["undo"], for: .screenshot)
        let replaced = migrated.profile(for: .screenshot)
        #expect(replaced.hiddenTools.contains("undo"))
        #expect(!replaced.hiddenTools.contains("record"))
        #expect(replaced.hiddenTools.contains("mosaic"), "setLegacy 只动动作槽位，不动工具隐藏")

        // 合并只增不减。
        migrated.mergeLegacyHiddenSlots(["pin"], for: .screenshot)
        #expect(migrated.legacyHiddenSlots(for: .screenshot) == ["undo", "pin"])
    }
}

// MARK: - 工具栏布局接入

@MainActor
@Suite("工具栏自定义 · 布局排序、分割线与隐藏")
struct ToolbarCustomizationLayoutTests {

    @Test("自定义槽位顺序精确反映到主栏；separator 生成组间距（渲染器据此画分割线）")
    func customOrderAndSeparatorAffectBarLayout() {
        var layout = AnnotationToolbarLayout()
        layout.customizationProfile = ToolbarCustomizationProfile(
            slots: [.tool("arrow"), .separator, .tool("rectangle"), .tool("ellipse")],
            hiddenTools: ["pointer"]
        )
        let items = layout.layoutBar().items

        let arrow = items.first { $0.kind == .tool(.arrow) }
        let rectangle = items.first { $0.kind == .tool(.rectangle) }
        let ellipse = items.first { $0.kind == .tool(.ellipse) }
        #expect(arrow?.rect.minX == AnnotationToolbarLayout.firstBarItemX, "首个自定义工具必须贴起始位")
        #expect(rectangle != nil && ellipse != nil)
        if let arrow, let rectangle, let ellipse {
            #expect(
                rectangle.rect.minX - arrow.rect.maxX == AnnotationToolbarLayout.groupSpacing,
                "separator 必须把下一项之前的间距提升为 groupSpacing"
            )
            #expect(
                ellipse.rect.minX - rectangle.rect.maxX == AnnotationToolbarLayout.itemSpacing,
                "无分割线时维持常规条目间距"
            )
        }
        #expect(!items.contains { $0.kind == .tool(.pointer) }, "hiddenTools 中的工具绝不出现在主栏")
    }

    @Test("hiddenTools 可隐藏动作槽位（record / undo），旧 hiddenSlots 同时继续生效")
    func hiddenToolsHideActionSlotsAlongsideLegacySlots() {
        var layout = AnnotationToolbarLayout()
        layout.customizationProfile = ToolbarCustomizationProfile(
            slots: ToolbarCustomizationProfile.defaultProfile(
                for: AnnotationToolbarLayout.defaultToolSlotIdentifiers
            ).slots,
            hiddenTools: ["record"]
        )
        #expect(!layout.layoutBar().items.contains { $0.kind == .record })
        #expect(layout.layoutBar().items.contains { $0.kind == .longScreenshot })

        layout.hiddenSlots = ["longScreenshot", "undo"]
        let kinds = layout.layoutBar().items.map(\.kind)
        #expect(!kinds.contains(.longScreenshot))
        #expect(!kinds.contains(.undo))
        #expect(!kinds.contains(.redo), "隐藏撤销时重做一并隐藏，与既有语义一致")
    }

    @Test("自定义顺序会影响「更多工具」槽的位置，但次高频工具仍只占一个槽")
    func moreToolsSlotFollowsFirstSecondaryTool() {
        var layout = AnnotationToolbarLayout()
        layout.customizationProfile = ToolbarCustomizationProfile(
            slots: [.tool("line"), .tool("rectangle"), .tool("ellipse"), .tool("arrow")],
            hiddenTools: []
        )
        let kinds = layout.layoutBar().items.map(\.kind)
        // line 是次高频工具：更多工具槽出现在它所在的位置（最前），后续次高频不重复占位。
        #expect(kinds.first == .moreTools)
        #expect(kinds.filter { $0 == .moreTools }.count == 1)
        #expect(kinds.contains(.tool(.rectangle)))
    }
}

// MARK: - 工具初始默认属性

@MainActor
@Suite("工具栏自定义 · 工具初始默认属性")
struct ToolbarToolDefaultsApplicationTests {

    @Test("默认属性按工具落到对应样式槽，不串改其它工具")
    func mergedStyleAppliesPerTool() {
        let defaults = ToolbarToolDefaults(
            color: RGBAColor(r: 1, g: 0.2, b: 0.1, a: 1),
            lineWidth: 9.5,
            fontSize: 28,
            mosaicIntensity: 18,
            opacity: 0.7
        )

        let rectangle = EditorStyleStore.mergedStyle(.default, applying: defaults, for: .rectangle)
        #expect(rectangle.shapeColor.r == 1 && rectangle.shapeColor.g == 0.2)
        #expect(rectangle.shapeLineWidth == 9.5)
        #expect(rectangle.textFontSize == AnnotationStyle.default.textFontSize, "形状默认属性不得串改字号")

        let text = EditorStyleStore.mergedStyle(.default, applying: defaults, for: .text)
        #expect(text.textFontSize == 28, "字号必须落在最近档位")
        #expect(text.shapeLineWidth == AnnotationStyle.default.shapeLineWidth)

        let mosaic = EditorStyleStore.mergedStyle(.default, applying: defaults, for: .mosaic)
        #expect(mosaic.mosaicBlockSize == 18)
        #expect(mosaic.shapeLineWidth == AnnotationStyle.default.shapeLineWidth)

        let spotlight = EditorStyleStore.mergedStyle(.default, applying: defaults, for: .spotlight)
        #expect(spotlight.spotlightDimOpacity == 0.7)
    }

    @Test("非档位字号/强度回落到最近档位；高亮颜色强制半透明")
    func nonPresetValuesSnapAndHighlightStaysTranslucent() {
        let defaults = ToolbarToolDefaults(
            color: RGBAColor(r: 0.2, g: 0.9, b: 0.3, a: 1),
            fontSize: 33,
            mosaicIntensity: 17
        )
        let text = EditorStyleStore.mergedStyle(.default, applying: defaults, for: .text)
        #expect(text.textFontSize == 28, "33 离 28 差 5、离 40 差 7，必须回落到 28")

        let mosaic = EditorStyleStore.mergedStyle(.default, applying: defaults, for: .mosaic)
        #expect(AnnotationStyle.mosaicBlockSizes.contains(mosaic.mosaicBlockSize))
        #expect(mosaic.mosaicBlockSize == 18)

        let highlight = EditorStyleStore.mergedStyle(.default, applying: defaults, for: .highlight)
        #expect(highlight.highlightColor.a < 0.99, "不透明颜色必须降为半透明荧光色")
    }

    @Test("ToolbarCustomizationStore.applyToolDefaults 直接驱动编辑器样式")
    func storeAppliesDefaultsToEditor() {
        let suiteName = "com.anshot.tests.toolbar.apply.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = ToolbarCustomizationStore(defaults: defaults, notificationCenter: NotificationCenter())

        store.setToolDefaults(
            ToolbarToolDefaults(color: RGBAColor(r: 0, g: 0.5, b: 1, a: 1), lineWidth: 8),
            for: "rectangle"
        )

        let editor = AnnotationEditorState(
            selection: PixelRect(
                origin: PixelPoint(x: 0, y: 0),
                size: PixelSize(width: 100, height: 80)
            )
        )
        editor.style = .default

        #expect(store.applyToolDefaults(for: .rectangle, to: editor) == true)
        #expect(editor.style.shapeLineWidth == 8)
        #expect(editor.style.shapeColor.b == 1)
        #expect(store.applyToolDefaults(for: .text, to: editor) == false, "未配置的工具不应用")
    }
}
