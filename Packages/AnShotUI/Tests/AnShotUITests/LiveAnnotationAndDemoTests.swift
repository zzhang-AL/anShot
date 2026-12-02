//
//  LiveAnnotationAndDemoTests.swift
//  AnShotUITests
//
//  P2 实时桌面标注 / 演示白板（Wave 3 · Agent 10）行为测试。
//
//  ── 覆盖范围 ─────────────────────────────────────────────────
//
//  1. 6 种工具都能画出真实可见的像素（含激光笔三层发光核）；
//  2. 撤销 / 重做 / 清屏的无限历史语义，以及「新笔迹截断重做」；
//  3. 激光笔 1.2 秒渐隐归零后自动注销 60fps Timer（静止 0% CPU 契约）；
//  4. 鼠标穿透翻转画布窗口 `ignoresMouseEvents`，控制栏永远可点，
//     画布 `.readOnly`（可录制）而控制栏 `.none`（录像排除）；
//  5. 演示白板 4 种背景、不透明度夹取、多图导入与翻页边界；
//  6. `init()` 零窗口、`start` → `discard` 后 weak 归零且 `onClose` 只触发一次。
//

import AppKit
import CoreGraphics
import Foundation
import Testing

@testable import AnShotUI

@Suite("实时标注与演示白板", .serialized)
@MainActor
struct LiveAnnotationAndDemoTests {

    // MARK: - 六种工具

    @Test("六种工具都能绘出可见笔迹，激光笔不进入撤销历史")
    func allToolsRenderVisibleInk() throws {
        _ = NSApplication.shared
        let tools: [LiveAnnotationTool] = [.laser, .pen, .highlighter, .rectangle, .ellipse, .arrow]

        for tool in tools {
            let canvas = LiveAnnotationCanvasView(frame: CGRect(x: 0, y: 0, width: 240, height: 160))
            defer { canvas.resetAllContent() }
            canvas.boardBackground = tool == .laser ? .darkStage : .whiteboard
            canvas.color = .red
            canvas.lineWidth = .medium
            canvas.tool = tool

            canvas.beginStroke(at: CGPoint(x: 40, y: 40))
            canvas.appendStrokePoint(CGPoint(x: 90, y: 100))
            canvas.appendStrokePoint(CGPoint(x: 180, y: 60))
            canvas.endStroke()

            if tool == .laser {
                #expect(canvas.strokes.isEmpty, "激光笔只存在于渐隐层，不应写进撤销历史")
                #expect(!canvas.canUndo)
                #expect(canvas.laserSampleCountForTesting > 0, "激光笔必须留下采样点")
                #expect(canvas.isLaserFadeTimerActiveForTesting, "有活跃轨迹时必须有渐隐驱动")
            } else {
                #expect(canvas.strokes.count == 1, "\(tool.displayName) 松手后应提交一条笔迹")
                #expect(canvas.strokes.last?.tool == tool)
                #expect(canvas.strokes.last?.color == .red)
                #expect(canvas.strokes.last?.lineWidth == LiveAnnotationLineWidth.medium.points)
                #expect(canvas.canUndo)
            }

            let rep = try renderedBitmap(of: canvas)
            if tool == .laser {
                let hasLaserGlow = containsPixel(in: rep) { color in
                    color.redComponent > 0.55 && color.redComponent - color.greenComponent > 0.15
                }
                #expect(hasLaserGlow, "激光笔必须画出红色发光核")
            } else {
                let hasRedInk = containsPixel(in: rep) { color in
                    color.redComponent > 0.85
                        && color.greenComponent < 0.85
                        && color.redComponent - color.greenComponent > 0.12
                }
                #expect(hasRedInk, "\(tool.displayName) 必须画出可见的红色笔迹")
            }
        }
    }

    // MARK: - 撤销 / 重做 / 清屏

    @Test("撤销与重做：历史可无限回退，新笔迹截断重做")
    func undoRedoAndClear() {
        let canvas = makeCanvas()
        drawPenStrokes(on: canvas, count: 2)
        #expect(canvas.strokes.count == 2)
        #expect(canvas.canUndo)
        #expect(!canvas.canRedo)

        #expect(canvas.undo())
        #expect(canvas.strokes.count == 1)
        #expect(canvas.canRedo)
        #expect(canvas.undo())
        #expect(canvas.strokes.isEmpty)
        #expect(!canvas.canUndo)
        #expect(!canvas.undo(), "空历史撤销应安全返回 false")

        #expect(canvas.redo())
        #expect(canvas.strokes.count == 1)
        #expect(canvas.redo())
        #expect(canvas.strokes.count == 2)
        #expect(!canvas.redo(), "末端重做应安全返回 false")

        // 撤销后再画新笔迹，重做栈必须被截断。
        #expect(canvas.undo())
        drawPenStrokes(on: canvas, count: 1)
        #expect(canvas.strokes.count == 2)
        #expect(!canvas.canRedo)

        // 清屏也是一步可撤销的历史。
        #expect(canvas.clear())
        #expect(canvas.strokes.isEmpty)
        #expect(canvas.canUndo)
        #expect(!canvas.clear(), "已空的画布再次清屏无需制造历史")
        #expect(canvas.undo())
        #expect(canvas.strokes.count == 2, "撤销清屏必须恢复全部笔迹")
    }

    // MARK: - 激光渐隐

    @Test("激光笔 1.2 秒渐隐归零后自动注销 Timer")
    func laserFadesAndStopsTimer() {
        let canvas = makeCanvas()
        canvas.tool = .laser
        canvas.beginStroke(at: CGPoint(x: 30, y: 30))
        canvas.appendStrokePoint(CGPoint(x: 120, y: 110))
        canvas.endStroke()

        #expect(canvas.laserSampleCountForTesting > 0)
        #expect(canvas.isLaserFadeTimerActiveForTesting)
        #expect(canvas.strokes.isEmpty)

        // 半程：轨迹仍在，Timer 必须继续驱动重绘。
        canvas.advanceLaserFade(by: 0.4)
        #expect(canvas.laserSampleCountForTesting > 0)
        #expect(canvas.isLaserFadeTimerActiveForTesting)

        // 跨过 1.2 秒：轨迹归零，Timer 必须立刻注销。
        canvas.advanceLaserFade(by: 0.9)
        #expect(canvas.laserSampleCountForTesting == 0)
        #expect(!canvas.isLaserFadeTimerActiveForTesting, "静止态不得保留 60fps Timer")

        // 继续画新轨迹会重新启动驱动。
        canvas.beginStroke(at: CGPoint(x: 60, y: 60))
        canvas.endStroke()
        #expect(canvas.isLaserFadeTimerActiveForTesting)
        canvas.advanceLaserFade(by: LiveAnnotationCanvasView.laserFadeDuration)
        #expect(!canvas.isLaserFadeTimerActiveForTesting)
    }

    // MARK: - 鼠标穿透与窗口职责

    @Test("鼠标穿透：画布忽略事件、控制栏始终可点、共享类型正确")
    func clickThroughTogglesWindowBehaviour() throws {
        _ = NSApplication.shared
        let controller = LiveAnnotationOverlayController()
        defer { controller.discard() }

        let overlayRect = CGRect(x: 20, y: 20, width: 160, height: 100)
        controller.start(mode: .recordingOverlay(rect: overlayRect, screen: nil))

        #expect(controller.isPresenting)
        #expect(!controller.isClickThrough)

        let canvasPanel = try #require(controller.canvasPanelForTesting)
        let controlBar = try #require(controller.controlBarPanelForTesting)
        let canvas = try #require(controller.canvasViewForTesting)

        #expect(canvas.boardBackground == .transparent, "边录边标注默认是透明叠加")
        #expect(abs(canvasPanel.frame.width - overlayRect.width) < 1)
        #expect(abs(canvasPanel.frame.height - overlayRect.height) < 1)

        // 画布允许被录制；控制栏永远不进录像。
        #expect(canvasPanel.sharingType == .readOnly)
        #expect(controlBar.sharingType == .none)
        #expect(!canvasPanel.ignoresMouseEvents)
        #expect(!controlBar.ignoresMouseEvents)
        #expect(controlBar.frame.width > 300, "控制胶囊必须按工具数量自适应展开")
        #expect(abs(controlBar.frame.height - 40) < 0.5)
        if controlBar.windowNumber > 0 {
            #expect(controller.controlBarWindowID == CGWindowID(controlBar.windowNumber))
        }

        // 进入穿透态。
        controller.toggleClickThrough()
        #expect(controller.isClickThrough)
        #expect(canvasPanel.ignoresMouseEvents, "穿透态画布必须放行鼠标")
        #expect(!controlBar.ignoresMouseEvents, "控制栏永远保持可点击")
        #expect(controller.hasActiveGlobalKeyMonitorForTesting, "穿透态需要全局反引号监听")
        #expect(canvasPanel.sharingType == .readOnly, "穿透不影响录制可见性")
        #expect(controlBar.sharingType == .none)

        // 切回标注态。
        controller.toggleClickThrough()
        #expect(!controller.isClickThrough)
        #expect(!canvasPanel.ignoresMouseEvents)
        #expect(!controller.hasActiveGlobalKeyMonitorForTesting, "退出穿透必须注销全局监听")
    }

    // MARK: - 演示白板背景与翻页

    @Test("演示白板：4 种背景、不透明度夹取、多图翻页边界")
    func demoBoardBackgroundsAndPaging() throws {
        _ = NSApplication.shared
        let controller = LiveAnnotationOverlayController()
        defer { controller.discard() }
        controller.start(mode: .demoWhiteboard)

        let canvas = try #require(controller.canvasViewForTesting)
        #expect(controller.isPresenting)
        #expect(controller.modeForTesting == .demoWhiteboard)
        #expect(controller.hasBoardControlsForTesting)
        #expect(canvas.boardBackground == .whiteboard, "演示白板默认护眼柔白")
        #expect(canvas.backgroundOpacity == 1.0)

        let barPanel = try #require(controller.controlBarPanelForTesting)
        #expect(barPanel.frame.width > 500, "演示态按钮较多，胶囊宽度必须随内容展开而不挤压图标")
        if let screen = barPanel.screen {
            #expect(barPanel.frame.minX >= screen.frame.minX - 1)
            #expect(barPanel.frame.maxX <= screen.frame.maxX + 1)
        }

        #expect(LiveAnnotationBoardBackground.allCases.count == 4)
        #expect(LiveAnnotationBoardBackground.transparent.nsColor == nil)
        #expect(LiveAnnotationBoardBackground.whiteboard.nsColor != nil)
        #expect(LiveAnnotationBoardBackground.chalkboard.nsColor != nil)
        #expect(LiveAnnotationBoardBackground.darkStage.nsColor != nil)

        for style in LiveAnnotationBoardBackground.allCases {
            canvas.boardBackground = style
            #expect(canvas.boardBackground == style)
        }

        // 不透明度夹取到 0.15 ... 1.0。
        canvas.boardBackground = .whiteboard
        canvas.backgroundOpacity = 0.02
        #expect(canvas.backgroundOpacity == LiveAnnotationCanvasView.backgroundOpacityRange.lowerBound)
        canvas.backgroundOpacity = 9
        #expect(canvas.backgroundOpacity == 1.0)
        canvas.backgroundOpacity = 0.6
        #expect(abs(canvas.backgroundOpacity - 0.6) < 0.0001)

        // 多图导入与翻页边界。
        let images = try (0..<3).map { index in
            try makeImage(width: 80, height: 60, red: CGFloat(index) / 3, green: 0.2, blue: 0.6)
        }
        canvas.setBackgroundImages(images)
        #expect(canvas.backgroundImageCount == 3)
        #expect(canvas.backgroundImageIndex == 0)
        #expect(canvas.currentBackgroundImage != nil)
        #expect(!canvas.showPreviousBackgroundImage(), "首页不能继续往前")

        #expect(canvas.showNextBackgroundImage())
        #expect(canvas.backgroundImageIndex == 1)
        #expect(canvas.handlePageNavigationKey(121), "PgDn 应翻到下一页")
        #expect(canvas.backgroundImageIndex == 2)
        #expect(!canvas.showNextBackgroundImage(), "末页不能继续往后")
        #expect(canvas.backgroundImageIndex == 2)
        #expect(canvas.handlePageNavigationKey(116), "PgUp 应翻回上一页")
        #expect(canvas.backgroundImageIndex == 1)
        #expect(canvas.handlePageNavigationKey(123), "← 应翻回上一页")
        #expect(canvas.backgroundImageIndex == 0)
        #expect(canvas.handlePageNavigationKey(124), "→ 应翻到下一页")
        #expect(canvas.backgroundImageIndex == 1)

        // 一键翻页清屏开关：默认保留，开启后翻页即清空笔迹。
        drawPenStrokes(on: canvas, count: 1)
        #expect(canvas.strokes.count == 1)
        #expect(canvas.showNextBackgroundImage())
        #expect(canvas.strokes.count == 1, "默认翻页保留讲解笔迹")

        canvas.clearsAnnotationsOnPageTurn = true
        #expect(canvas.showPreviousBackgroundImage())
        #expect(canvas.strokes.isEmpty, "开启翻页清屏后笔迹应被清空")
    }

    @Test("白板背景真实参与离屏绘制，不透明度产生半透明像素")
    func boardBackgroundRendering() throws {
        _ = NSApplication.shared
        let expectations: [(LiveAnnotationBoardBackground, CGFloat, CGFloat, CGFloat)] = [
            (.whiteboard, 0.969, 0.969, 0.973),
            (.chalkboard, 0.118, 0.208, 0.184),
            (.darkStage, 0.078, 0.078, 0.082),
        ]

        for (style, red, green, blue) in expectations {
            let canvas = LiveAnnotationCanvasView(frame: CGRect(x: 0, y: 0, width: 120, height: 80))
            defer { canvas.resetAllContent() }
            canvas.boardBackground = style
            let rep = try renderedBitmap(of: canvas)
            let center = try #require(
                rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.deviceRGB)
            )
            #expect(abs(center.redComponent - red) < 0.03, "\(style.displayName) 背景红通道不符")
            #expect(abs(center.greenComponent - green) < 0.03, "\(style.displayName) 背景绿通道不符")
            #expect(abs(center.blueComponent - blue) < 0.03, "\(style.displayName) 背景蓝通道不符")

            // 不透明度 0.5：输出的中心像素 alpha 必须落在半透明区间。
            canvas.backgroundOpacity = 0.5
            let translucent = try renderedBitmap(of: canvas)
            let blended = try #require(
                translucent.colorAt(x: translucent.pixelsWide / 2, y: translucent.pixelsHigh / 2)?
                    .usingColorSpace(.deviceRGB)
            )
            #expect(blended.alphaComponent > 0.35 && blended.alphaComponent < 0.65, "背景不透明度必须真实生效")
        }

        // 透明预设不应铺任何底色。
        let transparentCanvas = LiveAnnotationCanvasView(frame: CGRect(x: 0, y: 0, width: 120, height: 80))
        defer { transparentCanvas.resetAllContent() }
        transparentCanvas.boardBackground = .transparent
        let rep = try renderedBitmap(of: transparentCanvas)
        let corner = try #require(rep.colorAt(x: 2, y: 2)?.usingColorSpace(.deviceRGB))
        #expect(corner.alphaComponent < 0.05, "透明桌面不应铺底色")
    }

    // MARK: - 生命周期与零泄漏

    @Test("init 不创建任何窗口；discard 后 weak 归零且 onClose 只触发一次")
    func lifecycleCreatesNoWindowsAndReleases() async {
        _ = NSApplication.shared

        let idle = LiveAnnotationOverlayController()
        #expect(!idle.hasCreatedWindowsForTesting, "init 不得提前创建窗口")
        #expect(idle.canvasPanelForTesting == nil)
        #expect(idle.controlBarPanelForTesting == nil)
        #expect(idle.controlBarWindowID == nil)
        idle.discard()  // 未呈现时的 discard 必须是安全的空操作，且不触发 onClose。
        #expect(!idle.isPresenting)

        var closeCount = 0
        weak var weakController: LiveAnnotationOverlayController?
        autoreleasepool {
            let controller = LiveAnnotationOverlayController()
            weakController = controller
            controller.onClose = { closeCount += 1 }

            controller.start(
                mode: .recordingOverlay(
                    rect: CGRect(x: 0, y: 0, width: 120, height: 80),
                    screen: nil
                ))
            #expect(controller.isPresenting)
            #expect(controller.hasCreatedWindowsForTesting)

            controller.stop()
            #expect(!controller.isPresenting)
            #expect(!controller.isClickThrough)
            #expect(controller.canvasPanelForTesting == nil)
            #expect(controller.controlBarWindowID == nil)
            #expect(!controller.hasActiveLocalKeyMonitorForTesting)
            #expect(!controller.hasActiveGlobalKeyMonitorForTesting)

            // 重复收尾不得重复触发 onClose。
            controller.stop()
            controller.discard()
        }

        await settle()
        #expect(weakController == nil, "释放最后一个引用后控制器必须 deinit")
        #expect(closeCount == 1, "onClose 必须保证单次触发")
    }

    @Test("演示白板的录屏回调透出，边录边标注不出现演示专属入口")
    func demoRecordingCallbackAndModeSpecificControls() {
        _ = NSApplication.shared

        let demo = LiveAnnotationOverlayController()
        defer { demo.discard() }
        var demoRecordCount = 0
        demo.onToggleRecordingRequested = { demoRecordCount += 1 }
        demo.start(mode: .demoWhiteboard)
        #expect(demo.hasBoardControlsForTesting, "演示白板必须有背景 / 翻页 / 录屏入口")
        demo.performBarActionForTesting(.requestRecording)
        #expect(demoRecordCount == 1, "演示录屏按钮必须把请求透出给装配层")
        demo.stop()
        #expect(demoRecordCount == 1)
        #expect(demo.onToggleRecordingRequested == nil, "收尾必须断开闭包")

        let overlay = LiveAnnotationOverlayController()
        defer { overlay.discard() }
        var overlayRecordCount = 0
        overlay.onToggleRecordingRequested = { overlayRecordCount += 1 }
        overlay.start(
            mode: .recordingOverlay(
                rect: CGRect(x: 0, y: 0, width: 120, height: 80),
                screen: nil
            ))
        #expect(!overlay.hasBoardControlsForTesting, "边录边标注不应出现演示专属控制")
        overlay.performBarActionForTesting(.requestRecording)
        #expect(overlayRecordCount == 0)
    }

    // MARK: - 测试辅助

    private func makeCanvas() -> LiveAnnotationCanvasView {
        let canvas = LiveAnnotationCanvasView(frame: CGRect(x: 0, y: 0, width: 240, height: 160))
        canvas.boardBackground = .whiteboard
        canvas.color = .red
        canvas.lineWidth = .medium
        canvas.tool = .pen
        return canvas
    }

    private func drawPenStrokes(on canvas: LiveAnnotationCanvasView, count: Int) {
        canvas.tool = .pen
        for index in 0..<count {
            let offset = CGFloat(index) * 20
            canvas.beginStroke(at: CGPoint(x: 20 + offset, y: 20 + offset))
            canvas.appendStrokePoint(CGPoint(x: 80 + offset, y: 90 + offset))
            canvas.endStroke()
        }
    }

    private func renderedBitmap(of view: NSView) throws -> NSBitmapImageRep {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// 离屏位图按步长抽样，确认存在满足条件的真实像素。
    private func containsPixel(in rep: NSBitmapImageRep, step: Int = 3, matching predicate: (NSColor) -> Bool) -> Bool {
        let width = rep.pixelsWide
        let height = rep.pixelsHigh
        guard width > 0, height > 0 else { return false }
        for y in stride(from: 0, to: height, by: step) {
            for x in stride(from: 0, to: width, by: step) {
                guard
                    let raw = rep.colorAt(x: x, y: y),
                    let color = raw.usingColorSpace(.deviceRGB)
                else { continue }
                if predicate(color) {
                    return true
                }
            }
        }
        return false
    }

    private func makeImage(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        else {
            throw TestImageError.creationFailed
        }
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else {
            throw TestImageError.creationFailed
        }
        return image
    }

    /// 让主线程事件循环多跑几拍，确保 AppKit 的延迟释放与 autorelease 完成。
    private func settle() async {
        for _ in 0..<3 {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(30))
        for _ in 0..<3 {
            await Task.yield()
        }
    }

    private enum TestImageError: Error {
        case creationFailed
    }
}
