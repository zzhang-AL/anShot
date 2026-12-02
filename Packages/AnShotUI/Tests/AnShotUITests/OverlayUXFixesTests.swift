//
//  OverlayUXFixesTests.swift
//  AnShotUITests
//
//  用户体验第一批修复（A 组：P0-1 / P0-2 / P1-4）的回归测试。
//
//  ── 这些测试锁住的三类「静默错误」────────────────────────────
//
//  1. 取色复制读取过期放大镜缓存：确认选区后放大镜停止跟随鼠标，
//     旧实现仍复用确认那一刻的采样，按 `C` / `⇧C` 复制到的是旧位置颜色。
//     这类缺陷不崩溃、不报错，用户只会觉得「取色不准」。
//
//  2. 文字输入框贴边钳制只移动预览控件、不回写草稿原点：预览被推回选区内，
//     回车提交仍按旧原点渲染，文字在右/下边缘被裁掉。
//
//  3. 快捷键文案手写漂移：`.moreTools` 把测量的 `D` 写成 `E`，
//     速查卡漏掉直线 / 曲线箭头 / 测量 / 放大镜；以及滚动编辑窗内
//     按 `?` 被模式一并封死、或窗体模式下按 `?` 翻转状态导致退出后延迟弹出。
//
//  ── 测试策略 ──────────────────────────────────────────────────
//
//  几何与取色规则尽量直接调用被测的纯逻辑入口（`copyColorSample`），
//  交互链路则用真实 `OverlayView` + 真实鼠标/键盘事件驱动，
//  与 `SelectionGestureExportTests` 使用同一套 Fixture 手法。
//

import AnShotCore
import AppKit
import Testing

@testable import AnShotUI

// MARK: - 辅助

private func makeRect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> PixelRect {
    PixelRect(
        origin: PixelPoint(x: x, y: y),
        size: PixelSize(width: width, height: height)
    )
}

/// 单色底图。
private func makeSolidBackdrop(width: Int, height: Int) -> CGImage {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
    ) else {
        fatalError("底图构造失败：\(width)x\(height)")
    }
    context.setFillColor(CGColor(srgbRed: 0.2, green: 0.3, blue: 0.4, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage() else {
        fatalError("底图填充失败：\(width)x\(height)")
    }
    return image
}

/// 左右两半分别为纯红 / 纯绿的底图。
///
/// 取色缓存是否被复用，最直接的判据就是「同一指针位置是否返回了另一半的颜色」。
private func makeTwoToneBackdrop(width: Int, height: Int) -> CGImage {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
    ) else {
        fatalError("双色底图构造失败：\(width)x\(height)")
    }
    let half = width / 2
    context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: half, height: height))
    context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
    context.fill(CGRect(x: half, y: 0, width: width - half, height: height))
    guard let image = context.makeImage() else {
        fatalError("双色底图填充失败：\(width)x\(height)")
    }
    return image
}

/// 视图 + 承载它的窗口 + 编辑器状态。
@MainActor
private struct Fixture {
    let window: NSWindow
    let view: OverlayView
    let editor: AnnotationEditorState

    init(
        logicalSize: CGSize = CGSize(width: 800, height: 600),
        scale: Int = 2,
        backdrop: CGImage? = nil,
        initialSelection: PixelRect? = nil
    ) {
        let frame = CGRect(origin: .zero, size: logicalSize)
        let panel = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let overlay = OverlayView(frame: frame, displayID: CGMainDisplayID())
        window = panel
        view = overlay
        panel.contentView = overlay

        overlay.backdrop = backdrop ?? makeSolidBackdrop(
            width: Int(logicalSize.width) * scale,
            height: Int(logicalSize.height) * scale
        )

        let state = AnnotationEditorState(selection: initialSelection)
        editor = state
        overlay.editorState = state
    }

    /// 投递一次鼠标移动（视图坐标，左上原点）。
    func sendMouseMoved(at viewPoint: CGPoint) {
        guard let event = NSEvent.mouseEvent(
            with: .mouseMoved,
            location: view.convert(viewPoint, to: nil),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        ) else {
            Issue.record("无法构造鼠标移动事件")
            return
        }
        view.mouseMoved(with: event)
    }

    /// 投递一次鼠标按下（视图坐标，左上原点）。
    func sendMouseDown(at viewPoint: CGPoint, clickCount: Int = 1) {
        guard let event = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: view.convert(viewPoint, to: nil),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: 1
        ) else {
            Issue.record("无法构造鼠标按下事件")
            return
        }
        view.mouseDown(with: event)
    }
}

/// `?` 按键事件（shift + `/`，keyCode 44）。
private func makeQuestionMarkEvent(windowNumber: Int) -> NSEvent? {
    NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: .shift,
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: windowNumber,
        context: nil,
        characters: "?",
        charactersIgnoringModifiers: "/",
        isARepeat: false,
        keyCode: 44
    )
}

// MARK: - P0-1 取色缓存失效

@MainActor
@Suite("覆盖层取色 · 过期放大镜采样不得复用")
struct OverlayColorSamplingTests {

    @Test("确认选区后指针移到新位置：取色返回新位置色值，而不是旧缓存")
    func colorCopyUsesFreshSampleAfterConfirm() throws {
        // 视图 100×50 逻辑点，底图 200×100 像素（scale = 2）：
        // 逻辑点 (20,20) → 像素 (40,40) 红色；逻辑点 (80,20) → 像素 (160,40) 绿色。
        let backdrop = makeTwoToneBackdrop(width: 200, height: 100)
        let fixture = Fixture(
            logicalSize: CGSize(width: 100, height: 50),
            backdrop: backdrop,
            initialSelection: makeRect(0, 0, 100, 100)
        )

        // 候选态：鼠标停在红色区域，放大镜采样并缓存红色。
        fixture.sendMouseMoved(at: CGPoint(x: 20, y: 20))
        #expect(
            fixture.view.colorTextUnderPointer(at: CGPoint(x: 20, y: 20), asRGB: false) == "#FF0000",
            "候选态应取到指针下的红色"
        )

        // 确认选区：放大镜转入非微调态并停止跟随鼠标。
        fixture.editor.confirmSelection()

        // 指针移到绿色区域。旧实现会继续复用红色缓存；
        // 修复后必须按当前指针位置实时采样。
        fixture.sendMouseMoved(at: CGPoint(x: 80, y: 20))
        #expect(
            fixture.view.colorTextUnderPointer(at: CGPoint(x: 80, y: 20), asRGB: false) == "#00FF00",
            "确认选区后移动指针，取色必须是新位置的绿色而不是旧缓存"
        )
        #expect(
            fixture.view.colorTextUnderPointer(at: CGPoint(x: 80, y: 20), asRGB: true) == "RGB(0, 255, 0)",
            "⇧C 的 RGB 文案同样必须取新位置"
        )
    }

    @Test("放大镜隐藏或缓存像素与指针不一致时，采样器一律丢弃缓存")
    func samplerDropsStaleCache() throws {
        let backdrop = makeTwoToneBackdrop(width: 200, height: 100)
        let redPoint = CGPoint(x: 20, y: 20)
        let greenPoint = CGPoint(x: 80, y: 20)
        let cached = try #require(
            OverlayLoupeSampler.sample(from: backdrop, at: redPoint, scaleFactor: 2),
            "红色区域应能采样"
        )
        #expect(cached.hexString == "#FF0000")

        // 1. 放大镜可见但指针已移动：缓存的像素与当前指针不一致 → 重新采样。
        let visibleMoved = OverlayView.copyColorSample(
            from: backdrop,
            at: greenPoint,
            scaleFactor: 2,
            isLoupeVisible: true,
            cachedSample: cached
        )
        #expect(visibleMoved?.hexString == "#00FF00", "缓存像素不匹配时必须实时采样")

        // 2. 放大镜已隐藏（确认选区后的常态）：不论缓存是否匹配都不复用。
        let hidden = OverlayView.copyColorSample(
            from: backdrop,
            at: greenPoint,
            scaleFactor: 2,
            isLoupeVisible: false,
            cachedSample: cached
        )
        #expect(hidden?.hexString == "#00FF00", "放大镜隐藏后不得复用缓存")

        // 3. 放大镜可见且指针仍在缓存像素上：允许复用，保住高频鼠标移动的优化。
        let reused = OverlayView.copyColorSample(
            from: backdrop,
            at: redPoint,
            scaleFactor: 2,
            isLoupeVisible: true,
            cachedSample: cached
        )
        #expect(reused?.pixelX == cached.pixelX && reused?.pixelY == cached.pixelY)
        #expect(reused?.hexString == "#FF0000")
    }
}

// MARK: - P0-2 文字输入框贴边钳制

@MainActor
@Suite("文字输入框贴边 · 预览与提交使用同一原点")
struct OverlayTextEditorClampTests {

    /// 进入文字工具并点击选区内的指定点，返回同步后的草稿。
    private func beginText(
        fixture: Fixture,
        logicalSelection: CGRect,
        clickPoint: CGPoint
    ) throws -> TextEditDraft {
        fixture.view.setSelection(logicalSelection)
        fixture.editor.commitSelection(
            CoordinateConversion.pixelRect(
                fromLogical: logicalSelection,
                scaleFactor: fixture.view.pixelsPerPoint
            )
        )
        fixture.editor.select(.text)
        fixture.sendMouseDown(at: clickPoint)
        return try #require(fixture.editor.textDraft, "文字工具点击选区内应进入输入态")
    }

    @Test("选区右边缘点击文字：草稿原点与折行宽度都收进选区，提交后不越界")
    func textDraftNearRightEdgeStaysInsideSelection() throws {
        let fixture = Fixture(initialSelection: nil)
        let logicalSelection = CGRect(x: 0, y: 100, width: 800, height: 300)
        // 距右边缘 40pt：避开 6pt 边线热区与 12pt 中点手柄，仍属于「贴右边缘」。
        let draft = try beginText(
            fixture: fixture,
            logicalSelection: logicalSelection,
            clickPoint: CGPoint(x: 760, y: 250)
        )

        let pixelSelection = makeRect(0, 200, 1600, 600)
        let maxWidth = try #require(draft.maxWidth, "输入框应写入自适应折行宽度")
        #expect(draft.topLeft.x >= pixelSelection.origin.x, "原点不得越出选区左边")
        #expect(
            draft.topLeft.x + maxWidth <= pixelSelection.origin.x + pixelSelection.size.width,
            "原点 + 折行宽度必须落在选区右边界内，实际 \(draft.topLeft.x) + \(maxWidth)"
        )
        #expect(
            draft.topLeft.x < 760 * 2,
            "贴右边缘时原点应被推回左侧（预览左移），实际 \(draft.topLeft.x)"
        )

        // 提交后按 CoreText 同一套排版求包围盒：不得越过选区。
        fixture.editor.updateTextDraft("贴边文字不会越界")
        #expect(fixture.editor.commitTextDraft(scaleFactor: fixture.view.pixelsPerPoint))
        let annotation = try #require(fixture.editor.annotations.last)
        let bounds = annotation.hitBoundingRect
        #expect(bounds.origin.x >= pixelSelection.origin.x - 0.5)
        #expect(bounds.origin.x + bounds.size.width <= pixelSelection.origin.x + pixelSelection.size.width + 0.5)
        #expect(bounds.origin.y >= pixelSelection.origin.y - 0.5)
        #expect(bounds.origin.y + bounds.size.height <= pixelSelection.origin.y + pixelSelection.size.height + 0.5)
    }

    @Test("窄选区（宽度 < 136pt）点击文字：输入宽度不撑破选区边界")
    func narrowSelectionTextWidthNeverExceedsBoundary() throws {
        let fixture = Fixture(initialSelection: nil)
        let logicalSelection = CGRect(x: 100, y: 100, width: 60, height: 80)
        let draft = try beginText(
            fixture: fixture,
            logicalSelection: logicalSelection,
            clickPoint: CGPoint(x: 150, y: 120)
        )

        let pixelSelection = makeRect(200, 200, 120, 160)
        let maxWidth = try #require(draft.maxWidth, "窄选区也必须写入折行宽度")
        #expect(maxWidth > 0, "折行宽度必须为正，实际 \(maxWidth)")
        #expect(maxWidth <= pixelSelection.size.width, "折行宽度不得超过选区宽度")
        #expect(draft.topLeft.x >= pixelSelection.origin.x, "原点不得越出选区左边")
        #expect(
            draft.topLeft.x + maxWidth <= pixelSelection.origin.x + pixelSelection.size.width,
            "原点 + 折行宽度必须落在窄选区右边界内，实际 \(draft.topLeft.x) + \(maxWidth)"
        )

        // 提交一个能在窄宽度内单行排完的字符，包围盒同样不得越界。
        fixture.editor.updateTextDraft("窄")
        #expect(fixture.editor.commitTextDraft(scaleFactor: fixture.view.pixelsPerPoint))
        let annotation = try #require(fixture.editor.annotations.last)
        let bounds = annotation.hitBoundingRect
        #expect(bounds.origin.x + bounds.size.width <= pixelSelection.origin.x + pixelSelection.size.width + 0.5)
        #expect(bounds.origin.y + bounds.size.height <= pixelSelection.origin.y + pixelSelection.size.height + 0.5)
    }

    @Test("贴选区底边缘点击并多行输入：输入框自动向上让位，提交后底部不越界裁切")
    func bottomEdgeMultilineTextClampsUpwardWithoutClipping() throws {
        let fixture = Fixture(initialSelection: nil)
        let logicalSelection = CGRect(x: 80, y: 80, width: 320, height: 200)
        // 距选区底边缘仅 16pt 点击
        _ = try beginText(
            fixture: fixture,
            logicalSelection: logicalSelection,
            clickPoint: CGPoint(x: 140, y: 264)
        )
        fixture.editor.updateTextDraft("第一行文字\n第二行文字")
        // 再次布局同步多行高度
        fixture.view.layoutSubtreeIfNeeded()
        let draft = try #require(fixture.editor.textDraft)

        let pixelSelection = makeRect(160, 160, 640, 400)
        #expect(draft.topLeft.y >= pixelSelection.origin.y, "上推后原点不得越过选区顶边")
        #expect(draft.topLeft.y < 264 * 2, "贴底点击后原点应自动向上让出高度，实际 \(draft.topLeft.y)")

        #expect(fixture.editor.commitTextDraft(scaleFactor: fixture.view.pixelsPerPoint))
        let annotation = try #require(fixture.editor.annotations.last)
        let bounds = annotation.hitBoundingRect
        #expect(
            bounds.origin.y + bounds.size.height <= pixelSelection.origin.y + pixelSelection.size.height + 2.0,
            "多行文字提交后底部不得超出选区下边界，实际 \(bounds.origin.y + bounds.size.height) / \(pixelSelection.origin.y + pixelSelection.size.height)"
        )
    }
}

// MARK: - P1-4 快捷键文案与速查卡可用性

@MainActor
@Suite("快捷键速查 · 工具键位与 AnnotationTool 单源一致")
struct OverlayShortcutConsistencyTests {

    @Test("更多工具提示不再把测量 D 写成 E，且与 keyCharacter 单源一致")
    func moreToolsTooltipUsesKeyCharacters() {
        let spec = AnnotationToolbarView.tooltipSpec(for: .moreTools)
        let expected = [AnnotationTool.line, .curvedArrow, .measure, .magnifier]
            .map { String($0.keyCharacter).uppercased() }
            .joined(separator: " / ")
        #expect(spec.shortcut == expected, "提示键位必须与工具自身 keyCharacter 完全一致")
        #expect(spec.shortcut?.contains("D") == true, "测量的 D 必须在列")
        #expect(spec.shortcut?.contains("E") == false, "不存在 E 键位，不得出现")
    }

    @Test("速查卡工具行覆盖全部带 keyCharacter 的工具", arguments: [false, true])
    func cheatSheetToolRowCoversAllTools(isEnglish: Bool) throws {
        let sections = OverlayShortcutHUD.cheatSheetSections(isEnglish: isEnglish)
        let label = isEnglish ? "Switch annotation tools" : "快速切换标注工具"
        let row = try #require(
            sections.flatMap(\.items).first(where: { $0.label == label }),
            "速查卡应包含工具切换行"
        )
        let tokens = Set(row.key.split(separator: " ").map { String($0) })
        let expected = Set(AnnotationTool.allCases.map { String($0.keyCharacter).uppercased() })
        #expect(tokens == expected, "速查卡必须列出全部工具键位，实际 \(tokens.sorted())")
        #expect(tokens.contains("D"), "测量的 D 必须在列")
        #expect(!tokens.contains("E"), "不存在 E 键位，不得出现")
    }

    @Test("速查卡包含智能识别修饰键说明（中英同步）", arguments: [false, true])
    func cheatSheetMentionsDetectionModifiers(isEnglish: Bool) {
        let items = OverlayShortcutHUD.cheatSheetSections(isEnglish: isEnglish).flatMap(\.items)
        let expected = isEnglish ? "⇧ Window · ⌘ App · ⌥ Off" : "⇧ 窗口 · ⌘ 应用 · ⌥ 关闭识别"
        #expect(items.contains(where: { $0.label == expected }), "速查卡应说明 ⇧/⌘/⌥ 对自动识别的作用")
    }
}

@MainActor
@Suite("速查卡模式抑制 · 只封该封的")
struct OverlayShortcutSuppressionTests {

    @Test("窗体选择与录屏准备态按 ? 不翻转可见状态，退出后也不延迟弹出")
    func questionMarkIgnoredInSuppressingModes() throws {
        let fixture = Fixture(initialSelection: nil)
        let question = try #require(makeQuestionMarkEvent(windowNumber: fixture.window.windowNumber))

        fixture.view.isWindowPickerMode = true
        fixture.view.keyDown(with: question)
        fixture.view.keyDown(with: question)
        #expect(
            !fixture.view.isShortcutCheatSheetVisible,
            "窗体选择态按 ? 不得翻转速查卡状态（连按两次也不应抵消）"
        )
        fixture.view.isWindowPickerMode = false
        #expect(
            !fixture.view.isShortcutCheatSheetVisible,
            "退出窗体选择后不得突然弹出速查卡"
        )

        fixture.view.isRecordSetupActive = true
        fixture.view.keyDown(with: question)
        #expect(!fixture.view.isShortcutCheatSheetVisible, "录屏准备态按 ? 不得打开速查卡")
        fixture.view.isRecordSetupActive = false
        #expect(!fixture.view.isShortcutCheatSheetVisible, "退出录屏准备后不得延迟弹出")
    }

    @Test("滚动编辑窗口按 ? 可展开速查卡，但常驻微胶囊保持隐藏")
    func scrollEditorAllowsCheatSheetWhilePillStaysHidden() throws {
        let window = OverlayWindow(
            imageFrame: NSRect(x: 0, y: 0, width: 480, height: 320),
            displayID: 0
        )
        let view = window.overlayView
        view.backdrop = makeSolidBackdrop(width: 960, height: 640)
        let editor = AnnotationEditorState(selection: makeRect(20, 20, 400, 240))
        view.editorState = editor
        editor.confirmSelection()
        view.setSelection(CGRect(x: 10, y: 10, width: 200, height: 120))

        // 前提：滚动编辑窗恒隐藏常驻微胶囊（左下角是滚动内容，不是画布）。
        #expect(
            OverlayShortcutHUD.pillRect(for: view.shortcutHUDState()) == nil,
            "滚动编辑窗不应绘制常驻微胶囊"
        )

        let question = try #require(makeQuestionMarkEvent(windowNumber: window.windowNumber))
        view.keyDown(with: question)
        #expect(view.isShortcutCheatSheetVisible, "滚动编辑窗内按 ? 应能正常打开速查卡")

        let state = view.shortcutHUDState()
        let sheet = try #require(
            OverlayShortcutHUD.cheatSheetGeometry(for: state),
            "速查卡展开后应给出绘制几何"
        )
        #expect(
            state.viewBounds.contains(sheet.cardRect),
            "速查卡必须落在滚动视口的可见区域内，实际 \(sheet.cardRect) / \(state.viewBounds)"
        )
        #expect(
            OverlayShortcutHUD.pillRect(for: state) == nil,
            "展开速查卡也不应把常驻微胶囊带回来"
        )
    }
}
