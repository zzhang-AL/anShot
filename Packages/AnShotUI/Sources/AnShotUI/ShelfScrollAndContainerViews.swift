//
//  ShelfScrollAndContainerViews.swift
//  AnShotUI
//
//  灵动暂存坞 120Hz 物理惯性滚动视图与卡片容器。
//

import AnShotCore
import AppKit
import ApplicationServices
import QuartzCore

// MARK: - 横向滚动区

/// 弱引用桥接 `CADisplayLink`，用于 `ShelfHorizontalScrollView` 的 120Hz 物理惯性驱动。
@MainActor
private final class ShelfScrollDisplayLinkProxy: NSObject {
    weak var owner: ShelfHorizontalScrollView?

    init(owner: ShelfHorizontalScrollView) {
        self.owner = owner
    }

    @available(macOS 14.0, *)
    @objc func onDisplayLink(_ link: CADisplayLink) {
        owner?.handleScrollDisplayLink(link)
    }
}

/// 横向卡片/胶囊滚动视图：统一接管触控板双指滑动、120Hz 物理惯性滑行与鼠标滚轮平滑阻尼滚动。
///
/// 设计要点：
/// 1. 不将横向事件回退给 `super.scrollWheel`，避免非激活 `NSPanel` 与纵向滚轮混用时撕裂 AppKit 手势状态机；
/// 2. 采用横向优先智能主轴解析：已锁横轴防斜滑抽搐，且绝不因起手微小斜偏锁死纵轴吞掉横滑，无 phase 平滑鼠标永不锁轴；
/// 3. 触控板离手后支持双保险惯性接力：系统原生 `momentumPhase` 正常时无缝透传，若缺失、提前 `.cancelled` 或高速断流，
///    自动由 120Hz 指数惯性物理引擎无缝接棒滑完剩余距离；
/// 4. 外接离散/高精度鼠标统一驱动 120Hz 柔顺追赶与动量滑行，空闲时彻底释放 `CADisplayLink` 与全部 Timer，保证 0 唤醒 0 CPU。
/// 暂存坞滚动视图主轴方向（顶部/底部/浮窗采用横向，左/右侧边抽屉采用纵向）。
enum ShelfScrollAxis: Equatable, Sendable {
    case horizontal
    case vertical
}

final class ShelfHorizontalScrollView: NSScrollView {

    /// 当前滚动主轴（默认横向；切至左/右侧边抽屉时切换为纵向并共享同一套 120Hz 物理惯性引擎）。
    var scrollAxis: ShelfScrollAxis = .horizontal {
        didSet {
            guard oldValue != scrollAxis else { return }
            stopAllMomentumAndPhysics()
            hasHorizontalScroller = (scrollAxis == .horizontal)
            hasVerticalScroller = (scrollAxis == .vertical)
        }
    }

    private enum GestureAxis {
        case horizontal
        case vertical
    }

    private enum PhysicsMode {
        case idle
        /// 外接鼠标滚轮平滑目标追赶（丝滑插值 + 动量连滚）。
        case smoothTarget(targetOffset: CGFloat)
        /// 120Hz 指数阻尼惯性滑行（`pt/s`）。
        case momentum(velocity: CGFloat)
    }

    /// 普通外接鼠标离散滚轮（非精确像素事件）的单行像素步长。
    static let discreteLineStep: CGFloat = 32

    /// 指数惯性阻尼系数（略低于原生高摩擦，带来丝绸般悠长自然的滑行手感）。
    private static let momentumDecayRate: CGFloat = 2.45
    /// 外接鼠标目标追赶刚度（兼顾首帧跟手与柔润收尾，无生硬急停感）。
    private static let smoothTargetStiffness: CGFloat = 9.2
    /// 惯性最大初速度上限（`pt/s`），避免猛甩飞过头。
    private static let maxMomentumVelocity: CGFloat = 5600
    /// 判定系统原生惯性在高速中被异常掐断/断流的速度阈值（`pt/s`）。
    private static let interruptedMomentumHandoffSpeed: CGFloat = 140
    /// 高速离手后过早收到 `.ended` 的时间窗（小于 140ms 绝不可能是自然减速停稳，必为系统过早截断）。
    private static let prematureMomentumEndWindow: CFTimeInterval = 0.14

    /// 成功滚动偏移变化后的轻量回调。
    var onDidScroll: (() -> Void)?
    /// 滚动/惯性活跃状态变化回调（true = 正在滑动或惯性滑行，应冻结卡片 hover 避免抢镜与重绘）。
    var onScrollActivityChanged: ((Bool) -> Void)?

    /// 当前是否正在由代码内部推进滚动偏移（供外部跳过重复的 boundsDidChange 回调）。
    private(set) var isApplyingInternalScroll = false

    /// 当前是否处于活跃滚动或惯性滑行期（含停稳前短暂冷静期）。
    private(set) var isActivelyScrolling = false {
        didSet {
            if oldValue != isActivelyScrolling {
                onScrollActivityChanged?(isActivelyScrolling)
            }
        }
    }

    /// 当前 120Hz 物理滚动驱动是否处于活跃态。
    var isPhysicsAnimating: Bool {
        if case .idle = physicsMode { return false }
        return true
    }

    #if DEBUG
    /// 测试开关：允许在 `window == nil` 的无头单测中强制启用物理惯性引擎进行逐帧断言。
    var forcePhysicsInHeadlessForTesting = false

    /// 测试观测别名：当前 120Hz 物理滚动驱动是否处于活跃态。
    var isPhysicsAnimatingForTesting: Bool { isPhysicsAnimating }
    #endif

    private var lockedGestureAxis: GestureAxis?
    private var gestureAccumulatedX: CGFloat = 0
    private var gestureAccumulatedY: CGFloat = 0
    private var lastScrollerFlashTimestamp: CFTimeInterval = 0

    // 触控板离手速度追踪与系统惯性断流接力
    private var velocitySamples: [(timestamp: CFTimeInterval, offsetDelta: CGFloat)] = []
    private var systemMomentumSamples: [(timestamp: CFTimeInterval, offsetDelta: CGFloat)] = []
    private var pendingReleaseVelocity: CGFloat = 0
    private var lastReleaseTimestamp: CFTimeInterval = 0
    private var lastMomentumDirection: CGFloat = 0
    private var lastMomentumEndTimestamp: CFTimeInterval = 0
    private var fallbackMomentumTimer: Timer?
    private var momentumWatchdogTimer: Timer?
    private var preciseWheelCoastTimer: Timer?
    private var hoverResumeCooldownTimer: Timer?
    private var receivingSystemMomentum = false

    // 外接鼠标连滚加速与高精度无 phase 滚轮速度追踪
    private var lastWheelTimestamp: CFTimeInterval = 0
    private var lastWheelSign: CGFloat = 0
    private var consecutiveWheelCount: Int = 0
    private var preciseWheelSamples: [(timestamp: CFTimeInterval, offsetDelta: CGFloat)] = []

    // 120Hz 物理驱动状态
    private var physicsMode: PhysicsMode = .idle
    private var physicsDisplayLinkObj: AnyObject?
    private var physicsFallbackTimer: Timer?
    private var lastPhysicsTimestamp: CFTimeInterval = 0

    private var shouldRunAsyncPhysics: Bool {
        #if DEBUG
        return window != nil || forcePhysicsInHeadlessForTesting
        #else
        return window != nil
        #endif
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopAllMomentumAndPhysics()
        }
    }

    isolated deinit {
        fallbackMomentumTimer?.invalidate()
        momentumWatchdogTimer?.invalidate()
        preciseWheelCoastTimer?.invalidate()
        hoverResumeCooldownTimer?.invalidate()
        physicsFallbackTimer?.invalidate()
        if #available(macOS 14.0, *), let link = physicsDisplayLinkObj as? CADisplayLink {
            link.invalidate()
        }
    }

    /// 停止全部进行中的惯性与 120Hz 定时器（面板收起或重置内容时调用）。
    func stopAllMomentumAndPhysics() {
        fallbackMomentumTimer?.invalidate()
        fallbackMomentumTimer = nil
        momentumWatchdogTimer?.invalidate()
        momentumWatchdogTimer = nil
        preciseWheelCoastTimer?.invalidate()
        preciseWheelCoastTimer = nil
        hoverResumeCooldownTimer?.invalidate()
        hoverResumeCooldownTimer = nil
        receivingSystemMomentum = false
        pendingReleaseVelocity = 0
        lastReleaseTimestamp = 0
        velocitySamples.removeAll(keepingCapacity: true)
        systemMomentumSamples.removeAll(keepingCapacity: true)
        preciseWheelSamples.removeAll(keepingCapacity: true)
        lockedGestureAxis = nil
        gestureAccumulatedX = 0
        gestureAccumulatedY = 0
        stopPhysicsDriver()
        isActivelyScrolling = false
    }

    private func markScrollActivityPulse() {
        isActivelyScrolling = true
        hoverResumeCooldownTimer?.invalidate()
        // 缩短滚停后的解冻等待至 45ms，停稳瞬间立即交还 hover 响应，彻底消除「滑完发呆」的迟钝感。
        let timer = Timer(timeInterval: 0.045, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hoverResumeCooldownTimer = nil
                // 仅当系统原生惯性、看门狗、兜底定时器和自研 120Hz 物理引擎全部静止时，才恢复卡片 hover。
                if !self.receivingSystemMomentum
                    && self.fallbackMomentumTimer == nil
                    && self.momentumWatchdogTimer == nil
                    && self.preciseWheelCoastTimer == nil
                    && !self.isPhysicsAnimating
                {
                    self.isActivelyScrolling = false
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverResumeCooldownTimer = timer
    }

    override func scrollWheel(with event: NSEvent) {
        let maxOffset = maxScrollOffset()
        guard maxOffset > 0 else { return }

        let phase = event.phase
        let momentum = event.momentumPhase
        let isTrackpadGesture = !phase.isEmpty || !momentum.isEmpty

        // 1. 外接鼠标滚轮（含普通离散滚轮，以及不带 phase/momentumPhase 的高刷/罗技平滑鼠标）：
        //    统一进入 120Hz 平滑追赶 + 高精流惯性滑行，彻底消除生硬跳动与一滑就停感。
        if !isTrackpadGesture {
            let delta = resolvedPrimaryDelta(for: event)
            guard abs(delta) > 0.001 else { return }
            markScrollActivityPulse()
            handleMouseWheelOffset(-delta, precise: event.hasPreciseScrollingDeltas, maxOffset: maxOffset)
            return
        }

        // 2. 系统原生触控板惯性帧（momentumPhase）：
        //    收到有效惯性位移时实时透传并追踪速度；若在非激活面板/卡片区被系统提前 .cancelled 或突然断流，
        //    立即由 120Hz 物理惯性引擎无缝接棒滑完剩余惯性，彻底告别「一滑动就停止」！
        if !momentum.isEmpty {
            let delta = resolvedPrimaryDelta(for: event)
            let now = CACurrentMediaTime()
            if abs(delta) >= 0.4 {
                fallbackMomentumTimer?.invalidate()
                fallbackMomentumTimer = nil
                receivingSystemMomentum = true
                stopPhysicsDriver()
                markScrollActivityPulse()

                let offsetDelta = -delta
                recordSample(offsetDelta: offsetDelta, now: now, into: &systemMomentumSamples)
                let moved = applyScrollOffsetDelta(offsetDelta, revealScroller: true)
                if moved && shouldRunAsyncPhysics && !momentum.contains(.ended) && !momentum.contains(.cancelled) {
                    scheduleSystemMomentumWatchdog()
                }
            }

            if momentum.contains(.ended) || momentum.contains(.cancelled) {
                momentumWatchdogTimer?.invalidate()
                momentumWatchdogTimer = nil
                let wasCancelled = momentum.contains(.cancelled)
                let wasReceiving = receivingSystemMomentum
                receivingSystemMomentum = false

                let handoffVelocity = resolveInterruptedMomentumVelocity(
                    now: now,
                    wasCancelled: wasCancelled,
                    wasReceivingSystemFrames: wasReceiving,
                    maxOffset: maxOffset
                )
                velocitySamples.removeAll(keepingCapacity: true)
                systemMomentumSamples.removeAll(keepingCapacity: true)
                pendingReleaseVelocity = 0

                if shouldRunAsyncPhysics, let handoffVelocity {
                    fallbackMomentumTimer?.invalidate()
                    fallbackMomentumTimer = nil
                    markScrollActivityPulse()
                    startMomentumPhysics(initialVelocity: handoffVelocity)
                } else {
                    markScrollActivityPulse()
                }
            }
            return
        }

        // 3. 触控板手指直接接触阶段（phase）：
        //    注意：绝不在 .mayBegin（手指虚搭触控板边缘）时刹停上一段惯性；仅真正开始新一轮滚动 (.began) 或产生真实位移时才打断。
        if phase.contains(.began) {
            fallbackMomentumTimer?.invalidate()
            fallbackMomentumTimer = nil
            momentumWatchdogTimer?.invalidate()
            momentumWatchdogTimer = nil
            preciseWheelCoastTimer?.invalidate()
            preciseWheelCoastTimer = nil
            receivingSystemMomentum = false
            pendingReleaseVelocity = 0
            velocitySamples.removeAll(keepingCapacity: true)
            systemMomentumSamples.removeAll(keepingCapacity: true)
            stopPhysicsDriver()
        }

        let delta = resolvedPrimaryDelta(for: event)
        let now = CACurrentMediaTime()

        if abs(delta) > 0.001 {
            if isPhysicsAnimating || fallbackMomentumTimer != nil || momentumWatchdogTimer != nil {
                fallbackMomentumTimer?.invalidate()
                fallbackMomentumTimer = nil
                momentumWatchdogTimer?.invalidate()
                momentumWatchdogTimer = nil
                stopPhysicsDriver()
            }
            markScrollActivityPulse()
            let offsetDelta = -delta
            recordSample(offsetDelta: offsetDelta, now: now, into: &velocitySamples)
            _ = applyScrollOffsetDelta(offsetDelta, revealScroller: true)
        }

        if phase.contains(.cancelled) {
            velocitySamples.removeAll(keepingCapacity: true)
            pendingReleaseVelocity = 0
            return
        }

        if phase.contains(.ended) {
            var releaseVelocity = computeVelocity(from: velocitySamples, now: now, maxIdleGap: 0.115)
            velocitySamples.removeAll(keepingCapacity: true)
            guard abs(releaseVelocity) >= 24 else {
                pendingReleaseVelocity = 0
                return
            }

            // 连续快速同向扫动平滑增益（轻松翻越几十张卡片），单次轻滑保持 1:1 精准手感。
            let direction: CGFloat = releaseVelocity >= 0 ? 1 : -1
            if direction == lastMomentumDirection, now - lastMomentumEndTimestamp < 0.35 {
                releaseVelocity = min(
                    max(releaseVelocity * 1.28, -Self.maxMomentumVelocity),
                    Self.maxMomentumVelocity
                )
            }
            lastMomentumDirection = direction
            lastMomentumEndTimestamp = now
            lastReleaseTimestamp = now
            pendingReleaseVelocity = releaseVelocity

            markScrollActivityPulse()
            // 若 16ms 内系统下发真实有效位移的 momentumPhase，则先由系统透传并配断流看门狗；
            // 若系统未下发则自动启动 120Hz 苹果同款指数惯性滑行！
            #if DEBUG
            if window == nil && forcePhysicsInHeadlessForTesting {
                startMomentumPhysics(initialVelocity: releaseVelocity)
            } else if shouldRunAsyncPhysics {
                scheduleFallbackMomentum(velocity: releaseVelocity)
            }
            #else
            if shouldRunAsyncPhysics {
                scheduleFallbackMomentum(velocity: releaseVelocity)
            }
            #endif
        }
    }

    /// 供键盘翻页或测试直接驱动横向偏移（`offsetDelta > 0` 向右查看后续内容）。
    @discardableResult
    func scrollHorizontally(by offsetDelta: CGFloat, revealScroller: Bool = false) -> Bool {
        stopAllMomentumAndPhysics()
        return applyScrollOffsetDelta(offsetDelta, revealScroller: revealScroller)
    }

    /// 供侧边竖向抽屉或测试直接驱动纵向偏移（`offsetDelta > 0` 向下查看后续内容）。
    @discardableResult
    func scrollVertically(by offsetDelta: CGFloat, revealScroller: Bool = false) -> Bool {
        stopAllMomentumAndPhysics()
        return applyScrollOffsetDelta(offsetDelta, revealScroller: revealScroller)
    }

    /// 按当前主轴解析滚动增量。
    func resolvedPrimaryDelta(for event: NSEvent) -> CGFloat {
        switch scrollAxis {
        case .horizontal:
            return resolvedHorizontalDelta(for: event)
        case .vertical:
            return resolvedVerticalDelta(for: event)
        }
    }

    /// 纵向抽屉模式滚动增量解析（正值向上回滚，负值向下浏览后续卡片）。
    func resolvedVerticalDelta(for event: NSEvent) -> CGFloat {
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        guard event.hasPreciseScrollingDeltas else {
            lockedGestureAxis = nil
            gestureAccumulatedX = 0
            gestureAccumulatedY = 0
            let primary = abs(dy) >= abs(dx) ? dy : dx
            return primary * Self.discreteLineStep
        }

        let phase = event.phase
        let momentum = event.momentumPhase
        if phase.isEmpty && momentum.isEmpty {
            lockedGestureAxis = nil
            gestureAccumulatedX = 0
            gestureAccumulatedY = 0
            return abs(dy) > 0.001 ? dy : dx
        }

        if phase.contains(.mayBegin) || phase.contains(.began) {
            lockedGestureAxis = nil
            gestureAccumulatedX = 0
            gestureAccumulatedY = 0
        }
        defer {
            if phase.contains(.cancelled)
                || momentum.contains(.ended)
                || momentum.contains(.cancelled)
            {
                lockedGestureAxis = nil
                gestureAccumulatedX = 0
                gestureAccumulatedY = 0
            }
        }

        if lockedGestureAxis == nil {
            gestureAccumulatedX += abs(dx)
            gestureAccumulatedY += abs(dy)
            if max(gestureAccumulatedX, gestureAccumulatedY) >= 4.0 {
                lockedGestureAxis = (gestureAccumulatedY >= gestureAccumulatedX * 0.75) ? .vertical : .horizontal
            }
        } else if lockedGestureAxis == .horizontal && abs(dy) > max(3.5, abs(dx) * 1.5) {
            lockedGestureAxis = .vertical
        }

        switch lockedGestureAxis {
        case .vertical:
            return dy
        case .horizontal:
            return dx
        case nil:
            return (abs(dy) >= abs(dx) * 0.65 && abs(dy) > 0.001) ? dy : dx
        }
    }

    #if DEBUG
    /// 供单元测试确定性推进 120Hz 物理步长。
    func stepScrollPhysicsForTesting(dt: CGFloat) {
        advancePhysics(dt: dt)
    }
    #endif

    /// 将触控板连续像素事件与外接鼠标离散滚轮事件统一解析为横向滚动增量（正值向左回滚，负值向右前进）。
    func resolvedHorizontalDelta(for event: NSEvent) -> CGFloat {
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        // 1. 离散外接鼠标滚轮（hasPreciseScrollingDeltas == false）：单位为「行」，需乘以步长避免每格只动 1~3px。
        guard event.hasPreciseScrollingDeltas else {
            lockedGestureAxis = nil
            gestureAccumulatedX = 0
            gestureAccumulatedY = 0
            let primary = abs(dx) >= abs(dy) ? dx : dy
            return primary * Self.discreteLineStep
        }

        let phase = event.phase
        let momentum = event.momentumPhase

        // 2. 无 phase/momentumPhase 的高精度鼠标或第三方平滑驱动（如罗技 MX 横滚轮 / Mos）：
        //    绝不持久化锁轴（否则历史纵滑会永久锁死后续横滑！），每帧横向优先取主分量。
        if phase.isEmpty && momentum.isEmpty {
            lockedGestureAxis = nil
            gestureAccumulatedX = 0
            gestureAccumulatedY = 0
            if abs(dx) >= abs(dy) * 0.45 && abs(dx) > 0.001 {
                return dx
            }
            return dy
        }

        // 3. 触控板 / Magic Mouse 精确手势流：横向优先锁轴，斜滑不抽搐，且绝不因起手微小斜偏锁死纵轴吞掉横向滑动！
        if phase.contains(.mayBegin) || phase.contains(.began) {
            lockedGestureAxis = nil
            gestureAccumulatedX = 0
            gestureAccumulatedY = 0
        }

        defer {
            if phase.contains(.cancelled)
                || momentum.contains(.ended)
                || momentum.contains(.cancelled)
            {
                lockedGestureAxis = nil
                gestureAccumulatedX = 0
                gestureAccumulatedY = 0
            }
        }

        if lockedGestureAxis == nil {
            gestureAccumulatedX += abs(dx)
            gestureAccumulatedY += abs(dy)
            if max(gestureAccumulatedX, gestureAccumulatedY) >= 4.0 {
                // 横向优先倾斜保护：只要横向分量达到纵向的 75% 即判定为横向滚动，避免斜滑起手误锁纵轴。
                lockedGestureAxis = (gestureAccumulatedX >= gestureAccumulatedY * 0.75) ? .horizontal : .vertical
            }
        } else if lockedGestureAxis == .vertical && abs(dx) > max(3.5, abs(dy) * 1.5) {
            // 若起手误锁了纵轴，但用户随后明确转向左右横滑，立刻切回横轴消费 dx，杜绝「滑不动/一滑就停」。
            lockedGestureAxis = .horizontal
        }

        switch lockedGestureAxis {
        case .horizontal:
            return dx
        case .vertical:
            return dy
        case nil:
            return (abs(dx) >= abs(dy) * 0.65 && abs(dx) > 0.001) ? dx : dy
        }
    }

    // MARK: - 120Hz 物理惯性与平滑滚动引擎

    private func handleMouseWheelOffset(_ rawOffsetDelta: CGFloat, precise: Bool, maxOffset: CGFloat) {
        // 无窗口单元测试（未开启物理测试模式）保持同步立即到位，保证确定性断言。
        if !shouldRunAsyncPhysics {
            _ = applyScrollOffsetDelta(rawOffsetDelta, revealScroller: true)
            return
        }

        let now = CACurrentMediaTime()
        let sign: CGFloat = rawOffsetDelta >= 0 ? 1 : -1
        if now - lastWheelTimestamp < 0.24, sign == lastWheelSign {
            consecutiveWheelCount = min(consecutiveWheelCount + 1, 8)
        } else {
            consecutiveWheelCount = 0
            preciseWheelSamples.removeAll(keepingCapacity: true)
        }
        lastWheelTimestamp = now
        lastWheelSign = sign

        // 连续快速同向滚轮平滑增益（最高 2.6x），轻松横跨几十张卡片；单格滚动保持精准步幅。
        let accel: CGFloat = precise ? 1.45 : (1.0 + CGFloat(consecutiveWheelCount) * 0.20)
        let scaledDelta = rawOffsetDelta * accel

        let currentOffset = currentScrollOffset
        let baseOffset: CGFloat
        if case .smoothTarget(let existingTarget) = physicsMode {
            // 若反向滚动，以当前实际位置为基准立刻掉头，手感干脆不拖尾。
            let existingDir = existingTarget - currentOffset
            if existingDir * scaledDelta < 0 {
                baseOffset = currentOffset
            } else {
                baseOffset = existingTarget
            }
        } else {
            baseOffset = currentOffset
        }

        let nextTarget = min(max(0, baseOffset + scaledDelta), maxOffset)
        if abs(nextTarget - currentOffset) < 0.25 {
            preciseWheelCoastTimer?.invalidate()
            preciseWheelCoastTimer = nil
            stopPhysicsDriver()
            return
        }

        physicsMode = .smoothTarget(targetOffset: nextTarget)
        if hasActivePrimaryScroller {
            flashOverlayScrollerIfIdle()
        }
        startPhysicsDriver()

        // 高精度无 phase 鼠标（如罗技横滚轮 / 平滑滚轮驱动）：追踪速度，停拨后丝滑续出自然惯性尾韵。
        if precise {
            recordSample(offsetDelta: scaledDelta, now: now, into: &preciseWheelSamples)
            schedulePreciseWheelCoastHandoff()
        }
    }

    private func schedulePreciseWheelCoastHandoff() {
        preciseWheelCoastTimer?.invalidate()
        guard window != nil else { return }
        let timer = Timer(timeInterval: 0.036, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.preciseWheelCoastTimer = nil
                let now = CACurrentMediaTime()
                let velocity = self.computeVelocity(from: self.preciseWheelSamples, now: now, maxIdleGap: 0.09)
                self.preciseWheelSamples.removeAll(keepingCapacity: true)
                guard abs(velocity) >= 180 else { return }
                self.markScrollActivityPulse()
                self.startMomentumPhysics(initialVelocity: velocity * 0.85)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        preciseWheelCoastTimer = timer
    }

    private func recordSample(
        offsetDelta: CGFloat,
        now: CFTimeInterval,
        into buffer: inout [(timestamp: CFTimeInterval, offsetDelta: CGFloat)]
    ) {
        buffer.append((timestamp: now, offsetDelta: offsetDelta))
        let cutoff = now - 0.12
        if buffer.count > 18 {
            buffer.removeAll { $0.timestamp < cutoff }
        }
    }

    private func computeVelocity(
        from samples: [(timestamp: CFTimeInterval, offsetDelta: CGFloat)],
        now: CFTimeInterval,
        maxIdleGap: CFTimeInterval
    ) -> CGFloat {
        let cutoff = now - 0.12
        let recent = samples.filter { $0.timestamp >= cutoff }
        guard !recent.isEmpty else { return 0 }
        // 若离手前最后一次有效移动已停顿超过阈值，视为用户刻意刹停，不再触发惯性。
        if let last = recent.last, now - last.timestamp > maxIdleGap {
            return 0
        }
        let totalDelta = recent.reduce(CGFloat(0)) { $0 + $1.offsetDelta }
        let span: CFTimeInterval
        if recent.count >= 2, let first = recent.first, let last = recent.last {
            span = max(0.012, last.timestamp - first.timestamp)
        } else {
            span = 0.016
        }
        let avgVelocity = totalDelta / CGFloat(span)
        // 兼容离手最后一帧手指轻微减速导致的瞬时衰减：取窗口均速与近三帧尾速中更具代表性的方向速度。
        let tail = recent.suffix(3)
        let tailDelta = tail.reduce(CGFloat(0)) { $0 + $1.offsetDelta }
        let tailSpan: CFTimeInterval =
            tail.count >= 2
            ? max(0.010, (tail.last!.timestamp - tail.first!.timestamp))
            : 0.016
        let tailVelocity = tailDelta / CGFloat(tailSpan)
        let chosen: CGFloat = (avgVelocity * tailVelocity > 0 && abs(tailVelocity) > abs(avgVelocity))
            ? (avgVelocity * 0.45 + tailVelocity * 0.55)
            : avgVelocity
        return min(max(chosen, -Self.maxMomentumVelocity), Self.maxMomentumVelocity)
    }

    /// 判定系统 `momentumPhase` 是否在高速滑行中被异常取消或过早截断，并返回接力初速度。
    private func resolveInterruptedMomentumVelocity(
        now: CFTimeInterval,
        wasCancelled: Bool,
        wasReceivingSystemFrames: Bool,
        maxOffset: CGFloat
    ) -> CGFloat? {
        let currentOffset = currentScrollOffset
        let measuredSystemVel = computeVelocity(from: systemMomentumSamples, now: now, maxIdleGap: 0.09)
        let isPrematureEnd = lastReleaseTimestamp > 0 && (now - lastReleaseTimestamp) < Self.prematureMomentumEndWindow

        let candidate: CGFloat
        if abs(measuredSystemVel) >= Self.interruptedMomentumHandoffSpeed {
            candidate = measuredSystemVel
        } else if (wasCancelled || isPrematureEnd),
                  abs(pendingReleaseVelocity) >= Self.interruptedMomentumHandoffSpeed
        {
            // 系统只发了 0~1 帧便提前结束/取消：沿用离手速度接力（微幅衰减模拟已走过的首帧）。
            candidate = pendingReleaseVelocity * (wasReceivingSystemFrames ? 0.85 : 1.0)
        } else {
            return nil
        }

        // 已抵边界时自然停泊，不再多余续滑。
        if (currentOffset <= 0.5 && candidate < 0) || (currentOffset >= maxOffset - 0.5 && candidate > 0) {
            return nil
        }
        return candidate
    }

    /// 系统原生 `momentumPhase` 断流看门狗：若 32ms 内未再收到后续惯性帧而瞬时速度仍高，由 120Hz 引擎无缝接棒。
    private func scheduleSystemMomentumWatchdog() {
        momentumWatchdogTimer?.invalidate()
        guard window != nil else { return }
        let timer = Timer(timeInterval: 0.032, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.momentumWatchdogTimer = nil
                guard self.receivingSystemMomentum else { return }
                let maxOffset = self.maxScrollOffset()
                let now = CACurrentMediaTime()
                let handoff = self.resolveInterruptedMomentumVelocity(
                    now: now,
                    wasCancelled: true,
                    wasReceivingSystemFrames: true,
                    maxOffset: maxOffset
                )
                self.receivingSystemMomentum = false
                self.systemMomentumSamples.removeAll(keepingCapacity: true)
                self.pendingReleaseVelocity = 0
                if let handoff {
                    self.markScrollActivityPulse()
                    self.startMomentumPhysics(initialVelocity: handoff)
                } else {
                    self.markScrollActivityPulse()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        momentumWatchdogTimer = timer
    }

    private func scheduleFallbackMomentum(velocity: CGFloat) {
        fallbackMomentumTimer?.invalidate()
        let clamped = min(max(velocity, -Self.maxMomentumVelocity), Self.maxMomentumVelocity)
        let timer = Timer(timeInterval: 0.016, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.fallbackMomentumTimer = nil
                guard !self.receivingSystemMomentum else { return }
                self.pendingReleaseVelocity = 0
                self.startMomentumPhysics(initialVelocity: clamped)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackMomentumTimer = timer
    }

    private func startMomentumPhysics(initialVelocity: CGFloat) {
        let clamped = min(max(initialVelocity, -Self.maxMomentumVelocity), Self.maxMomentumVelocity)
        guard abs(clamped) >= 24 else {
            stopPhysicsDriver()
            return
        }
        physicsMode = .momentum(velocity: clamped)
        startPhysicsDriver()
    }

    private func startPhysicsDriver() {
        lastPhysicsTimestamp = CACurrentMediaTime()
        if window == nil {
            // 无窗口单测由 `stepScrollPhysicsForTesting(dt:)` 同步推进，不创建常驻定时器。
            return
        }

        if #available(macOS 14.0, *) {
            if physicsDisplayLinkObj == nil {
                let proxy = ShelfScrollDisplayLinkProxy(owner: self)
                let link = displayLink(
                    target: proxy,
                    selector: #selector(ShelfScrollDisplayLinkProxy.onDisplayLink(_:))
                )
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                physicsDisplayLinkObj = link
            }
            return
        }

        if physicsFallbackTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepPhysicsFrame(timestamp: CACurrentMediaTime())
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            physicsFallbackTimer = timer
        }
    }

    private func stopPhysicsDriver() {
        physicsMode = .idle
        if #available(macOS 14.0, *), let link = physicsDisplayLinkObj as? CADisplayLink {
            link.invalidate()
        }
        physicsDisplayLinkObj = nil
        physicsFallbackTimer?.invalidate()
        physicsFallbackTimer = nil
        if isActivelyScrolling
            && !receivingSystemMomentum
            && fallbackMomentumTimer == nil
            && momentumWatchdogTimer == nil
            && preciseWheelCoastTimer == nil
        {
            markScrollActivityPulse()
        }
    }

    @available(macOS 14.0, *)
    fileprivate func handleScrollDisplayLink(_ link: CADisplayLink) {
        stepPhysicsFrame(timestamp: link.timestamp)
    }

    private func stepPhysicsFrame(timestamp: CFTimeInterval) {
        if case .idle = physicsMode {
            stopPhysicsDriver()
            return
        }
        let rawDt: CGFloat
        if lastPhysicsTimestamp > 0, timestamp > lastPhysicsTimestamp {
            rawDt = CGFloat(timestamp - lastPhysicsTimestamp)
        } else {
            rawDt = 1.0 / 120.0
        }
        lastPhysicsTimestamp = timestamp
        let dt = min(max(rawDt, 1.0 / 240.0), 1.0 / 30.0)
        advancePhysics(dt: dt)
    }

    private var currentScrollOffset: CGFloat {
        scrollAxis == .horizontal ? contentView.bounds.origin.x : contentView.bounds.origin.y
    }

    private var hasActivePrimaryScroller: Bool {
        scrollAxis == .horizontal ? hasHorizontalScroller : hasVerticalScroller
    }

    private func maxScrollOffset() -> CGFloat {
        guard let documentView else { return 0 }
        switch scrollAxis {
        case .horizontal:
            return max(0, documentView.frame.width - contentView.bounds.width)
        case .vertical:
            return max(0, documentView.frame.height - contentView.bounds.height)
        }
    }

    private func advancePhysics(dt: CGFloat) {
        let maxOffset = maxScrollOffset()
        guard maxOffset > 0 else {
            stopPhysicsDriver()
            return
        }

        switch physicsMode {
        case .idle:
            stopPhysicsDriver()

        case .smoothTarget(let targetOffset):
            let clampedTarget = min(max(0, targetOffset), maxOffset)
            let current = currentScrollOffset
            let remaining = clampedTarget - current
            if abs(remaining) <= 0.35 {
                _ = applyScrollToAbsoluteOffset(clampedTarget, maxOffset: maxOffset, revealScroller: false)
                stopPhysicsDriver()
                return
            }
            let factor = 1 - exp(-Self.smoothTargetStiffness * dt)
            let nextOffset = current + remaining * factor
            _ = applyScrollToAbsoluteOffset(nextOffset, maxOffset: maxOffset, revealScroller: false)

        case .momentum(let velocity):
            let decay = exp(-Self.momentumDecayRate * dt)
            // 指数衰减速度的精确积分位移，比离散欧拉法在任意帧率（60/120Hz）下都保持恒定滑行距离。
            let delta = velocity * (1 - decay) / Self.momentumDecayRate
            let nextVelocity = velocity * decay

            let current = currentScrollOffset
            let unclampedNext = current + delta
            let clampedNext = min(max(0, unclampedNext), maxOffset)
            let hitBoundary = (clampedNext <= 0.001 && velocity < 0)
                || (clampedNext >= maxOffset - 0.001 && velocity > 0)

            _ = applyScrollToAbsoluteOffset(clampedNext, maxOffset: maxOffset, revealScroller: false)

            if hitBoundary || abs(nextVelocity) < 14 {
                stopPhysicsDriver()
            } else {
                physicsMode = .momentum(velocity: nextVelocity)
            }
        }
    }

    @discardableResult
    private func applyScrollOffsetDelta(_ offsetDelta: CGFloat, revealScroller: Bool) -> Bool {
        let maxOffset = maxScrollOffset()
        guard maxOffset > 0 else { return false }
        let target = min(max(0, currentScrollOffset + offsetDelta), maxOffset)
        return applyScrollToAbsoluteOffset(target, maxOffset: maxOffset, revealScroller: revealScroller)
    }

    @discardableResult
    private func applyScrollToAbsoluteOffset(_ targetOffset: CGFloat, maxOffset: CGFloat, revealScroller: Bool) -> Bool {
        let clip = contentView
        let clamped = min(max(0, targetOffset), maxOffset)
        let current = currentScrollOffset
        guard abs(clamped - current) > 0.001 else { return false }

        isApplyingInternalScroll = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let nextOrigin = scrollAxis == .horizontal
            ? NSPoint(x: clamped, y: 0)
            : NSPoint(x: 0, y: clamped)
        clip.setBoundsOrigin(nextOrigin)
        reflectScrolledClipView(clip)
        CATransaction.commit()
        isApplyingInternalScroll = false

        if revealScroller && hasActivePrimaryScroller {
            flashOverlayScrollerIfIdle()
        }
        onDidScroll?()
        return true
    }

    /// 仅在静止超过 1.2 秒后的新一次滚动起手时轻闪一次 overlay 滚动条，避免 120Hz 滚动帧内反复重排抢帧。
    private func flashOverlayScrollerIfIdle() {
        let now = CACurrentMediaTime()
        guard now - lastScrollerFlashTimestamp >= 1.2 else { return }
        lastScrollerFlashTimestamp = now
        flashScrollers()
    }
}

// MARK: - 卡片容器

/// 横向虚拟化卡片容器：支持按需懒建卡片视图，仅在内存与视图树中保留可见视口及左右缓冲区的少量卡片（<= 10 张），
/// 彻底消除百卡滚动全量重绘与数百张离屏 NSView/CALayer 内存驻留。
final class ShelfCardsContainerView: NSView {

    /// 卡片排列模式：顶部/底部/浮窗采用横向单排，左右侧边抽屉采用竖向双列网格。
    enum LayoutMode: Equatable, Sendable {
        case horizontal
        case verticalGrid(columns: Int)
    }

    var layoutMode: LayoutMode = .horizontal {
        didSet {
            guard oldValue != layoutMode else { return }
            for index in mountedIndexRange {
                mountedCard(at: index)?.frame = frameForCard(at: index)
            }
            needsLayout = true
            needsDisplay = true
        }
    }

    /// 竖向双列抽屉在「暖意晾衣绳」主题下，为每行可见卡片绘制一根随卡片同步滚动的专属细绳，
    /// 使银灰衣夹逐像素咬合在每排绳子上，彻底消除固定单绳在纵向滚动时的悬空穿帮。
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard case .verticalGrid(let columns) = layoutMode,
              virtualTheme == .clothesline,
              totalCardCount > 0,
              bounds.width > 60
        else { return }

        let cols = max(1, columns)
        let totalRows = (totalCardCount + cols - 1) / cols
        let strideY = ShelfCardView.viewSize.height + verticalSpacing
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: .clothesline, isDark: dark)

        let firstRow = max(0, Int(floor((dirtyRect.minY - topInset - 16) / strideY)))
        let lastRow = min(totalRows - 1, Int(ceil((dirtyRect.maxY - topInset + 16) / strideY)))
        guard firstRow <= lastRow else { return }

        let leftX: CGFloat = 12
        let rightX: CGFloat = bounds.width - 12
        let sheenColor = palette.rope.blended(withFraction: 0.55, of: .white) ?? palette.rope

        for row in firstRow...lastRow {
            // 衣夹金属扣精确位于单张卡片内部 y ≈ 5.2，绳子微垂 2.2pt 正好穿过夹口。
            let y = topInset + CGFloat(row) * strideY + 4.8
            let path = NSBezierPath()
            path.move(to: NSPoint(x: leftX, y: y))
            path.curve(
                to: NSPoint(x: rightX, y: y),
                controlPoint1: NSPoint(x: bounds.width * 0.33, y: y + 2.4),
                controlPoint2: NSPoint(x: bounds.width * 0.67, y: y + 2.4)
            )

            let ambient = path.copy() as? NSBezierPath
            ambient?.lineWidth = 3.0
            palette.rope.withAlphaComponent(0.10).setStroke()
            ambient?.stroke()

            let shadowPath = path.copy() as? NSBezierPath
            shadowPath?.lineWidth = 1.8
            palette.rope.withAlphaComponent(0.24).setStroke()
            shadowPath?.stroke()

            path.lineWidth = 1.0
            palette.rope.setStroke()
            path.stroke()

            let sheen = path.copy() as? NSBezierPath
            sheen?.lineWidth = 0.45
            sheenColor.withAlphaComponent(0.55).setStroke()
            sheen?.stroke()

            for x in [leftX + 3, rightX - 3] {
                let knot = NSRect(x: x - 1.5, y: y - 1.5, width: 3.0, height: 3.0)
                palette.rope.withAlphaComponent(0.90).setFill()
                NSBezierPath(ovalIn: knot).fill()
            }
        }
    }

    /// 预建卡片列表（仅测试直接注入 `setCards(_:)` 时使用；生产数据驱动路径保持为空以实现 O(可见数) 内存）。
    private(set) var cardViews: [ShelfCardView] = []
    private(set) var mountedIndexRange: Range<Int> = 0..<0

    // 生产数据驱动虚拟化数据源与按需挂载表
    private var virtualItems: [ShelfClipboardItem] = []
    private var virtualTheme: TopDockShelfTheme = .liquidGlass
    private weak var virtualController: TopDockShelfController?
    private var virtualRotationProvider: ((Int) -> CGFloat)?
    private var mountedVirtualCards: [Int: ShelfCardView] = [:]

    /// 当前键盘高亮选中的卡片序号（nil 表示未激活键盘选卡）。
    private(set) var selectedIndex: Int?
    /// 当前选中项的稳定 ID（用于数据刷新后尽可能保持选中同一条）。
    private var selectedItemID: UUID?

    /// 当前被鼠标悬停的卡片（供未用方向键选卡时，鼠标悬停按 Space 直接快速预览）。
    var activeHoveredCardView: ShelfCardView? { activeHoveredCard }

    /// 获取指定序号对应的数据条目。
    func item(at index: Int) -> ShelfClipboardItem? {
        if !cardViews.isEmpty {
            return (index >= 0 && index < cardViews.count) ? cardViews[index].item : nil
        }
        return (index >= 0 && index < virtualItems.count) ? virtualItems[index] : nil
    }

    /// 获取当前键盘选中的数据条目。
    var selectedItem: ShelfClipboardItem? {
        guard let selectedIndex else { return nil }
        return item(at: selectedIndex)
    }

    /// 获取已挂载的卡片视图（用于快速预览定位锚点或播放反馈胶囊）。
    func mountedCardView(at index: Int) -> ShelfCardView? {
        mountedCard(at: index)
    }

    /// 精确设置键盘选中序号（纯 GPU 切换焦点描边，零 CPU 整卡重绘）。
    func setSelectedIndex(_ newIndex: Int?) {
        let clamped: Int?
        if let idx = newIndex, totalCardCount > 0 {
            clamped = max(0, min(totalCardCount - 1, idx))
        } else {
            clamped = nil
        }
        if clamped == selectedIndex {
            selectedItemID = clamped.flatMap { item(at: $0)?.id }
            return
        }
        let previous = selectedIndex
        selectedIndex = clamped
        selectedItemID = clamped.flatMap { item(at: $0)?.id }
        if let previous {
            mountedCard(at: previous)?.isKeyboardSelected = false
        }
        if let clamped {
            mountedCard(at: clamped)?.isKeyboardSelected = true
        }
    }

    /// 在当前卡片布局中按方向键步进移动选中焦点（横排支持左右，侧边双列网格支持完整二维上下左右）。
    @discardableResult
    func moveSelection(dx: Int, dy: Int) -> Int? {
        let total = totalCardCount
        guard total > 0 else {
            setSelectedIndex(nil)
            return nil
        }
        guard let current = selectedIndex else {
            setSelectedIndex(0)
            return 0
        }

        let target: Int
        switch layoutMode {
        case .horizontal:
            let delta = dx != 0 ? dx : dy
            target = max(0, min(total - 1, current + delta))
        case .verticalGrid(let columns):
            let cols = max(1, columns)
            if dx != 0 {
                target = max(0, min(total - 1, current + dx))
            } else {
                let candidate = current + dy * cols
                if candidate >= 0 && candidate < total {
                    target = candidate
                } else if dy > 0 {
                    target = total - 1
                } else {
                    target = current % cols
                }
            }
        }
        setSelectedIndex(target)
        return target
    }

    /// 当前数据总数（兼容预建模式与按需虚拟化模式）。
    var totalCardCount: Int {
        cardViews.isEmpty ? virtualItems.count : cardViews.count
    }

    #if DEBUG
    /// 测试观测：当前内存与视图树中实际存活的卡片视图数量。
    var liveCardViewCountForTesting: Int {
        cardViews.isEmpty ? mountedVirtualCards.count : cardViews.count
    }
    #endif

    var topInset: CGFloat = 6 {
        didSet {
            guard oldValue != topInset else { return }
            for index in mountedIndexRange {
                mountedCard(at: index)?.frame = frameForCard(at: index)
            }
        }
    }
    var sideInset: CGFloat = 14
    var spacing: CGFloat = 10
    var verticalSpacing: CGFloat = 8
    var bottomInset: CGFloat = 10

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    /// 生产入口：仅保存轻量数据数组，按需在 `syncVisibleCards` 中懒建可见缓冲区卡片，滑出即销毁释放。
    func setItems(
        _ items: [ShelfClipboardItem],
        theme: TopDockShelfTheme,
        controller: TopDockShelfController?,
        rotationProvider: @escaping (Int) -> CGFloat
    ) {
        let previousSelectedID = selectedItemID
        let hadSelection = (selectedIndex != nil)
        unmountAllMountedCards()
        cardViews.removeAll(keepingCapacity: false)
        virtualItems = items
        virtualTheme = theme
        virtualController = controller
        virtualRotationProvider = rotationProvider
        mountedIndexRange = 0..<0
        if hadSelection {
            if let previousSelectedID, let matched = items.firstIndex(where: { $0.id == previousSelectedID }) {
                selectedIndex = matched
                selectedItemID = previousSelectedID
            } else if !items.isEmpty {
                selectedIndex = 0
                selectedItemID = items[0].id
            } else {
                selectedIndex = nil
                selectedItemID = nil
            }
        } else {
            selectedIndex = nil
            selectedItemID = nil
        }
        needsLayout = true
        needsDisplay = true
    }

    /// 测试兼容入口：直接注入预建卡片数组并沿用相同视口虚拟化挂载逻辑。
    func setCards(_ cards: [ShelfCardView]) {
        unmountAllMountedCards()
        virtualItems.removeAll(keepingCapacity: false)
        virtualRotationProvider = nil
        virtualController = nil
        mountedIndexRange = 0..<0
        cardViews = cards
        needsLayout = true
    }

    /// 彻底卸载全部已挂载卡片并释放离屏纹理与视图引用。
    func releaseAllMountedCards() {
        unmountAllMountedCards()
        mountedIndexRange = 0..<0
    }

    private func unmountAllMountedCards() {
        activeHoveredCard = nil
        if !mountedVirtualCards.isEmpty {
            for card in mountedVirtualCards.values {
                card.layer?.transform = CATransform3DIdentity
                card.layer?.opacity = 1
                card.removeFromSuperview()
                card.releaseCachedSurface()
            }
            mountedVirtualCards.removeAll(keepingCapacity: false)
        }
        for index in mountedIndexRange where index < cardViews.count {
            let card = cardViews[index]
            card.layer?.transform = CATransform3DIdentity
            card.layer?.opacity = 1
            card.removeFromSuperview()
            card.releaseCachedSurface()
        }
    }

    private func mountedCard(at index: Int) -> ShelfCardView? {
        if !cardViews.isEmpty {
            return index < cardViews.count ? cardViews[index] : nil
        }
        return mountedVirtualCards[index]
    }

    private func ensureCard(at index: Int) -> ShelfCardView? {
        if !cardViews.isEmpty {
            return index < cardViews.count ? cardViews[index] : nil
        }
        if let existing = mountedVirtualCards[index] {
            return existing
        }
        guard index >= 0 && index < virtualItems.count else { return nil }
        let card = ShelfCardView(
            item: virtualItems[index],
            theme: virtualTheme,
            rotationDegrees: virtualRotationProvider?(index) ?? 0,
            shortcutIndex: index < 9 ? (index + 1) : nil,
            controller: virtualController
        )
        card.isKeyboardSelected = (index == selectedIndex)
        mountedVirtualCards[index] = card
        return card
    }

    private weak var activeHoveredCard: ShelfCardView?

    /// 滚动或惯性滑行期间冻结卡片悬停高亮，防止指针下方呼啸而过的卡片反复触发 hover 动画抢帧与刹停错觉；
    /// 滚停解冻瞬间立刻按当前指针位置激活下方卡片，实现零迟钝跟手反馈。
    var isHoverSuspendedForScrolling = false {
        didSet {
            guard oldValue != isHoverSuspendedForScrolling else { return }
            if isHoverSuspendedForScrolling {
                clearActiveHoverIfNeeded()
            } else {
                refreshHoverUnderCurrentPointer()
            }
        }
    }

    /// 真正的 O(1) 互斥悬停协调：同卡直接短路，切换时仅重置上一张卡片，绝不遍历全部卡片反复打断退场动画。
    func setActiveHoveredCard(_ active: ShelfCardView?) {
        guard !isHoverSuspendedForScrolling else {
            clearActiveHoverIfNeeded()
            return
        }
        guard activeHoveredCard !== active else { return }
        if let previous = activeHoveredCard {
            previous.resetHoverState(animated: true)
        }
        activeHoveredCard = active
    }

    /// 滚停解冻后立刻主动探测指针下方卡片并激活 hover，无需用户额外晃动鼠标。
    func refreshHoverUnderCurrentPointer() {
        guard !isHoverSuspendedForScrolling, let window, window.isVisible else { return }
        let screenPoint = NSEvent.mouseLocation
        guard window.frame.contains(screenPoint) else { return }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let localPoint = convert(windowPoint, from: nil)
        guard visibleRect.contains(localPoint) else { return }
        for index in mountedIndexRange {
            if let card = mountedCard(at: index), card.frame.contains(localPoint) {
                setActiveHoveredCard(card)
                card.activateHoverFromPointerSync(windowPoint: windowPoint)
                return
            }
        }
    }

    /// 滚动过程中 O(1) 瞬时清除当前悬停高亮（跳过 60Hz 过渡光栅化，避免滚动起手期与 120Hz 动画抢帧）。
    func clearActiveHoverIfNeeded() {
        guard let active = activeHoveredCard else { return }
        activeHoveredCard = nil
        active.resetHoverState(animated: false)
    }

    /// 清空全部已挂载卡片悬停态（鼠标离开面板或面板收起时调用）。
    func clearAllHoverStates() {
        activeHoveredCard = nil
        for index in mountedIndexRange {
            mountedCard(at: index)?.resetHoverState()
        }
    }

    /// 刷新已挂载卡片外观缓存（深浅色切换时调用）。
    func invalidateAllCardVisuals() {
        if !cardViews.isEmpty {
            for card in cardViews {
                card.invalidateCardVisual()
            }
        } else {
            for card in mountedVirtualCards.values {
                card.invalidateCardVisual()
            }
        }
    }

    /// 展开/收起期间对当前可见卡片施加纯 GPU 中心向外微涟漪编排（零 CPU 重绘，运动矢量严格对齐当前停靠形态方向）。
    func applyRevealChoreography(
        progress: CGFloat,
        isExpanding: Bool,
        viewportCenterX: CGFloat,
        viewportCenterY: CGFloat = 0,
        placement: TopDockShelfPlacement = .topNotch
    ) {
        let clampedProgress = max(0, min(1, progress))
        let strideX = ShelfCardView.viewSize.width + spacing
        let strideY = ShelfCardView.viewSize.height + verticalSpacing

        for index in mountedIndexRange {
            guard let card = mountedCard(at: index), let cardLayer = card.layer else { continue }

            // 按与视口中轴的距离做对称微错峰（中心卡先行，向外每格仅错开 0.042 进度，总延迟 < 70ms）。
            let distanceInCards: CGFloat
            switch layoutMode {
            case .horizontal:
                distanceInCards = abs(card.frame.midX - viewportCenterX) / max(1, strideX)
            case .verticalGrid:
                distanceInCards = abs(card.frame.midY - viewportCenterY) / max(1, strideY)
            }
            let stagger = min(0.18, distanceInCards * 0.042)

            let localT: CGFloat
            if isExpanding {
                let span = max(0.18, 1.0 - stagger)
                localT = max(0, min(1, (clampedProgress - stagger) / span))
            } else {
                // 收起时外侧卡片略微先向内收束，再由中心归位，形成自然的回吸聚合感。
                let reverseDelay = min(0.10, max(0, 0.10 - distanceInCards * 0.025))
                let span = max(0.20, 1.0 - reverseDelay)
                localT = max(0, min(1, (clampedProgress - reverseDelay) / span))
            }

            // 苹果原生级三次缓出曲线：起手柔和、落定丝绸般停泊，绝无生硬跳变。
            let inv = 1 - localT
            let eased = 1 - inv * inv * inv
            let scale: CGFloat = isExpanding
                ? (0.955 + 0.045 * eased)
                : (0.968 + 0.032 * eased)

            let translateX: CGFloat
            let translateY: CGFloat
            let remain = 1 - eased
            switch placement {
            case .topNotch:
                translateX = 0
                translateY = (isExpanding ? -12.0 : -9.0) * remain
            case .bottomDock:
                translateX = 0
                translateY = (isExpanding ? 12.0 : 9.0) * remain
            case .floatingCenter:
                translateX = 0
                translateY = (isExpanding ? 5.0 : 4.0) * remain
            case .leftEdge:
                translateX = (isExpanding ? -14.0 : -10.0) * remain
                translateY = 0
            case .rightEdge:
                translateX = (isExpanding ? 14.0 : 10.0) * remain
                translateY = 0
            }

            // 围绕卡片自身几何中心缩放（保留 AppKit 默认 anchorPoint=(0,0) 不影响 frame 命中与布局）。
            let cx = card.bounds.midX
            let cy = card.bounds.midY
            var transform = CATransform3DIdentity
            transform = CATransform3DTranslate(
                transform,
                cx * (1 - scale) + translateX,
                cy * (1 - scale) + translateY,
                0
            )
            transform = CATransform3DScale(transform, scale, scale, 1)

            cardLayer.transform = transform
            cardLayer.opacity = Float(eased)
        }
    }

    /// 动画落定或中断复位时彻底清零全部卡片的 GPU 临时变换，确保滚动、悬停与拖拽零残留。
    func resetRevealChoreography() {
        for index in mountedIndexRange {
            guard let card = mountedCard(at: index) else { continue }
            card.layer?.transform = CATransform3DIdentity
            card.layer?.opacity = 1
        }
    }

    func requiredWidth() -> CGFloat {
        let total = totalCardCount
        guard total > 0 else { return 0 }
        switch layoutMode {
        case .horizontal:
            let count = CGFloat(total)
            return sideInset * 2 + count * ShelfCardView.viewSize.width + (count - 1) * spacing
        case .verticalGrid(let columns):
            let cols = max(1, columns)
            return sideInset * 2 + CGFloat(cols) * ShelfCardView.viewSize.width + CGFloat(cols - 1) * spacing
        }
    }

    func requiredHeight() -> CGFloat {
        let total = totalCardCount
        guard total > 0 else { return 0 }
        switch layoutMode {
        case .horizontal:
            return topInset + ShelfCardView.viewSize.height + bottomInset
        case .verticalGrid(let columns):
            let cols = max(1, columns)
            let rows = (total + cols - 1) / cols
            return topInset + bottomInset
                + CGFloat(rows) * ShelfCardView.viewSize.height
                + CGFloat(max(0, rows - 1)) * verticalSpacing
        }
    }

    func frameForCard(at index: Int) -> NSRect {
        switch layoutMode {
        case .horizontal:
            let stride = ShelfCardView.viewSize.width + spacing
            return NSRect(
                x: sideInset + CGFloat(index) * stride,
                y: topInset,
                width: ShelfCardView.viewSize.width,
                height: ShelfCardView.viewSize.height
            )
        case .verticalGrid(let columns):
            let cols = max(1, columns)
            let row = index / cols
            let col = index % cols
            let gridWidth = CGFloat(cols) * ShelfCardView.viewSize.width + CGFloat(cols - 1) * spacing
            let startX = bounds.width > gridWidth
                ? floor((bounds.width - gridWidth) * 0.5)
                : sideInset
            let strideX = ShelfCardView.viewSize.width + spacing
            let strideY = ShelfCardView.viewSize.height + verticalSpacing
            return NSRect(
                x: startX + CGFloat(col) * strideX,
                y: topInset + CGFloat(row) * strideY,
                width: ShelfCardView.viewSize.width,
                height: ShelfCardView.viewSize.height
            )
        }
    }

    /// 按当前可见区域做 O(可见数) 虚拟化挂载与卸载，并对缓冲卡片预热受控后台缩略图解码（严控常驻位图数）。
    func syncVisibleCards(for visibleRect: NSRect, bufferCount: Int = 1) {
        let total = totalCardCount
        guard total > 0 else {
            unmountAllMountedCards()
            mountedIndexRange = 0..<0
            return
        }

        let targetRange: Range<Int>
        switch layoutMode {
        case .horizontal:
            if visibleRect.width <= 1 {
                targetRange = 0..<min(total, 8)
            } else {
                let stride = ShelfCardView.viewSize.width + spacing
                let minX = max(0, visibleRect.minX - sideInset)
                let maxX = max(0, visibleRect.maxX - sideInset)
                let rawStart = Int(floor(minX / stride)) - bufferCount
                let rawEnd = Int(ceil(maxX / stride)) + bufferCount
                let lower = max(0, min(total, rawStart))
                let upper = max(lower, min(total, rawEnd))
                targetRange = lower..<upper
            }
        case .verticalGrid(let columns):
            let cols = max(1, columns)
            if visibleRect.height <= 1 {
                targetRange = 0..<min(total, cols * 4)
            } else {
                let strideY = ShelfCardView.viewSize.height + verticalSpacing
                let minY = max(0, visibleRect.minY - topInset)
                let maxY = max(0, visibleRect.maxY - topInset)
                let startRow = max(0, Int(floor(minY / strideY)) - bufferCount)
                let endRow = max(startRow, Int(ceil(maxY / strideY)) + bufferCount)
                let lower = max(0, min(total, startRow * cols))
                let upper = max(lower, min(total, endRow * cols))
                targetRange = lower..<upper
            }
        }

        if targetRange == mountedIndexRange && (!cardViews.isEmpty || mountedVirtualCards.count == targetRange.count) {
            return
        }

        // 卸载滑出视口缓冲区的卡片并回收离屏纹理（数据驱动模式下直接释放整张卡片视图），保持内存恒定在 ~9 张卡片。
        for index in mountedIndexRange where !targetRange.contains(index) && index < total {
            guard let card = mountedCard(at: index) else { continue }
            if activeHoveredCard === card {
                activeHoveredCard = nil
            }
            card.layer?.transform = CATransform3DIdentity
            card.layer?.opacity = 1
            card.removeFromSuperview()
            card.releaseCachedSurface()
            if cardViews.isEmpty {
                mountedVirtualCards.removeValue(forKey: index)
            }
        }

        // 挂载新进入视口缓冲区的卡片（数据驱动模式下按需懒建），并提前派发后台缩略图解码。
        for index in targetRange {
            guard let card = ensureCard(at: index) else { continue }
            let expectedFrame = frameForCard(at: index)
            if card.frame != expectedFrame {
                card.frame = expectedFrame
            }
            if card.superview !== self {
                addSubview(card)
            }
            card.isKeyboardSelected = (index == selectedIndex)
            card.preloadThumbnailIfNeeded()
        }

        mountedIndexRange = targetRange
    }

    override func layout() {
        super.layout()
        let fallbackRect: NSRect
        switch layoutMode {
        case .horizontal:
            fallbackRect = NSRect(x: 0, y: 0, width: 820, height: bounds.height)
        case .verticalGrid:
            fallbackRect = NSRect(x: 0, y: 0, width: bounds.width, height: 540)
        }
        let vis = (visibleRect.width > 1 && visibleRect.height > 1) ? visibleRect : fallbackRect
        syncVisibleCards(for: vis)
        for index in mountedIndexRange {
            guard let card = mountedCard(at: index) else { continue }
            let expectedFrame = frameForCard(at: index)
            if card.frame != expectedFrame {
                card.frame = expectedFrame
            }
        }
    }
}

