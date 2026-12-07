//
//  UXGateSnapshotTests.swift
//  AnShotUITests
//
//  界面视觉验收证据导出专用测试：仅在显式设置 `ANSHOT_UX_DUMP_DIR` 环境变量时运行，
//  平时 `swift test` 零耗时直接跳过。
//  严格在同一深色外观、固定视口、确定性测试数据下以 2× Retina 导出真实 AppKit
//  渲染图与视图文本/坐标树 JSON，确保改前 / 改后对比 100% 同条件真实像素。
//
import AnShotCapture
import AnShotCore
import AppKit
import Foundation
import Testing

@testable import AnShotUI

@Suite("视觉验收 · 离线高清快照导出", .serialized)
@MainActor
struct UXGateSnapshotTests {

    @Test("按需导出全部核心界面的真实 2x Retina 快照与控件坐标清单")
    func dumpAllPagesWhenRequested() throws {
        guard let dumpRoot = ProcessInfo.processInfo.environment["ANSHOT_UX_DUMP_DIR"],
              !dumpRoot.isEmpty else {
            return
        }

        _ = NSApplication.shared
        let darkAppearance = try #require(NSAppearance(named: .darkAqua))
        let previousAppearance = NSApp.appearance
        NSApp.appearance = darkAppearance
        defer { NSApp.appearance = previousAppearance }

        let outDir = URL(fileURLWithPath: dumpRoot, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let suiteName = "com.anshot.uxgate.dump.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(store: store)

        var manifest: [[String: Any]] = []

        // 1. 菜单栏液态玻璃快捷面板
        do {
            let popCtrl = StatusBarMenuPopoverController()
            let snapshot = StatusBarMenuSnapshot(
                permission: .granted,
                isRecording: false,
                isRecordingPaused: false,
                recordingElapsedText: "00:00",
                exportProgressPercent: nil,
                clickThroughPinCount: 0,
                pinCount: 2,
                pinLimit: 12,
                historyCount: 24,
                isTopDockShelfEnabled: true,
                isTopDockShelfVisible: false,
                shelfItemCount: 12,
                isSelectionTranslateFloatingEnabled: false,
                captureShortcut: "⌃⇧A",
                windowCaptureShortcut: nil,
                longScreenshotShortcut: "⌃⇧S",
                ocrShortcut: "⌃⇧O",
                ocrTranslateShortcut: nil,
                selectionTranslateShortcut: nil,
                recordingShortcut: nil
            )
            let actions = StatusBarMenuActions(
                onRequestPermission: {}, onOpenScreenRecordingSettings: {},
                onDisableClickThrough: {}, onStopRecording: {},
                onToggleRecordingPause: {}, onCancelRecording: {},
                onCapture: {}, onWindowCapture: {}, onLongScreenshot: {},
                onRecording: {}, onFullScreenRecording: {}, onOCR: {},
                onOCRTranslate: {}, onSelectionTranslate: {},
                onToggleSelectionTranslateFloating: {}, onToggleTopDockShelf: {},
                onOpenImageStudio: {}, onStartDemoWhiteboard: {}, onOpenHistory: {},
                makePinSubmenu: { NSMenu() }, makeMoreMenu: { NSMenu() },
                onOpenSettings: {}, onQuit: {}
            )
            let view = popCtrl.makeAuditViewForTesting(snapshot: snapshot, actions: actions)
            let wrapped = wrapOnBackdrop(view, padding: 20, appearance: darkAppearance)
            let target = outDir.appendingPathComponent("01-menubar-popover.png")
            try renderPNG(of: wrapped, to: target)
            let tree = dumpViewMetadata(in: view, root: wrapped)
            try writeJSON(tree, to: outDir.appendingPathComponent("01-menubar-popover.json"))
            manifest.append(["id": "01-menubar-popover", "name": "菜单栏液态玻璃快捷面板", "width": Int(wrapped.bounds.width), "height": Int(wrapped.bounds.height)])
        }

        // 2. 菜单栏传统下拉菜单 / 更多工具（完整菜单树 JSON + 可视化卡片渲染）
        do {
            let delegate = AppDelegate(settings: settings)
            let menu = delegate.buildStatusMenuForTesting()
            let menuTree = serializeMenu(menu)
            try writeJSON(["items": menuTree], to: outDir.appendingPathComponent("02-menubar-menu.json"))
            let menuCanvas = makeMenuVisualView(items: menuTree, appearance: darkAppearance)
            let wrapped = wrapOnBackdrop(menuCanvas, padding: 20, appearance: darkAppearance)
            try renderPNG(of: wrapped, to: outDir.appendingPathComponent("02-menubar-menu.png"))
            manifest.append(["id": "02-menubar-menu", "name": "菜单栏传统下拉菜单与更多工具", "width": Int(wrapped.bounds.width), "height": Int(wrapped.bounds.height)])
        }

        // 3–13. 设置窗口全部 11 个分页（首屏 860×680 + 若滚动超出则另存完整长图）
        do {
            let host = UXDumpShortcutHost()
            let controller = SettingsWindowController(settings: settings, shortcutHost: host)
            let window = try #require(controller.window)
            defer { window.close() }
            window.appearance = darkAppearance
            window.setContentSize(NSSize(width: SettingsTheme.windowWidth, height: SettingsTheme.windowHeight))

            let pages: [(String, SettingsPage)] = [
                ("03-settings-general", .general),
                ("04-settings-notifications", .notifications),
                ("05-settings-capture", .capture),
                ("06-settings-shortcuts", .shortcuts),
                ("07-settings-save", .save),
                ("08-settings-pin", .pin),
                ("09-settings-shelf", .shelf),
                ("10-settings-sync", .sync),
                ("11-settings-recognition", .recognition),
                ("12-settings-translation", .translation),
                ("13-settings-about", .about),
            ]

            for (fileID, page) in pages {
                window.setContentSize(NSSize(width: SettingsTheme.windowWidth, height: SettingsTheme.windowHeight))
                controller.showPageForDiagnostics(page)
                let contentView = try #require(window.contentView)
                contentView.appearance = darkAppearance
                contentView.layoutSubtreeIfNeeded()
                let pngURL = outDir.appendingPathComponent("\(fileID).png")
                try renderPNG(of: contentView, to: pngURL)

                var entry: [String: Any] = [
                    "id": fileID,
                    "name": "设置 · \(page.title)",
                    "width": Int(contentView.bounds.width),
                    "height": Int(contentView.bounds.height),
                ]

                // 检测滚动文档总高度；若超过首屏（> 680pt），同时导出展开全页长图以覆盖下方卡片
                if let scroll = findFirstScrollView(in: contentView),
                   let doc = scroll.documentView {
                    doc.layoutSubtreeIfNeeded()
                    let docH = ceil(doc.fittingSize.height)
                    entry["documentHeight"] = Int(docH)
                    if docH > SettingsTheme.windowHeight - 24 {
                        let expandedHeight = min(2200, docH + 32)
                        window.setContentSize(NSSize(width: SettingsTheme.windowWidth, height: expandedHeight))
                        contentView.layoutSubtreeIfNeeded()
                        let fullURL = outDir.appendingPathComponent("\(fileID)-full.png")
                        try renderPNG(of: contentView, to: fullURL)
                        let fullTree = dumpViewMetadata(in: contentView, root: contentView)
                        try writeJSON(fullTree, to: outDir.appendingPathComponent("\(fileID).json"))
                        entry["fullHeight"] = Int(expandedHeight)
                    } else {
                        let tree = dumpViewMetadata(in: contentView, root: contentView)
                        try writeJSON(tree, to: outDir.appendingPathComponent("\(fileID).json"))
                    }
                }
                manifest.append(entry)
            }
        }

        // 14. 历史记录面板
        do {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("anshot-uxgate-hist-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let sampleImgURL = tmpDir.appendingPathComponent("anShot-2026-12-01-213000.png")
            let sampleImg = makeGradientSampleImage(width: 640, height: 400)
            if let data = Exporter.pngData(from: sampleImg) {
                try data.write(to: sampleImgURL)
            }
            let sampleLongURL = tmpDir.appendingPathComponent("anShot-长截图-2026-12-01.png")
            if let data = Exporter.pngData(from: sampleImg) {
                try data.write(to: sampleLongURL)
            }

            let hStore = HistoryStore(directory: tmpDir)
            let panel = HistoryPanel(store: hStore)
            // 挂载与真实应用一致的行操作回调，确保审计截图真实呈现启用态图标配色与对比度。
            panel.onCopy = { _ in }
            panel.onEdit = { _ in }
            panel.onPin = { _ in }
            panel.onReveal = { _ in }
            panel.onDelete = { _ in }
            panel.onFavorite = { _, _ in }
            panel.onClear = {}
            defer { panel.hideForTesting() }

            let now = Date()
            let entries = [
                HistoryEntry(createdAt: now.addingTimeInterval(-120), filePath: sampleImgURL.path, pixelWidth: 2880, pixelHeight: 1800, kind: .screenshot, isCached: false, isFavorite: true),
                HistoryEntry(createdAt: now.addingTimeInterval(-600), filePath: sampleLongURL.path, pixelWidth: 1440, pixelHeight: 6820, kind: .longScreenshot, isCached: false, isFavorite: false),
                HistoryEntry(createdAt: now.addingTimeInterval(-1800), filePath: tmpDir.appendingPathComponent("演播室演示.mp4").path, pixelWidth: 1920, pixelHeight: 1080, kind: .recording, isCached: false, isFavorite: false),
                HistoryEntry(createdAt: now.addingTimeInterval(-3600), filePath: tmpDir.appendingPathComponent("已移动的旧图.png").path, pixelWidth: 1280, pixelHeight: 800, kind: .screenshot, isCached: true, isFavorite: false),
            ]
            panel.showForTesting(entries)
            let win = panel.windowForTesting
            win.appearance = darkAppearance
            if let cv = win.contentView {
                cv.appearance = darkAppearance
                cv.layoutSubtreeIfNeeded()
                try renderPNG(of: cv, to: outDir.appendingPathComponent("14-history-panel.png"))
                try writeJSON(dumpViewMetadata(in: cv, root: cv), to: outDir.appendingPathComponent("14-history-panel.json"))
                manifest.append(["id": "14-history-panel", "name": "历史记录面板", "width": Int(cv.bounds.width), "height": Int(cv.bounds.height)])
            }
        }

        // 15. 顶边灵动暂存坞
        do {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("anshot-uxgate-shelf-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let shelfPrefs = TopDockShelfPreferences(userDefaults: store)
            shelfPrefs.isEnabled = true
            let shelfStore = ClipboardHistoryStore(directory: tmpDir)
            shelfStore.addText("brew install xcodegen", sourceAppName: "终端")
            shelfStore.addText("https://github.com/zzhang-AL/anShot", sourceAppName: "浏览器")
            shelfStore.addText("#3D84F5", sourceAppName: "取色器")
            shelfStore.addText("截图、标注、暂存坞与跨端加密同步一站闭环，默认本地离线。", sourceAppName: "备忘录")

            let shelfCtrl = TopDockShelfController(store: shelfStore, preferences: shelfPrefs)
            shelfCtrl.shelfAnimationDuration = 0
            shelfCtrl.suppressesToast = true
            defer { shelfCtrl.discard() }
            shelfCtrl.toggleShelf()
            if let win = shelfCtrl.panelWindowForTesting, let cv = win.contentView {
                win.appearance = darkAppearance
                cv.appearance = darkAppearance
                cv.layoutSubtreeIfNeeded()
                let wrapped = wrapOnBackdrop(cv, padding: 12, appearance: darkAppearance)
                try renderPNG(of: wrapped, to: outDir.appendingPathComponent("15-top-dock-shelf.png"))
                try writeJSON(dumpViewMetadata(in: cv, root: wrapped), to: outDir.appendingPathComponent("15-top-dock-shelf.json"))
                manifest.append(["id": "15-top-dock-shelf", "name": "顶边灵动暂存坞", "width": Int(wrapped.bounds.width), "height": Int(wrapped.bounds.height)])
            }
        }

        // 16. 首次欢迎引导页
        do {
            let welcome = WelcomeWindowController(
                permission: ScreenCapturePermissionService(),
                settings: settings,
                onOpenSettings: {},
                onOpenShortcuts: {},
                onRelaunch: {},
                onTryCapture: {}
            )
            let win = welcome.makeAuditWindowForTesting()
            defer { win.close() }
            win.appearance = darkAppearance
            if let cv = win.contentView {
                cv.appearance = darkAppearance
                cv.layoutSubtreeIfNeeded()
                try renderPNG(of: cv, to: outDir.appendingPathComponent("16-welcome-window.png"))
                try writeJSON(dumpViewMetadata(in: cv, root: cv), to: outDir.appendingPathComponent("16-welcome-window.json"))
                manifest.append(["id": "16-welcome-window", "name": "首次欢迎引导页", "width": Int(cv.bounds.width), "height": Int(cv.bounds.height)])
            }
        }

        // 17–21. OCR 全家桶高清双外观快照（经典单区+二维码 / 经典翻译对照 / 窄窗失败卡 / 原位原文 / 原位译文 / 浅色识别设置页）
        do {
            let lightAppearance = try #require(NSAppearance(named: .aqua))
            let (sampleOCRImage, sampleLines) = makeOCRSampleCardImageAndLines(width: 680, height: 340)
            let sampleResult = OCRResult(
                lines: sampleLines,
                imagePixelSize: PixelSize(width: 680, height: 340)
            )
            let sampleBarcodeResult = OCRResult(
                lines: sampleLines,
                imagePixelSize: PixelSize(width: 680, height: 340),
                barcodes: [BarcodeItem(payload: "https://github.com/zzhang-AL/anShot", symbology: "VNBarcodeSymbologyQR")]
            )
            let sampleTranslation = TranslationAligner.align(
                lines: sampleLines,
                translations: [
                    "anShot 智能 OCR 工作台",
                    "直接在截图原位精准划词选字，高亮与复制严丝合缝。",
                    "长按空格键或眼睛按钮可随时透视对比原图。",
                ],
                sourceLanguage: "en",
                targetLanguage: "zh-Hans"
            )

            // 17. 经典 OCR 卡片：纯 OCR + 二维码（深色 / 浅色）
            for (suffix, app) in [("dark", darkAppearance), ("light", lightAppearance)] {
                NSApp.appearance = app
                let panel = OCRResultPanel()
                defer { panel.discard() }
                panel.applyTranslationAvailability(.available)
                panel.setInPlaceOverlayAvailable(true)
                panel.show(result: sampleBarcodeResult, near: CGRect(x: 100, y: 100, width: 200, height: 120))
                let win = panel.windowForDiagnostics
                win.appearance = app
                if let cv = win.contentView {
                    cv.appearance = app
                    cv.layoutSubtreeIfNeeded()
                    let wrapped = wrapOnBackdrop(cv, padding: 18, appearance: app)
                    try renderPNG(of: wrapped, to: outDir.appendingPathComponent("17-ocr-panel-pure-\(suffix).png"))
                }
            }

            // 18. 经典 OCR 卡片：上下翻译对照态（深色 / 浅色）
            for (suffix, app) in [("dark", darkAppearance), ("light", lightAppearance)] {
                NSApp.appearance = app
                let panel = OCRResultPanel()
                defer { panel.discard() }
                panel.applyTranslationAvailability(.available)
                panel.setInPlaceOverlayAvailable(true)
                panel.show(result: sampleResult, near: CGRect(x: 100, y: 100, width: 200, height: 120))
                panel.showTranslation(sampleTranslation)
                let win = panel.windowForDiagnostics
                win.appearance = app
                if let cv = win.contentView {
                    cv.appearance = app
                    cv.layoutSubtreeIfNeeded()
                    let wrapped = wrapOnBackdrop(cv, padding: 18, appearance: app)
                    try renderPNG(of: wrapped, to: outDir.appendingPathComponent("18-ocr-panel-translate-\(suffix).png"))
                }
            }

            // 19. 经典 OCR 卡片：390pt 最小窄窗失败恢复卡压力测试
            do {
                NSApp.appearance = darkAppearance
                let panel = OCRResultPanel()
                defer { panel.discard() }
                panel.onRetryOCR = {}
                panel.onFallbackToSystemOCR = {}
                panel.onOpenOCRSettings = {}
                panel.showFailure(
                    title: "云端识别失败",
                    detail: "云端 OCR 认证失败（HTTP 401），请检查 API Key 或服务配置",
                    allowsSystemFallback: true,
                    near: .zero
                )
                let win = panel.windowForDiagnostics
                win.setContentSize(OCRResultPanel.minimumSize)
                win.appearance = darkAppearance
                if let cv = win.contentView {
                    cv.appearance = darkAppearance
                    cv.layoutSubtreeIfNeeded()
                    let wrapped = wrapOnBackdrop(cv, padding: 18, appearance: darkAppearance)
                    try renderPNG(of: wrapped, to: outDir.appendingPathComponent("19-ocr-panel-failure-minwidth.png"))
                }
            }

            // 20 & 21. 原位 OCR 浮窗：原文划词态 & 原位译文态（深色 / 浅色）
            for (suffix, app) in [("dark", darkAppearance), ("light", lightAppearance)] {
                NSApp.appearance = app
                let overlay = InPlaceOCROverlayWindow()
                defer { overlay.discard() }
                overlay.show(result: sampleResult, sourceImage: sampleOCRImage, near: CGRect(x: 200, y: 200, width: 300, height: 180))
                overlay.setSelectionForTesting(
                    fromPixels: PixelPoint(x: 112, y: 132),
                    toPixels: PixelPoint(x: 342, y: 188)
                )
                let win = overlay.windowForDiagnostics
                win.appearance = app
                if let cv = win.contentView {
                    cv.appearance = app
                    cv.layoutSubtreeIfNeeded()
                    let wrapped = wrapOnBackdrop(cv, padding: 18, appearance: app)
                    try renderPNG(of: wrapped, to: outDir.appendingPathComponent("20-inplace-ocr-original-\(suffix).png"))
                }

                // 译文覆盖态
                let overlayTrans = InPlaceOCROverlayWindow()
                defer { overlayTrans.discard() }
                overlayTrans.show(result: sampleResult, sourceImage: sampleOCRImage, near: CGRect(x: 200, y: 200, width: 300, height: 180))
                overlayTrans.showTranslation(sampleTranslation)
                let winT = overlayTrans.windowForDiagnostics
                winT.appearance = app
                if let cv = winT.contentView {
                    cv.appearance = app
                    cv.layoutSubtreeIfNeeded()
                    let wrapped = wrapOnBackdrop(cv, padding: 18, appearance: app)
                    try renderPNG(of: wrapped, to: outDir.appendingPathComponent("21-inplace-ocr-translated-\(suffix).png"))
                }
            }

            // 22. 浅色外观的「文字识别」设置页
            do {
                NSApp.appearance = lightAppearance
                let host = UXDumpShortcutHost()
                let controller = SettingsWindowController(settings: settings, shortcutHost: host)
                let window = try #require(controller.window)
                defer { window.close() }
                window.appearance = lightAppearance
                window.setContentSize(NSSize(width: SettingsTheme.windowWidth, height: SettingsTheme.windowHeight))
                controller.showPageForDiagnostics(.recognition)
                if let cv = window.contentView {
                    cv.appearance = lightAppearance
                    cv.layoutSubtreeIfNeeded()
                    try renderPNG(of: cv, to: outDir.appendingPathComponent("11-settings-recognition-light.png"))
                }
            }

            NSApp.appearance = darkAppearance
        }

        try writeJSON(["pages": manifest], to: outDir.appendingPathComponent("manifest.json"))
    }

    private func makeOCRSampleCardImageAndLines(width: Int, height: Int) -> (CGImage, [OCRTextLine]) {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.965, green: 0.972, blue: 0.985, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let specs: [(text: String, topY: CGFloat, size: CGFloat, weight: NSFont.Weight)] = [
            ("anShot Intelligent OCR Workspace", 46, 26, .semibold),
            ("Select text directly on screenshots with crisp alignment.", 120, 18.5, .regular),
            ("Hold Space or Eye button to compare with original image.", 174, 18.5, .regular),
        ]
        var lines: [OCRTextLine] = []
        for spec in specs {
            let font = NSFont.systemFont(ofSize: spec.size, weight: spec.weight)
            let attr = NSAttributedString(string: spec.text, attributes: [
                .font: font,
                .foregroundColor: NSColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1),
            ])
            let ctLine = CTLineCreateWithAttributedString(attr)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let lineWidth = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
            let baselineFromBottom = CGFloat(height) - spec.topY - ascent
            ctx.textPosition = CGPoint(x: 44, y: baselineFromBottom)
            CTLineDraw(ctLine, ctx)

            let boxHeight = ceil(ascent + descent + 4)
            lines.append(OCRTextLine(
                text: spec.text,
                candidates: [],
                confidence: 0.99,
                boundingBox: PixelRect(
                    origin: PixelPoint(x: 44, y: Double(spec.topY - 2)),
                    size: PixelSize(width: Double(ceil(lineWidth)), height: Double(boxHeight))
                )
            ))
        }
        return (ctx.makeImage()!, lines)
    }

    // MARK: - 渲染与元数据辅助

    private func wrapOnBackdrop(_ view: NSView, padding: CGFloat, appearance: NSAppearance) -> NSView {
        let size = NSSize(width: ceil(view.bounds.width + padding * 2), height: ceil(view.bounds.height + padding * 2))
        let host = NSView(frame: NSRect(origin: .zero, size: size))
        host.appearance = appearance
        host.wantsLayer = true
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        // 浅色外观下搭配明亮桌面衬底，真实反映浅色真毛玻璃的轻盈通透感，而非在深黑背景上发闷。
        host.layer?.backgroundColor = (isDark
            ? NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 1)
            : NSColor(srgbRed: 0.91, green: 0.92, blue: 0.95, alpha: 1)).cgColor
        view.removeFromSuperview()
        view.frame.origin = NSPoint(x: padding, y: padding)
        host.addSubview(view)
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func renderPNG(of view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        let scale: CGFloat = 2.0
        let pixelW = max(1, Int((bounds.width * scale).rounded()))
        let pixelH = max(1, Int((bounds.height * scale).rounded()))
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: url, options: .atomic)
    }

    private func findFirstScrollView(in view: NSView) -> NSScrollView? {
        if let s = view as? NSScrollView { return s }
        for child in view.subviews {
            if let found = findFirstScrollView(in: child) { return found }
        }
        return nil
    }

    private func dumpViewMetadata(in view: NSView, root: NSView) -> [String: Any] {
        var labels: [[String: Any]] = []
        var buttons: [[String: Any]] = []
        let rw = max(1.0, Double(root.bounds.width))
        let rh = max(1.0, Double(root.bounds.height))

        func normalizedRect(for v: NSView) -> [Double] {
            let rectInRoot = v.convert(v.bounds, to: root)
            let x = max(0, min(1, Double(rectInRoot.minX) / rw))
            let yTop: Double
            if root.isFlipped {
                yTop = max(0, min(1, Double(rectInRoot.minY) / rh))
            } else {
                yTop = max(0, min(1, Double(root.bounds.height - rectInRoot.maxY) / rh))
            }
            let w = max(0, min(1 - x, Double(rectInRoot.width) / rw))
            let h = max(0, min(1 - yTop, Double(rectInRoot.height) / rh))
            return [
                (x * 1000).rounded() / 1000,
                (yTop * 1000).rounded() / 1000,
                (w * 1000).rounded() / 1000,
                (h * 1000).rounded() / 1000,
            ]
        }

        func walk(_ v: NSView) {
            if v.isHidden || v.alphaValue < 0.01 { return }
            if let tf = v as? NSTextField {
                let text = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    labels.append([
                        "text": text,
                        "region": normalizedRect(for: tf),
                        "fontSize": Double(tf.font?.pointSize ?? 0),
                    ])
                }
            } else if let btn = v as? NSButton {
                let title = btn.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty {
                    buttons.append([
                        "title": title,
                        "region": normalizedRect(for: btn),
                    ])
                }
            }
            for child in v.subviews { walk(child) }
        }

        walk(view)
        return [
            "width": Int(root.bounds.width),
            "height": Int(root.bounds.height),
            "labels": labels,
            "buttons": buttons,
        ]
    }

    private func serializeMenu(_ menu: NSMenu) -> [[String: Any]] {
        menu.items.map { item in
            if item.isSeparatorItem {
                return ["type": "separator"]
            }
            var dict: [String: Any] = [
                "type": "item",
                "title": item.title,
                "enabled": item.isEnabled,
            ]
            if !item.keyEquivalent.isEmpty {
                dict["key"] = item.keyEquivalent
            }
            if let sub = item.submenu {
                dict["submenu"] = serializeMenu(sub)
            }
            return dict
        }
    }

    /// 把 NSMenu 结构按 macOS 深色菜单样式可视化成清单卡片，供 UI Gate 前后视觉对照。
    private func makeMenuVisualView(items: [[String: Any]], appearance: NSAppearance) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)

        func addRow(_ text: String, indent: CGFloat = 0, muted: Bool = false, bold: Bool = false) {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: bold ? 13 : 12.5, weight: bold ? .semibold : .regular)
            label.textColor = muted ? .secondaryLabelColor : .labelColor
            let row = NSView()
            label.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(label)
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),
                label.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -2),
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: indent),
                label.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor),
            ])
            stack.addArrangedSubview(row)
        }

        addRow("anShot 状态栏传统下拉菜单与子菜单结构", bold: true)
        for item in items {
            if item["type"] as? String == "separator" {
                let sep = NSBox()
                sep.boxType = .separator
                sep.translatesAutoresizingMaskIntoConstraints = false
                sep.widthAnchor.constraint(equalToConstant: 360).isActive = true
                stack.addArrangedSubview(sep)
                continue
            }
            let title = item["title"] as? String ?? ""
            let sub = item["submenu"] as? [[String: Any]]
            addRow(sub != nil ? "▸ \(title)" : "• \(title)", bold: sub != nil)
            if let sub {
                for s in sub {
                    if s["type"] as? String == "separator" {
                        addRow("  ──────────", indent: 14, muted: true)
                    } else {
                        let st = s["title"] as? String ?? ""
                        let sub2 = s["submenu"] as? [[String: Any]]
                        addRow(sub2 != nil ? "▸ \(st)" : "· \(st)", indent: 16, muted: false)
                        if let sub2 {
                            for s2 in sub2 {
                                if s2["type"] as? String != "separator" {
                                    addRow("◦ \(s2["title"] as? String ?? "")", indent: 32, muted: true)
                                }
                            }
                        }
                    }
                }
            }
        }

        let card = NSView()
        card.appearance = appearance
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.145, blue: 0.165, alpha: 1).cgColor
        card.layer?.cornerRadius = 12
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            card.widthAnchor.constraint(equalToConstant: 420),
        ])
        card.layoutSubtreeIfNeeded()
        card.frame = NSRect(origin: .zero, size: NSSize(width: 420, height: ceil(stack.fittingSize.height)))
        card.layoutSubtreeIfNeeded()
        return card
    }

    private func makeGradientSampleImage(width: Int, height: Int) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.18, green: 0.44, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 1.0, alpha: 0.9))
        ctx.fill(CGRect(x: 40, y: 40, width: width - 80, height: height - 80))
        return ctx.makeImage()!
    }

    private func writeJSON(_ obj: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}

@MainActor
private final class UXDumpShortcutHost: ShortcutHosting {
    func applyCaptureShortcut(_ shortcut: Shortcut) -> String? { nil }
    func suspendCaptureShortcut() -> Bool { true }
    func resumeCaptureShortcut() -> String? { nil }
    func applyPinToggleShortcut(_ shortcut: Shortcut) -> String? { nil }
    func suspendPinToggleShortcut() -> Bool { true }
    func resumePinToggleShortcut() -> String? { nil }
}
