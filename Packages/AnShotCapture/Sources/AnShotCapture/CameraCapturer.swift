//
//  CameraCapturer.swift
//  AnShotCapture
//
//  共享摄像头预览与旁路 MP4 录屏采集器：
//    - 同一条 `AVCaptureSession` 同时驱动：
//      1) `AVCaptureVideoPreviewLayer` 硬件零拷贝实时自拍预览气泡（准备阶段与录制中随时看到自己）；
//      2) 旁路 `.camera.mp4` 视频文件写入（演播室录后无损合成，开启录屏时不重启摄像头零闪断）。
//
//  严格遵循 AVFoundation 纪律：
//    1. `configure()` 必须独立于 `startRunning()`，绝不在 `beginConfiguration()` 事务内启动；
//    2. 所有 session 启停运行在独立串行 `sessionQueue`，绝不阻塞主线程或 Swift 协作式线程池；
//    3. 暂停/恢复与主录屏同步扣除时长，停止后彻底关闭摄像头熄灭硬件绿灯。
//

import AnShotCore
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os

private let cameraLogger = AnShotLog.recording

/// 摄像头实时预览 + 旁路 MP4 录屏共享控制器。
public final class CameraCapturer: NSObject, @unchecked Sendable {

    private let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.anshot.recording.camera.session")
    private let writerQueue = DispatchQueue(label: "com.anshot.recording.camera.writer")

    private let stateLock = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())

    private struct RuntimeState {
        var isRecordingToFile = false
        var isPaused = false
        var awaitingPauseSettle = false
        var originPTS: CMTime?
        var lastOriginalPTS: CMTime?
        var pauseAnchorPTS: CMTime?
        var accumulatedPause: CMTime = .zero
        var lastOutputPTS: CMTime?
        var writtenFrames = 0
        var isStoppingRecording = false
    }

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var outputURL: URL?
    private var isSessionRunning = false
    private let frameStep = CMTime(value: 1, timescale: 30)

    public override init() {
        super.init()
    }

    /// 创建绑定到本采集会话的硬件加速预览图层（主线程挂到气泡窗视图即可实时看到自己）。
    @MainActor
    public func makePreviewLayer() -> AVCaptureVideoPreviewLayer {
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        return layer
    }

    /// 仅启动实时摄像头预览（不写盘，用于录制准备阶段及快速模式悬浮气泡）。
    public func startPreview(deviceID: String? = nil) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: RecordingError.writerFailed("摄像头控制器已释放"))
                    return
                }
                do {
                    try self.ensureSessionRunning(deviceID: deviceID)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 启动摄像头采集并开始写入旁路 MP4（若已在预览中，零闪断无缝切换为边预览边录盘）。
    public func start(outputURL: URL, deviceID: String? = nil) async throws {
        try await startPreview(deviceID: deviceID)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                if FileManager.default.fileExists(atPath: outputURL.path) {
                    try? FileManager.default.removeItem(at: outputURL)
                }
                self.assetWriter = nil
                self.videoInput = nil
                self.outputURL = outputURL
                self.stateLock.withLock { state in
                    state = RuntimeState()
                    state.isRecordingToFile = true
                }
                continuation.resume()
            }
        }
        cameraLogger.notice("摄像头旁路写盘已开启：\(outputURL.lastPathComponent, privacy: .public)")
    }

    /// 同步暂停写盘（预览仍保持实时，不冻结气泡画面）。
    public func pause() {
        stateLock.withLock { state in
            guard state.isRecordingToFile, !state.isPaused else { return }
            state.isPaused = true
            state.awaitingPauseSettle = true
            state.pauseAnchorPTS = state.lastOriginalPTS
        }
    }

    /// 同步恢复写盘。
    public func resume() {
        stateLock.withLock { state in
            state.isPaused = false
        }
    }

    /// 仅结束旁路 MP4 写盘（返回已保存的 `.camera.mp4` 路径）；可选同时关闭摄像头会话。
    public func stop(stopSession: Bool = true) async -> URL? {
        stateLock.withLock { state in
            state.isStoppingRecording = true
            state.isRecordingToFile = false
        }

        if stopSession {
            await stopPreviewSession()
        }

        let (writerToFinish, inputToFinish, urlToReturn, writtenFrames, lastPTS) = await withCheckedContinuation {
            (continuation: CheckedContinuation<(AVAssetWriter?, AVAssetWriterInput?, URL?, Int, CMTime?), Never>) in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: (nil, nil, nil, 0, nil))
                    return
                }
                let snapshot = self.stateLock.withLock { ($0.writtenFrames, $0.lastOutputPTS) }
                let result = (self.assetWriter, self.videoInput, self.outputURL, snapshot.0, snapshot.1)
                self.assetWriter = nil
                self.videoInput = nil
                self.outputURL = nil
                continuation.resume(returning: result)
            }
        }

        guard let writer = writerToFinish, let url = urlToReturn else { return nil }
        guard writtenFrames > 0, writer.status == .writing else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        inputToFinish?.markAsFinished()
        if let lastPTS {
            writer.endSession(atSourceTime: CMTimeAdd(lastPTS, frameStep))
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                continuation.resume()
            }
        }

        guard writer.status == .completed else {
            cameraLogger.error("摄像头旁路收尾失败：\(String(describing: writer.error), privacy: .public)")
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        cameraLogger.notice("摄像头旁路录制完成：frames=\(writtenFrames, privacy: .public) url=\(url.lastPathComponent, privacy: .public)")
        return url
    }

    /// 彻底停止摄像头预览会话（熄灭摄像头硬件指示灯）。
    public func stopPreviewSession() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [weak self] in
                self?.performStopSession()
                continuation.resume()
            }
        }
    }

    // MARK: - sessionQueue 内部

    private func configure(deviceID: String?) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }

        if session.canSetSessionPreset(.hd1280x720) {
            session.sessionPreset = .hd1280x720
        } else if session.canSetSessionPreset(.medium) {
            session.sessionPreset = .medium
        }

        let device: AVCaptureDevice
        if let deviceID, !deviceID.isEmpty, let preferred = AVCaptureDevice(uniqueID: deviceID) {
            device = preferred
        } else if let defaultDevice = AVCaptureDevice.default(for: .video) {
            device = defaultDevice
        } else {
            throw RecordingError.writerFailed("找不到可用的摄像头设备")
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw RecordingError.writerFailed("无法添加摄像头输入：\(device.localizedName)")
        }
        session.addInput(input)

        videoOutput.alwaysDiscardsLateVideoFrames = true
        // 使用硬件原生 NV12 (420v)：比 32BGRA 节省 62.5% 帧带宽，零 CPU 色彩转换直通硬件编码器
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        videoOutput.setSampleBufferDelegate(self, queue: writerQueue)
        guard session.canAddOutput(videoOutput) else {
            throw RecordingError.writerFailed("无法添加摄像头输出")
        }
        session.addOutput(videoOutput)
        cameraLogger.notice("摄像头配置完成：\(device.localizedName, privacy: .public)")
    }

    private func ensureSessionRunning(deviceID: String?) throws {
        if isSessionRunning, session.isRunning {
            return
        }
        try configure(deviceID: deviceID)
        session.startRunning()
        isSessionRunning = session.isRunning
        cameraLogger.notice("摄像头采集已启动：isRunning=\(self.isSessionRunning, privacy: .public)")
    }

    private func performStopSession() {
        guard isSessionRunning || session.isRunning else { return }
        session.stopRunning()
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.commitConfiguration()
        isSessionRunning = false
        cameraLogger.notice("摄像头会话已停止")
    }

    // MARK: - writerQueue 写帧

    private func setupWriterIfNeeded(for sampleBuffer: CMSampleBuffer) -> Bool {
        if assetWriter != nil { return true }
        guard let outputURL,
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return false
        }
        let width = max(2, CVPixelBufferGetWidth(imageBuffer) & ~1)
        let height = max(2, CVPixelBufferGetHeight(imageBuffer) & ~1)

        do {
            let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
            // `.mp4` 禁用 movieFragmentInterval，避免 macOS 27 MovieHeaderMaker err=-16341。
            // 摄像头旁路轨仅由本机演播室读取合成，使用硬件 HEVC 1.5 Mbps + 2s GOP：
            // 保持 720p 人像通透清晰的同时磁盘体积直降 ~40%，时间轴 seek 更跟手。
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoExpectedSourceFrameRateKey: 30,
                    AVVideoAverageBitRateKey: 1_500_000,
                    AVVideoMaxKeyFrameIntervalKey: 60
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            // 锁定 6000 媒体时间刻度，防止摄像头纳秒 PTS 在 2 秒分片写入下溢出 32-bit MP4 头部（OSStatus -16341）。
            input.mediaTimeScale = 6000
            guard writer.canAdd(input) else { return false }
            writer.add(input)
            guard writer.startWriting() else { return false }
            writer.startSession(atSourceTime: .zero)
            self.assetWriter = writer
            self.videoInput = input
            return true
        } catch {
            cameraLogger.error("摄像头旁路写入器初始化失败：\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private static func retimed(_ sampleBuffer: CMSampleBuffer, to pts: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &count
        ) == noErr, count > 0 else {
            return nil
        }
        var timings = Array(repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: count,
            arrayToFill: &timings,
            entriesNeededOut: &count
        ) == noErr else {
            return nil
        }
        for i in 0..<timings.count {
            timings[i].presentationTimeStamp = pts
            timings[i].decodeTimeStamp = .invalid
        }
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: timings.count,
            sampleTimingArray: &timings,
            sampleBufferOut: &copy
        ) == noErr else {
            return nil
        }
        return copy
    }
}

extension CameraCapturer: AVCaptureVideoDataOutputSampleBufferDelegate {

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return }

        let shouldWrite: CMTime? = stateLock.withLock { state in
            guard state.isRecordingToFile, !state.isStoppingRecording, !state.isPaused else {
                return nil
            }
            if state.originPTS == nil {
                state.originPTS = pts
            }
            if state.awaitingPauseSettle {
                state.awaitingPauseSettle = false
                if let anchor = state.pauseAnchorPTS {
                    let gap = CMTimeSubtract(pts, anchor)
                    let candidate = CMTimeSubtract(gap, frameStep)
                    if candidate.isValid, candidate.seconds > 0 {
                        state.accumulatedPause = CMTimeAdd(state.accumulatedPause, candidate)
                    }
                }
                state.pauseAnchorPTS = nil
            }
            guard let origin = state.originPTS else { return nil }
            var outputPTS = CMTimeConvertScale(
                CMTimeSubtract(CMTimeSubtract(pts, origin), state.accumulatedPause),
                timescale: 6000,
                method: .roundHalfAwayFromZero
            )
            if CMTimeCompare(outputPTS, .zero) < 0 { outputPTS = CMTime(value: 0, timescale: 6000) }
            if let last = state.lastOutputPTS, CMTimeCompare(outputPTS, last) <= 0 {
                outputPTS = CMTimeAdd(last, CMTime(value: 1, timescale: 6000))
            }
            state.lastOriginalPTS = pts
            state.lastOutputPTS = outputPTS
            return outputPTS
        }

        guard let outputPTS = shouldWrite else { return }
        guard setupWriterIfNeeded(for: sampleBuffer),
              let input = videoInput,
              input.isReadyForMoreMediaData,
              let retimed = Self.retimed(sampleBuffer, to: outputPTS) else {
            return
        }
        if input.append(retimed) {
            stateLock.withLock { $0.writtenFrames += 1 }
        }
    }
}
