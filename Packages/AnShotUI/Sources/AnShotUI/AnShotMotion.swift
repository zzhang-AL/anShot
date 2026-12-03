//
//  AnShotMotion.swift
//  AnShotUI
//
//  全站统一动效原语库。
//
//  ── 为什么需要一层「动效原语」────────────────────────────────
//
//  在此之前，窗口入场、列表刷新、按钮悬停各自散落在调用点里：有的用
//  `NSAnimationContext` 默认曲线，有的用裸 `easeOut`，时长从 0.1 冲到
//  0.5 不等。同一块屏幕上的动效因此像几个不同团队做的产品。这里把
//  「时长 / 曲线 / 无障碍退化」收敛成唯一来源，所有动效入口只描述
//  **意图**（滑行、交叉淡化、微按压），不各写一份参数。
//
//  ── 审美纪律 ─────────────────────────────────────────────────
//
//  1. 克制：时长 0.12s–0.24s，绝不出现夸张的过冲弹跳或廉价渐变；
//  2. 连续：胶囊滑行从 `presentation()` 的当前视觉位置接续，快速连点
//     不会跳回起点再出发；
//  3. 无障碍：所有入口先问 `prefersReducedMotion`，开启「减弱动态效果」
//     后一律退化为瞬时落位或极轻淡入，绝不与系统偏好对抗；
//  4. 无泄漏：所有计时器 / 动画都只捕获 `weak self`，不建立循环强引用。
//

import AppKit
import QuartzCore

// MARK: - 统一动效原语

/// anShot 全站动效原语。
///
/// 只放「跨窗口共用的动效语义」，不放业务状态：视图仍自己决定何时调用，
/// 这里保证同一语义在全应用里得到同一手感。
@MainActor
enum AnShotMotion {

    // MARK: - 时长

    /// 标准时长阶梯。
    ///
    /// 0.12s 用于微交互（悬停、按压、色彩过渡）；0.18s 用于标准过渡
    /// （列表交叉淡化、胶囊滑行）；0.22s / 0.16s 是面板进出的上下限。
    /// 所有值都明显短于系统默认 0.25s，保证「跟手」而不是「拖泥带水」。
    enum Duration {
        /// 微交互：悬停光泽、按压回弹、色彩过渡。
        static let micro: TimeInterval = 0.12
        /// 标准过渡：列表交叉淡化、分段胶囊滑行。
        static let standard: TimeInterval = 0.18
        /// 面板入场（淡入 + 微偏移归位）。
        static let panelEnter: TimeInterval = 0.22
        /// 面板退场（只允许比入场更快）。
        static let panelExit: TimeInterval = 0.16
    }

    // MARK: - 曲线

    /// 快速收敛缓出：起步果断、末端柔和，交互响应的首选曲线。
    ///
    /// 与 Apple 系统控件的响应手感同源：前 60% 时间走完约 90% 的距离，
    /// 最后一段只负责「停稳」，因此看起来快，但不会生硬截断。
    static let snappyEaseOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

    /// 平滑进出：交叉淡化与色彩过渡。
    ///
    /// 两端速度均为 0，中段稳定推进，用于「两个状态互为替代物」的过渡，
    /// 避免淡入淡出时出现速度突变造成的闪烁感。
    static let smoothEaseInOut = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)

    // MARK: - 无障碍

    /// 测试注入点：`nil` 时读取系统「减弱动态效果」开关。
    ///
    /// 生产路径永远保持 `nil`；只有单元测试会临时改写它来验证退化分支，
    /// 用完必须在 `defer` 里复位，避免污染同进程内的其它测试。
    static var reduceMotionOverride: Bool?

    /// 当前是否应减弱动态效果。
    ///
    /// 每个动效入口都必须先问这一句：开启无障碍后，动效不是「变慢」，
    /// 而是**消失**——直接落位、瞬时切换，用户要的是稳定而不是表演。
    static var prefersReducedMotion: Bool {
        reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: - 动画键

    /// 统一的动画键。
    ///
    /// 同一个键重复添加会自动替换旧动画，天然避免快速连续触发时叠出
    /// 多条动画互相拉扯；测试也靠它精确断言「当前是否在动」。
    enum AnimationKey {
        /// 列表区域交叉淡化。
        ///
        /// `CATransition` 在图层上由 Core Animation 固定登记在 `transition`
        /// 这个键下（传入别的键也查不到），因此这里直接对齐系统行为。
        static let crossDissolve = "transition"
        /// 分段胶囊的位移弹簧。
        static let pillPosition = "anshot.motion.pill.position"
        /// 分段胶囊的尺寸弹簧（分段宽度变化时才会出现）。
        static let pillBounds = "anshot.motion.pill.bounds"
        /// 微按压缩放。
        static let microPress = "anshot.motion.microPress"
        /// 浮层纯 GPU 进出场变换。
        static let surfaceTransform = "anshot.motion.surface.transform"
        /// 浮层纯 GPU 进出场透明度。
        static let surfaceOpacity = "anshot.motion.surface.opacity"
    }

    /// 快速收束缓入（用于退场动效：干脆加速离场、绝不拖泥带水）。
    static let crispEaseIn = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)

    // MARK: - 面板入场

    /// 面板入场的几何计划。
    ///
    /// 把「从哪来、到哪去、用多久」抽成纯数据，窗口动效本身只负责执行。
    /// 这样测试可以不依赖真实 RunLoop 就精确验证两种模式下的几何差异。
    struct PanelPresentPlan: Equatable {
        /// 起始 frame（未动画时等于目标）。
        let startFrame: CGRect
        /// 归位后的目标 frame。
        let endFrame: CGRect
        /// 动画时长（未动画时为 0）。
        let duration: TimeInterval
        /// 是否真的播放动画。
        let isAnimated: Bool
    }

    /// 计算面板入场计划。
    ///
    /// - Parameters:
    ///   - frame: 面板最终应停留的 frame。
    ///   - offsetY: 起始时向下的位移量（视觉上「从下方轻轻托起」）。
    ///   - animated: 是否允许动画；减弱动态时应传 `false`。
    static func panelPresentPlan(
        for frame: CGRect,
        offsetY: CGFloat,
        animated: Bool
    ) -> PanelPresentPlan {
        guard animated, offsetY != 0 else {
            return PanelPresentPlan(
                startFrame: frame,
                endFrame: frame,
                duration: 0,
                isAnimated: false
            )
        }
        var start = frame
        start.origin.y -= offsetY
        return PanelPresentPlan(
            startFrame: start,
            endFrame: frame,
            duration: Duration.panelEnter,
            isAnimated: true
        )
    }

    /// 面板呈现：先透明 + 微偏移，再平滑归位淡入。
    ///
    /// 调用方应先把窗口摆到最终位置并 `makeKeyAndOrderFront`，这里只负责
    /// 视觉入场；减弱动态时直接置为完全可见，连 1pt 的位移都不发生。
    ///
    /// - Parameters:
    ///   - panel: 已经 order front 的窗口。
    ///   - offsetY: 起始下移量，默认 6pt（肉眼可感但绝不夸张）。
    static func animatePanelPresent(_ panel: NSWindow, offsetY: CGFloat = 6) {
        let plan = panelPresentPlan(
            for: panel.frame,
            offsetY: offsetY,
            animated: !prefersReducedMotion
        )
        guard plan.isAnimated else {
            panel.alphaValue = 1
            // 减弱动态下不允许任何位移：frame 只在必要时校正回目标值。
            if panel.frame != plan.endFrame {
                panel.setFrame(plan.endFrame, display: false)
            }
            return
        }

        panel.alphaValue = 0
        panel.setFrame(plan.startFrame, display: false)
        if panel.styleMask.contains(.borderless), let contentView = panel.contentView {
            contentView.wantsLayer = true
            if let layer = contentView.layer {
                let startTransform = anchoredTransform(
                    scale: 0.975,
                    translateY: 0,
                    anchorRatioX: 0.5,
                    anchorRatioY: 0.5,
                    in: layer
                )
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.transform = CATransform3DIdentity
                CATransaction.commit()

                let anim = CABasicAnimation(keyPath: "transform")
                anim.fromValue = startTransform
                anim.toValue = CATransform3DIdentity
                anim.duration = plan.duration
                anim.timingFunction = snappyEaseOut
                anim.isRemovedOnCompletion = true
                layer.add(anim, forKey: AnimationKey.surfaceTransform)
            }
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = plan.duration
            context.timingFunction = snappyEaseOut
            context.allowsImplicitAnimation = true
            // animator 代理会立刻把模型值写成终值，因此无需 completion
            // 回调去「补最后一帧」，也避免了闭包捕获窗口造成额外引用。
            panel.animator().alphaValue = 1
            panel.animator().setFrame(plan.endFrame, display: true)
        }
    }

    /// 面板对称退场：比入场更干脆（默认 0.14s），先交由调用方隐藏窗口再复原透明度与图层变换。
    static func animatePanelDismiss(
        _ panel: NSWindow,
        offsetY: CGFloat = 5,
        duration: TimeInterval = 0.14,
        completion: @escaping @MainActor () -> Void
    ) {
        guard !prefersReducedMotion, panel.isVisible else {
            panel.contentView?.layer?.removeAnimation(forKey: AnimationKey.surfaceTransform)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.contentView?.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
            completion()
            if !panel.isVisible {
                panel.alphaValue = 1
            }
            return
        }

        let originFrame = panel.frame
        var endFrame = originFrame
        endFrame.origin.y -= offsetY

        if panel.styleMask.contains(.borderless), let contentView = panel.contentView {
            contentView.wantsLayer = true
            if let layer = contentView.layer {
                let endTransform = anchoredTransform(
                    scale: 0.975,
                    translateY: 0,
                    anchorRatioX: 0.5,
                    anchorRatioY: 0.5,
                    in: layer
                )
                let anim = CABasicAnimation(keyPath: "transform")
                anim.fromValue = (layer.presentation() ?? layer).transform
                anim.toValue = endTransform
                anim.duration = duration
                anim.timingFunction = crispEaseIn
                anim.fillMode = .forwards
                anim.isRemovedOnCompletion = false
                layer.add(anim, forKey: AnimationKey.surfaceTransform)
            }
        }

        let gate = OneShotMainActorGate()
        var fallbackTimer: Timer?
        let finish: @MainActor @Sendable () -> Void = {
            gate.runOnce {
                fallbackTimer?.invalidate()
                fallbackTimer = nil
                // 务必先执行调用方的隐藏/销毁回调，绝不在窗口仍可见时复原 alpha 造成回闪。
                completion()
                panel.contentView?.layer?.removeAnimation(forKey: AnimationKey.surfaceTransform)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                panel.contentView?.layer?.transform = CATransform3DIdentity
                CATransaction.commit()
                if !panel.isVisible {
                    panel.setFrame(originFrame, display: false)
                    panel.alphaValue = 1
                }
            }
        }

        // 防御性超时兜底挂在 RunLoop.common：即使处在菜单/拖拽追踪循环或极端切屏吞掉回调，也保证必完成且完成后立即释放 Timer。
        let timer = Timer(timeInterval: duration + 0.12, repeats: false) { _ in
            MainActor.assumeIsolated {
                finish()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = crispEaseIn
            context.allowsImplicitAnimation = true
            panel.animator().alphaValue = 0
            panel.animator().setFrame(endFrame, display: true)
        }, completionHandler: {
            MainActor.assumeIsolated {
                finish()
            }
        })
    }

    /// 无边框浮层的纯 GPU 120Hz 锚点弹出（不触碰 `NSWindow.setFrame`，零 WindowServer 布局抖动）。
    ///
    /// - Parameters:
    ///   - panel: 已完成定位并 `orderFront` 的无边框窗口。
    ///   - fromScale: 起始缩放比例（例如 `0.95` 表示轻盈放大，`1.03` 表示贴图轻落定格）。
    ///   - offsetY: 起始 Y 偏移（屏幕视觉坐标系：正值表示起点偏下向上托起，负值表示起点偏上向下垂落）。
    ///   - anchorRatioX: 缩放锚点 X 比例（`0...1`，默认 `0.5` 居中）。
    ///   - anchorRatioY: 缩放锚点视觉 Y 比例（`0` = 底部，`1` = 顶部，自动适配视图翻转坐标系）。
    ///   - duration: 入场时长，默认 `0.17s`。
    static func animateSurfacePresent(
        _ panel: NSWindow,
        fromScale: CGFloat = 0.96,
        offsetY: CGFloat = 6,
        anchorRatioX: CGFloat = 0.5,
        anchorRatioY: CGFloat = 0.5,
        duration: TimeInterval = 0.17,
        resetWindowAlpha: Bool = true
    ) {
        guard let contentView = panel.contentView else {
            if resetWindowAlpha { panel.alphaValue = 1 }
            return
        }
        contentView.wantsLayer = true
        guard !prefersReducedMotion, let layer = contentView.layer else {
            contentView.layer?.removeAnimation(forKey: AnimationKey.surfaceTransform)
            contentView.layer?.removeAnimation(forKey: AnimationKey.surfaceOpacity)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentView.layer?.transform = CATransform3DIdentity
            contentView.layer?.opacity = 1
            CATransaction.commit()
            if resetWindowAlpha { panel.alphaValue = 1 }
            return
        }

        // 将「视觉上 Y 向上为正」的约定换算成图层本地坐标系（兼容 flipped / non-flipped 视图）。
        let isFlipped = contentView.isFlipped
        let localAnchorY = isFlipped ? (1 - anchorRatioY) : anchorRatioY
        let localTranslateY = isFlipped ? offsetY : -offsetY
        let startTransform = anchoredTransform(
            scale: fromScale,
            translateY: localTranslateY,
            anchorRatioX: anchorRatioX,
            anchorRatioY: localAnchorY,
            in: layer
        )

        layer.removeAnimation(forKey: AnimationKey.surfaceTransform)
        layer.removeAnimation(forKey: AnimationKey.surfaceOpacity)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        CATransaction.commit()

        let transformAnim = CABasicAnimation(keyPath: "transform")
        transformAnim.fromValue = startTransform
        transformAnim.toValue = CATransform3DIdentity
        transformAnim.duration = duration
        transformAnim.timingFunction = snappyEaseOut
        transformAnim.isRemovedOnCompletion = true
        layer.add(transformAnim, forKey: AnimationKey.surfaceTransform)

        if resetWindowAlpha {
            // 驱动窗口级 alphaValue，让 NSVisualEffectView 毛玻璃与原生阴影同步丝滑淡入。
            panel.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration * 0.85
                context.timingFunction = snappyEaseOut
                panel.animator().alphaValue = 1
            }
        } else {
            let opacityAnim = CABasicAnimation(keyPath: "opacity")
            opacityAnim.fromValue = Float(0)
            opacityAnim.toValue = Float(1)
            opacityAnim.duration = duration * 0.78
            opacityAnim.timingFunction = snappyEaseOut
            opacityAnim.isRemovedOnCompletion = true
            layer.add(opacityAnim, forKey: AnimationKey.surfaceOpacity)
        }
    }

    /// 无边框浮层的锚点退场：窗口级淡出同步消除毛玻璃与投影 + GPU 锚点微缩，先回调关闭再安全复位。
    static func animateSurfaceDismiss(
        _ panel: NSWindow,
        toScale: CGFloat = 0.96,
        offsetY: CGFloat = 4,
        anchorRatioX: CGFloat = 0.5,
        anchorRatioY: CGFloat = 0.5,
        duration: TimeInterval = 0.11,
        completion: @escaping @MainActor () -> Void
    ) {
        guard !prefersReducedMotion,
              panel.isVisible,
              let contentView = panel.contentView
        else {
            panel.contentView?.layer?.removeAnimation(forKey: AnimationKey.surfaceTransform)
            panel.contentView?.layer?.removeAnimation(forKey: AnimationKey.surfaceOpacity)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.contentView?.layer?.transform = CATransform3DIdentity
            panel.contentView?.layer?.opacity = 1
            CATransaction.commit()
            completion()
            if !panel.isVisible {
                panel.alphaValue = 1
            }
            return
        }

        contentView.wantsLayer = true
        guard let layer = contentView.layer else {
            completion()
            return
        }

        let isFlipped = contentView.isFlipped
        let localAnchorY = isFlipped ? (1 - anchorRatioY) : anchorRatioY
        let localTranslateY = isFlipped ? offsetY : -offsetY
        let endTransform = anchoredTransform(
            scale: toScale,
            translateY: localTranslateY,
            anchorRatioX: anchorRatioX,
            anchorRatioY: localAnchorY,
            in: layer
        )

        let currentTransform = (layer.presentation() ?? layer).transform
        layer.removeAnimation(forKey: AnimationKey.surfaceOpacity)
        let transformAnim = CABasicAnimation(keyPath: "transform")
        transformAnim.fromValue = currentTransform
        transformAnim.toValue = endTransform
        transformAnim.duration = duration
        transformAnim.timingFunction = crispEaseIn
        transformAnim.fillMode = .forwards
        transformAnim.isRemovedOnCompletion = false
        layer.add(transformAnim, forKey: AnimationKey.surfaceTransform)

        let gate = OneShotMainActorGate()
        var fallbackTimer: Timer?
        let finish: @MainActor @Sendable () -> Void = {
            gate.runOnce {
                fallbackTimer?.invalidate()
                fallbackTimer = nil
                // 先回调让调用方立刻 orderOut/close，绝不在窗口仍可见时复原 alpha 造成闪烁或僵尸回显。
                completion()
                layer.removeAnimation(forKey: AnimationKey.surfaceTransform)
                layer.removeAnimation(forKey: AnimationKey.surfaceOpacity)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.transform = CATransform3DIdentity
                layer.opacity = 1
                CATransaction.commit()
                if !panel.isVisible {
                    panel.alphaValue = 1
                }
            }
        }

        // 防御性超时兜底挂在 RunLoop.common：即使 AppKit 吞掉回调也 100% 且仅执行一次，完成后立刻销毁 Timer。
        let timer = Timer(timeInterval: duration + 0.12, repeats: false) { _ in
            MainActor.assumeIsolated {
                finish()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer

        // 以 AppKit 确定可靠的窗口动画驱动整窗淡出（同步消隐毛玻璃与原生窗口阴影）。
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = crispEaseIn
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                finish()
            }
        })
    }

    /// 一次性主线程执行闸门：保证退场动画正常回调与超时兜底严格互斥，绝不重复触发。
    private final class OneShotMainActorGate: @unchecked Sendable {
        private var didRun = false

        @MainActor
        func runOnce(_ block: () -> Void) {
            guard !didRun else { return }
            didRun = true
            block()
        }
    }

    /// 围绕任意相对锚点缩放并叠加 Y 轴平移的 3D 变换（兼容 macOS 默认 `anchorPoint == (0, 0)`）。
    private static func anchoredTransform(
        scale: CGFloat,
        translateY: CGFloat,
        anchorRatioX: CGFloat,
        anchorRatioY: CGFloat,
        in layer: CALayer
    ) -> CATransform3D {
        let clampedX = min(max(anchorRatioX, 0), 1)
        let clampedY = min(max(anchorRatioY, 0), 1)
        let dx = layer.bounds.width * (clampedX - layer.anchorPoint.x) * (1 - scale)
        let dy = layer.bounds.height * (clampedY - layer.anchorPoint.y) * (1 - scale) + translateY
        var transform = CATransform3DIdentity
        transform.m11 = scale
        transform.m22 = scale
        transform.m41 = dx
        transform.m42 = dy
        return transform
    }

    // MARK: - 图层交叉淡化

    /// 对一个图层做轻量交叉淡化（`.fade` 过渡，无残影）。
    ///
    /// 适合「同一位置的内容整体替换」：列表切换筛选、清空搜索、封面换图。
    /// 只是给图层挂一次性的 `CATransition`，不改变布局、不拦截滚轮事件；
    /// 减弱动态时不挂任何过渡，内容瞬时更新。
    ///
    /// - Parameters:
    ///   - layer: 需要过渡的图层。
    ///   - duration: 淡化时长，默认标准过渡 0.18s。
    static func animateLayerCrossDissolve(
        _ layer: CALayer,
        duration: TimeInterval = Duration.standard
    ) {
        let effectiveDuration = prefersReducedMotion ? 0 : max(0, duration)
        guard effectiveDuration > 0 else {
            layer.removeAnimation(forKey: AnimationKey.crossDissolve)
            return
        }
        let transition = CATransition()
        transition.type = .fade
        transition.subtype = nil
        transition.duration = effectiveDuration
        transition.timingFunction = smoothEaseInOut
        transition.isRemovedOnCompletion = true
        layer.add(transition, forKey: AnimationKey.crossDissolve)
    }

    /// 可选图层的便捷重载：图层尚未建立时静默跳过，调用点不必写 `if let`。
    static func animateLayerCrossDissolve(
        _ layer: CALayer?,
        duration: TimeInterval = Duration.standard
    ) {
        guard let layer else { return }
        animateLayerCrossDissolve(layer, duration: duration)
    }

    // MARK: - 分段胶囊滑行

    /// 让分段选中胶囊平滑滑行到目标 frame。
    ///
    /// - 使用近临界阻尼的 `CASpringAnimation`：没有廉价回弹过冲，
    ///   但保留弹簧「先快后稳」的自然收束；
    /// - 起点优先取 `presentation()` 的当前视觉位置，快速连续点击时
    ///   胶囊从半途继续滑行，绝不跳回上一段的终点再出发；
    /// - 模型 frame 先落位、动画只负责表现层，任何时刻中断都能停在
    ///   正确的目标位置；减弱动态或 `animated == false` 时立即落位。
    ///
    /// - Parameters:
    ///   - pillLayer: 选中胶囊图层。
    ///   - targetFrame: 目标 frame（通常是目标分段的轨道内 rect）。
    ///   - animated: 是否允许动画。
    static func animateSlidingPill(
        _ pillLayer: CALayer,
        to targetFrame: CGRect,
        animated: Bool = true
    ) {
        guard animated, !prefersReducedMotion, pillLayer.bounds.width > 0 else {
            pillLayer.removeAnimation(forKey: AnimationKey.pillPosition)
            pillLayer.removeAnimation(forKey: AnimationKey.pillBounds)
            setFrameWithoutImplicitAnimation(targetFrame, on: pillLayer)
            return
        }

        // presentation() 才是屏幕上真正被看到的位置；模型位置在上一段
        // 动画结束瞬间就已经等于终点，单看模型值会让连点出现跳闪。
        let currentFrame = (pillLayer.presentation() ?? pillLayer).frame
        setFrameWithoutImplicitAnimation(targetFrame, on: pillLayer)

        guard !currentFrame.equalTo(targetFrame) else {
            pillLayer.removeAnimation(forKey: AnimationKey.pillPosition)
            pillLayer.removeAnimation(forKey: AnimationKey.pillBounds)
            return
        }

        let currentPosition = position(for: currentFrame, in: pillLayer)
        let targetPosition = position(for: targetFrame, in: pillLayer)
        if abs(currentPosition.x - targetPosition.x) > 0.01
            || abs(currentPosition.y - targetPosition.y) > 0.01
        {
            let spring = pillSpring(
                keyPath: "position",
                from: NSValue(point: currentPosition),
                to: NSValue(point: targetPosition)
            )
            pillLayer.add(spring, forKey: AnimationKey.pillPosition)
        } else {
            pillLayer.removeAnimation(forKey: AnimationKey.pillPosition)
        }

        if abs(currentFrame.width - targetFrame.width) > 0.01
            || abs(currentFrame.height - targetFrame.height) > 0.01
        {
            let spring = pillSpring(
                keyPath: "bounds",
                from: NSValue(rect: CGRect(origin: .zero, size: currentFrame.size)),
                to: NSValue(rect: CGRect(origin: .zero, size: targetFrame.size))
            )
            pillLayer.add(spring, forKey: AnimationKey.pillBounds)
        } else {
            pillLayer.removeAnimation(forKey: AnimationKey.pillBounds)
        }
    }

    /// 胶囊弹簧：临界阻尼（ζ = 1.0），无过冲；时长压进 0.22s 上限。
    ///
    /// `settlingDuration` 在临界阻尼下约 0.4s，那是「数学上完全静止」的
    /// 时间；视觉上 0.22s 时振幅已不足 1%，再等只会显得拖沓。因此显式
    /// 截断到 `panelEnter`，让动画在几乎不可察觉的残差处收尾。
    private static func pillSpring(keyPath: String, from: Any, to: Any) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.mass = 1
        spring.stiffness = 900
        spring.damping = 60
        spring.initialVelocity = 0
        spring.fromValue = from
        spring.toValue = to
        spring.duration = min(spring.settlingDuration, Duration.panelEnter)
        spring.isRemovedOnCompletion = true
        return spring
    }

    /// 按图层锚点把 frame 换算成 position，兼容任意 anchorPoint。
    private static func position(for frame: CGRect, in layer: CALayer) -> CGPoint {
        CGPoint(
            x: frame.minX + layer.anchorPoint.x * frame.width,
            y: frame.minY + layer.anchorPoint.y * frame.height
        )
    }

    /// 改 frame 时关掉隐式动画，避免与显式弹簧互相叠加。
    private static func setFrameWithoutImplicitAnimation(_ frame: CGRect, on layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = frame
        CATransaction.commit()
    }

    // MARK: - 微按压

    /// 细腻的按压反馈：按下缩到 0.97，松手顺滑复原。
    ///
    /// 只动 `transform`，不碰 frame / 约束，因此不会引起任何布局抖动；
    /// 3% 的幅度在 Retina 上「看得见但说不出哪里变了」，正是 Apple
    /// 原生按钮的克制量级。减弱动态时仍然保留最终状态（按压仍然成立），
    /// 只是不做过渡。
    ///
    /// - Parameters:
    ///   - layer: 控件的 backing layer。
    ///   - pressed: `true` 为按下，`false` 为松开。
    static func animateMicroPress(_ layer: CALayer, pressed: Bool) {
        let scale: CGFloat = pressed ? 0.97 : 1.0
        let targetTransform = centeredScaleTransform(scale: scale, in: layer)
        guard !prefersReducedMotion else {
            layer.removeAnimation(forKey: AnimationKey.microPress)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = targetTransform
            CATransaction.commit()
            return
        }

        let currentTransform = (layer.presentation() ?? layer).transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = targetTransform
        CATransaction.commit()

        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = currentTransform
        animation.toValue = targetTransform
        animation.duration = Duration.micro
        animation.timingFunction = snappyEaseOut
        animation.isRemovedOnCompletion = true
        layer.add(animation, forKey: AnimationKey.microPress)
    }

    /// 可选图层的便捷重载：图层不可用时静默跳过。
    static func animateMicroPress(_ layer: CALayer?, pressed: Bool) {
        guard let layer else { return }
        animateMicroPress(layer, pressed: pressed)
    }

    /// 围绕视觉中心缩放的 transform。
    ///
    /// 视图的 backing layer 在 macOS 上锚点是 `(0, 0)`（position 就是
    /// frame 原点），直接缩放会往左下角跑；这里按锚点补一个半程平移，
    /// 让缩放严格发生在中心。
    private static func centeredScaleTransform(scale: CGFloat, in layer: CALayer) -> CATransform3D {
        // 平移分量必须与缩放分量并列写在矩阵里：`CATransform3DTranslate`
        // 的拼接顺序会让位移再被缩放一次，按 0.97 缩放时视觉中心偏掉。
        let dx = layer.bounds.width * (0.5 - layer.anchorPoint.x) * (1 - scale)
        let dy = layer.bounds.height * (0.5 - layer.anchorPoint.y) * (1 - scale)
        var transform = CATransform3DIdentity
        transform.m11 = scale
        transform.m22 = scale
        transform.m41 = dx
        transform.m42 = dy
        return transform
    }

    // MARK: - 色彩过渡

    /// 统一缓动的色彩 / 属性过渡封装。
    ///
    /// `NSAnimationContext` 负责曲线与时长，闭包里只需写目标值。
    /// 减弱动态时把时长压到 0：闭包照常执行，状态照常变化，只是没有过渡。
    ///
    /// - Parameters:
    ///   - duration: 过渡时长，默认标准 0.18s。
    ///   - changes: 在动画上下文内执行的状态变更。
    static func animateColorTransition(
        duration: TimeInterval = Duration.standard,
        changes: () -> Void
    ) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = prefersReducedMotion ? 0 : max(0, duration)
            context.timingFunction = smoothEaseInOut
            context.allowsImplicitAnimation = true
            changes()
        }
    }

    // MARK: - 色彩插值

    /// 在两种（可能是动态）颜色之间按进度插值。
    ///
    /// 自绘控件没有可动画的图层属性，悬停过渡靠「进度 → 混合色 → 重绘」
    /// 完成。两端直接返回原始颜色，保证静止态的渲染与旧版逐像素一致；
    /// 只有中间帧才解析成 sRGB 固定色。
    ///
    /// - Parameters:
    ///   - from: 起始颜色（进度 0）。
    ///   - to: 目标颜色（进度 1）。
    ///   - progress: 0…1 的插值进度。
    ///   - appearance: 用于解析动态色的当前外观。
    static func blend(
        _ from: NSColor,
        _ to: NSColor,
        progress: CGFloat,
        appearance: NSAppearance
    ) -> NSColor {
        let t = min(max(progress, 0), 1)
        if t <= 0 { return from }
        if t >= 1 { return to }

        var resolvedFrom = from
        var resolvedTo = to
        appearance.performAsCurrentDrawingAppearance {
            resolvedFrom = from.usingColorSpace(.sRGB) ?? from
            resolvedTo = to.usingColorSpace(.sRGB) ?? to
        }

        // 预乘 Alpha 线性插值：避免把「不透明深色」与「低透明度纯白」或 `.clear` 混合时
        // 在过渡中段产生亮度尖峰（深色模式下 hover 白闪一下）或发灰发脏。
        let a0 = resolvedFrom.alphaComponent
        let a1 = resolvedTo.alphaComponent
        let alpha = min(max(a0 + (a1 - a0) * t, 0), 1)
        guard alpha > 0.000_1 else { return .clear }

        func premulMix(_ c0: CGFloat, _ c1: CGFloat) -> CGFloat {
            let premul = (c0 * a0) * (1 - t) + (c1 * a1) * t
            return min(max(premul / alpha, 0), 1)
        }
        return NSColor(
            srgbRed: premulMix(resolvedFrom.redComponent, resolvedTo.redComponent),
            green: premulMix(resolvedFrom.greenComponent, resolvedTo.greenComponent),
            blue: premulMix(resolvedFrom.blueComponent, resolvedTo.blueComponent),
            alpha: alpha
        )
    }

    // MARK: - 贝塞尔进度求值

    /// 用 `snappyEaseOut` 曲线把线性时间进度映射为视觉进度。
    ///
    /// 自绘悬停过渡需要「和 CA 曲线完全一致」的数值曲线，否则同一屏幕
    /// 上按钮的悬停和胶囊的滑行会呈现两种速度感。
    static func snappyProgress(_ progress: CGFloat) -> CGFloat {
        cubicBezierProgress(progress, x1: 0.22, y1: 1.0, x2: 0.36, y2: 1.0)
    }

    /// 求三次贝塞尔缓动在给定时间进度上的输出值。
    ///
    /// 先用牛顿迭代由 x(t)=progress 解出参数 t，再代回 y(t)。
    /// 曲线在定义域内单调，6 次迭代足以收敛到亚像素精度。
    static func cubicBezierProgress(
        _ progress: CGFloat,
        x1: CGFloat,
        y1: CGFloat,
        x2: CGFloat,
        y2: CGFloat
    ) -> CGFloat {
        let target = min(max(progress, 0), 1)
        guard target > 0, target < 1 else { return target }

        var parameter = target
        for _ in 0..<6 {
            let x = cubicCoordinate(parameter, control1: x1, control2: x2)
            let derivative = cubicDerivative(parameter, control1: x1, control2: x2)
            guard abs(derivative) > 0.000_001 else { break }
            parameter -= (x - target) / derivative
            parameter = min(max(parameter, 0), 1)
        }
        return cubicCoordinate(parameter, control1: y1, control2: y2)
    }

    /// 三次贝塞尔某一维在参数 t 处的取值（P0 = 0，P3 = 1）。
    private static func cubicCoordinate(_ t: CGFloat, control1: CGFloat, control2: CGFloat) -> CGFloat {
        let inverse = 1 - t
        return 3 * inverse * inverse * t * control1
            + 3 * inverse * t * t * control2
            + t * t * t
    }

    /// 三次贝塞尔某一维在参数 t 处的导数。
    private static func cubicDerivative(_ t: CGFloat, control1: CGFloat, control2: CGFloat) -> CGFloat {
        let inverse = 1 - t
        return 3 * inverse * inverse * control1
            + 6 * inverse * t * (control2 - control1)
            + 3 * t * t * (1 - control2)
    }
}

// MARK: - 悬停进度驱动

/// 自绘控件的悬停 / 聚焦过渡驱动。
///
/// AppKit 的自绘控件没有「悬停透明度」这种可动画属性，直接二值切换会
/// 像开关灯一样生硬。这里用 60Hz 的短生命周期计时器把进度从当前值推进
/// 到目标值（0.12s，与 `Duration.micro` 同一节奏），只驱动宿主重绘。
///
/// 生命周期纪律：
/// - 宿主只被 `weak` 持有，驱动随宿主一起销毁；
/// - 计时器只捕获 `weak self`，宿主先走时下一帧就自行 invalidate；
/// - 到达目标立即停表，静止状态下不占用任何主线程时间。
@MainActor
final class AnShotHoverFade {

    /// 当前插值进度（0 = 静止态，1 = 完全悬停 / 聚焦态）。
    private(set) var value: CGFloat = 0

    private weak var host: NSView?
    private var timer: Timer?
    private var startValue: CGFloat = 0
    private var targetValue: CGFloat = 0
    private var startTime: CFTimeInterval = 0
    private let duration: TimeInterval

    /// - Parameters:
    ///   - host: 需要重绘的宿主视图（弱引用）。
    ///   - duration: 过渡时长，默认与微交互同为 0.12s。
    init(host: NSView, duration: TimeInterval = AnShotMotion.Duration.micro) {
        self.host = host
        self.duration = duration
    }

    /// 设定目标进度。
    ///
    /// - Parameters:
    ///   - target: 0…1；悬停进入传 1，离开传 0。
    ///   - animated: `false` 或系统减弱动态时立即落位。
    func setTarget(_ target: CGFloat, animated: Bool = true) {
        let clamped = min(max(target, 0), 1)
        guard clamped != targetValue else { return }
        targetValue = clamped

        guard animated, !AnShotMotion.prefersReducedMotion else {
            stopTimer()
            value = clamped
            host?.needsDisplay = true
            return
        }

        startValue = value
        startTime = CACurrentMediaTime()
        scheduleTimerIfNeeded()
    }

    /// 立即落位到指定进度（用于控件被移出窗口等需要硬复位的场景）。
    func reset(to newValue: CGFloat = 0) {
        stopTimer()
        targetValue = min(max(newValue, 0), 1)
        value = targetValue
        host?.needsDisplay = true
    }

    private func scheduleTimerIfNeeded() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            // 宿主已销毁：计时器没有存在意义，立刻自行退场。
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                self.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let elapsed = CACurrentMediaTime() - startTime
        let raw = duration > 0 ? min(1, elapsed / duration) : 1
        let eased = AnShotMotion.snappyProgress(CGFloat(raw))
        value = startValue + (targetValue - startValue) * eased
        if raw >= 1 {
            value = targetValue
            stopTimer()
        }
        host?.needsDisplay = true
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
