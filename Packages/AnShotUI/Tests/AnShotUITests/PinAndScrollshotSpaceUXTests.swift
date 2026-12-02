//
//  PinAndScrollshotSpaceUXTests.swift
//  AnShotUITests
//
//  第三批 UX 打磨 A 组：超长图贴图自适应、隐形按钮防误触与
//  大选区预览卡自动穿透的空间几何守护。
//
//  ── 为什么这些看似"只是数学"的函数需要单测 ─────────────
//
//  1. `initialScaleForScreen` 同时承担两个相反的目标：普通截图必须保持
//     100% 原始尺寸（既有用户习惯与 `PinClampTests` / `Phase3OCRAndPinTests`
//     都锁着这个行为），而 2332×20583 的超长图必须以百分之几的比例建窗，
//     否则会得到一块一万多点高、几乎拖不动的巨型窗口。一个 `>=` 写错，
//     要么普通截图莫名缩小，要么超长图依旧装不进屏幕。
//  2. 右上角按钮"淡出"与"隐藏"是两回事：只把 `alphaValue` 设为 0 时，
//     按钮仍然参与命中测试，会在卡片右上角静默吞掉点击。断言 `isHidden`
//     才能锁住"透明不再等于不存在"。
//  3. 预览卡是否该自动穿透，决定用户能不能在大选区上继续滚动页面；
//     判定过宽会让正常贴边摆放的预览卡无故失去交互，过窄则直接吞掉滚轮。
//

import AppKit
import CoreGraphics
import Testing

@testable import AnShotUI

@MainActor
@Suite("贴图与长截图 · 空间自适应 UX")
struct PinAndScrollshotSpaceUXTests {

    /// 一块典型可见区：比整屏矮（菜单栏 + Dock），与 `PinClampTests` 同源。
    private static let visible = CGRect(x: 0, y: 40, width: 1440, height: 835)

    private func makeSolidImage(width: Int, height: Int) -> CGImage {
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
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    // MARK: - 1. 初始缩放纯函数

    @Test("常规截图初始缩放保持 100%，超长图自动缩小到可见区 82% 以内")
    func initialScaleFitsNormalAndOverlongImages() {
        // 常规截图：两个方向都落在占用区内，必须返回 1.0，
        // 保持既有「贴图按原始尺寸显示」的行为完全不变。
        let normal = PinWindow.initialScaleForScreen(
            logicalSize: CGSize(width: 200, height: 100),
            visibleFrame: Self.visible
        )
        #expect(normal == 1.0)

        // 2332×20583 的 2x 超长图 → 逻辑尺寸 1166×10291.5。
        let longLogicalSize = CGSize(width: 1166, height: 10291.5)
        let scale = PinWindow.initialScaleForScreen(
            logicalSize: longLogicalSize,
            visibleFrame: Self.visible
        )
        #expect(scale < 1.0, "超长图必须缩小，实际 \(scale)")
        #expect(scale >= CGFloat(PinWindow.initialMinimumScale), "不得低于安全底线，实际 \(scale)")

        // 缩小后的窗口必须完整落在「可见区 × 82%」之内。
        let displaySize = CGSize(
            width: longLogicalSize.width * scale,
            height: longLogicalSize.height * scale
        )
        #expect(displaySize.width <= Self.visible.width * 0.82 + 0.001)
        #expect(displaySize.height <= Self.visible.height * 0.82 + 0.001)
    }

    // MARK: - 2. PinManager 建窗与「适应屏幕」

    @Test("超长图钉住后窗口不超过屏幕可视高度，右键「适应屏幕」可回到适配尺寸")
    func overlongPinFitsScreenAndFitToScreenRestoresAdaptation() throws {
        _ = NSApplication.shared
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let image = makeSolidImage(width: 1200, height: 6000)
        let manager = PinManager()
        defer { manager.closeAll() }

        guard case .created(let pin) = manager.pin(image: image, screenScale: 2) else {
            Issue.record("创建贴图失败")
            return
        }

        // 2x 下逻辑尺寸 600×3000，远超屏幕高度：建窗时就该已缩小到装得下。
        #expect(pin.frame.height <= visible.height,
                "超长图窗口高度 \(pin.frame.height) 不得超出可视区 \(visible.height)")
        #expect(pin.scale < 1.0)
        let fitHeight = pin.frame.height
        let fitWidth = pin.frame.width

        // 放大到 3x 后窗口远超屏幕，这是用户滚轮放大后的真实状态。
        pin.applyScale(3, pixelSize: pin.pixelSize, screenScale: 2)
        #expect(pin.frame.height > visible.height)

        // 右键「适应屏幕」应把窗口等比缩回适配尺寸并居中钳入屏幕。
        pin.fitToScreen()
        #expect(abs(pin.frame.height - fitHeight) <= 1.0,
                "适应屏幕后高度应回到 \(fitHeight)，实际 \(pin.frame.height)")
        #expect(abs(pin.frame.width - fitWidth) <= 1.0)
        #expect(pin.frame.height <= visible.height)
        #expect(visible.insetBy(dx: -1, dy: -1).contains(pin.frame),
                "适应屏幕后窗口必须完整位于可视区内，实际 \(pin.frame) / \(visible)")

        // 右键菜单入口存在且指向同一个动作（紧邻「原始大小」）。
        let menu = pin.cardAdjustmentMenu()
        let fitItem = menu.items.first { $0.title == "适应屏幕" }
        let fitSelector = #selector(PinWindow.fitToScreen)
        #expect(fitItem?.action == fitSelector, "右键菜单必须提供「适应屏幕」入口")
        #expect(fitItem?.target === pin)
    }

    // MARK: - 3. 隐形按钮不拦截点击

    @Test("贴图初始隐藏右上角控件时按钮 isHidden，避免透明按钮静默吞点击")
    func cardButtonsStartHiddenInsteadOfTransparentOnly() throws {
        _ = NSApplication.shared
        let image = makeSolidImage(width: 400, height: 200)
        let manager = PinManager()
        defer { manager.closeAll() }

        guard case .created(let pin) = manager.pin(image: image, screenScale: 2) else {
            Issue.record("创建贴图失败")
            return
        }

        // 初始（鼠标未移入）必须真正 hidden：`alphaValue == 0` 的按钮仍会
        // 参与命中测试，正是「贴图右上角点不动 / 误关」的根因。
        #expect(pin.cardButtons.allSatisfy { $0.isHidden }, "初始隐藏的卡片按钮必须 isHidden")
        #expect(pin.cardButtons.allSatisfy { $0.alphaValue == 0 })
    }

    // MARK: - 4. 预览卡自动穿透判定

    @Test("预览卡与选区显著重叠时自动穿透，选区外侧摆放时保持可交互")
    func previewAutoClickThroughFollowsSelectionOverlap() {
        let selection = CGRect(x: 100, y: 200, width: 900, height: 500)

        // 大选区：卡片只能压进选区内部 → 必须自动穿透。
        let overlappingCard = CGRect(x: 850, y: 220, width: 300, height: 280)
        #expect(ScrollshotProgressBar.shouldAutoClickThroughPreview(
            cardFrame: overlappingCard,
            selectionScreenRect: selection
        ))

        // 正常摆放在选区右侧、互不重叠 → 保持可交互。
        let sideCard = CGRect(x: 1012, y: 420, width: 300, height: 280)
        #expect(!ScrollshotProgressBar.shouldAutoClickThroughPreview(
            cardFrame: sideCard,
            selectionScreenRect: selection
        ))

        // 只擦到 ≤8pt 的边：视为正常贴边，不误开穿透。
        let touchingCard = CGRect(x: 994, y: 300, width: 300, height: 280)
        #expect(!ScrollshotProgressBar.shouldAutoClickThroughPreview(
            cardFrame: touchingCard,
            selectionScreenRect: selection
        ))
    }

    @Test("预览卡上屏后暴露自身窗口号，供抓帧链路显式排除")
    func previewCardExposesWindowIDForExclusion() {
        _ = NSApplication.shared
        let bar = ScrollshotProgressBar()
        defer { bar.hide() }

        bar.show(near: CGRect(x: 120, y: 240, width: 420, height: 320))
        #expect(bar.windowID != nil)
        #expect(bar.previewWindowID != nil, "预览卡上屏后必须能拿到窗口号用于 ScreenCaptureKit 排除")
    }
}
