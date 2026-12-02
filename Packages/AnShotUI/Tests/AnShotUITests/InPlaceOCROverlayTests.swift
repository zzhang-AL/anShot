//
//  InPlaceOCROverlayTests.swift
//  AnShotUITests
//
//  P1 原位 OCR 覆盖 / 划词 / 静默自动复制 专项测试：
//    - 偏好读写使用独立 suite，绝不污染真实用户配置；
//    - 原位画布的划词、复制、译文覆盖与「对比原图」状态；
//    - 静默复制跳过弹窗、二维码结果不被静默吞掉；
//    - 原位浮窗 ↔ 经典卡片的无损切换；
//    - 关闭后存储归零、窗口可 deinit（P0 内存纪律）。
//

import AnShotCore
import AppKit
import Foundation
import Testing

@testable import AnShotUI

@Suite("原位 OCR 覆盖与静默复制", .serialized)
@MainActor
struct InPlaceOCROverlayTests {

    // MARK: - 偏好与呈现策略

    @Test("原位 OCR 偏好默认值正确，并通过注入 suite 持久化")
    func preferencesDefaultsAndPersistence() {
        let suiteName = "com.anshot.tests.inplace.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = InPlaceOCRPreferences(defaults: defaults)
        #expect(!preferences.silentCopyEnabled, "静默复制默认关闭，不能擅自改变用户预期")
        #expect(preferences.preferInPlaceOverlay, "带源图时默认优先原位浮窗")

        preferences.silentCopyEnabled = true
        preferences.preferInPlaceOverlay = false

        let reloaded = InPlaceOCRPreferences(defaults: defaults)
        #expect(reloaded.silentCopyEnabled)
        #expect(!reloaded.preferInPlaceOverlay)
    }

    @Test("呈现策略：静默复制只吞纯文本，二维码与自动翻译绝不静默")
    func surfacePolicyRules() {
        let line = OCRTextLine(
            text: "Hello",
            candidates: [],
            confidence: 1,
            boundingBox: PixelRect(origin: PixelPoint(x: 10, y: 10), size: PixelSize(width: 80, height: 24))
        )
        let textResult = OCRResult(lines: [line], imagePixelSize: PixelSize(width: 200, height: 100))
        let barcode = BarcodeItem(payload: "https://example.com", symbology: "QR")
        let barcodeResult = OCRResult(
            lines: [line],
            imagePixelSize: PixelSize(width: 200, height: 100),
            barcodes: [barcode]
        )
        let emptyResult = OCRResult(lines: [], imagePixelSize: PixelSize(width: 200, height: 100))

        #expect(InPlaceOCRSurfacePolicy.surface(
            result: textResult,
            silentCopyEnabled: true,
            preferInPlaceOverlay: true,
            autoTranslate: false,
            hasSourceImage: true
        ) == .silentCopy)

        #expect(InPlaceOCRSurfacePolicy.surface(
            result: barcodeResult,
            silentCopyEnabled: true,
            preferInPlaceOverlay: true,
            autoTranslate: false,
            hasSourceImage: true
        ) == .resultCard, "二维码需要交互，必须落到卡片窗")

        #expect(InPlaceOCRSurfacePolicy.surface(
            result: textResult,
            silentCopyEnabled: true,
            preferInPlaceOverlay: true,
            autoTranslate: true,
            hasSourceImage: true
        ) == .inPlaceOverlay, "自动翻译需要展示译文，不能静默吞掉")

        #expect(InPlaceOCRSurfacePolicy.surface(
            result: textResult,
            silentCopyEnabled: true,
            preferInPlaceOverlay: true,
            autoTranslate: false,
            hasSourceImage: false
        ) == .silentCopy, "静默复制不依赖源图")

        #expect(InPlaceOCRSurfacePolicy.surface(
            result: textResult,
            silentCopyEnabled: false,
            preferInPlaceOverlay: true,
            autoTranslate: false,
            hasSourceImage: false
        ) == .resultCard, "没有源图时原位浮窗无处可画，只能回经典卡片")

        #expect(InPlaceOCRSurfacePolicy.surface(
            result: textResult,
            silentCopyEnabled: false,
            preferInPlaceOverlay: false,
            autoTranslate: false,
            hasSourceImage: true
        ) == .resultCard)

        #expect(InPlaceOCRSurfacePolicy.surface(
            result: emptyResult,
            silentCopyEnabled: true,
            preferInPlaceOverlay: true,
            autoTranslate: false,
            hasSourceImage: true
        ) == .inPlaceOverlay, "空结果仍要可见（原图上给出未识别提示），绝不静默复制空白")
    }

    // MARK: - 原位画布

    @Test("原位画布：划词取所选片段，未划词复制全文")
    func canvasSelectionAndCopy() throws {
        _ = NSApplication.shared
        let window = InPlaceOCROverlayWindow()
        defer { window.discard() }
        let (result, image) = makeResult()

        window.show(result: result, sourceImage: image, near: .zero)

        #expect(window.debugModeForTesting == .original)
        #expect(window.debugBlocksForTesting.count == 2)
        #expect(window.debugCurrentCopyTextForTesting == "Hello\nworld")
        #expect(window.debugModeSegmentIndexForTesting == 0, "原文模式必须落在极性反色分段的第一段")

        // 从第一行中部拖到第二行中部：只取两端的部分字符。
        window.setSelectionForTesting(
            fromPixels: PixelPoint(x: 120, y: 55),
            toPixels: PixelPoint(x: 100, y: 135)
        )
        #expect(window.debugSelectedTextForTesting == "lo\nwo")

        var copied: String?
        window.onCopyText = { copied = $0 }
        #expect(window.copyCurrentText() == "lo\nwo")
        #expect(copied == "lo\nwo")
        #expect(window.debugCopyFeedbackActiveForTesting, "复制后按钮应原地进入「✓ 已复制」反馈")

        window.clearSelectionForTesting()
        #expect(window.copyCurrentText() == "Hello\nworld")
        #expect(copied == "Hello\nworld")
    }

    @Test("原位译文：译文块原位覆盖、复制优先取译文、可对比原图")
    func translationOverlayAndCompare() throws {
        _ = NSApplication.shared
        let window = InPlaceOCROverlayWindow()
        defer { window.discard() }
        let (result, image) = makeResult()

        window.show(result: result, sourceImage: image, near: .zero)
        window.showTranslation(TranslationAligner.align(
            lines: result.lines,
            translations: ["你好", "世界"],
            sourceLanguage: "en",
            targetLanguage: "zh-Hans"
        ))

        #expect(window.debugModeForTesting == .translation)
        #expect(window.debugModeSegmentIndexForTesting == 1, "译文模式的分段指示块必须滑到第二段")
        #expect(window.debugHasTranslationForTesting)
        #expect(window.debugBlocksForTesting.first?.translatedText == "你好")
        #expect(window.debugBlocksForTesting.last?.translatedText == "世界")
        #expect(window.debugCurrentCopyTextForTesting == "你好\n世界")

        window.setSelectionForTesting(
            fromPixels: PixelPoint(x: 45, y: 55),
            toPixels: PixelPoint(x: 195, y: 140)
        )
        #expect(window.debugSelectedTextForTesting == "你好\n世界")

        // 「对比原图」保持态：只改变透视，不丢失译文块。
        window.setComparingOriginalForTesting(true)
        #expect(window.debugIsComparingOriginalForTesting)
        #expect(window.debugHasTranslationForTesting)
        #expect(window.debugBlocksForTesting.first?.translatedText == "你好")
        window.setComparingOriginalForTesting(false)
        #expect(!window.debugIsComparingOriginalForTesting)
    }

    @Test("翻译不可用时回到原文模式并说明原因，不残留空白覆盖")
    func translationUnavailableFallsBackToOriginal() throws {
        _ = NSApplication.shared
        let window = InPlaceOCROverlayWindow()
        defer { window.discard() }
        let (result, image) = makeResult()

        window.show(result: result, sourceImage: image, near: .zero)
        window.showTranslationUnavailable(.requiresNewerSystem(required: "macOS 15.0"))

        #expect(window.debugModeForTesting == .original)
        #expect(!window.debugHasTranslationForTesting)
        #expect(window.debugStatusTextForTesting.contains("macOS 15.0"))
        #expect(window.debugCurrentCopyTextForTesting == "Hello\nworld")
    }

    @Test("原位浮窗是无红绿灯、可缩放的现代通透面板")
    func panelChromeIsModernAndHiddenTrafficLights() throws {
        _ = NSApplication.shared
        let window = InPlaceOCROverlayWindow()
        defer { window.discard() }
        let (result, image) = makeResult()
        window.show(result: result, sourceImage: image, near: .zero)

        let panel = window.windowForDiagnostics
        #expect(panel.styleMask.contains(.fullSizeContentView))
        #expect(panel.styleMask.contains(.resizable))
        #expect(panel.titlebarAppearsTransparent)
        #expect(panel.minSize == InPlaceOCROverlayWindow.minimumSize)
        for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            #expect(panel.standardWindowButton(buttonType)?.isHidden == true)
        }
    }

    @Test("画布按等比缩放绘制原图，且上下方向正确")
    func canvasRendersImageUpright() throws {
        _ = NSApplication.shared
        let canvas = InPlaceOCRCanvasView(frame: CGRect(x: 0, y: 0, width: 400, height: 240))
        let image = makeTwoToneImage(width: 400, height: 240)
        canvas.update(
            image: image,
            blocks: [],
            pixelSize: PixelSize(width: 400, height: 240)
        )

        let rep = try #require(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: rep)

        // 缓存位图是 2× 背衬；按比例取样，避免把 Retina 缩放误判成方向问题。
        let scale = CGFloat(rep.pixelsWide) / canvas.bounds.width
        let topY = Int(10 * scale)
        let bottomY = Int((canvas.bounds.height - 10) * scale)
        let midX = Int(canvas.bounds.midX * scale)

        // NSBitmapImageRep 的 y=0 是图像顶部：顶部红、底部蓝才说明没有上下颠倒。
        let top = try #require(rep.colorAt(x: midX, y: topY)?.usingColorSpace(.deviceRGB))
        let bottom = try #require(rep.colorAt(x: midX, y: bottomY)?.usingColorSpace(.deviceRGB))
        #expect(top.redComponent > 0.75 && top.blueComponent < 0.4, "原图上半必须仍在画布上半")
        #expect(bottom.blueComponent > 0.75 && bottom.redComponent < 0.4, "原图下半必须仍在画布下半")
    }

    @Test("浮窗落点始终位于屏幕安全区内，并优先贴合选区")
    func preferredFrameStaysInsideVisibleArea() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = CGRect(x: 600, y: 300, width: 240, height: 160)
        let frame = InPlaceOCROverlayWindow.preferredFrame(
            near: anchor,
            imagePixelSize: PixelSize(width: 1200, height: 800),
            visibleFrame: visible
        )

        #expect(visible.contains(frame))
        #expect(frame.width >= InPlaceOCROverlayWindow.minimumSize.width)
        #expect(frame.height >= InPlaceOCROverlayWindow.minimumSize.height)
        #expect(abs(frame.midX - anchor.midX) < frame.width / 2)
    }

    // MARK: - 静默复制与呈现流程（控制器）

    @Test("静默复制：纯文本识别后直接写入剪贴板，不创建任何窗口")
    func silentCopySkipsAllWindows() throws {
        _ = NSApplication.shared
        let settings = makeSettings()
        let preferences = makePreferences(silentCopy: true, inPlace: true)
        let controller = OverlayController(settings: settings, inPlaceOCRPreferences: preferences)
        let (result, image) = makeResult()

        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        defer {
            ToastPresenter.dismissImmediately()
            pasteboard.clearContents()
            if let saved { pasteboard.setString(saved, forType: .string) }
        }

        controller.handleOCRResultForTesting(result, for: image, near: CGRect(x: 100, y: 100, width: 80, height: 60))

        #expect(pasteboard.string(forType: .string) == "Hello\nworld")
        #expect(!controller.isOCRPanelCreatedForTesting, "静默复制不得创建卡片窗")
        #expect(!controller.isInPlaceOCRWindowCreatedForTesting, "静默复制不得创建原位浮窗")
    }

    @Test("静默复制遇到二维码结果时回落卡片窗，绝不吞掉交互入口")
    func silentCopyFallsBackToCardForBarcodes() throws {
        _ = NSApplication.shared
        let settings = makeSettings()
        let preferences = makePreferences(silentCopy: true, inPlace: true)
        let controller = OverlayController(settings: settings, inPlaceOCRPreferences: preferences)
        let (result, image) = makeResult()
        let barcode = BarcodeItem(payload: "https://example.com", symbology: "QR")
        let barcodeResult = OCRResult(
            lines: result.lines,
            imagePixelSize: result.imagePixelSize,
            barcodes: [barcode]
        )
        defer {
            ToastPresenter.dismissImmediately()
            controller.ocrPanelForTesting.hide()
        }

        controller.handleOCRResultForTesting(
            barcodeResult,
            for: image,
            near: CGRect(x: 100, y: 100, width: 80, height: 60)
        )

        #expect(controller.isOCRPanelCreatedForTesting)
        #expect(!controller.isInPlaceOCRWindowCreatedForTesting)
        #expect(controller.ocrPanelForTesting.currentBarcodes.count == 1)
    }

    @Test("默认偏好走原位浮窗，并可无损切换到卡片再切回")
    func inPlaceFlowSwitchesToCardAndBack() async throws {
        _ = NSApplication.shared
        let settings = makeSettings()
        let preferences = makePreferences(silentCopy: false, inPlace: true)
        let controller = OverlayController(settings: settings, inPlaceOCRPreferences: preferences)
        let (result, image) = makeResult()
        let translation = TranslationAligner.align(
            lines: result.lines,
            translations: ["你好", "世界"],
            sourceLanguage: "en",
            targetLanguage: "zh-Hans"
        )

        controller.handleOCRResultForTesting(result, for: image, near: CGRect(x: 100, y: 100, width: 80, height: 60))
        let window = try #require(controller.inPlaceOCRWindowForTesting)
        #expect(window.isVisible)
        #expect(!controller.isOCRPanelCreatedForTesting, "同一时刻只允许存在一个文字界面")
        #expect(window.debugBlocksForTesting.count == 2)

        window.showTranslation(translation)
        #expect(window.debugModeForTesting == .translation)

        // 「文本卡片」：结果与译文一并带到经典卡片，绝不重跑识别。
        window.onSwitchToTextCard?()
        #expect(controller.isOCRPanelCreatedForTesting)
        #expect(!controller.isInPlaceOCRWindowCreatedForTesting)

        let panel = controller.ocrPanelForTesting
        #expect(panel.text == "你好\n世界")
        #expect(panel.isInPlaceOverlayEntryVisibleForDiagnostics, "持有源图时卡片必须提供「原位查看」")

        // 「原位查看」：切回原位浮窗，译文仍在。
        panel.onShowInPlaceOverlay?()
        #expect(!controller.isOCRPanelCreatedForTesting)
        let restored = try #require(controller.inPlaceOCRWindowForTesting)
        #expect(restored.debugHasTranslationForTesting)
        #expect(restored.debugModeForTesting == .translation)
        #expect(restored.debugCurrentCopyTextForTesting == "你好\n世界")

        restored.hide()
        await settle()
        #expect(!controller.isInPlaceOCRWindowCreatedForTesting)
    }

    @Test("OCRResultPanel 的「原位查看」入口默认隐藏，仅按上下文开启")
    func textCardInPlaceEntryVisibility() throws {
        _ = NSApplication.shared
        let panel = OCRResultPanel()
        defer { panel.discard() }

        #expect(!panel.isInPlaceOverlayEntryVisibleForDiagnostics)
        panel.setInPlaceOverlayAvailable(true)
        #expect(panel.isInPlaceOverlayEntryVisibleForDiagnostics)
        panel.setInPlaceOverlayAvailable(false)
        #expect(!panel.isInPlaceOverlayEntryVisibleForDiagnostics)
    }

    // MARK: - 释放纪律

    @Test("原位浮窗 discard 并释放引用后可正常 deinit")
    func overlayWindowDeallocatesAfterDiscard() async {
        _ = NSApplication.shared
        let (result, image) = makeResult()

        weak var weakWindow: InPlaceOCROverlayWindow?
        autoreleasepool {
            let window = InPlaceOCROverlayWindow()
            weakWindow = window
            window.show(result: result, sourceImage: image, near: .zero)
            window.showTranslation(TranslationAligner.align(
                lines: result.lines,
                translations: ["你好", "世界"],
                sourceLanguage: "en",
                targetLanguage: "zh-Hans"
            ))
            window.discard()
        }

        await settle()
        #expect(weakWindow == nil, "discard 后必须释放窗口、画布与源图")
    }

    @Test("关闭原位浮窗后控制器立即清空存储，窗口可 deinit")
    func closingOverlayReleasesControllerStorage() async throws {
        _ = NSApplication.shared
        let settings = makeSettings()
        let preferences = makePreferences(silentCopy: false, inPlace: true)
        let controller = OverlayController(settings: settings, inPlaceOCRPreferences: preferences)
        let (result, image) = makeResult()

        weak var weakWindow: InPlaceOCROverlayWindow?
        do {
            controller.handleOCRResultForTesting(result, for: image, near: .zero)
            let window = try #require(controller.inPlaceOCRWindowForTesting)
            weakWindow = window
            window.hide()
        }

        await settle()
        #expect(!controller.isInPlaceOCRWindowCreatedForTesting, "用户关闭后控制器不得继续持有原位浮窗")
        #expect(weakWindow == nil, "关闭后的原位浮窗应能 deinit")
    }

    // MARK: - 测试辅助

    private func makePreferences(silentCopy: Bool, inPlace: Bool) -> InPlaceOCRPreferences {
        let suiteName = "com.anshot.tests.inplace.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let preferences = InPlaceOCRPreferences(defaults: defaults)
        preferences.silentCopyEnabled = silentCopy
        preferences.preferInPlaceOverlay = inPlace
        return preferences
    }

    private func makeSettings() -> AppSettings {
        let suiteName = "com.anshot.tests.inplace.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return AppSettings(store: defaults)
    }

    /// 400×240 的纯白底图 + 两行文字，坐标与包围盒一一对应。
    private func makeResult() -> (OCRResult, CGImage) {
        let image = makeImage(width: 400, height: 240)
        let lines = [
            OCRTextLine(
                text: "Hello",
                candidates: [],
                confidence: 1,
                boundingBox: PixelRect(
                    origin: PixelPoint(x: 40, y: 40),
                    size: PixelSize(width: 160, height: 40)
                )
            ),
            OCRTextLine(
                text: "world",
                candidates: [],
                confidence: 1,
                boundingBox: PixelRect(
                    origin: PixelPoint(x: 40, y: 120),
                    size: PixelSize(width: 160, height: 40)
                )
            ),
        ]
        return (
            OCRResult(lines: lines, imagePixelSize: PixelSize(width: 400, height: 240)),
            image
        )
    }

    /// 上半红、下半蓝的定向底图（CGContext 原点在左下，故先画蓝）。
    private func makeTwoToneImage(width: Int, height: Int) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        context.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
        return context.makeImage()!
    }

    private func makeImage(width: Int, height: Int) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// 让主线程事件循环多跑几轮，等延迟销毁任务与 autorelease 收尾。
    private func settle() async {
        for _ in 0..<3 {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(30))
        for _ in 0..<3 {
            await Task.yield()
        }
    }
}
