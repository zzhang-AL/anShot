//
//  OverlayHardwareLayerTests.swift
//  AnShotUITests
//
//  P0「覆盖层底图硬件分层」的验收测试。
//
//  ── 测的是哪几件事 ───────────────────────────────────────────
//
//  1. 底图只写进底层硬件视图的 `CALayer.contents`，并随 `backdrop` 同步；
//  2. `releaseBackdropMemory()` 当场清空硬件层纹理与合成缓存；
//  3. 屏上交互重绘走画布层，**不再**用 CPU 重画整屏底图（计数为 0）；
//  4. 离屏 `draw(_:)` / `cacheDisplay` 自动回退到完整合成，底图不丢失；
//  5. 独立图片编辑窗的 `NSScrollView` 里，底图层与画布层严格跟随文档几何；
//  6. 悬停手柄这类轻量状态只失效手柄附近的小块脏区；
//  7. 选区尺寸合成缓存只在含像素读回标注时生成，选区一变立即释放。
//

import AnShotCore
import AppKit
import Testing

@testable import AnShotUI

// MARK: - 辅助

/// 纯色底图（像素尺寸与视图逻辑点比例由调用方决定）。
private func makeSolidImage(width: Int, height: Int, color: CGColor) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("无法创建测试位图上下文")
    }
    context.setFillColor(color)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage() else {
        fatalError("无法生成测试底图")
    }
    return image
}

/// 上半红、下半绿的双色图（图像坐标系：上半 = CG 的 y 高侧）。
private func makeTwoToneImage(width: Int, height: Int) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("无法创建双色位图上下文")
    }
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: CGFloat(height) / 2, width: CGFloat(width), height: CGFloat(height) / 2))
    context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height) / 2))
    guard let image = context.makeImage() else {
        fatalError("无法生成双色底图")
    }
    return image
}

/// 在位图里执行一次离屏绘制（等价于诊断里的直接 `draw` 路径）。
///
/// 用 1:1 像素比例：手动调用 `draw(_:)` 时拿到的 CGContext 没有视图的
/// 翻转 CTM，按 2x 建位图只会把内容画进左下象限，断言坐标会失真。
/// 这里只验证「有没有画出底图」，方向由硬件层方向测试单独覆盖。
@MainActor
private func renderOffscreen(_ view: NSView) -> NSBitmapImageRep? {
    let pixelWidth = max(1, Int(view.bounds.width))
    let pixelHeight = max(1, Int(view.bounds.height))
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelWidth,
        pixelsHigh: pixelHeight,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let graphicsContext = NSGraphicsContext(bitmapImageRep: rep) else {
        return nil
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphicsContext
    view.draw(view.bounds)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

/// 视图 + 窗口 + 编辑器的最小夹具（不显示窗口，避免测试期间闪屏）。
@MainActor
private final class Fixture {
    let window: NSWindow
    let view: OverlayView
    let editor: AnnotationEditorState

    init(
        logicalSize: CGSize = CGSize(width: 400, height: 300),
        scale: Int = 2,
        selection: CGRect? = nil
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

        let pixelSelection = selection.map {
            CoordinateConversion.pixelRect(fromLogical: $0, scaleFactor: CGFloat(scale))
        } ?? PixelRect(
            origin: PixelPoint(x: 0, y: 0),
            size: PixelSize(width: Double(logicalSize.width) * Double(scale), height: Double(logicalSize.height) * Double(scale))
        )
        let state = AnnotationEditorState(selection: pixelSelection)
        state.confirmSelection()
        editor = state
        overlay.editorState = state
        overlay.backdrop = makeSolidImage(
            width: Int(logicalSize.width) * scale,
            height: Int(logicalSize.height) * scale,
            color: CGColor(red: 0.12, green: 0.32, blue: 0.62, alpha: 1)
        )
        if let selection {
            overlay.setSelection(selection)
        }
    }

    /// 投递一次真实鼠标移动（视图坐标，左上原点）。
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

    /// 以「屏上重绘」语义把交互画布渲染到位图里（测试拿不到真实屏幕上下文）。
    @discardableResult
    func renderCanvas() -> NSBitmapImageRep? {
        view.simulatesOnscreenRedrawForTesting = true
        defer { view.simulatesOnscreenRedrawForTesting = false }
        let canvas = view.canvasViewForTesting
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(canvas.bounds.width)),
            pixelsHigh: max(1, Int(canvas.bounds.height)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let graphicsContext = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        canvas.draw(canvas.bounds)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
}

// MARK: - 用例

@Suite("覆盖层底图硬件分层", .serialized)
@MainActor
struct OverlayHardwareLayerTests {

    @Test("底图同步到硬件层：contents / 铺满方式 / 释放后归零")
    func hardwareBackdropSynchronizesWithBackdrop() throws {
        _ = NSApplication.shared
        let fixture = Fixture()
        let view = fixture.view
        let expectedScale: CGFloat = view.window?.backingScaleFactor ?? view.scaleFactor
        let pixelWidth = max(1, Int((view.bounds.width * expectedScale).rounded()))
        let pixelHeight = max(1, Int((view.bounds.height * expectedScale).rounded()))
        let first = makeSolidImage(
            width: pixelWidth,
            height: pixelHeight,
            color: CGColor(red: 1, green: 0, blue: 0, alpha: 1)
        )
        view.backdrop = first

        // 硬件路径必须已激活，且两层与覆盖层严格同尺寸。
        #expect(view.isHardwareBackdropActiveForTesting)
        #expect(view.backdropViewForTesting.frame == view.bounds)
        #expect(view.canvasViewForTesting.frame == view.bounds)
        #expect(view.backdropViewForTesting.superview === view)
        #expect(view.canvasViewForTesting.superview === view)

        let layer = try #require(view.backdropViewForTesting.layer)
        let contents: Any = try #require(layer.contents)
        let contentsObject = contents as AnyObject
        let keptIdentity: Bool = contentsObject === first
        #expect(keptIdentity, "底图必须原样交给 layer.contents，而不是拷贝或重绘")
        #expect(layer.contentsGravity == .resize)
        // 1:1 像素映射时关闭插值，避免 Retina 与非 Retina 下发虚。
        let magnify: CALayerContentsFilter = layer.magnificationFilter
        let minify: CALayerContentsFilter = layer.minificationFilter
        #expect(magnify == .nearest)
        #expect(minify == .nearest)
        let scaleMatches: Bool = abs(layer.contentsScale - expectedScale) < 0.001
        #expect(scaleMatches)

        // 换图：层内容同步替换。
        let second = makeSolidImage(
            width: pixelWidth,
            height: pixelHeight,
            color: CGColor(red: 0, green: 1, blue: 0, alpha: 1)
        )
        view.backdrop = second
        let secondContents: Any = try #require(view.backdropViewForTesting.layer?.contents)
        let replacedIdentity: Bool = (secondContents as AnyObject) === second
        #expect(replacedIdentity)
        #expect(!view.hasComposedCacheForTesting)

        // 释放：硬件纹理、底图引用、合成缓存一并归零。
        view.releaseBackdropMemory()
        #expect(view.backdrop == nil)
        #expect(view.backdropViewForTesting.layer?.contents == nil)
        #expect(!view.isHardwareBackdropActiveForTesting)
        #expect(!view.hasComposedCacheForTesting)
    }

    @Test("硬件层 contents 方向正确：翻转子视图会让 CGImage 上下颠倒，底图层必须保持非翻转")
    func hardwareLayerContentsRenderUpright() throws {
        _ = NSApplication.shared
        let fixture = Fixture(logicalSize: CGSize(width: 200, height: 100))
        let view = fixture.view
        view.backdrop = makeTwoToneImage(width: 400, height: 200)

        let layer = try #require(view.backdropViewForTesting.layer)
        // 方向取决于 `contentsAreFlipped()`：AppKit 会为翻转父视图下的子层
        // 补偿 `isGeometryFlipped`，但只有 contents 层被翻转时图片才会上下颠倒。
        #expect(!layer.contentsAreFlipped())

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: 400,
            height: 200,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.scaleBy(x: 2, y: 2)
        layer.render(in: context)
        let rendered = try #require(context.makeImage())
        let rep = NSBitmapImageRep(cgImage: rendered)

        // NSBitmapImageRep 的 y=0 是图像顶部：顶部应为红色（源图上半），底部为绿色。
        let top = try #require(rep.colorAt(x: 200, y: 10)?.usingColorSpace(.deviceRGB))
        let bottom = try #require(rep.colorAt(x: 200, y: 190)?.usingColorSpace(.deviceRGB))
        #expect(top.redComponent > 0.9 && top.greenComponent < 0.2, "底图上半必须仍是上半")
        #expect(bottom.greenComponent > 0.9 && bottom.redComponent < 0.2, "底图下半必须仍是下半")
    }

    @Test("屏上交互重绘不重画底图：画布只画遮罩，CPU 回退计数保持 0")
    func onscreenRedrawDoesNotRasterizeBackdrop() throws {
        _ = NSApplication.shared
        let selection = CGRect(x: 150, y: 110, width: 100, height: 100)
        let fixture = Fixture(selection: selection)
        let view = fixture.view

        // 屏上路径：父视图 draw 直接跳过（底图/交互都不由它承担）。
        view.simulatesOnscreenRedrawForTesting = true
        let parentRep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 400,
                pixelsHigh: 300,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        let parentContext = try #require(NSGraphicsContext(bitmapImageRep: parentRep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = parentContext
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        view.simulatesOnscreenRedrawForTesting = false

        #expect(
            view.backdropCPUFallbackDrawCountForTesting == 0,
            "屏上重绘绝不能走 drawBackdrop：底图应由硬件层承担"
        )
        let center = try #require(parentRep.colorAt(x: 200, y: 150)?.usingColorSpace(.deviceRGB))
        #expect(center.alphaComponent < 0.01, "屏上父视图 draw 不应画出任何底图像素")

        // 交互画布：遮罩正常压暗选区外，选区内保持通透。
        // 采样点避开左下角的快捷键微胶囊（它常驻于该角）。
        let canvasRep = try #require(fixture.renderCanvas())
        #expect(view.canvasRenderCountForTesting > 0)
        let outside = try #require(canvasRep.colorAt(x: 380, y: 20)?.usingColorSpace(.deviceRGB))
        let inside = try #require(canvasRep.colorAt(x: 200, y: 150)?.usingColorSpace(.deviceRGB))
        #expect(abs(outside.alphaComponent - 0.45) < 0.03, "选区外应由遮罩压暗（0.45）")
        #expect(inside.alphaComponent < 0.01, "选区内不应被遮罩覆盖")
        #expect(view.backdropCPUFallbackDrawCountForTesting == 0)
    }

    @Test("离屏绘制自动回退：draw / cacheDisplay 都完整画出底图")
    func offscreenRenderingFallsBackToBackdrop() throws {
        _ = NSApplication.shared
        let fixture = Fixture()
        let view = fixture.view

        // ① 直接离屏 draw（位图目标）
        let rep = try #require(renderOffscreen(view))
        #expect(view.backdropCPUFallbackDrawCountForTesting == 1)
        let center = try #require(rep.colorAt(x: 200, y: 150)?.usingColorSpace(.deviceRGB))
        #expect(center.redComponent > 0.05 && center.redComponent < 0.2, "离屏绘制必须包含底图")
        #expect(center.blueComponent > 0.5)

        // ② cacheDisplay：AppKit 的位图上下文仍报告 drawing-to-screen，
        //    必须靠显式缓存标记回退，否则底图会从诊断截图里消失。
        let cacheRep = try #require(
            view.bitmapImageRepForCachingDisplay(in: view.bounds)
        )
        view.cacheDisplay(in: view.bounds, to: cacheRep)
        let cached = try #require(
            cacheRep.colorAt(x: cacheRep.pixelsWide / 2, y: cacheRep.pixelsHigh / 2)?
                .usingColorSpace(.deviceRGB)
        )
        // 缓存截图会经窗口色彩配置（P3）转换，分量绝对值会有偏移；
        // 这里验证「不透明且蓝>绿>红」的底色存在，就足以证明底图没有被漏画。
        let cachedLooksLikeBackdrop = cached.alphaComponent > 0.9
            && cached.blueComponent > 0.4
            && cached.blueComponent > cached.greenComponent
            && cached.greenComponent > cached.redComponent
        #expect(cachedLooksLikeBackdrop, "cacheDisplay 必须包含底图")
        #expect(view.backdropCPUFallbackDrawCountForTesting >= 2)
    }

    @Test("图片编辑 NSScrollView 模式下底图与画布跟随文档几何，滚动时不错位")
    func scrollEditorKeepsBackdropAlignedWithCanvas() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main ?? NSScreen.screens.first,
              let displayID = screen.displayID else {
            // 无可用显示器时跳过（CI 无头环境）。
            return
        }
        let canvasSize = CGSize(width: 400, height: 2000)
        let windowFrame = CGRect(x: 40, y: 40, width: 400, height: 300)
        let window = OverlayWindow(
            imageFrame: windowFrame,
            canvasSize: canvasSize,
            displayID: displayID
        )
        let view = window.overlayView
        view.backdrop = makeSolidImage(width: 800, height: 4000, color: CGColor(red: 0.2, green: 0.5, blue: 0.3, alpha: 1))

        // 文档视图身份不变：滚动编辑窗仍直接承载 OverlayView。
        let scrollView = try #require(window.contentView as? NSScrollView)
        #expect(scrollView.documentView === view)
        #expect(view.enclosingScrollView === scrollView)
        #expect(view.bounds.size == canvasSize)

        // 两层与画布严格同尺寸、同原点。
        #expect(view.backdropViewForTesting.frame == view.bounds)
        #expect(view.canvasViewForTesting.frame == view.bounds)
        #expect(view.backdropViewForTesting.superview === view)
        #expect(view.canvasViewForTesting.superview === view)
        #expect(view.isHardwareBackdropActiveForTesting)
        #expect(view.backdropViewForTesting.layer?.contents != nil)

        // 滚动后底图层仍贴在文档原点：它跟随画布一起滚动，而不是固定在视口上。
        let clipView = scrollView.contentView
        view.scroll(NSPoint(x: 0, y: 600))
        #expect(clipView.bounds.origin.y == 600, "超长画布应能按文档坐标滚动")
        #expect(view.backdropViewForTesting.frame == view.bounds)
        #expect(view.canvasViewForTesting.frame == view.bounds)
        #expect(view.backdropViewForTesting.frame.origin == .zero)
    }

    @Test("悬停手柄只失效手柄附近的小脏区，其余画面不重绘")
    func hoveringHandleInvalidatesLocalRectOnly() throws {
        _ = NSApplication.shared
        let selection = CGRect(x: 100, y: 80, width: 200, height: 140)
        let fixture = Fixture(selection: selection)
        let view = fixture.view
        // 工具栏会挡住手柄检测：本用例只验证画布脏区，先收起工具栏。
        view.hidesToolbarForIntent = true

        // 先完成一次整画布绘制，局部失效的前提才成立。
        _ = try #require(fixture.renderCanvas())
        let canvas = view.canvasViewForTesting
        canvas.resetInvalidationTrackingForTesting()

        let effectiveSelection = try #require(view.effectiveSelection)
        let items = SelectionHandleLayout.items(
            for: effectiveSelection,
            viewBounds: view.bounds,
            displayID: view.displayID
        )
        let topLeft = try #require(items.first { $0.handle == .topLeft })

        fixture.sendMouseMoved(at: topLeft.center)

        let dirtyRect = try #require(canvas.lastInvalidationRectForTesting)
        #expect(dirtyRect.contains(topLeft.center), "脏区必须覆盖被悬停的手柄")
        #expect(dirtyRect.width < view.bounds.width / 2, "悬停手柄不得退化成整屏重绘")
        #expect(dirtyRect.height < view.bounds.height, "悬停手柄不得退化成整屏重绘")
    }

    @Test("合成缓存只为像素读回标注生成，选区变化与释放会话时立即销毁")
    func composedCacheOnlyExistsForPixelAnnotations() throws {
        _ = NSApplication.shared
        let selection = CGRect(x: 100, y: 80, width: 200, height: 140)
        let fixture = Fixture(selection: selection)
        let view = fixture.view
        let editor = fixture.editor

        // ① 纯矢量标注：直接矢量绘制，零选区尺寸位图。
        editor.select(.rectangle)
        editor.beginDraft(at: PixelPoint(x: 240, y: 200))
        editor.updateDraft(to: PixelPoint(x: 320, y: 260))
        #expect(editor.commitDraft())
        _ = try #require(renderOffscreen(view))
        #expect(!view.hasComposedCacheForTesting, "纯矢量标注不应生成整张选区位图")
        #expect(view.backdropCPUFallbackDrawCountForTesting == 1)

        // ② 加入马赛克（像素读回）：此时才需要合成缓存。
        editor.select(.mosaic)
        editor.beginDraft(at: PixelPoint(x: 250, y: 210))
        editor.updateDraft(to: PixelPoint(x: 330, y: 270))
        #expect(editor.commitDraft())
        _ = try #require(renderOffscreen(view))
        #expect(view.hasComposedCacheForTesting, "马赛克必须走像素合成并缓存")

        // ③ 选区一变：缓存立即归还，不等下一次绘制。
        view.setSelection(CGRect(x: 60, y: 50, width: 180, height: 150))
        #expect(!view.hasComposedCacheForTesting, "选区变化后旧合成缓存必须立即释放")

        // ④ 会话释放：底图与缓存都不残留。
        _ = try #require(renderOffscreen(view))
        view.releaseBackdropMemory()
        #expect(!view.hasComposedCacheForTesting)
        #expect(view.backdropViewForTesting.layer?.contents == nil)
    }
}
