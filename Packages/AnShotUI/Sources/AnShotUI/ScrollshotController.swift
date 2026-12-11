//
//  ScrollshotController.swift
//  AnShotUI
//
//  滚动截图会话：抓帧循环 → 廉价变化检测 → 世界坐标追踪 → 拼接。
//
//  ── 为什么是「手动滚动」 ──────────────────────────────────
//
//  自动滚动要向系统投递合成的滚轮事件（`CGEvent.post(tap:)`），而那需要
//  **辅助功能权限**；本机实测未授权（见 auto-detect 的实测记录），也不该为了
//  长截图向用户再要一个权限。所以会话由用户自己滚动：
//  我们只负责按帧变化自适应采样，用户滚到哪就采到哪。
//
//  ── 「自适应」的含义 ──────────────────────────────────────
//
//  定时抓帧但不盲目处理：每一帧先与上一帧做**廉价抽样比较**，
//  画面没变就整帧跳过——连配准都不跑。只有真的变了才交给
//  `ScrollshotSession` 做配准与采纳决策。
//
//  ── 「上下滚动不反复采集」由谁保证 ────────────────────────
//
//  不由本文件保证，而是 `ScrollshotSession`：它拿相邻两帧配准出**有符号**的位移，
//  据此维护世界坐标。回滚帧与「回到已覆盖区」的帧在进入输出之前就被拦下，
//  既不会让最终拼接重复跑一遍配准，也不会占像素内存。
//  本文件只负责「按帧变化抓取」与「把结论转成界面」。
//
//  ── 会话期间画面可见性 ────────────────────────────────────
//
//  截图覆盖层必须隐藏：它盖住的是用户要滚的那个窗口，不隐藏就没法滚。
//  进度浮层则要留在屏幕上，且**不抢焦点**（用户还要继续滚下层应用）。
//

import AnShotCapture
import AnShotCore
import AppKit

/// 一次滚动截图会话。
@MainActor
final class ScrollshotController {

    /// 长截图完成时的期望后续交付出口（支持控制栏快捷按钮与 Carbon 瞬态热键直达）。
    enum FinishMode: Equatable, Sendable {
        case defaultResult
        case copy
        case save(forceAsk: Bool)
        case edit
        case ocr
    }

    /// 会话结果。
    struct Outcome {
        /// 拼好的长图；失败时为 nil。
        let image: CGImage?
        /// 逐帧决策记录（用于把「哪一帧因为什么被丢」交代给用户）。
        let plan: ScrollStitcher.Plan?
        /// 失败原因；成功时为 nil。
        let failure: String?
        /// 实际**采纳**进长图的帧数（不含被拦下的回滚、重复、瞬态帧）。
        let capturedFrames: Int
        /// 会话期间共抓取并提交了多少帧（含被拦下的）——诊断用，能看出回滚比例。
        let observedFrames: Int
        /// 收尾时是否仍未恢复对齐；已经采集的连续内容仍可保存。
        let stalled: Bool
        /// 本次完成的交付出口。
        let finishMode: FinishMode

        init(
            image: CGImage?,
            plan: ScrollStitcher.Plan?,
            failure: String?,
            capturedFrames: Int,
            observedFrames: Int,
            stalled: Bool,
            finishMode: FinishMode = .defaultResult
        ) {
            self.image = image
            self.plan = plan
            self.failure = failure
            self.capturedFrames = capturedFrames
            self.observedFrames = observedFrames
            self.stalled = stalled
            self.finishMode = finishMode
        }
    }

    /// 会话触到的上限。
    ///
    /// 与 `onStall` 是**两回事**，文案必须分开：
    ///
    /// * **上限**——已经采够了，该收尾（长图可用）；
    /// * **跟丢**——暂停收录，回滚到重叠内容可恢复（已采内容仍可保存）。
    ///
    /// 混成一句会把「可以点完成保存」说成「请重新开始」，让用户白丢一张
    /// 其实能用的长图。
    enum Limit {
        /// 输出高度上限（长图不能无限长：内存是 宽×高×4）。
        case outputHeight(Int)
        /// 抓帧数上限。
        case frameCount(Int)
    }

    /// 进度回调：已采纳帧数、已覆盖高度（像素）。
    var onProgress: ((Int, Int) -> Void)?
    /// 首帧已经抓到，可以开始滚动；避免冷启动时尚未建立基准就滚出一屏。
    var onReady: (() -> Void)?
    /// 预览回调：**整幅长图**的导航缩略图 + 当前位置标记 + 放大栏所需的坐标基准。
    ///
    /// 只在带来新内容、且距上次预览超过节流间隔时触发；首帧之前或生成失败为 nil。
    var onPreview: ((ScrollshotPreviewContent?) -> Void)?
    /// 结束回调（完成或失败）。
    var onFinish: ((Outcome) -> Void)?
    /// 跟丢回调（**会话进行中**，不是结束时的 `Outcome.stalled`）。
    ///
    /// 只在状态变化时上报，提示用户回滚到已采内容。
    var onStall: (() -> Void)?
    /// 重新对齐到已知内容，引导语恢复为正常滚动。
    var onRecovery: (() -> Void)?
    /// 触到上限回调（高度或帧数），每种各报一次。
    var onLimitReached: ((Limit) -> Void)?
    /// 自动翻页状态或速度档位变化回调（驱动轻量控制栏 UI 实时同步）。
    var onAutoScrollStateChanged: ((AutoScrollState, AutoScrollSpeed) -> Void)?
    /// 实时像素宽高与撤销可用性更新回调（宽、高、是否可撤销）。
    var onDimensionsChanged: ((Int, Int, Bool) -> Void)?
    /// 会话级 Carbon 瞬态热键 `Esc` 触发时的外部取消入口（让 `OverlayController` 同步收起选区框与控制栏）。
    var onExternalCancel: (() -> Void)?
    /// 自动翻页缺少辅助功能权限且用户点击切换按钮时触发授权引导。
    var onNeedsAccessibilityAction: (() -> Void)?

    private let capturer: ScreenCapturing
    private let selection: PixelRect
    private let selectionScreenRect: CGRect?
    private let displayID: CGDirectDisplayID
    private let scaleFactor: CGFloat
    private let options: ScrollStitcher.Options
    /// 增长轴。会话内部永远按**竖直**工作，横向靠出入口转置映射。
    private let axis: ScrollAxis
    private let autoScrollEnabledByDefault: Bool
    private var autoScrollSpeed: AutoScrollSpeed
    private let enableTransientHotKeys: Bool
    /// 需要从 ScreenCaptureKit 合成画面中显式排除的本应用窗口 ID。
    ///
    /// 与 `sharingType = .none` 构成双保险：控制栏、预览卡与选区边框都压在
    /// 选区附近，`.region` 截图若只依赖窗口自身声明，一旦系统忽略它，
    /// 每一帧都会把自家 UI 拼进长图。
    private let excludedWindowIDs: Set<CGWindowID>

    /// 可选像素级自动平滑翻页驱动器。
    private var autoScrollDriver: AutoScrollDriver?
    /// 会话级 Carbon 瞬态热键集合（会话结束/取消/销毁时多重兜底反注册）。
    private var transientHotKeys: TransientHotKeySet?

    /// 当前自动翻页状态（供控制栏与单测查询）。
    var currentAutoScrollState: AutoScrollState {
        autoScrollDriver?.state ?? .idle
    }

    /// 当前自动翻页速度。
    var currentAutoScrollSpeed: AutoScrollSpeed { autoScrollSpeed }

    /// 当前是否可撤销上一段拼接。
    var canUndoSegment: Bool { hudMetrics.canUndoSegment }

    /// 当前已覆盖长图在屏幕朝向下的实时像素尺寸（`W × H`）。
    var currentOutputPixelSize: (width: Int, height: Int) {
        let rawWidth = Int(selection.size.width.rounded())
        let rawHeight = max(1, hudMetrics.coveredWorldHeight)
        if axis == .horizontal {
            return (width: rawHeight, height: Int(selection.size.height.rounded()))
        }
        return (width: rawWidth, height: rawHeight)
    }

    /// 世界坐标追踪与采纳决策最新快照（仅首帧、采纳新段、撤销或收尾时同步，拒绝/重复帧仅更新轻量 hudMetrics 避免破坏后台数组 CoW）。
    private var sessionSnapshot: ScrollshotSession
    private var hudMetrics: ScrollshotSessionWorker.HUDMetrics
    /// 后台串行配准执行器：把像素转置、抽样对比与 `ScrollshotSession.submit` / `result` 移出主线程。
    private var worker: ScrollshotSessionWorker
    private var captureTask: Task<Void, Never>?
    /// 旧会话异步返回时不能提交到取消后重新启动的会话。
    private var sessionGeneration = 0
    private var isRunning = false
    private var isFinishing = false
    private var returnedWhileFinishing: CapturedFrame?
    private var captureFailure: String?
    /// 当前是否有一个 `tick` 正在执行。
    ///
    /// 自动采样与诊断调用都不能交错提交，否则会破坏世界坐标的先后顺序。
    /// `internal` 以便测试直接并发调用两次来验证闸门。
    private(set) var isTicking = false
    /// 当前暂停状态是否已上报；恢复后清零，避免每帧重复提示。
    private var hasReportedStall = false
    /// 高度 / 帧数上限是否已各报过一次。
    private var hasReportedHeightLimit = false
    private var hasReportedFrameLimit = false
    private var lastPreviewAt = Date.distantPast
    private var lastSubmittedAt = ContinuousClock.now
    private var nextCaptureInterval: TimeInterval

    /// 变化检测阈值：抽样比较的平均通道差超过它才进入配准。
    ///
    /// 定得太低会把鼠标悬停动画、光标闪烁这类噪声当成滚动；
    /// 定得太高则会漏掉缓慢滚动。3 是实测下的折中。
    private nonisolated static let changeThreshold = 3.0

    /// 目标抓帧间隔（秒）。默认最高 30 Hz，实际速率受抓帧与配准耗时约束。
    ///
    /// 实例化而非 `static`：测试需要注入一个远大于用例时长的间隔，
    /// 让自动采样在断言窗口内不触发，从而把「并发调用 `tick`」的影响隔离出来
    /// —— 否则闸门测试会被定时器自己的合法调用污染。
    private let frameInterval: TimeInterval

    /// 抓帧数上限：即使内容一直在变，也不无限抓下去。
    /// 输出本身的硬边界是 `ScrollshotSession.outputHeightLimit`
    /// （`maxOutputHeight` 与宽度感知的内存预算取小）。
    private static let maxFrames = 1200
    /// 回看已采内容不占图像内存，允许更多观察帧，但日志元数据仍有上限。
    private static let maxObservedFrames = 1200

    /// 预览节流间隔。预览要跑一次降采样，比配准便宜，但也没必要每帧都做。
    private static let previewInterval: TimeInterval = 0.15

    /// 导航缩略图的像素框：取进度浮层导航区在 2x 屏上的物理尺寸。
    ///
    /// 缩略图按它**等比 contain**：长图很长时会窄成一条，那是「整幅可见」的必然
    /// 结果，细节由浮层的放大栏按需取原图切片补上（见 `detailImage`）。
    private static let navigatorWidth = Int(ScrollshotProgressBar.navigatorPixelSize.width)
    private static let navigatorHeight = Int(ScrollshotProgressBar.navigatorPixelSize.height)

    init(
        capturer: ScreenCapturing,
        selection: PixelRect,
        displayID: CGDirectDisplayID,
        scaleFactor: CGFloat,
        options: ScrollStitcher.Options? = nil,
        axis: ScrollAxis = .vertical,
        frameInterval: TimeInterval = 1.0 / 30,
        selectionScreenRect: CGRect? = nil,
        autoScrollEnabled: Bool = false,
        autoScrollSpeed: AutoScrollSpeed = .normal,
        enableTransientHotKeys: Bool = false,
        excludedWindowIDs: Set<CGWindowID> = []
    ) {
        self.capturer = capturer
        self.selection = selection
        self.selectionScreenRect = selectionScreenRect
        self.displayID = displayID
        self.scaleFactor = scaleFactor
        self.axis = axis
        self.frameInterval = frameInterval
        self.nextCaptureInterval = frameInterval
        self.autoScrollEnabledByDefault = autoScrollEnabled
        self.autoScrollSpeed = autoScrollSpeed
        self.enableTransientHotKeys = enableTransientHotKeys
        self.excludedWindowIDs = excludedWindowIDs
        // 默认启用重叠加缝、首帧静默兜底、静态侧栏背景延展与窗口底角防黑角。
        let resolved = options ?? ScrollStitcher.Options(
            joinsInsideOverlap: true,
            retainsSourceFrames: false,
            allowsSingleFrameFallback: true,
            cleanStaticSidebar: true,
            detectBottomWindowCorners: true
        )
        self.options = resolved
        let initialSession = ScrollshotSession(options: resolved)
        self.sessionSnapshot = initialSession
        self.hudMetrics = ScrollshotSessionWorker.HUDMetrics(from: initialSession)
        self.worker = ScrollshotSessionWorker(options: resolved, axis: axis)
    }

    /// 响应 `Space` 或控制栏「暂停/继续」切换自动翻页。
    func toggleAutoScroll() {
        guard isRunning else { return }
        if autoScrollDriver == nil {
            installAutoScrollDriver()
            autoScrollDriver?.start()
            return
        }
        autoScrollDriver?.togglePauseResume()
    }

    /// 切换自动翻页速度档位（慢 / 标准 / 快）。
    func setAutoScrollSpeed(_ speed: AutoScrollSpeed) {
        autoScrollSpeed = speed
        autoScrollDriver?.speed = speed
        onAutoScrollStateChanged?(currentAutoScrollState, speed)
    }

    /// 控制栏鼠标悬停防抖回调：移入自动暂停滚轮投递，移出恢复。
    func setControlBarHovered(_ hovered: Bool) {
        autoScrollDriver?.setControlBarHovered(hovered)
    }

    /// 撤销上一段已拼接内容（响应 `⌘Z` 或控制栏「撤销」按钮）。
    @discardableResult
    func undoLastSegment() async -> Bool {
        guard isRunning, !isFinishing else { return false }
        let generation = sessionGeneration
        let result = await worker.undoLastSegment()
        guard result.didUndo, sessionGeneration == generation else { return false }
        sessionSnapshot = result.snapshot
        hudMetrics = result.hud
        emitDimensionsUpdate()
        lastPreviewAt = .distantPast
        emitPreviewIfDue()
        ScrollshotLogStore.shared.appendEvent("session-undo 撤销上一段，当前覆盖高=\(hudMetrics.coveredWorldHeight)")
        return true
    }

    private func installAutoScrollDriver() {
        guard autoScrollDriver == nil, let rect = selectionScreenRect else { return }
        let driver = AutoScrollDriver(
            selectionAppKitRect: rect,
            axis: axis,
            speed: autoScrollSpeed
        )
        driver.onStateChanged = { [weak self] state in
            guard let self else { return }
            self.onAutoScrollStateChanged?(state, self.autoScrollSpeed)
        }
        driver.onManualTakeover = { [weak self] in
            guard let self else { return }
            self.onAutoScrollStateChanged?(self.currentAutoScrollState, self.autoScrollSpeed)
        }
        driver.onReachedBottom = { [weak self] in
            guard let self else { return }
            self.onAutoScrollStateChanged?(.reachedBottom, self.autoScrollSpeed)
        }
        driver.onNeedsAccessibilityAction = { [weak self] in
            self?.onNeedsAccessibilityAction?()
        }
        autoScrollDriver = driver
    }

    private func installTransientHotKeysIfNeeded() {
        guard enableTransientHotKeys, transientHotKeys == nil else { return }
        transientHotKeys = TransientHotKeySet { [weak self] key in
            guard let self else { return }
            switch key {
            case .space:
                self.toggleAutoScroll()
            case .returnKey, .keypadEnter:
                Task { await self.finish(mode: .defaultResult) }
            case .escape:
                if let onExternalCancel = self.onExternalCancel {
                    onExternalCancel()
                } else {
                    self.cancel()
                }
            case .commandC:
                Task { await self.finish(mode: .copy) }
            case .commandS:
                Task { await self.finish(mode: .save(forceAsk: false)) }
            case .shiftCommandS:
                Task { await self.finish(mode: .save(forceAsk: true)) }
            case .commandZ:
                Task { _ = await self.undoLastSegment() }
            }
        }
    }

    private func teardownInputHooks() {
        autoScrollDriver?.stop()
        autoScrollDriver = nil
        transientHotKeys?.invalidateAll()
        transientHotKeys = nil
    }

    private func emitDimensionsUpdate() {
        let size = currentOutputPixelSize
        onDimensionsChanged?(size.width, size.height, hudMetrics.canUndoSegment)
    }

    /// 开始会话：先注册瞬态热键并抓首帧，随后启动自动翻页（若开启）并按间隔采样。
    func start() {
        guard !isRunning else { return }
        isRunning = true
        captureFailure = nil
        sessionGeneration += 1
        let generation = sessionGeneration
        installTransientHotKeysIfNeeded()
        // 日志分段：一次长截图 == 一次会话，异常时能把多次会话区分开。
        ScrollshotLogStore.shared.beginSession()
        captureTask = Task { [weak self] in
            guard let self else { return }
            // 首帧之前把自家浮窗 ID 下发给有界预取器：过滤器在流启动时固化，
            // 晚于首帧再设就无效了。为空时不发起 actor 跳转，保持测试抓帧时序不变。
            if !self.excludedWindowIDs.isEmpty,
               let buffered = self.capturer as? ScrollshotFrameCapturer {
                await buffered.setExcludedWindowIDs(self.excludedWindowIDs)
            }
            guard self.isRunning, self.sessionGeneration == generation, !Task.isCancelled else { return }
            await self.captureInitialFrame()
            guard self.isRunning, self.sessionGeneration == generation, !Task.isCancelled else { return }
            // 首次续抓也遵守注入的间隔，避免与就绪回调后的诊断调用争用闸门。
            do {
                try await Task.sleep(for: .seconds(self.frameInterval))
            } catch {
                return
            }
            // 串行续抓，不让慢帧碰到定时器刻度后再额外空等一个周期。
            while self.isRunning, self.sessionGeneration == generation, !Task.isCancelled {
                let began = ContinuousClock.now
                await self.tick()
                let remaining = (self.capturer is ScrollshotFrameCapturer ? .zero : Duration.seconds(self.nextCaptureInterval))
                    - began.duration(to: ContinuousClock.now)
                if remaining > .zero {
                    do {
                        try await Task.sleep(for: remaining)
                    } catch {
                        return
                    }
                }
            }
        }
    }

    /// 结束并拼接。
    func finish(mode: FinishMode = .defaultResult, waitForCaptureTask: Bool = true) async {
        guard isRunning else { return }
        let generation = sessionGeneration
        isFinishing = true
        isRunning = false
        teardownInputHooks()
        let activeTask = captureTask
        captureTask?.cancel()
        captureTask = nil

        if let buffered = capturer as? ScrollshotFrameCapturer {
            let pending = await buffered.stopAndDrain()
            if waitForCaptureTask { await activeTask?.value }
            guard sessionGeneration == generation else { return }
            let frames = (returnedWhileFinishing.map { [$0] } ?? []) + pending
            returnedWhileFinishing = nil
            let observedNow = hudMetrics.observedFrameCount
            let remainingSlots = max(0, Self.maxObservedFrames - observedNow)
            for frame in frames.prefix(remainingSlots) {
                await processCapturedFrame(frame, began: Date(), generation: generation)
                guard sessionGeneration == generation else { return }
            }
            let dropped = await buffered.droppedFrames
            ScrollshotLogStore.shared.appendEvent("capture-buffer 峰值=\(await buffered.peakBufferedFrames) 丢弃=\(dropped)")
        }
        // 取消可能发生在「停止抓帧 / 排空缓冲」的 await 期间：`cancel()` 会递增
        // `sessionGeneration`，此处必须再确认一次。结果已作废时不能发预览，更不能
        // 调用 `onFinish`——它会把长图写进剪贴板（调用方在 OverlayController）。
        guard sessionGeneration == generation else { return }
        isFinishing = false
        // 收尾不受节流影响，导航和明细的坐标必须覆盖刚处理完的最后几帧。
        lastPreviewAt = .distantPast
        emitPreviewIfDue()

        let finished = await worker.finishAndReset()
        guard sessionGeneration == generation else { return }
        sessionSnapshot = finished.freshSnapshot
        hudMetrics = ScrollshotSessionWorker.HUDMetrics(from: finished.freshSnapshot)
        ScrollshotLogStore.shared.appendEvent(
            "session-finish 采纳=\(finished.capturedFrames) 观察=\(finished.observedFrames) 输出高=\(finished.outputHeight) 跟丢=\(finished.stalled)"
        )
        // 跟丢结束时，结果窗必须有一句人类可读的「为什么到此为止」，
        // 否则用户只看到一张明显不完整的长图却没有任何解释。
        // 会话核心通常已经产出未对齐提醒，这里只在缺失时补一条，绝不重复。
        let finalPlan = finished.plan.map { plan in
            ScrollStitcher.Plan(
                frames: plan.frames,
                seamRows: plan.seamRows,
                outputWidth: plan.outputWidth,
                outputHeight: plan.outputHeight,
                warnings: Self.warningsIncludingStallNotice(plan.warnings, stalled: finished.stalled)
            )
        }
        onFinish?(Outcome(
            image: finished.image,
            plan: finalPlan,
            failure: captureFailure ?? finished.failure,
            capturedFrames: finished.capturedFrames,
            observedFrames: finished.observedFrames,
            stalled: finished.stalled,
            finishMode: mode
        ))
    }

    /// 收尾告警归一化：会话末尾仍未恢复对齐时，补一条「已自动结束」说明。
    ///
    /// 判重是必要的：会话核心在末尾未恢复时已经会产出「仍有未对齐的画面……」
    /// 这类提示，再追加一条只会让结果窗的告警卡片变吵。只检查语义关键词而
    /// 不是整句相等——文案会演进，关键词才是契约。
    nonisolated static func warningsIncludingStallNotice(
        _ warnings: [String],
        stalled: Bool
    ) -> [String] {
        guard stalled else { return warnings }
        let stallMarkers = ["未对齐", "暂停收录", "跟丢", "停滞"]
        let hasNotice = warnings.contains { message in
            stallMarkers.contains { message.contains($0) }
        }
        guard !hasNotice else { return warnings }
        return warnings + ["滚动过程中出现未能对齐的画面，已自动结束长截图；建议核对长图接缝或重新采集"]
    }

    /// 取消：不产出结果。
    func cancel() {
        teardownInputHooks()
        guard isRunning || isFinishing else { return }
        isRunning = false
        isFinishing = false
        sessionGeneration += 1
        captureTask?.cancel()
        captureTask = nil
        returnedWhileFinishing = nil
        if let buffered = capturer as? ScrollshotFrameCapturer {
            Task { _ = await buffered.stopAndDrain() }
        }
        ScrollshotLogStore.shared.appendEvent("session-cancel 用户取消")
        let fresh = ScrollshotSession(options: options)
        sessionSnapshot = fresh
        hudMetrics = ScrollshotSessionWorker.HUDMetrics(from: fresh)
        worker = ScrollshotSessionWorker(options: options, axis: axis)
    }

    // MARK: - 抓帧

    private var scope: CaptureScope {
        // `region` 的 rect 是**逻辑点**，选区模型是像素。
        let logical = CGRect(
            x: CGFloat(selection.origin.x) / scaleFactor,
            y: CGFloat(selection.origin.y) / scaleFactor,
            width: CGFloat(selection.size.width) / scaleFactor,
            height: CGFloat(selection.size.height) / scaleFactor
        )
        return .region(displayID, rect: logical)
    }

    // MARK: - 轴向转换

    /// 屏幕空间 ↔ 会话空间的轴向转换。
    ///
    /// 转置是**自逆**的（转两次回到原图），所以入口与出口共用这一个方法：
    /// 横向模式下它把「宽图」变成「高图」交给会话，也把会话产出的「高图」
    /// 变回「宽图」交给界面；竖直模式下两者都是恒等。
    ///
    /// 返回可选：转置要分配一整块新缓冲，内存吃紧时可能失败。
    /// 失败必须走各自的错误路径，**不能退化成「不转置」**——那会让横向会话
    /// 把宽图当高图用，世界坐标与输出尺寸全错。
    private func convertAxis(_ image: ScrollshotImage) -> ScrollshotImage? {
        axis == .horizontal ? image.transposed() : image
    }

    private func captureInitialFrame() async {
        let generation = sessionGeneration
        let frame = try? await capturer.captureFrame(scope: scope)
        guard isRunning, sessionGeneration == generation, !Task.isCancelled else { return }
        guard let frame,
              let submitted = await worker.submitInitial(cgImage: frame.image) else {
            guard sessionGeneration == generation else { return }
            isRunning = false
            teardownInputHooks()
            if let buffered = capturer as? ScrollshotFrameCapturer { _ = await buffered.stopAndDrain() }
            onFinish?(Outcome(
                image: nil, plan: nil, failure: "首帧抓取失败",
                capturedFrames: 0, observedFrames: 0, stalled: false
            ))
            return
        }
        guard isRunning, sessionGeneration == generation, !Task.isCancelled else { return }
        sessionSnapshot = submitted.snapshot
        hudMetrics = submitted.hud
        lastSubmittedAt = .now
        ScrollshotFrameRecorder.begin()
        recordFrame(submitted.image, index: submitted.decision.inputIndex, decision: submitted.decision)
        onReady?()
        emitDimensionsUpdate()
        onProgress?(hudMetrics.acceptedFrameCount, hudMetrics.coveredWorldHeight)
        emitPreviewIfDue()

        // 首帧建好后再启动自动翻页，避免冷启动首帧尚未落定就被提前滚偏。
        if autoScrollEnabledByDefault {
            installAutoScrollDriver()
            autoScrollDriver?.start()
        } else {
            onAutoScrollStateChanged?(.idle, autoScrollSpeed)
        }
    }

    /// 单次采样。
    ///
    /// `internal` 而非 `private`：单飞闸门是这类「定时器 + async」结构最容易
    /// 破的一处不变式，测试需要能直接并发调用两次来验证它确实拦住了第二个。
    func tick() async {
        // 自动循环串行执行；诊断直接调用 tick 时仍须避免两个异步抓帧乱序提交。
        guard isRunning, !isTicking else { return }
        isTicking = true
        defer { isTicking = false }
        let generation = sessionGeneration
        let began = Date()

        guard hudMetrics.acceptedFrameCount < Self.maxFrames,
              hudMetrics.observedFrameCount < Self.maxObservedFrames else {
            // 「帧数到顶」不是跟丢：已经采够了，该收尾而不是重来。
            if !hasReportedFrameLimit {
                hasReportedFrameLimit = true
                onLimitReached?(.frameCount(hudMetrics.acceptedFrameCount >= Self.maxFrames
                    ? Self.maxFrames : Self.maxObservedFrames))
            }
            await finish(waitForCaptureTask: false)
            return
        }
        let frame: CapturedFrame
        do {
            frame = try await capturer.captureFrame(scope: scope)
        } catch {
            guard isRunning, sessionGeneration == generation, !Task.isCancelled else { return }
            AnShotLog.capture.error("scrollshot frame failed: \(error.localizedDescription, privacy: .public)")
            if capturer is ScrollshotFrameCapturer {
                // 预取器失败后已经关闭，不能在零等待循环里不断读取同一个错误。
                captureFailure = error.localizedDescription
                ScrollshotLogStore.shared.appendEvent("capture-failed \(error.localizedDescription)")
                await finish(waitForCaptureTask: false)
            }
            return
        }
        if isFinishing, sessionGeneration == generation {
            returnedWhileFinishing = frame
            return
        }
        guard isRunning, sessionGeneration == generation, !Task.isCancelled else { return }
        await processCapturedFrame(frame, began: began, generation: generation)
    }

    private func processCapturedFrame(_ frame: CapturedFrame, began: Date, generation: Int) async {
        let outcome = await worker.processFrame(cgImage: frame.image)
        guard sessionGeneration == generation, !Task.isCancelled else { return }

        switch outcome {
        case .invalidImage:
            return
        case .unchanged:
            nextCaptureInterval = max(frameInterval, 0.125)
            autoScrollDriver?.observeFrameFeedback(didAdvance: false, isUnresolved: false)
            emitPreviewIfDue()
            return
        case let .processed(image, decision, hud, snapshot):
            hudMetrics = hud
            if let snapshot {
                sessionSnapshot = snapshot
            }
            autoScrollDriver?.observeFrameFeedback(
                didAdvance: decision.isAccepted,
                isUnresolved: decision.verdict == .unresolved
            )
            let now = ContinuousClock.now
            let elapsed = lastSubmittedAt.duration(to: now)
            let elapsedSeconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18
            lastSubmittedAt = now
            if decision.verdict == .unresolved {
                // 未对齐时尽快保留后续重叠，不再继续拉大与可信参考帧的间距。
                nextCaptureInterval = frameInterval
            } else if decision.deltaY != 0 {
                // 让相邻采样的预期位移保持在约 1/5 屏；慢滚回到 8 Hz，快滚最高 30 Hz。
                let target = elapsedSeconds * Double(image.height) / (5 * Double(abs(decision.deltaY)))
                nextCaptureInterval = max(frameInterval, min(max(frameInterval, 0.125), target))
            }
            AnShotLog.capture.notice("""
                scrollshot timing: frame=\(decision.inputIndex, privacy: .public) \
                prepare=\(Int(Date().timeIntervalSince(began) * 1000), privacy: .public)ms \
                verdict=\(decision.verdict.rawValue, privacy: .public)
                """)
            recordFrame(image, index: decision.inputIndex, decision: decision)
            // 跟丢要当场告诉用户，并只报一次。
            if decision.stalled, !hasReportedStall {
                hasReportedStall = true
                onStall?()
            } else if hasReportedStall, !hudMetrics.isStalled {
                hasReportedStall = false
                onRecovery?()
            }
            // 高度到顶单独判：帧被拒收但配准成功，所以它不会表现为 `stalled`。
            // 比较与上报都用宽度感知的有效上限（`session.outputHeightLimit`），
            // 否则窄窗口下内存已经吃紧、回调却还说没到顶。
            if hudMetrics.coveredWorldHeight >= hudMetrics.outputHeightLimit, !hasReportedHeightLimit {
                hasReportedHeightLimit = true
                autoScrollDriver?.stop()
                onLimitReached?(.outputHeight(hudMetrics.outputHeightLimit))
            }
            guard decision.isAccepted else { return }
            emitDimensionsUpdate()
            onProgress?(hudMetrics.acceptedFrameCount, hudMetrics.coveredWorldHeight)
            emitPreviewIfDue()
        }
    }

    var retainedPixelBytesForDiagnostics: Int { hudMetrics.retainedPixelBytes }

    /// 诊断：把本帧的结论写成一行，并在「可疑帧」时把画面也落盘。
    ///
    /// 可疑 = 没有被直接采纳，或者位移由 Vision 翻案。这些帧才是问题现场；
    /// 正常推进的帧只留一行日志，避免几十帧 PNG 编码拖慢采集。
    ///
    /// 未开启录制时**在构造诊断字符串之前就返回**：Release 构建下这条路径要
    /// 逐帧走，拼接字符串与写盘都不该出现在默认使用路径上。
    private func recordFrame(_ image: ScrollshotImage, index: Int, decision: ScrollshotSession.Decision) {
        // 翻转求解的帧也算可疑：它是「正向解不出来」时走的备用路径，
        // 需要能回看实际画面判断「到底救回了哪一帧、救得对不对」。
        let suspicious = !decision.isAccepted
            || decision.visionArbitrated
            || decision.matchSource == .flippedKernel

        // ── UI 日志：**无条件**写入 ──────────────────────────
        //
        // 与下面的帧录制分开：录制要写 PNG、开销大，所以有开关；
        // 而逐帧结论只是往内存环形缓冲里填空，代价可忽略，却是用户
        // 事后排查断层**唯一**的入口（他不可能为了这一刻事先开 -recordFrames）。
        // 所以不能把它放在 `ScrollshotFrameRecorder.isEnabled` 之后。
        ScrollshotLogStore.shared.appendFrame(
            index: index,
            decision: decision,
            coveredHeight: hudMetrics.coveredWorldHeight,
            suspicious: suspicious
        )

        guard ScrollshotFrameRecorder.isEnabled else { return }
        // 拆成多个短表达式：拼成一个长串会让类型检查器超时。
        let confidence = String(format: "%.3f", decision.confidence)
        let sourceY = decision.sourceY.map(String.init) ?? "-"
        let coveredHeight = hudMetrics.coveredWorldHeight
        let warnings = decision.warnings.joined(separator: " | ")
        let parts = [
            "verdict=\(decision.verdict)",
            "d=\(decision.deltaY)",
            "c=\(confidence)",
            "world=\(decision.worldOffset)",
            "sourceY=\(sourceY)",
            "rows=\(decision.acceptedRows)",
            "sticky=\(decision.stickyRows)",
            "coveredStart=\(hudMetrics.coveredWorldStart)",
            "coveredEnd=\(hudMetrics.coveredWorldEnd)",
            "coveredHeight=\(coveredHeight)",
            "vision=\(decision.visionArbitrated)",
            "src=\(decision.matchSource?.rawValue ?? "-")",
            "warnings=[\(warnings)]"
        ]
        let note = parts.joined(separator: " ")
        ScrollshotFrameRecorder.record(image, index: index, note: note, saveImage: suspicious)
    }

    /// 按节流频率生成一次预览：整幅导航缩略图 + 当前位置。
    private func emitPreviewIfDue() {
        guard onPreview != nil else { return }
        let now = Date()
        guard now.timeIntervalSince(lastPreviewAt) >= Self.previewInterval else { return }
        lastPreviewAt = now

        guard let preview = sessionSnapshot.preview(
            fittingWidth: Self.navigatorWidth,
            fittingHeight: Self.navigatorHeight
        ), let cgImage = preview.image.makeCGImage() else {
            onPreview?(nil)
            return
        }
        // ── 预览**不**做轴向转换（与导出、放大栏相反）───────────
        //
        // 导航区是一个竖长的容器（浮层里 84×244），它的「纵向」就是**世界轴**：
        // 定位框按 y 拖、按 worldStart/worldHeight 换算。
        //
        // 会话空间的图天然就是「沿纵向增长」的：
        // * 竖向会话：会话空间 == 屏幕空间，直接吻合；
        // * 横向会话：会话空间是屏幕转置后的样子（宽 = 屏幕高，高 = 世界长度），
        //   同样沿纵向增长。
        //
        // 所以这里**不能**调 `convertAxis`：一旦把横向长图转回「宽而晶」的显示
        // 方向，它会被 contain 成一条几像素高的线（5000×200 缩进 84×244 只剩
        // 3.4 点高），导航区等于作废；而定位框的「行」与缩略图的「y」也不再
        // 对应，拖动会错位。
        //
        // 代价是横向时缩略图内容侧躺。这是有意的取舍：导航区回答问题
        // 「整体到哪了、我在哪一段」，内容的可读性由右侧放大栏负责——
        // 而放大栏的切片是**转回正向**的（见 `detailImage`）。
        onPreview?(ScrollshotPreviewContent(
            navigatorImage: cgImage,
            navigatorPixelWidth: preview.image.width,
            navigatorPixelHeight: preview.image.height,
            worldWidth: preview.worldWidth,
            worldStart: preview.worldStart,
            worldHeight: preview.worldHeight,
            viewportWorldRows: preview.viewportWorldRows,
            axis: axis
        ))
    }

    /// 取长图中某段世界行的原图切片，供浮层的放大栏显示。
    ///
    /// 会话进行中由用户**拖动定位框**连续触发，所以这里只做一次 `slice` +
    /// 一次 `CGImage` 构造，不做任何缓存——切片本身就是最近邻采样，重复缓存的
    /// 收益抵不上它带来的失效判断复杂度。
    ///
    /// `finish()` 会释放会话的段缓冲（收尾峰值），因此**结束后返回 nil**；
    /// 调用方只应在进度浮层仍存活时取切片。
    func detailImage(worldRows: Range<Int>, targetWidth: Int) -> CGImage? {
        // ── 横向时切片宽度取「视口高」而不是详情区宽 ──────────
        //
        // `slice` 的 `targetWidth` 是**会话空间**的宽：竖向时它就等于屏幕宽，
        // 传详情区宽即可；横向时会话空间的宽是**屏幕高**（两者在转置后互换），
        // 传详情区宽会把它横向拉伸/压缩一次，转置回来后就是纵向形变。
        //
        // 传视口高（像素）才能让切片保持等比：切片宽 = 屏幕高，转置后即
        // 「高 = 屏幕高、宽 = 世界列数」，正是横向长截图该有的比例。
        let sliceWidth = axis == .horizontal
            ? max(1, Int(selection.size.height))
            : targetWidth
        guard let slice = sessionSnapshot.slice(worldRows: worldRows, targetWidth: sliceWidth) else {
            return nil
        }
        // 切片是会话空间，横向时转回正向再显示（与预览相反：内容要看得懂）。
        guard let oriented = convertAxis(slice) else { return nil }
        return oriented.makeCGImage()
    }

    /// 廉价变化检测：抽样比较（不进入配准）。
    nonisolated static func isDifferent(_ a: ScrollshotImage, _ b: ScrollshotImage) -> Bool {
        guard a.width == b.width, a.height == b.height else { return true }
        let stepY = max(1, a.height / 128)
        let stepX = max(1, a.width / 96)
        var sum = 0
        var count = 0
        var changed = 0
        a.withPixels { pa in
            b.withPixels { pb in
                var y = 0
                while y < a.height {
                    var x = 0
                    while x < a.width {
                        let index = (y * a.width + x) * 4
                        // 拆成独立语句：把三通道差写成一个多行 + 表达式时，
                        // 编译器在两层嵌套闭包里会推断超时（实测报
                        // "unable to type-check this expression in reasonable time"）。
                        let d0 = abs(Int(pa[index]) - Int(pb[index]))
                        let d1 = abs(Int(pa[index + 1]) - Int(pb[index + 1]))
                        let d2 = abs(Int(pa[index + 2]) - Int(pb[index + 2]))
                        sum += d0 + d1 + d2
                        if d0 + d1 + d2 > 45 { changed += 1 }
                        count += 1
                        x += stepX
                    }
                    y += stepY
                }
            }
        }
        guard count > 0 else { return false }
        // 稀疏文字不能被大片共同背景稀释；旧 24×24 网格会整帧漏掉真实滚动，
        // 等下一帧再提交时已经跨过重叠范围。保留绝对数量下限以过滤小光标闪烁。
        return Double(sum) / Double(count) / 3 > changeThreshold
            || changed >= max(8, count / 500)
    }
}

/// 滚动截图后台串行配准执行器。
///
/// 将像素转置、抽样对比、`ScrollshotSession.submit` 配准及收尾拼接从 `@MainActor` 移至
/// 独立 Actor 串行执行，彻底避免长截图滚屏期间卡死主线程交互与进度浮层。
private actor ScrollshotSessionWorker {
    struct HUDMetrics: Sendable {
        let acceptedFrameCount: Int
        let observedFrameCount: Int
        let coveredWorldStart: Int
        let coveredWorldEnd: Int
        let coveredWorldHeight: Int
        let outputHeightLimit: Int
        let canUndoSegment: Bool
        let isStalled: Bool
        let retainedPixelBytes: Int

        init(from session: ScrollshotSession) {
            self.acceptedFrameCount = session.acceptedFrameCount
            self.observedFrameCount = session.decisions.count
            self.coveredWorldStart = session.coveredWorldStart
            self.coveredWorldEnd = session.coveredWorldEnd
            self.coveredWorldHeight = session.coveredWorldHeight
            self.outputHeightLimit = session.outputHeightLimit
            self.canUndoSegment = session.canUndoSegment
            self.isStalled = session.isStalled
            self.retainedPixelBytes = session.retainedPixelBytes
        }
    }

    struct InitialSubmitResult: Sendable {
        let image: ScrollshotImage
        let decision: ScrollshotSession.Decision
        let hud: HUDMetrics
        let snapshot: ScrollshotSession
    }

    enum FrameProcessResult: Sendable {
        case invalidImage
        case unchanged
        case processed(image: ScrollshotImage, decision: ScrollshotSession.Decision, hud: HUDMetrics, snapshot: ScrollshotSession?)
    }

    struct FinishResult: Sendable {
        let image: CGImage?
        let plan: ScrollStitcher.Plan?
        let failure: String?
        let capturedFrames: Int
        let observedFrames: Int
        let stalled: Bool
        let outputHeight: Int
        let freshSnapshot: ScrollshotSession
    }

    private let options: ScrollStitcher.Options
    private let axis: ScrollAxis
    private var session: ScrollshotSession
    private var lastSubmitted: ScrollshotImage?

    init(options: ScrollStitcher.Options, axis: ScrollAxis) {
        self.options = options
        self.axis = axis
        self.session = ScrollshotSession(options: options)
    }

    func submitInitial(cgImage: CGImage) -> InitialSubmitResult? {
        guard let raw = ScrollshotImage(cgImage),
              let image = convertAxis(raw) else {
            return nil
        }
        lastSubmitted = image
        let decision = session.submit(image)
        return InitialSubmitResult(image: image, decision: decision, hud: HUDMetrics(from: session), snapshot: session)
    }

    func processFrame(cgImage: CGImage) -> FrameProcessResult {
        guard let raw = ScrollshotImage(cgImage),
              let image = convertAxis(raw) else {
            return .invalidImage
        }
        if let previous = lastSubmitted, !ScrollshotController.isDifferent(previous, image) {
            return .unchanged
        }
        lastSubmitted = image
        let decision = session.submit(image)
        // 仅在真正采纳新段时回传 ScrollshotSession 快照，拒绝/未对齐帧仅回传轻量 HUD 标量避免破坏内部数组 CoW。
        return .processed(
            image: image,
            decision: decision,
            hud: HUDMetrics(from: session),
            snapshot: decision.isAccepted ? session : nil
        )
    }

    func undoLastSegment() -> (didUndo: Bool, hud: HUDMetrics, snapshot: ScrollshotSession) {
        let didUndo = session.undoLastSegment()
        if didUndo {
            // 清空去重基准，确保撤销后用户继续微滚仍会被立刻采纳。
            lastSubmitted = nil
        }
        return (didUndo, HUDMetrics(from: session), session)
    }

    func finishAndReset() -> FinishResult {
        let result = session.result()
        let capturedFrames = session.acceptedFrameCount
        let observedFrames = session.decisions.count
        let stalled = session.isStalled
        let outputHeight = result.image?.height ?? 0
        let plan = result.plan
        let failure = result.failure.map(String.init(describing:))

        // 在转 CGImage 前即重置会话以释放每段像素缓冲，压低收尾内存峰值。
        session = ScrollshotSession(options: options)
        lastSubmitted = nil
        let freshSnapshot = session

        let image = result.image
            .flatMap { convertAxis($0) }
            .flatMap { $0.makeCGImage() }

        return FinishResult(
            image: image,
            plan: plan,
            failure: failure,
            capturedFrames: capturedFrames,
            observedFrames: observedFrames,
            stalled: stalled,
            outputHeight: outputHeight,
            freshSnapshot: freshSnapshot
        )
    }

    private func convertAxis(_ image: ScrollshotImage) -> ScrollshotImage? {
        axis == .horizontal ? image.transposed() : image
    }
}
