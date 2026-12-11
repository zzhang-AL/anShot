import AnShotCore
import CoreGraphics
import CoreMedia
import Foundation
import os
import ScreenCaptureKit

/// 长截图专用的有界预取。
///
/// 当底层是系统截图实现时，改用单条持续 `SCStream` 推帧（仅启动时查一次
/// `SCShareableContent`，避免每秒 30 次跨进程枚举与 `.notice` 日志刷屏）；
/// 当底层是测试注入的自定义 `ScreenCapturing` 时，保留轮询生产路径。
public actor ScrollshotFrameCapturer: ScreenCapturing {
    private let underlying: any ScreenCapturing
    private let interval: Duration
    private let capacity: Int
    private var scope: CaptureScope?
    private var frames: [CapturedFrame] = []
    private var waiter: (id: UUID, continuation: CheckedContinuation<CapturedFrame, any Error>)?
    private var producer: Task<Void, Never>?
    private var streamRelay: ScrollshotStreamRelay?
    private var streamInFlightCounter: OSAllocatedUnfairLock<Int>?
    private var streamEarlyDroppedCounter: OSAllocatedUnfairLock<Int>?
    private var hasStarted = false
    private var stopped = false
    private var failure: (any Error)?
    /// 需要在 ScreenCaptureKit 合成阶段显式排除的本应用窗口 ID。
    ///
    /// 长截图控制栏、预览卡与选区边框都声明了 `sharingType = .none`，
    /// 但那是窗口自身的「不可被捕获」声明；这里再在过滤器里排除一次，
    /// 才能在系统忽略该声明时依旧保证它们不被逐帧拼进长图。
    private var excludedWindowIDs: Set<CGWindowID>
    public private(set) var droppedFrames = 0
    public private(set) var peakBufferedFrames = 0

    public init(
        capturer: any ScreenCapturing = CapturerFactory.makeDefault(),
        interval: Duration = .seconds(1.0 / 30),
        capacity: Int = 8,
        excludedWindowIDs: Set<CGWindowID> = []
    ) {
        underlying = capturer
        self.interval = interval
        self.capacity = max(1, capacity)
        self.excludedWindowIDs = excludedWindowIDs
    }

    /// 登记需要排除的窗口 ID。
    ///
    /// 允许在 `start` 之前随时调用（窗口 ID 只有 `orderFront` 之后才存在，
    /// 调用方拿到真实 ID 的时机晚于构造器）。采集一旦开始就不再变更：
    /// 过滤器在流启动时已经固化，改值只会让「登记了但没生效」变成隐蔽缺陷。
    public func setExcludedWindowIDs(_ ids: Set<CGWindowID>) {
        guard !hasStarted else { return }
        excludedWindowIDs = ids
    }

    public func captureFrame(scope requestedScope: CaptureScope) async throws -> CapturedFrame {
        try Task.checkCancellation()
        guard !stopped else { throw failure ?? CancellationError() }
        if let scope, scope != requestedScope {
            throw CaptureError.unsupportedScope("长截图采集期间选区不能改变")
        }
        if !hasStarted {
            hasStarted = true
            scope = requestedScope
            startBackend(scope: requestedScope)
        }
        if !frames.isEmpty {
            let next = frames.removeFirst()
            streamInFlightCounter?.withLock { $0 = max(0, $0 - 1) }
            return next
        }
        guard waiter == nil else {
            throw CaptureError.underlying("长截图帧必须按顺序读取")
        }

        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if stopped {
                    continuation.resume(throwing: failure ?? CancellationError())
                    return
                }
                if !frames.isEmpty {
                    let next = frames.removeFirst()
                    streamInFlightCounter?.withLock { $0 = max(0, $0 - 1) }
                    continuation.resume(returning: next)
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiter = (id: token, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: token) }
        }
    }

    /// 根据后端类型选择持续流模式或兼容轮询模式。
    private func startBackend(scope: CaptureScope) {
        if Self.shouldUseContinuousStream(for: underlying) {
            producer = Task { [weak self] in
                await self?.produceWithContinuousStream(scope: scope)
            }
        } else {
            producer = Task { [weak self] in
                await self?.produceByPolling(scope: scope)
            }
        }
    }

    private static func shouldUseContinuousStream(for capturer: any ScreenCapturing) -> Bool {
        if capturer is StreamCapturer {
            return true
        }
        if #available(macOS 14.0, *), capturer is ScreenshotCapturer {
            return true
        }
        return false
    }

    // MARK: - 持续 SCStream 生产

    private func produceWithContinuousStream(scope: CaptureScope) async {
        defer {
            streamRelay?.stop()
            streamRelay = nil
            finishProducerIfNeeded()
        }

        do {
            let seconds = max(1.0 / 120.0, Self.seconds(from: interval))
            // 持续流模式严格限制最多 2 帧在途解码，超出时在 CMSampleBuffer 阶段直接丢弃避免无谓 CIContext 像素拷贝。
            let streamMaxInFlight = max(1, min(capacity, 2))
            let inFlight = OSAllocatedUnfairLock<Int>(initialState: 0)
            let earlyDropped = OSAllocatedUnfairLock<Int>(initialState: 0)
            streamInFlightCounter = inFlight
            streamEarlyDroppedCounter = earlyDropped
            let (relay, eventStream) = try await Self.prepareContinuousStream(
                scope: scope,
                frameIntervalSeconds: seconds,
                bufferCapacity: streamMaxInFlight,
                inFlightCounter: inFlight,
                earlyDroppedCounter: earlyDropped,
                excludedWindowIDs: excludedWindowIDs
            )
            guard !stopped, !Task.isCancelled else {
                relay.stop()
                return
            }
            streamRelay = relay

            try await relay.startCapture()
            guard !stopped, !Task.isCancelled else { return }

            for await event in eventStream {
                guard !stopped, !Task.isCancelled else { break }
                let newlyDropped = earlyDropped.withLock { count -> Int in
                    let value = count
                    count = 0
                    return value
                }
                if newlyDropped > 0 {
                    droppedFrames += newlyDropped
                }
                switch event {
                case .success(let frame):
                    acceptProducedFrame(frame, fromContinuousStream: true)
                case .failure(let error):
                    failProducer(with: error)
                    return
                }
            }
        } catch {
            guard !stopped else { return }
            let mapped = CaptureSetup.mapError(error)
            if !(error is CancellationError) {
                AnShotLog.capture.error("scrollshot stream failed: \(mapped.localizedDescription, privacy: .public)")
            }
            failProducer(with: mapped)
        }
    }

    // MARK: - 轮询生产（兼容注入捕获器）

    private func produceByPolling(scope: CaptureScope) async {
        defer {
            finishProducerIfNeeded()
        }

        while !stopped, !Task.isCancelled {
            let began = ContinuousClock.now
            do {
                let frame = try await underlying.captureFrame(scope: scope)
                guard !stopped, !Task.isCancelled else { return }
                acceptProducedFrame(frame)
                let remaining = interval - began.duration(to: .now)
                if remaining > .zero {
                    try await Task.sleep(for: remaining)
                }
            } catch {
                guard !stopped else { return }
                if !(error is CancellationError) {
                    AnShotLog.capture.error("scrollshot capture failed: \(error.localizedDescription, privacy: .public)")
                }
                failProducer(with: error)
                return
            }
        }
    }

    // MARK: - 帧分发与清理

    private func acceptProducedFrame(_ frame: CapturedFrame, fromContinuousStream: Bool = false) {
        if let currentWaiter = waiter {
            waiter = nil
            if fromContinuousStream {
                streamInFlightCounter?.withLock { $0 = max(0, $0 - 1) }
            }
            currentWaiter.continuation.resume(returning: frame)
        } else if frames.count < capacity {
            frames.append(frame)
            peakBufferedFrames = max(peakBufferedFrames, frames.count)
        } else {
            // 保留队列中的连续旧帧，不能静默用最新画面覆盖尚未匹配的中间帧。
            if fromContinuousStream {
                streamInFlightCounter?.withLock { $0 = max(0, $0 - 1) }
            }
            droppedFrames += 1
        }
    }

    private func failProducer(with error: Error) {
        failure = error
        stopped = true
        if let currentWaiter = waiter {
            waiter = nil
            currentWaiter.continuation.resume(throwing: error)
        }
    }

    private func finishProducerIfNeeded() {
        if let currentWaiter = waiter {
            waiter = nil
            currentWaiter.continuation.resume(throwing: failure ?? CancellationError())
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let currentWaiter = waiter, currentWaiter.id == id else { return }
        waiter = nil
        currentWaiter.continuation.resume(throwing: CancellationError())
    }

    /// 收尾时取走已拍摄但尚未匹配的帧，释放缓冲并唤醒等待者。
    public func stopAndDrain() -> [CapturedFrame] {
        stopped = true
        producer?.cancel()
        producer = nil
        streamRelay?.stop()
        streamRelay = nil
        if let earlyDropped = streamEarlyDroppedCounter {
            let remaining = earlyDropped.withLock { count -> Int in
                let value = count
                count = 0
                return value
            }
            droppedFrames += remaining
        }
        streamInFlightCounter?.withLock { $0 = 0 }
        streamInFlightCounter = nil
        streamEarlyDroppedCounter = nil
        if let currentWaiter = waiter {
            waiter = nil
            currentWaiter.continuation.resume(throwing: failure ?? CancellationError())
        }
        let pending = frames
        frames.removeAll()
        return pending
    }

    /// 在非隔离上下文中完成权限检查、内容查询与 `SCStream` 构造，避免非 `Sendable` 系统对象跨越 actor 边界。
    private nonisolated static func prepareContinuousStream(
        scope: CaptureScope,
        frameIntervalSeconds: TimeInterval,
        bufferCapacity: Int,
        inFlightCounter: OSAllocatedUnfairLock<Int>,
        earlyDroppedCounter: OSAllocatedUnfairLock<Int>,
        excludedWindowIDs: Set<CGWindowID>
    ) async throws -> (relay: ScrollshotStreamRelay, eventStream: AsyncStream<Result<CapturedFrame, Error>>) {
        try CaptureSetup.requirePermission()
        let target = try CaptureSetup.resolveSingleFrameTarget(scope)
        let content = try await CaptureSetup.fetchShareableContent(for: target)

        let setup = try CaptureSetup.makeSingleFrameSetup(
            target: target,
            scope: scope,
            content: content,
            showsCursor: false,
            excludedWindowIDs: excludedWindowIDs
        )

        let streamConfig = setup.configuration
        streamConfig.queueDepth = 3
        streamConfig.minimumFrameInterval = CMTime(seconds: frameIntervalSeconds, preferredTimescale: 600)

        let (eventStream, continuation) = AsyncStream<Result<CapturedFrame, Error>>.makeStream(
            bufferingPolicy: .bufferingNewest(bufferCapacity)
        )
        let relay = ScrollshotStreamRelay(
            displayID: setup.displayID,
            scaleFactor: setup.scaleFactor,
            windowInfo: setup.windowInfo,
            maxInFlight: bufferCapacity,
            inFlightCounter: inFlightCounter,
            earlyDroppedCounter: earlyDroppedCounter,
            continuation: continuation
        )
        let stream = SCStream(filter: setup.filter, configuration: streamConfig, delegate: relay)
        let outputQueue = DispatchQueue(label: "com.anshot.capture.scrollshot-stream")
        try stream.addStreamOutput(relay, type: .screen, sampleHandlerQueue: outputQueue)
        relay.attach(stream: stream)
        return (relay, eventStream)
    }

    private static func seconds(from duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }
}

/// 将持续 `SCStream` 回调桥接到 `AsyncStream` 并统一托管流启停生命周期。
private final class ScrollshotStreamRelay: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let displayID: CGDirectDisplayID
    private let scaleFactor: CGFloat
    private let windowInfo: WindowCaptureInfo?
    private let maxInFlight: Int
    private let inFlightCounter: OSAllocatedUnfairLock<Int>
    private let earlyDroppedCounter: OSAllocatedUnfairLock<Int>
    private let lock = NSLock()
    private var continuation: AsyncStream<Result<CapturedFrame, Error>>.Continuation?
    private var stream: SCStream?

    init(
        displayID: CGDirectDisplayID,
        scaleFactor: CGFloat,
        windowInfo: WindowCaptureInfo?,
        maxInFlight: Int,
        inFlightCounter: OSAllocatedUnfairLock<Int>,
        earlyDroppedCounter: OSAllocatedUnfairLock<Int>,
        continuation: AsyncStream<Result<CapturedFrame, Error>>.Continuation
    ) {
        self.displayID = displayID
        self.scaleFactor = scaleFactor
        self.windowInfo = windowInfo
        self.maxInFlight = max(1, maxInFlight)
        self.inFlightCounter = inFlightCounter
        self.earlyDroppedCounter = earlyDroppedCounter
        self.continuation = continuation
    }

    func attach(stream: SCStream) {
        lock.withLock { self.stream = stream }
    }

    func startCapture() async throws {
        let currentStream = lock.withLock { stream }
        guard let currentStream else { return }
        // 通过回调桥接而非直接 await async 接口，避免旧版 SDK 中非 Sendable 的 SCStream 跨并发域报错。
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            currentStream.startCapture { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func stop() {
        let (cont, streamToStop) = lock.withLock { () -> (AsyncStream<Result<CapturedFrame, Error>>.Continuation?, SCStream?) in
            let c = continuation
            continuation = nil
            let s = stream
            stream = nil
            return (c, s)
        }
        cont?.finish()
        // 直接触发异步停流回调，避免在 `@Sendable` 的 Task 闭包中捕获非 Sendable 的 `SCStream`。
        streamToStop?.stopCapture(completionHandler: nil)
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }
        guard CaptureSetup.isCompleteFrame(sampleBuffer) else { return }
        let cont = lock.withLock { continuation }
        guard let cont else { return }
        // 在触发昂贵的 CIContext.createCGImage 像素转换之前先做背压准入：队列已满直接丢弃裸 CMSampleBuffer。
        let admitted = inFlightCounter.withLock { count -> Bool in
            if count >= maxInFlight { return false }
            count += 1
            return true
        }
        guard admitted else {
            earlyDroppedCounter.withLock { $0 += 1 }
            return
        }
        guard let image = StreamCapturer.makeImage(from: sampleBuffer) else {
            inFlightCounter.withLock { $0 = max(0, $0 - 1) }
            return
        }
        let frame = CapturedFrame(
            image: image,
            displayID: displayID,
            scaleFactor: scaleFactor,
            window: windowInfo
        )
        switch cont.yield(.success(frame)) {
        case .enqueued:
            break
        case .dropped, .terminated:
            inFlightCounter.withLock { $0 = max(0, $0 - 1) }
            earlyDroppedCounter.withLock { $0 += 1 }
        @unknown default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let cont = lock.withLock { () -> AsyncStream<Result<CapturedFrame, Error>>.Continuation? in
            let c = continuation
            continuation = nil
            return c
        }
        cont?.yield(.failure(CaptureSetup.mapError(error)))
        cont?.finish()
    }
}
