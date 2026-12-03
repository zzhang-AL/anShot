//
//  MotionAndPolishTests.swift
//  AnShotUITests
//
//  Wave 4「全站动效原语」验收：
//  - 时长 / 曲线常量是唯一基准，且贝塞尔进度求值与曲线一致；
//  - 面板入场在常规与「减弱动态效果」两种模式下几何精确、无位移泄漏；
//  - 图层交叉淡化 / 分段胶囊弹簧 / 微按压都严格尊重无障碍开关；
//  - 历史类型分段胶囊的滑块图层 frame 精确落到目标分段，
//    快速连续切换不会跳闪、减弱动态下瞬时落位且不崩溃。
//

import AppKit
import AnShotCapture
import QuartzCore
import Testing

@testable import AnShotUI

@Suite("动效原语 · 弹簧胶囊与无障碍退化")
@MainActor
struct MotionAndPolishTests {

    /// 在指定无障碍取值下执行，结束后无条件复位注入点。
    ///
    /// 本套件与其它测试共享同一进程：`defer` 保证无论断言是否失败，
    /// `reduceMotionOverride` 都不会污染后续用例。
    private func withReduceMotion(_ reduced: Bool, _ body: () -> Void) {
        AnShotMotion.reduceMotionOverride = reduced
        defer { AnShotMotion.reduceMotionOverride = nil }
        body()
    }

    /// 通过缓冲区读出贝塞尔控制点。
    ///
    /// Core Animation 把曲线存成四个点：起点、两个控制点、终点，
    /// 索引 1 / 2 才是构造函数里传入的两组坐标。
    private func controlPoint(_ function: CAMediaTimingFunction, at index: Int) -> CGPoint {
        var values = [Float](repeating: -1, count: 2)
        values.withUnsafeMutableBufferPointer { buffer in
            function.getControlPoint(at: index, values: buffer.baseAddress!)
        }
        return CGPoint(x: CGFloat(values[0]), y: CGFloat(values[1]))
    }

    /// frame 逐边近似相等（分段宽度是 360 - 4 除以段数，必然带小数）。
    private func framesMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.001
            && abs(lhs.origin.y - rhs.origin.y) < 0.001
            && abs(lhs.width - rhs.width) < 0.001
            && abs(lhs.height - rhs.height) < 0.001
    }

    // MARK: - 1. 常量与曲线

    @Test("动效时长与贝塞尔控制点严格匹配设计基准")
    func motionTokens() {
        #expect(AnShotMotion.Duration.micro == 0.12)
        #expect(AnShotMotion.Duration.standard == 0.18)
        #expect(AnShotMotion.Duration.panelEnter == 0.22)
        #expect(AnShotMotion.Duration.panelExit == 0.16)

        let snappyFirst = controlPoint(AnShotMotion.snappyEaseOut, at: 1)
        let snappySecond = controlPoint(AnShotMotion.snappyEaseOut, at: 2)
        #expect(abs(snappyFirst.x - 0.22) < 0.0001)
        #expect(abs(snappyFirst.y - 1.0) < 0.0001)
        #expect(abs(snappySecond.x - 0.36) < 0.0001)
        #expect(abs(snappySecond.y - 1.0) < 0.0001)

        let smoothFirst = controlPoint(AnShotMotion.smoothEaseInOut, at: 1)
        let smoothSecond = controlPoint(AnShotMotion.smoothEaseInOut, at: 2)
        #expect(abs(smoothFirst.x - 0.4) < 0.0001)
        #expect(abs(smoothFirst.y - 0.0) < 0.0001)
        #expect(abs(smoothSecond.x - 0.2) < 0.0001)
        #expect(abs(smoothSecond.y - 1.0) < 0.0001)
    }

    @Test("snappy 贝塞尔进度：端点精确、全程单调、前段快速收敛")
    func snappyProgressCurve() {
        #expect(AnShotMotion.snappyProgress(0) == 0)
        #expect(AnShotMotion.snappyProgress(1) == 1)

        var previous: CGFloat = -1
        for step in 0...20 {
            let value = AnShotMotion.snappyProgress(CGFloat(step) / 20)
            #expect(value >= previous - 0.0001)
            previous = value
        }
        // 时间过半时视觉上已走过九成距离——「跟手」的量化定义。
        #expect(AnShotMotion.snappyProgress(0.5) > 0.9)
        #expect(AnShotMotion.snappyProgress(0.75) > 0.99)
    }

    // MARK: - 2. 面板入场

    @Test("面板入场计划：常规带 6pt 位移，减弱动态完全静止")
    func panelPresentPlanGeometry() {
        let frame = CGRect(x: 120, y: 240, width: 720, height: 640)

        let animated = AnShotMotion.panelPresentPlan(for: frame, offsetY: 6, animated: true)
        #expect(animated.isAnimated)
        #expect(animated.startFrame.origin.y == frame.origin.y - 6)
        #expect(animated.startFrame.size == frame.size)
        #expect(animated.endFrame == frame)
        #expect(animated.duration == AnShotMotion.Duration.panelEnter)

        let reduced = AnShotMotion.panelPresentPlan(for: frame, offsetY: 6, animated: false)
        #expect(!reduced.isAnimated)
        #expect(reduced.startFrame == frame)
        #expect(reduced.endFrame == frame)
        #expect(reduced.duration == 0)

        // 零位移等价于「无需动画」，避免空弹簧白白占用 0.22s。
        let zeroOffset = AnShotMotion.panelPresentPlan(for: frame, offsetY: 0, animated: true)
        #expect(!zeroOffset.isAnimated)
    }

    @Test("面板呈现：两种模式都收束为完全可见，减弱动态不移动窗口")
    func panelPresentRuntime() {
        _ = NSApplication.shared

        func makeWindow() -> NSWindow {
            let window = NSWindow(
                contentRect: CGRect(x: 240, y: 320, width: 320, height: 220),
                styleMask: [.titled],
                backing: .buffered,
                defer: true
            )
            window.contentView = NSView(frame: window.contentLayoutRect)
            window.orderFrontRegardless()
            return window
        }

        let normal = makeWindow()
        defer { normal.orderOut(nil) }
        withReduceMotion(false) {
            let targetFrame = normal.frame
            AnShotMotion.animatePanelPresent(normal)
            // 窗口动画由主 RunLoop 驱动：推进到超过入场时长再检查落点，
            // 起点应当是「完全透明 + 目标下方 6pt」，终点必须严丝合缝。
            let deadline = Date(timeIntervalSinceNow: 1.2)
            while normal.alphaValue < 1, Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
            }
            #expect(normal.alphaValue == 1)
            #expect(normal.frame == targetFrame)
        }

        let reduced = makeWindow()
        defer { reduced.orderOut(nil) }
        withReduceMotion(true) {
            let targetFrame = reduced.frame
            AnShotMotion.animatePanelPresent(reduced)
            #expect(reduced.alphaValue == 1)
            #expect(reduced.frame == targetFrame)
        }
    }

    // MARK: - 3. 图层交叉淡化

    @Test("图层交叉淡化：常规挂 .fade 过渡，减弱动态与零时长不挂动画")
    func crossDissolve() {
        withReduceMotion(false) {
            let layer = CALayer()
            AnShotMotion.animateLayerCrossDissolve(layer, duration: AnShotMotion.Duration.standard)
            let transition =
                layer.animation(
                    forKey: AnShotMotion.AnimationKey.crossDissolve
                ) as? CATransition
            #expect(transition != nil)
            #expect(transition?.type == .fade)
            #expect(transition?.duration == AnShotMotion.Duration.standard)
        }

        withReduceMotion(true) {
            let layer = CALayer()
            AnShotMotion.animateLayerCrossDissolve(layer)
            #expect(layer.animationKeys()?.isEmpty ?? true)
        }

        // 可选重载：图层尚未建立时静默跳过。
        AnShotMotion.animateLayerCrossDissolve(nil)

        let zeroDuration = CALayer()
        AnShotMotion.animateLayerCrossDissolve(zeroDuration, duration: 0)
        #expect(zeroDuration.animation(forKey: AnShotMotion.AnimationKey.crossDissolve) == nil)
    }

    // MARK: - 4. 分段胶囊滑行

    @Test("分段胶囊滑行：临界阻尼弹簧落位目标，快速连点从当前位置接续")
    func slidingPillSpring() {
        let layer = CALayer()
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.bounds = CGRect(x: 0, y: 0, width: 90, height: 22)
        layer.position = CGPoint(x: 45, y: 11)

        withReduceMotion(false) {
            let firstTarget = CGRect(x: 90, y: 0, width: 90, height: 22)
            AnShotMotion.animateSlidingPill(layer, to: firstTarget)
            #expect(layer.frame == firstTarget)

            let spring =
                layer.animation(
                    forKey: AnShotMotion.AnimationKey.pillPosition
                ) as? CASpringAnimation
            #expect(spring != nil)
            #expect((spring?.duration ?? 0) <= AnShotMotion.Duration.panelEnter + 0.0001)

            // 临界阻尼、无过冲：阻尼系数不小于 2√(km)，绝不做廉价回弹。
            let mass = spring?.mass ?? 0
            let stiffness = spring?.stiffness ?? 0
            let criticalDamping = 2 * (mass * stiffness).squareRoot()
            #expect((spring?.damping ?? 0) >= criticalDamping - 0.5)

            // 连续第二次切换：起点必须是上一次的终点位置，而不是回到原点。
            let secondTarget = CGRect(x: 0, y: 0, width: 90, height: 22)
            AnShotMotion.animateSlidingPill(layer, to: secondTarget)
            #expect(layer.frame == secondTarget)

            let second =
                layer.animation(
                    forKey: AnShotMotion.AnimationKey.pillPosition
                ) as? CASpringAnimation
            var fromPoint = CGPoint.zero
            (second?.fromValue as? NSValue)?.getValue(&fromPoint)
            #expect(abs(fromPoint.x - 135) < 0.001)
            #expect(abs(fromPoint.y - 11) < 0.001)
            // 同一个键替换旧动画，不叠加、不跳闪。
            #expect(layer.animationKeys()?.count == 1)
        }

        withReduceMotion(true) {
            let target = CGRect(x: 180, y: 0, width: 90, height: 22)
            AnShotMotion.animateSlidingPill(layer, to: target)
            #expect(layer.frame == target)
            #expect(layer.animationKeys()?.isEmpty ?? true)
        }
    }

    // MARK: - 5. 微按压

    @Test("微按压：0.97 中心缩放与复原，减弱动态保留终态但不做过渡")
    func microPress() {
        let centerAnchored = CALayer()
        centerAnchored.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        centerAnchored.bounds = CGRect(x: 0, y: 0, width: 100, height: 40)
        centerAnchored.position = CGPoint(x: 50, y: 20)

        withReduceMotion(false) {
            AnShotMotion.animateMicroPress(centerAnchored, pressed: true)
            #expect(abs(centerAnchored.transform.m11 - 0.97) < 0.0001)
            #expect(abs(centerAnchored.transform.m22 - 0.97) < 0.0001)
            #expect(centerAnchored.animation(forKey: AnShotMotion.AnimationKey.microPress) != nil)

            AnShotMotion.animateMicroPress(centerAnchored, pressed: false)
            #expect(abs(centerAnchored.transform.m11 - 1.0) < 0.0001)
        }

        // 视图 backing layer 的锚点是 (0,0)：缩放必须补半程平移，视觉中心不动。
        let originAnchored = CALayer()
        originAnchored.anchorPoint = .zero
        originAnchored.bounds = CGRect(x: 0, y: 0, width: 100, height: 40)
        originAnchored.position = .zero
        AnShotMotion.animateMicroPress(originAnchored, pressed: true)
        #expect(abs(originAnchored.transform.m11 - 0.97) < 0.0001)
        #expect(abs(originAnchored.transform.m41 - 1.5) < 0.0001)
        #expect(abs(originAnchored.transform.m42 - 0.6) < 0.0001)

        withReduceMotion(true) {
            let layer = CALayer()
            layer.bounds = CGRect(x: 0, y: 0, width: 100, height: 40)
            AnShotMotion.animateMicroPress(layer, pressed: true)
            #expect(abs(layer.transform.m11 - 0.97) < 0.0001)
            #expect(layer.animation(forKey: AnShotMotion.AnimationKey.microPress) == nil)
        }
    }

    // MARK: - 6. 色彩过渡与插值

    @Test("色彩过渡上下文：常规沿用标准时长，减弱动态压到瞬时")
    func colorTransitionContext() {
        withReduceMotion(false) {
            var duration: TimeInterval = -1
            var allowsImplicit = false
            AnShotMotion.animateColorTransition(duration: AnShotMotion.Duration.standard) {
                duration = NSAnimationContext.current.duration
                allowsImplicit = NSAnimationContext.current.allowsImplicitAnimation
            }
            #expect(abs(duration - AnShotMotion.Duration.standard) < 0.0001)
            #expect(allowsImplicit)
        }

        withReduceMotion(true) {
            var duration: TimeInterval = -1
            var didRun = false
            AnShotMotion.animateColorTransition {
                duration = NSAnimationContext.current.duration
                didRun = true
            }
            // 状态变更照常执行，只是没有过渡时间。
            #expect(didRun)
            #expect(duration == 0)
        }
    }

    @Test("色彩插值：两端保持原色对象，中点落在两色之间")
    func colorBlend() {
        let appearance = NSAppearance(named: .aqua)!
        let start = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        let end = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)

        #expect(AnShotMotion.blend(start, end, progress: 0, appearance: appearance) === start)
        #expect(AnShotMotion.blend(start, end, progress: 1, appearance: appearance) === end)

        let middle =
            AnShotMotion.blend(start, end, progress: 0.5, appearance: appearance)
            .usingColorSpace(.sRGB) ?? start
        #expect(abs(middle.redComponent - 0.5) < 0.01)
        #expect(abs(middle.greenComponent - 0.5) < 0.01)
        #expect(abs(middle.blueComponent - 0.5) < 0.01)
    }

    @Test("深色模式悬停色彩过渡：预乘 Alpha 与实心悬停色亮度严格单调，绝不出现中段白闪")
    func darkModeHoverBlendHasNoWhiteFlash() {
        let dark = NSAppearance(named: .darkAqua)!

        func effectiveLuminance(of color: NSColor, over bg: NSColor) -> CGFloat {
            var fg = color
            var backdrop = bg
            dark.performAsCurrentDrawingAppearance {
                fg = color.usingColorSpace(.sRGB) ?? color
                backdrop = bg.usingColorSpace(.sRGB) ?? bg
            }
            let a = fg.alphaComponent
            let r = fg.redComponent * a + backdrop.redComponent * (1 - a)
            let g = fg.greenComponent * a + backdrop.greenComponent * (1 - a)
            let b = fg.blueComponent * a + backdrop.blueComponent * (1 - a)
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }

        // 1) 次级按钮：insetBackground -> insetHoverBackground 必须严格单调柔和提亮
        let steps: [CGFloat] = [0.0, 0.25, 0.5, 0.75, 1.0]
        let btnLums = steps.map { t in
            effectiveLuminance(
                of: AnShotMotion.blend(
                    SettingsTheme.insetBackground,
                    SettingsTheme.insetHoverBackground,
                    progress: t,
                    appearance: dark
                ),
                over: SettingsTheme.cardBackground
            )
        }
        for idx in 1..<btnLums.count {
            #expect(btnLums[idx] >= btnLums[idx - 1] - 0.001, "深色悬停亮度必须单调平滑，不得回落闪烁")
        }

        // 2) 即使混合不透明深色与低透明度纯白，预乘 Alpha 中段亮度也必须严格落在起点与终点之间
        let l0 = effectiveLuminance(of: SettingsTheme.insetBackground, over: SettingsTheme.cardBackground)
        let l1 = effectiveLuminance(of: SettingsTheme.hoverSurface, over: SettingsTheme.cardBackground)
        let lMid = effectiveLuminance(
            of: AnShotMotion.blend(
                SettingsTheme.insetBackground,
                SettingsTheme.hoverSurface,
                progress: 0.5,
                appearance: dark
            ),
            over: SettingsTheme.cardBackground
        )
        #expect(lMid >= min(l0, l1) - 0.002 && lMid <= max(l0, l1) + 0.002, "预乘混合中段不得出现白闪尖峰")
    }

    // MARK: - 7. 悬停进度驱动

    @Test("悬停进度驱动：减弱动态瞬时落位，复位不遗留进行中的进度")
    func hoverFadeDriver() {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 48, height: 24))
        let fade = AnShotHoverFade(host: host)

        withReduceMotion(true) {
            fade.setTarget(1)
            #expect(fade.value == 1)
            fade.setTarget(0)
            #expect(fade.value == 0)
        }

        fade.setTarget(1, animated: false)
        #expect(fade.value == 1)
        fade.reset(to: 0)
        #expect(fade.value == 0)
    }

    // MARK: - 8. 历史分段胶囊滑块

    @Test("历史分段胶囊：滑块 frame 精确随选中段移动，无障碍退化路径无崩溃")
    func historyFilterCapsulePill() {
        AnShotMotion.reduceMotionOverride = false
        defer { AnShotMotion.reduceMotionOverride = nil }

        let capsule = HistoryFilterSegmentedCapsule()
        capsule.frame = CGRect(x: 0, y: 0, width: 360, height: 26)
        capsule.layoutForTesting()

        // 初始选中第 0 段：滑块与目标分段逐像素重合。
        #expect(framesMatch(capsule.pillFrameForTesting, capsule.pillTargetFrameForTesting(at: 0)))
        #expect(capsule.pillTargetFrameForTesting(at: 0).height == 22)

        // 常规模式：模型 frame 立即落到目标，视觉由弹簧追赶。
        capsule.selectSegmentForTesting(2)
        #expect(capsule.selectedIndex == 2)
        #expect(framesMatch(capsule.pillFrameForTesting, capsule.pillTargetFrameForTesting(at: 2)))
        #expect(capsule.isPillAnimatingForTesting)

        // 快速连点：从当前位置继续滑行，终点仍然精确、动画不叠加。
        capsule.selectSegmentForTesting(4)
        #expect(capsule.selectedIndex == 4)
        #expect(framesMatch(capsule.pillFrameForTesting, capsule.pillTargetFrameForTesting(at: 4)))
        #expect(capsule.isPillAnimatingForTesting)

        // 无障碍退化：瞬时落位、没有任何残留动画。
        AnShotMotion.reduceMotionOverride = true
        capsule.selectSegmentForTesting(1)
        #expect(framesMatch(capsule.pillFrameForTesting, capsule.pillTargetFrameForTesting(at: 1)))
        #expect(!capsule.isPillAnimatingForTesting)

        // 退化路径下重排 + 绘制一遍，确认文字层与胶囊层协同不出错。
        capsule.layoutForTesting()
        #expect(framesMatch(capsule.pillFrameForTesting, capsule.pillTargetFrameForTesting(at: 1)))

        // 回调语义保持：同一段重复点击不重复通知。
        var changes: [Int] = []
        capsule.onChange = { changes.append($0) }
        capsule.selectSegmentForTesting(1)
        #expect(changes.isEmpty)
        capsule.selectSegmentForTesting(3)
        #expect(changes == [3])
    }

    @Test("历史分段胶囊：选中块图层压在文字层之下，滑行不遮挡标题")
    func historyFilterCapsuleLayerOrder() {
        _ = NSApplication.shared

        let capsule = HistoryFilterSegmentedCapsule()
        capsule.translatesAutoresizingMaskIntoConstraints = true
        capsule.frame = CGRect(x: 0, y: 0, width: 360, height: 26)

        let window = NSWindow(
            contentRect: CGRect(x: 420, y: 420, width: 400, height: 80),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 80))
        host.wantsLayer = true
        host.addSubview(capsule)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        // AppKit 在下一轮 RunLoop 才把子视图图层挂进宿主图层树。
        let deadline = Date(timeIntervalSinceNow: 1.0)
        while !capsule.isPillBelowLabelsForTesting, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        #expect(capsule.isPillBelowLabelsForTesting)

        // 文字层存在的前提下，滑块仍能正确滑行到第 3 段。
        capsule.selectSegmentForTesting(3)
        #expect(framesMatch(capsule.pillFrameForTesting, capsule.pillTargetFrameForTesting(at: 3)))
    }

    @Test("纯 GPU 浮层锚点进出场：支持保留窗口自定义透明度与减弱动态瞬时降级")
    func gpuSurfacePresentAndDismissRespectReduceMotionAndAlpha() {
        _ = NSApplication.shared

        let window = NSPanel(
            contentRect: CGRect(x: 220, y: 260, width: 240, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 240, height: 140))
        host.wantsLayer = true
        window.contentView = host
        window.alphaValue = 0.65
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        withReduceMotion(false) {
            AnShotMotion.animateSurfacePresent(
                window,
                fromScale: 0.94,
                offsetY: 4,
                anchorRatioX: 0.5,
                anchorRatioY: 0.0,
                duration: 0.14,
                resetWindowAlpha: false
            )
            #expect(abs(window.alphaValue - 0.65) < 0.001, "resetWindowAlpha=false 时不得冲掉贴图自定义透明度")
            #expect(host.layer?.animation(forKey: AnShotMotion.AnimationKey.surfaceTransform) != nil)
        }

        withReduceMotion(true) {
            AnShotMotion.animateSurfacePresent(window, fromScale: 0.94, offsetY: 4, duration: 0.14)
            #expect(window.alphaValue == 1)
            #expect(host.layer?.animation(forKey: AnShotMotion.AnimationKey.surfaceTransform) == nil)

            var dismissed = false
            AnShotMotion.animateSurfaceDismiss(window, duration: 0.10) {
                dismissed = true
            }
            #expect(dismissed, "减弱动态下退场必须 0ms 同步回调完成")
        }
    }

    @Test("浮层常规退场：100% 触发一次关闭回调且隐藏后复原状态、绝不闪回僵尸窗")
    func gpuSurfaceDismissCompletesOnceAndNeverResurrectsWindow() async {
        _ = NSApplication.shared

        let window = NSPanel(
            contentRect: CGRect(x: 240, y: 260, width: 240, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 240, height: 140))
        host.wantsLayer = true
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        AnShotMotion.reduceMotionOverride = false
        defer { AnShotMotion.reduceMotionOverride = nil }

        var callbackCount = 0
        AnShotMotion.animateSurfaceDismiss(window, duration: 0.06) {
            callbackCount += 1
            window.orderOut(nil)
        }

        let deadline = Date(timeIntervalSinceNow: 0.8)
        while callbackCount == 0, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        // 超过动画时长 + 超时兜底窗口再观测，确保严格仅触发一次回调。
        try? await Task.sleep(for: .milliseconds(240))

        #expect(callbackCount == 1, "退场回调必须严格执行一次，实际 \(callbackCount) 次")
        #expect(!window.isVisible, "退场完成后窗口必须真正隐藏")
        #expect(abs(window.alphaValue - 1) < 0.001, "隐藏后应复原 alphaValue 供复用型浮窗下次展示")
    }

    @Test("状态栏弹层防僵尸窗：退场中强关或控制器提前释放时必须立即彻底关闭窗口")
    func statusBarPopoverNeverLeaksZombieWindowOnDismissOrDeinit() {
        _ = NSApplication.shared

        let snapshot = StatusBarMenuSnapshot(
            permission: .granted,
            isRecording: false,
            isRecordingPaused: false,
            recordingElapsedText: "00:00",
            exportProgressPercent: nil,
            clickThroughPinCount: 0,
            pinCount: 0,
            pinLimit: 12,
            historyCount: 3,
            isTopDockShelfEnabled: true,
            isTopDockShelfVisible: false,
            shelfItemCount: 5,
            isSelectionTranslateFloatingEnabled: false,
            captureShortcut: nil,
            windowCaptureShortcut: nil,
            longScreenshotShortcut: nil,
            ocrShortcut: nil,
            ocrTranslateShortcut: nil,
            selectionTranslateShortcut: nil,
            recordingShortcut: nil
        )
        let actions = StatusBarMenuActions(
            onRequestPermission: {},
            onOpenScreenRecordingSettings: {},
            onDisableClickThrough: {},
            onStopRecording: {},
            onToggleRecordingPause: {},
            onCancelRecording: {},
            onCapture: {},
            onWindowCapture: {},
            onLongScreenshot: {},
            onRecording: {},
            onFullScreenRecording: {},
            onOCR: {},
            onOCRTranslate: {},
            onSelectionTranslate: {},
            onToggleSelectionTranslateFloating: {},
            onToggleTopDockShelf: {},
            onOpenImageStudio: {},
            onStartDemoWhiteboard: {},
            onOpenHistory: {},
            makePinSubmenu: { NSMenu() },
            makeMoreMenu: { NSMenu() },
            onOpenSettings: {},
            onQuit: {}
        )

        withReduceMotion(false) {
            // 1. 动画退场中途收到强制同步关闭（如再次点击状态栏图标），立即拆窗且回调不重复。
            let controller = StatusBarMenuPopoverController()
            var dismissCount = 0
            controller.onDismiss = { dismissCount += 1 }
            controller.present(relativeTo: nil, snapshot: snapshot, actions: actions)
            #expect(controller.isShown)
            #expect(controller.hasPanel)

            controller.dismiss(animated: true)
            #expect(!controller.isShown)
            #expect(controller.hasPanel)

            controller.dismiss(animated: false)
            #expect(!controller.hasPanel, "非动画强制关闭必须立即打断退场并销毁面板")
            #expect(!controller.hasActiveMonitorsForTesting)
            #expect(dismissCount == 1)

            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25))
            #expect(dismissCount == 1, "已同步拆窗后，旧动画超时不得重复回调 onDismiss")

            // 2. 退场动画途中控制器被外部直接覆盖释放，deinit 必须立刻关闭并清理窗口与监听。
            var transient: StatusBarMenuPopoverController? = StatusBarMenuPopoverController()
            transient?.present(relativeTo: nil, snapshot: snapshot, actions: actions)
            #expect(transient?.isShown == true)
            transient?.dismiss(animated: true)
            transient = nil

            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25))
            let leakedPanels = NSApp.windows.filter {
                $0.isVisible && String(describing: type(of: $0)).contains("StatusBarPopoverPanel")
            }
            #expect(leakedPanels.isEmpty, "控制器释放后绝不得残留可见的 StatusBarPopoverPanel 僵尸窗口")
        }
    }
}
