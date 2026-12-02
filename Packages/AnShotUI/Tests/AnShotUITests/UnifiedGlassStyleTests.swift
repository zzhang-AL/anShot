//
//  UnifiedGlassStyleTests.swift
//  AnShotUITests
//
//  全域统一「01 精修版 · 原生液态磨砂 + 12pt 精致圆角」视觉体系回归测试：
//    - 校验 AnShotTheme.GlassPalette 纯中性浅/深双态调色板、轻透 glassTint、系统蓝确认语义与同心圆角尺度；
//    - 校验截图工具栏、放大镜、长截图控制栏/预览卡、录屏控制栏、录屏准备面板、取色器、划词浮标与贴图角标均挂载激活态真实 NSVisualEffectView 并跟随系统浅/深外观；
//    - 校验覆盖层快捷提示胶囊在浅色与深色模式下真实产出不同像素亮度，杜绝硬编码纯黑回退。
//

import AnShotCore
import AppKit
import CoreGraphics
import Foundation
import Testing

@testable import AnShotUI

@Suite("全域统一风格 · 01 精修版原生真毛玻璃与 12pt 同心圆角", .serialized)
@MainActor
struct UnifiedGlassStyleTests {

    @Test("GlassPalette 浅/深双态亮度清晰分离、真毛玻璃润色轻透且全域圆角尺度一致")
    func glassPaletteAndRadiiContracts() {
        #expect(AnShotTheme.toolbarRadius == 12)
        #expect(AnShotTheme.floatingRadius == AnShotTheme.toolbarRadius)
        #expect(AnShotTheme.cardRadius == AnShotTheme.toolbarRadius)
        #expect(AnShotTheme.popoverRadius == 10)
        #expect(AnShotTheme.controlRadius == 7)

        let light = AnShotTheme.GlassPalette.resolve(isDark: false)
        let dark = AnShotTheme.GlassPalette.resolve(isDark: true)

        #expect(light.glassTint.alphaComponent <= 0.35, "浅色真毛玻璃润色层必须轻透，不得覆盖实时背景模糊")
        #expect(dark.glassTint.alphaComponent <= 0.35, "深色真毛玻璃润色层必须轻透，不得覆盖实时背景模糊")
        #expect(light.positiveIdleFill == light.accentFill, "主确认动作统一收敛至系统强调色")
        #expect(dark.positiveIdleFill == dark.accentFill, "深色下主确认动作同样统一收敛至系统强调色")

        let lightBg = light.barTop.usingColorSpace(.sRGB)?.brightnessComponent ?? 0
        let darkBg = dark.barTop.usingColorSpace(.sRGB)?.brightnessComponent ?? 1
        #expect(lightBg > 0.90, "浅色玻璃表面应保持高明度纯中性冰晶白")
        #expect(darkBg < 0.25, "深色玻璃表面应保持纯中性烟熏深灰")

        let lightInk = light.primaryInk.usingColorSpace(.sRGB)?.brightnessComponent ?? 1
        let darkInk = dark.primaryInk.usingColorSpace(.sRGB)?.brightnessComponent ?? 0
        #expect(lightInk < 0.25, "浅色玻璃表面文字必须为深炭高对比色")
        #expect(darkInk > 0.90, "深色玻璃表面文字必须为柔白高对比色")
    }

    @Test("全域核心浮层、工具栏、放大镜、长截图、录屏、取色器、划词与贴图按钮统一挂载原生真毛玻璃")
    func floatingPanelsFollowSystemAppearanceAndRealBackdropBlur() {
        _ = NSApplication.shared

        let toolbar = AnnotationToolbarView(frame: CGRect(x: 0, y: 0, width: 420, height: 42))
        #expect(toolbar.hasRealBackdropBlurForTesting, "截图工具栏必须挂载激活态 .withinWindow 原生毛玻璃")

        let loupe = OverlayLoupeView(frame: CGRect(origin: .zero, size: OverlayLoupeView.panelSize))
        #expect(loupe.hasRealBackdropBlurForTesting, "像素放大镜必须挂载激活态 .withinWindow 原生毛玻璃")

        let scrollshotBar = ScrollshotProgressBar()
        defer { scrollshotBar.hide() }
        #expect(scrollshotBar.usesUnifiedGlassSurfaceForTesting)
        #expect(scrollshotBar.controlBarHeightForTesting == 42)

        let recordingBar = RecordingControlBar()
        defer { recordingBar.hide() }
        #expect(recordingBar.panelAppearanceForTesting == nil, "录屏控制条不得强制锁死 darkAqua")
        #expect(recordingBar.usesGlassSurfaceForTesting)
        #expect(recordingBar.barHeightForTesting == 42)

        let setupPanel = RecordingSetupPanel()
        #expect(setupPanel.panelAppearanceForTesting == nil, "录屏准备面板不得强制锁死 darkAqua")
        #expect(setupPanel.usesGlassSurfaceForTesting)

        let colorPicker = ColorPickerPanel()
        #expect(colorPicker.appearance == nil, "取色器浮窗必须跟随系统浅/深外观")
        #expect(colorPicker.usesGlassSurfaceForTesting, "取色器浮窗必须挂载激活态原生毛玻璃")

        let translateBubble = SelectionTranslateBubblePanel()
        #expect(translateBubble.appearance == nil, "划词翻译浮标必须跟随系统浅/深外观")
        #expect(translateBubble.usesGlassSurfaceForTesting, "划词翻译浮标必须挂载激活态原生毛玻璃")

        let pinButton = PinCardButton.make(symbol: "xmark", fallbackTitle: "×", toolTip: "关闭", isDestructive: true)
        #expect(pinButton.hasRealBackdropBlurForTesting, "贴图角标按钮必须挂载激活态 .withinWindow 原生毛玻璃")

        // 性能与功耗守卫：视图隐藏时自动休眠底层 NSVisualEffectView（零合成负担），恢复可见时即时激活。
        toolbar.isHidden = true
        loupe.isHidden = true
        pinButton.isHidden = true
        #expect(!toolbar.hasRealBackdropBlurForTesting, "隐藏态工具栏应自动休眠毛玻璃")
        #expect(!loupe.hasRealBackdropBlurForTesting, "隐藏态放大镜应自动休眠毛玻璃")
        #expect(!pinButton.hasRealBackdropBlurForTesting, "隐藏态贴图按钮应自动休眠毛玻璃")

        toolbar.isHidden = false
        loupe.isHidden = false
        pinButton.isHidden = false
        #expect(toolbar.hasRealBackdropBlurForTesting)
        #expect(loupe.hasRealBackdropBlurForTesting)
        #expect(pinButton.hasRealBackdropBlurForTesting)
    }

    @Test("覆盖层尺寸胶囊与快捷提示条按浅/深双态真实切换像素亮度")
    func overlayCapsulesAdaptBetweenLightAndDarkAppearances() throws {
        func averageBrightness(isDark: Bool) throws -> Double {
            let width = 320
            let height = 160
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = try #require(CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            // 翻转坐标系匹配 OverlayView（左上原点）
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)

            let state = OverlayShortcutHUD.State(
                viewBounds: CGRect(x: 0, y: 0, width: width, height: height),
                safeInsets: NSEdgeInsets(),
                isSelectionConfirmed: false,
                isHintEnabled: true,
                isCheatSheetVisible: false,
                isPillSuppressed: false,
                isCheatSheetSuppressed: false,
                avoidRects: [],
                isEnglish: false,
                isDarkAppearance: isDark
            )
            let pill = try #require(OverlayShortcutHUD.pillRect(for: state))
            OverlayShortcutHUD.draw(state, in: ctx)

            let data = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
            // 避开中心文字像素，在左侧纯玻璃内边距处采样背景明度；
            // CGBitmapContext 内存第 0 行对应视觉顶部，翻转坐标系后 y 直接对应内存行号。
            let sampleX = min(width - 2, max(1, Int(pill.minX + 4)))
            let sampleY = min(height - 2, max(1, Int(pill.midY)))
            let offset = (sampleY * width + sampleX) * 4
            let r = Double(data[offset]) / 255.0
            let g = Double(data[offset + 1]) / 255.0
            let b = Double(data[offset + 2]) / 255.0
            return (r + g + b) / 3.0
        }

        let lightSample = try averageBrightness(isDark: false)
        let darkSample = try averageBrightness(isDark: true)
        #expect(lightSample > 0.70, "浅色模式下快捷提示胶囊应呈现高明度冰晶白（实际 \(lightSample)）")
        #expect(darkSample < 0.30, "深色模式下快捷提示胶囊应呈现烟熏深灰（实际 \(darkSample)）")
        #expect(lightSample - darkSample > 0.50)
    }

    @Test("工具栏切换工具必触发前景画布重绘，且鼠标移入工具栏光标切换为手型而不被十字准星覆写")
    func toolbarRedrawsOnToolSwitchAndKeepsPointerCursor() throws {
        _ = NSApplication.shared

        // 1. 真实上屏窗口下验证 layer-backed 工具栏切换工具确实重绘前景画布（防止 didSet 吞掉 needsDisplay）。
        let window = NSWindow(
            contentRect: CGRect(x: 120, y: 120, width: 640, height: 180),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0.01
        defer { window.orderOut(nil) }

        let toolbar = AnnotationToolbarView(frame: CGRect(x: 10, y: 10, width: 580, height: 110))
        toolbar.tool = .pointer
        window.contentView?.addSubview(toolbar)
        window.orderBack(nil)
        // 显式冲刷已标脏视图，并兼容虚拟化无头 WindowServer 的延迟展示周期。
        let firstDeadline = Date(timeIntervalSinceNow: 1.5)
        while toolbar.foregroundDrawCountForTesting < 1 && Date() < firstDeadline {
            window.displayIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
        let initialDraws = toolbar.foregroundDrawCountForTesting
        #expect(initialDraws >= 1, "首次展示应完成前景绘制")

        toolbar.tool = .rectangle
        let switchDeadline = Date(timeIntervalSinceNow: 1.5)
        while toolbar.foregroundDrawCountForTesting <= initialDraws && Date() < switchDeadline {
            window.displayIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
        let afterSwitchDraws = toolbar.foregroundDrawCountForTesting
        #expect(afterSwitchDraws > initialDraws, "切换工具后必须真实触发前景画布重绘，否则选中高亮不会更新")

        // 2. 验证 OverlayView.updateCursor 在工具栏按钮上切换为手型光标而非十字准星。
        let overlay = OverlayView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), displayID: 1)
        let editor = AnnotationEditorState(
            selection: PixelRect(
                origin: PixelPoint(x: 120, y: 80),
                size: PixelSize(width: 420, height: 240)
            )
        )
        editor.confirmSelection()
        overlay.editorState = editor
        let ctx = try #require(CGContext(
            data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 800 * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        overlay.backdrop = ctx.makeImage()
        overlay.setSelection(CGRect(x: 120, y: 80, width: 420, height: 240))
        overlay.refreshToolbar()

        let centers = overlay.toolbarItemCenters()
        let rectCenter = try #require(centers[.tool(.rectangle)])
        NSCursor.crosshair.set()
        overlay.updateCursorForTesting(at: rectCenter)
        #expect(NSCursor.current == NSCursor.pointingHand, "悬停工具栏按钮必须显示手型光标，绝不能被覆盖层改回十字准星")
    }
}
