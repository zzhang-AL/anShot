//
//  StudioVideoExporter.swift
//  AnShotCapture
//
//  录屏演播室全 GPU 零拷贝硬件加速离线导出器：
//    - 事件驱动音视频双轨真正并发喂帧（`requestMediaDataWhenReady`），彻底杜绝
//      `AVAssetWriter` 多轨交错死锁（此前串行写视频再写音频会在 ~6% 处永久卡死）与 2ms 轮询空转；
//    - 源帧硬件 NV12 (`420v`) 解码 + `IOSurface`/`MetalCompatibility` 目标缓冲池 +
//      `StudioFrameRenderer` 单 Pass GPU 渲染直出，全程零 CPU 全屏拷贝；
//    - 结合 `StudioTimelineMap` 裁剪范围硬件起始跳转解码，跳过 `trimStart` 之前的无用帧；
//    - GIF 导出直接流式 GPU 合成入 `CGImageDestination`，彻底消除临时 MP4 二次重编码与磁盘占用；
//    - 支持独立双音轨音量（0%–200% + 静音）高质量 AAC 混音与毫秒级安全取消清理。
//

import AnShotCore
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

private let studioExportLogger = AnShotLog.recording

/// 演播室导出格式。
public enum StudioExportFormat: Equatable, Sendable {
    case mp4(codec: VideoCodec)
    case gif(GIFSettings)

    public var fileExtension: String {
        switch self {
        case .mp4: return "mp4"
        case .gif: return "gif"
        }
    }
}

/// 演播室导出参数配置。
public struct StudioExportOptions: Equatable, Sendable {
    public var format: StudioExportFormat
    /// 输出最长边上限（像素）；`nil` 表示保持源分辨率（不超过 4K）。
    public var maxLongSide: Int?
    /// 输出目标帧率（30 / 60）。
    public var frameRate: Int
    /// 平均码率（bps）；`nil` 时按分辨率、帧率与编码器自动估算高画质码率。
    public var averageBitRate: Int?
    /// 可选预分析麦克风声学画像（演播室预览期已算好时直接透传，导出阶段零重复全片音轨扫描）。
    public var precomputedVoiceProfile: StudioVoiceProfile?

    public init(
        format: StudioExportFormat = .mp4(codec: .h264),
        maxLongSide: Int? = nil,
        frameRate: Int = 60,
        averageBitRate: Int? = nil,
        precomputedVoiceProfile: StudioVoiceProfile? = nil
    ) {
        self.format = format
        self.maxLongSide = maxLongSide
        self.frameRate = max(12, min(60, frameRate))
        self.averageBitRate = averageBitRate
        self.precomputedVoiceProfile = precomputedVoiceProfile
    }
}

/// 演播室导出结果。
public struct StudioExportResult: Equatable, Sendable {
    public let url: URL
    public let duration: TimeInterval
    public let pixelSize: CGSize
    public let frameCount: Int
    public let fileSize: Int64

    public init(
        url: URL,
        duration: TimeInterval,
        pixelSize: CGSize,
        frameCount: Int,
        fileSize: Int64
    ) {
        self.url = url
        self.duration = duration
        self.pixelSize = pixelSize
        self.frameCount = frameCount
        self.fileSize = fileSize
    }
}

/// 录屏演播室硬件合成导出器。
public enum StudioVideoExporter {

    /// 将演播室工程导出为最终 MP4 或 GIF 文件。
    public static func export(
        project: RecordingStudioProject,
        to destinationURL: URL,
        options: StudioExportOptions = StudioExportOptions(),
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> StudioExportResult {
        switch options.format {
        case .mp4(let codec):
            return try await exportMovie(
                project: project,
                to: destinationURL,
                codec: codec,
                options: options,
                includeAudio: true,
                progress: progress
            )

        case .gif(let gifSettings):
            return try await exportGIFDirect(
                project: project,
                to: destinationURL,
                gifSettings: gifSettings,
                progress: progress
            )
        }
    }

    // MARK: - 1. MP4 全 GPU 零拷贝并发双轨硬件导出

    private static func exportMovie(
        project: RecordingStudioProject,
        to destinationURL: URL,
        codec: VideoCodec,
        options: StudioExportOptions,
        includeAudio: Bool,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> StudioExportResult {
        let exportStart = Date()
        let prepared = try await prepareSourceContext(project: project, maxLongSide: options.maxLongSide)
        let workingProject = prepared.project
        let timeline = prepared.timeline
        let layout = prepared.layout
        let outWidth = Int(layout.canvasSize.width)
        let outHeight = Int(layout.canvasSize.height)
        let effectiveCodec: VideoCodec = (codec == .h264 && max(outWidth, outHeight) > 4096) ? .hevc : codec
        let fps = max(12, options.frameRate)

        studioExportLogger.notice("""
            开始演播室 MP4 导出：\(outWidth, privacy: .public)×\(outHeight, privacy: .public) \
            fps=\(fps, privacy: .public) codec=\(effectiveCodec.displayName, privacy: .public) \
            时长=\(String(format: "%.2f", timeline.outputDuration), privacy: .public)s
            """)

        let stagingURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".anshot-export-\(UUID().uuidString).mp4")
        defer {
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        // 1. 准备写入器（严禁对 .mp4 设置 movieFragmentInterval，避免 macOS 27 MovieHeaderMaker -16341）
        let writer = try AVAssetWriter(outputURL: stagingURL, fileType: .mp4)
        let autoBitRate = options.averageBitRate ?? estimatedBitRate(width: outWidth, height: outHeight, fps: fps, codec: effectiveCodec)
        var compressionProps: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoAverageBitRateKey: autoBitRate,
            AVVideoMaxKeyFrameIntervalKey: fps * 2
        ]
        if effectiveCodec == .h264 {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: effectiveCodec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: outWidth,
            AVVideoHeightKey: outHeight,
            AVVideoCompressionPropertiesKey: compressionProps,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false

        // 关键：挂载 IOSurface + MetalCompatibility，打通 Metal GPU → VideoToolbox 硬件编码零拷贝直通
        let pixelAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outWidth,
            kCVPixelBufferHeightKey as String: outHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: pixelAttributes
        )
        guard writer.canAdd(videoInput) else {
            throw RecordingError.writerFailed("导出写入器不接受视频轨道")
        }
        writer.add(videoInput)

        // 2. 准备可选音频混音读取器（与视频轨道并发交错喂入，彻底消灭双轨死锁）
        var audioReader: AVAssetReader?
        var audioOutput: AVAssetReaderAudioMixOutput?
        var audioInput: AVAssetWriterInput?
        var audioEnhancementAppliedPerTrack = false
        var voiceProfile: StudioVoiceProfile?
        let wantsVoiceEnhance = workingProject.audioMix.voiceNoiseReduction || workingProject.audioMix.voiceLoudnessNormalize
        if includeAudio {
            if wantsVoiceEnhance {
                // 优先复用演播室预览期已预扫的声学画像，避免导出阶段重复全片解码麦克风音轨
                if let precomputed = options.precomputedVoiceProfile {
                    voiceProfile = precomputed
                } else {
                    voiceProfile = await StudioAudioWaveformExtractor.extractVoiceProfile(
                        from: workingProject.sourceVideoURL,
                        hasMicrophone: workingProject.telemetry.hasMicrophone,
                        hasSystemAudio: workingProject.telemetry.hasSystemAudio
                    )
                }
            }
            if let mixed = try await prepareMixedAudioPipeline(
                sourceAsset: prepared.sourceAsset,
                timeline: timeline,
                telemetry: workingProject.telemetry,
                audioMix: workingProject.audioMix,
                voiceProfile: voiceProfile
            ) {
                let aSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) {
                    writer.add(input)
                    audioReader = mixed.reader
                    audioOutput = mixed.output
                    audioInput = input
                    audioEnhancementAppliedPerTrack = mixed.voiceEnhancedPerTrack
                }
            }
        }

        // 3. 按裁剪起止区间构建硬件 NV12 流式帧游标（跳过 trimStart 之前的无用解码）
        let readRange = trimReadTimeRange(timeline: timeline)
        let videoCursor = try SequentialVideoFrameReader(
            asset: prepared.sourceAsset,
            track: prepared.sourceVideoTrack,
            timeRange: readRange
        )
        var cameraCursor: SequentialVideoFrameReader?
        if workingProject.cameraOverlay.isEnabled,
           let camURL = workingProject.cameraVideoURL,
           FileManager.default.fileExists(atPath: camURL.path) {
            let camAsset = AVURLAsset(url: camURL)
            if let camTrack = try? await camAsset.loadTracks(withMediaType: .video).first {
                cameraCursor = try? SequentialVideoFrameReader(
                    asset: camAsset,
                    track: camTrack,
                    timeRange: readRange
                )
            }
        }

        guard writer.startWriting() else {
            videoCursor.close()
            cameraCursor?.close()
            audioReader?.cancelReading()
            throw RecordingError.writerFailed(writer.error?.localizedDescription ?? "无法启动导出写入器")
        }
        writer.startSession(atSourceTime: .zero)
        if let audioReader, !audioReader.startReading() {
            studioExportLogger.error("音频混音读取启动失败，将仅导出视频轨：\(audioReader.error?.localizedDescription ?? "-", privacy: .public)")
            audioInput?.markAsFinished()
            audioInput = nil
            audioOutput = nil
        }

        // 4. 事件驱动双轨并发泵送（视频与音频各自在独立串行队列上响应 isReadyForMoreMediaData）
        let totalFrames = max(1, Int(ceil(timeline.outputDuration * Double(fps))))
        let timescale: CMTimeScale = 600
        let engine = RecordingCameraEngine(project: workingProject)
        let renderer = StudioFrameRenderer()

        let pump = ConcurrentExportPump(
            writer: writer,
            videoInput: videoInput,
            adaptor: adaptor,
            videoCursor: videoCursor,
            cameraCursor: cameraCursor,
            audioReader: audioReader,
            audioOutput: audioOutput,
            audioInput: audioInput,
            // 双轨录屏时人声增强已通过 MTAudioProcessingTap 精准只作用于麦克风人声轨（系统音乐零损伤）；
            // 仅单轨录屏或 Tap 未启用时才在混音后兜底运行后级增强。
            voiceEnhancer: (!audioEnhancementAppliedPerTrack && wantsVoiceEnhance)
                ? StudioVoiceEnhancer(
                    noiseReduction: workingProject.audioMix.voiceNoiseReduction,
                    loudnessNormalize: workingProject.audioMix.voiceLoudnessNormalize,
                    sampleRate: 48_000,
                    channelCount: 2,
                    profile: voiceProfile
                )
                : nil,
            engine: engine,
            renderer: renderer,
            timeline: timeline,
            project: workingProject,
            layout: layout,
            fps: fps,
            totalFrames: totalFrames,
            timescale: timescale,
            progress: progress
        )

        let writtenFrames = try await withTaskCancellationHandler {
            try await pump.run()
        } onCancel: {
            pump.cancel()
        }

        renderer.purgeCaches()
        videoCursor.close()
        cameraCursor?.close()
        audioReader?.cancelReading()

        try Task.checkCancellation()

        let endPTS = CMTime(seconds: timeline.outputDuration, preferredTimescale: timescale)
        writer.endSession(atSourceTime: endPTS)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                continuation.resume()
            }
        }

        try Task.checkCancellation()

        guard writer.status == .completed else {
            throw RecordingError.writerFailed(writer.error?.localizedDescription ?? "导出收尾失败")
        }

        // 5. 原子落位到目标路径
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
        progress?(1.0)

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? Int64) ?? 0
        let elapsed = max(0.01, Date().timeIntervalSince(exportStart))
        let exportFPS = Double(writtenFrames) / elapsed
        studioExportLogger.notice("""
            演播室 MP4 导出完成：frames=\(writtenFrames, privacy: .public) \
            耗时=\(String(format: "%.2f", elapsed), privacy: .public)s \
            (\(String(format: "%.1f", exportFPS), privacy: .public) fps) \
            size=\(String(format: "%.2f", Double(fileSize) / 1_048_576), privacy: .public)MB \
            url=\(destinationURL.lastPathComponent, privacy: .public)
            """)

        return StudioExportResult(
            url: destinationURL,
            duration: timeline.outputDuration,
            pixelSize: layout.canvasSize,
            frameCount: writtenFrames,
            fileSize: fileSize
        )
    }

    // MARK: - 2. GIF 零中间文件直出（彻底消除 MP4 重编码 + 二次解码）

    private static func exportGIFDirect(
        project: RecordingStudioProject,
        to destinationURL: URL,
        gifSettings: GIFSettings,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> StudioExportResult {
        let exportStart = Date()
        let prepared = try await prepareSourceContext(
            project: project,
            maxLongSide: max(64, gifSettings.maximumPixelDimension)
        )
        let workingProject = prepared.project
        let timeline = prepared.timeline
        let layout = prepared.layout

        let effectiveDuration = min(timeline.outputDuration, max(0.1, gifSettings.maximumDuration))
        let fps = max(1, gifSettings.frameRate)
        let frameCount = max(1, Int((effectiveDuration * Double(fps)).rounded(.down)))
        let slotDuration = 1.0 / Double(fps)

        let stagingURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".anshot-export-\(UUID().uuidString).gif")
        defer {
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        let readRange = trimReadTimeRange(timeline: timeline)
        let sourceAsset = prepared.sourceAsset
        let sourceVideoTrack = prepared.sourceVideoTrack
        var camAssetTrack: (AVURLAsset, AVAssetTrack)?
        if workingProject.cameraOverlay.isEnabled,
           let camURL = workingProject.cameraVideoURL,
           FileManager.default.fileExists(atPath: camURL.path) {
            let camAsset = AVURLAsset(url: camURL)
            if let camTrack = try? await camAsset.loadTracks(withMediaType: .video).first {
                camAssetTrack = (camAsset, camTrack)
            }
        }

        // 全部非 Sendable 的解码器 / GPU 渲染器 / ImageIO 目的地均在专用后台任务内就地构造、独占访问并释放，
        // 严守 Swift 6 并发安全且不阻塞 Swift 并发协作线程池。
        let finalWritten = try await Task.detached(priority: .userInitiated) { () -> Int in
            let videoCursor = try SequentialVideoFrameReader(
                asset: sourceAsset,
                track: sourceVideoTrack,
                timeRange: readRange
            )
            let cameraCursor = camAssetTrack.flatMap { pair in
                try? SequentialVideoFrameReader(asset: pair.0, track: pair.1, timeRange: readRange)
            }
            defer {
                videoCursor.close()
                cameraCursor?.close()
            }

            guard let destination = CGImageDestinationCreateWithURL(
                stagingURL as CFURL,
                UTType.gif.identifier as CFString,
                frameCount,
                nil
            ) else {
                throw RecordingError.gifExportFailed("无法创建 GIF 输出：\(destinationURL.path)")
            }

            let fileProperties: [String: Any] = [
                kCGImagePropertyGIFDictionary as String: [
                    kCGImagePropertyGIFLoopCount as String: gifSettings.loopCount
                ]
            ]
            CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

            let engine = RecordingCameraEngine(project: workingProject)
            let renderer = StudioFrameRenderer()
            defer { renderer.purgeCaches() }

            var timing = GIFFrameTiming(frameRate: fps, totalSlots: frameCount, duration: effectiveDuration)
            var gifTimeline = GIFFrameTimeline<GIFSourceFrame>(isSame: { $0.hasSamePixels(as: $1) })
            var writtenFrames = 0
            var lastReportedPercent = -1

            func emit(_ item: (frame: GIFSourceFrame, slots: Int)?) {
                guard let item else { return }
                CGImageDestinationAddImage(destination, item.frame.image, timing.properties(slots: item.slots))
                writtenFrames += 1
            }

            for slot in 0..<frameCount {
                try Task.checkCancellation()
                autoreleasepool {
                    let outputTime = Double(slot) * slotDuration
                    let sourceTime = timeline.sourceTime(forOutputTime: outputTime)
                    guard let srcBuf = videoCursor.pixelBuffer(at: sourceTime) else { return }
                    let camBuf = cameraCursor?.pixelBuffer(at: sourceTime)
                    let evaluated = engine.evaluate(atSourceTime: sourceTime)
                    if let cgImage = renderer.renderImage(
                        sourcePixelBuffer: srcBuf,
                        cameraPixelBuffer: camBuf,
                        evaluated: evaluated,
                        project: workingProject,
                        layout: layout
                    ) {
                        emit(gifTimeline.accept(GIFSourceFrame(cgImage), at: slot))
                    }
                    let percent = min(96, (slot + 1) * 96 / frameCount)
                    if percent != lastReportedPercent {
                        lastReportedPercent = percent
                        progress?(Double(percent) / 100.0)
                    }
                }
            }
            try Task.checkCancellation()
            emit(gifTimeline.finish(totalSlots: frameCount))
            guard writtenFrames > 0 else {
                throw RecordingError.gifExportFailed("源视频中没有可导出的有效帧")
            }
            guard CGImageDestinationFinalize(destination) else {
                throw RecordingError.gifExportFailed("GIF 编码收尾失败")
            }
            return writtenFrames
        }.value

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
        progress?(1.0)

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? Int64) ?? 0
        let elapsed = max(0.01, Date().timeIntervalSince(exportStart))
        studioExportLogger.notice("""
            演播室 GIF 直出完成：frames=\(finalWritten, privacy: .public)/\(frameCount, privacy: .public) \
            耗时=\(String(format: "%.2f", elapsed), privacy: .public)s \
            size=\(String(format: "%.2f", Double(fileSize) / 1_048_576), privacy: .public)MB
            """)

        return StudioExportResult(
            url: destinationURL,
            duration: effectiveDuration,
            pixelSize: layout.canvasSize,
            frameCount: finalWritten,
            fileSize: fileSize
        )
    }

    // MARK: - 3. 源素材与时间轴准备

    private struct PreparedSourceContext {
        let sourceAsset: AVURLAsset
        let sourceVideoTrack: AVAssetTrack
        let project: RecordingStudioProject
        let timeline: StudioTimelineMap
        let layout: StudioCanvasLayout
    }

    private static func prepareSourceContext(
        project: RecordingStudioProject,
        maxLongSide: Int?
    ) async throws -> PreparedSourceContext {
        let sourceURL = project.sourceVideoURL
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw RecordingError.writerFailed("找不到原始录屏文件：\(sourceURL.lastPathComponent)")
        }

        let sourceAsset = AVURLAsset(url: sourceURL)
        let videoTracks = try await sourceAsset.loadTracks(withMediaType: .video)
        guard let sourceVideoTrack = videoTracks.first else {
            throw RecordingError.writerFailed("原始录屏文件中没有视频轨道")
        }

        let naturalSize = try await sourceVideoTrack.load(.naturalSize)
        let preferredTransform = try await sourceVideoTrack.load(.preferredTransform)
        let transformed = naturalSize.applying(preferredTransform)
        let realSourceSize = CGSize(width: abs(transformed.width), height: abs(transformed.height))
        let assetDuration = try await sourceAsset.load(.duration).seconds
        let effectiveSourceDuration = max(assetDuration, project.telemetry.duration)

        var workingProject = project
        if effectiveSourceDuration > 0 && abs(workingProject.telemetry.duration - effectiveSourceDuration) > 0.25 {
            workingProject.telemetry.duration = effectiveSourceDuration
            if workingProject.trimEnd > effectiveSourceDuration || workingProject.trimEnd <= 0 {
                workingProject.trimEnd = effectiveSourceDuration
            }
        }

        let timeline = StudioTimelineMap(project: workingProject)
        guard timeline.outputDuration > 0.05 else {
            throw RecordingError.writerFailed("剪辑后的视频时长过短，无法导出")
        }

        let layout = StudioCanvasLayout.compute(
            sourcePixelSize: realSourceSize,
            style: workingProject.canvas,
            maxLongSide: maxLongSide
        )
        return PreparedSourceContext(
            sourceAsset: sourceAsset,
            sourceVideoTrack: sourceVideoTrack,
            project: workingProject,
            timeline: timeline,
            layout: layout
        )
    }

    /// 按有效保留段构造硬件读取起始区间，跳过 `trimStart` 之前的全部冗余帧解码。
    private static func trimReadTimeRange(timeline: StudioTimelineMap) -> CMTimeRange? {
        guard let first = timeline.keptSegments.first,
              let last = timeline.keptSegments.last else {
            return nil
        }
        // 向前留出 0.15s 安全余量确保首帧关键帧命中
        let startSec = max(0, first.start - 0.15)
        let endSec = last.end + 0.15
        guard endSec > startSec + 0.05 else { return nil }
        return CMTimeRange(
            start: CMTime(seconds: startSec, preferredTimescale: 600),
            duration: CMTime(seconds: endSec - startSec, preferredTimescale: 600)
        )
    }

    // MARK: - 4. 双音轨粗剪与音量混音管线

    private static func prepareMixedAudioPipeline(
        sourceAsset: AVAsset,
        timeline: StudioTimelineMap,
        telemetry: RecordingTelemetry,
        audioMix: StudioAudioMix,
        voiceProfile: StudioVoiceProfile? = nil
    ) async throws -> (reader: AVAssetReader, output: AVAssetReaderAudioMixOutput, voiceEnhancedPerTrack: Bool)? {
        let sourceAudioTracks = try await sourceAsset.loadTracks(withMediaType: .audio)
        guard !sourceAudioTracks.isEmpty else { return nil }

        let gains: [Float] = sourceAudioTracks.enumerated().map { index, _ in
            if sourceAudioTracks.count >= 2 {
                return index == 0 ? audioMix.effectiveSystemGain : audioMix.effectiveMicrophoneGain
            }
            if telemetry.hasMicrophone && !telemetry.hasSystemAudio {
                return audioMix.effectiveMicrophoneGain
            }
            return audioMix.effectiveSystemGain
        }
        guard gains.contains(where: { $0 > 0.001 }) else { return nil }

        let wantsVoiceEnhance = audioMix.voiceNoiseReduction || audioMix.voiceLoudnessNormalize
        let hasDualTrackMic = sourceAudioTracks.count >= 2
        var voiceEnhancedPerTrack = false

        let composition = AVMutableComposition()
        var compTracks: [AVMutableCompositionTrack] = []
        var mixParams: [AVMutableAudioMixInputParameters] = []
        let timescale: CMTimeScale = 600

        for (index, srcTrack) in sourceAudioTracks.enumerated() {
            let gain = gains[index]
            guard gain > 0.001 else { continue }
            let srcTrackRange = (try? await srcTrack.load(.timeRange)) ?? CMTimeRange(start: .zero, duration: CMTime(seconds: timeline.sourceDuration, preferredTimescale: timescale))
            guard srcTrackRange.duration.seconds > 0.005 else { continue }
            guard let compTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { continue }

            let params = AVMutableAudioMixInputParameters(track: compTrack)
            params.setVolume(gain, at: .zero)
            // 双轨录屏（Track 0 系统声 + Track 1 麦克风）：精准只对麦克风人声轨挂载人声增强 Tap，
            // 让系统声/背景音乐 100% 原汁原味无损通过，绝不被降噪高通或噪声门误伤！
            if wantsVoiceEnhance && hasDualTrackMic && index >= 1,
               let tap = StudioVoiceEnhancer.makeRealtimeAudioTap(
                   noiseReduction: audioMix.voiceNoiseReduction,
                   loudnessNormalize: audioMix.voiceLoudnessNormalize,
                   profile: voiceProfile
               ) {
                params.audioTapProcessor = tap
                voiceEnhancedPerTrack = true
            }

            var insertAt = CMTime.zero
            for slice in timeline.keptSlices {
                let start = CMTime(seconds: slice.start, preferredTimescale: timescale)
                let srcDur = CMTime(seconds: slice.sourceDuration, preferredTimescale: timescale)
                guard srcDur.seconds > 0.005 else { continue }
                let requested = CMTimeRange(start: start, duration: srcDur)
                let clipped = requested.intersection(srcTrackRange)
                let outDur = CMTime(seconds: max(0.01, slice.outputDuration), preferredTimescale: timescale)
                if clipped.isValid && !clipped.isEmpty && clipped.duration.seconds > 0.005 {
                    try compTrack.insertTimeRange(clipped, of: srcTrack, at: insertAt)
                    if slice.rate > 1.01 {
                        let scaledDur = CMTime(seconds: max(0.01, clipped.duration.seconds / slice.rate), preferredTimescale: timescale)
                        compTrack.scaleTimeRange(CMTimeRange(start: insertAt, duration: clipped.duration), toDuration: scaledDur)
                        // 高倍速（≥2.5×）快进等待段自动柔和压低音轨，避免刺耳高频尖啸影响观感
                        let effectiveGain: Float = slice.rate >= 2.5 ? (gain * 0.14) : gain
                        params.setVolume(effectiveGain, at: insertAt)
                    } else {
                        params.setVolume(gain, at: insertAt)
                    }
                }
                insertAt = CMTimeAdd(insertAt, outDur)
            }

            compTracks.append(compTrack)
            mixParams.append(params)
        }

        // 1) 双轨录屏下若用户将麦克风静音（仅剩系统声），绝不对纯系统声跑后级人声降噪
        // 2) 单轨纯系统声录屏（无麦克风）同样绝不对系统音乐/游戏音频跑人声降噪或响度均衡
        if (hasDualTrackMic && gains.count >= 2 && gains[1] <= 0.001)
            || (sourceAudioTracks.count == 1 && telemetry.hasSystemAudio && !telemetry.hasMicrophone) {
            voiceEnhancedPerTrack = true
        }

        guard !compTracks.isEmpty else { return nil }

        let mix = AVMutableAudioMix()
        mix.inputParameters = mixParams

        let reader = try AVAssetReader(asset: composition)
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: compTracks, audioSettings: pcmSettings)
        output.audioMix = mix
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        return (reader, output, voiceEnhancedPerTrack)
    }

    private static func estimatedBitRate(width: Int, height: Int, fps: Int, codec: VideoCodec) -> Int {
        let pixelsPerSec = Double(width * height) * Double(fps)
        if codec == .hevc {
            // HEVC 同等清晰度只需约 65% 码率：0.095 bpp，封顶 16 Mbps、保底 2.5 Mbps
            let raw = Int(pixelsPerSec * 0.095)
            return min(16_000_000, max(2_500_000, raw))
        }
        // H.264 屏幕文字与 UI 线条高清晰度：约 0.13 bpp，封顶 22 Mbps、保底 3.2 Mbps
        let raw = Int(pixelsPerSec * 0.13)
        return min(22_000_000, max(3_200_000, raw))
    }
}

// MARK: - 事件驱动并发音视频双轨泵送引擎（彻底消灭 6% 交错死锁）

private final class ConcurrentExportPump: @unchecked Sendable {

    private struct SharedState {
        var cancelled = false
        var firstError: Error?
        var writtenFrames = 0
        var videoCompleted = false
        var audioCompleted = false
    }

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let videoCursor: SequentialVideoFrameReader
    private let cameraCursor: SequentialVideoFrameReader?
    private let audioReader: AVAssetReader?
    private let audioOutput: AVAssetReaderAudioMixOutput?
    private let audioInput: AVAssetWriterInput?
    private let voiceEnhancer: StudioVoiceEnhancer?
    private let engine: RecordingCameraEngine
    private let renderer: StudioFrameRenderer
    private let timeline: StudioTimelineMap
    private let project: RecordingStudioProject
    private let layout: StudioCanvasLayout
    private let fps: Int
    private let totalFrames: Int
    private let timescale: CMTimeScale
    private let progress: (@Sendable (Double) -> Void)?

    private let videoQueue = DispatchQueue(label: "com.anshot.studio.export.video", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "com.anshot.studio.export.audio", qos: .userInitiated)
    private let group = DispatchGroup()
    private let lock = OSAllocatedUnfairLock<SharedState>(initialState: SharedState())

    private var frameIndex = 0
    private var lastReportedPercent = -1

    init(
        writer: AVAssetWriter,
        videoInput: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        videoCursor: SequentialVideoFrameReader,
        cameraCursor: SequentialVideoFrameReader?,
        audioReader: AVAssetReader?,
        audioOutput: AVAssetReaderAudioMixOutput?,
        audioInput: AVAssetWriterInput?,
        voiceEnhancer: StudioVoiceEnhancer?,
        engine: RecordingCameraEngine,
        renderer: StudioFrameRenderer,
        timeline: StudioTimelineMap,
        project: RecordingStudioProject,
        layout: StudioCanvasLayout,
        fps: Int,
        totalFrames: Int,
        timescale: CMTimeScale,
        progress: (@Sendable (Double) -> Void)?
    ) {
        self.writer = writer
        self.videoInput = videoInput
        self.adaptor = adaptor
        self.videoCursor = videoCursor
        self.cameraCursor = cameraCursor
        self.audioReader = audioReader
        self.audioOutput = audioOutput
        self.audioInput = audioInput
        self.voiceEnhancer = voiceEnhancer
        self.engine = engine
        self.renderer = renderer
        self.timeline = timeline
        self.project = project
        self.layout = layout
        self.fps = fps
        self.totalFrames = totalFrames
        self.timescale = timescale
        self.progress = progress
    }

    func run() async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            // 1. 视频轨事件驱动泵送
            group.enter()
            videoInput.requestMediaDataWhenReady(on: videoQueue) { [weak self] in
                self?.pumpVideoFrames()
            }

            // 2. 音频轨真正并发交错泵送（有音轨时与视频同步并行）
            if let audioInput, audioReader != nil, audioOutput != nil {
                group.enter()
                audioInput.requestMediaDataWhenReady(on: audioQueue) { [weak self] in
                    self?.pumpAudioSamples()
                }
            } else {
                lock.withLock { $0.audioCompleted = true }
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) { [weak self] in
                guard let self else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let snapshot = self.lock.withLock { $0 }
                if snapshot.cancelled {
                    self.writer.cancelWriting()
                    continuation.resume(throwing: CancellationError())
                } else if let error = snapshot.firstError {
                    self.writer.cancelWriting()
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: snapshot.writtenFrames)
                }
            }
        }
    }

    /// 响应外部 `Task.cancel()`：立即置位取消并主动结束两轨，由 `group.notify` 零竞争执行 `writer.cancelWriting()`。
    func cancel() {
        lock.withLock { $0.cancelled = true }
        audioReader?.cancelReading()
        videoQueue.async { [weak self] in
            self?.finishVideoIfNeeded()
        }
        audioQueue.async { [weak self] in
            self?.finishAudioIfNeeded()
        }
    }

    // MARK: - 视频帧泵送（仅在 videoQueue 执行）

    private func pumpVideoFrames() {
        while videoInput.isReadyForMoreMediaData {
            let shouldStop = lock.withLock { $0.cancelled || $0.firstError != nil || $0.videoCompleted }
            if shouldStop {
                finishVideoIfNeeded()
                return
            }
            if frameIndex >= totalFrames {
                finishVideoIfNeeded()
                return
            }

            let idx = frameIndex
            frameIndex += 1
            let outputTime = Double(idx) / Double(fps)
            let sourceTime = timeline.sourceTime(forOutputTime: outputTime)

            var appendSucceeded = true
            var loopError: Error?

            autoreleasepool {
                guard let sourcePixelBuffer = videoCursor.pixelBuffer(at: sourceTime) else {
                    return
                }
                let cameraPixelBuffer = cameraCursor?.pixelBuffer(at: sourceTime)

                guard let pool = adaptor.pixelBufferPool else {
                    loopError = RecordingError.writerFailed("导出像素缓冲池不可用")
                    return
                }
                var targetBuffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &targetBuffer) == kCVReturnSuccess,
                      let dstBuffer = targetBuffer else {
                    loopError = RecordingError.writerFailed("无法分配导出帧像素缓冲")
                    return
                }

                let evaluated = engine.evaluate(atSourceTime: sourceTime)
                guard renderer.renderIntoPixelBuffer(
                    dstBuffer,
                    sourcePixelBuffer: sourcePixelBuffer,
                    cameraPixelBuffer: cameraPixelBuffer,
                    evaluated: evaluated,
                    project: project,
                    layout: layout
                ) else {
                    loopError = RecordingError.writerFailed("GPU 帧合成渲染失败")
                    return
                }

                let pts = CMTime(seconds: outputTime, preferredTimescale: timescale)
                if adaptor.append(dstBuffer, withPresentationTime: pts) {
                    lock.withLock { $0.writtenFrames += 1 }
                } else {
                    appendSucceeded = false
                    if writer.status == .failed {
                        loopError = RecordingError.writerFailed(writer.error?.localizedDescription ?? "视频帧编码失败")
                    }
                }
            }

            if let loopError {
                recordFailure(loopError)
                finishVideoIfNeeded()
                return
            }
            if !appendSucceeded {
                finishVideoIfNeeded()
                return
            }

            // 进度映射到 0%–98%（留 2% 给收尾落盘）
            let percent = min(98, Int((Double(idx + 1) / Double(totalFrames) * 98.0).rounded()))
            if percent != lastReportedPercent {
                lastReportedPercent = percent
                progress?(Double(percent) / 100.0)
            }
        }
    }

    // MARK: - 音频样本并发泵送（仅在 audioQueue 执行）

    private func pumpAudioSamples() {
        guard let audioInput, let audioReader, let audioOutput else {
            finishAudioIfNeeded()
            return
        }

        while audioInput.isReadyForMoreMediaData {
            let shouldStop = lock.withLock { $0.cancelled || $0.firstError != nil || $0.audioCompleted }
            if shouldStop {
                finishAudioIfNeeded()
                return
            }
            guard audioReader.status == .reading else {
                finishAudioIfNeeded()
                return
            }
            guard let rawSample = audioOutput.copyNextSampleBuffer() else {
                finishAudioIfNeeded()
                return
            }
            let sample = voiceEnhancer?.processSampleBuffer(rawSample) ?? rawSample
            if !audioInput.append(sample) {
                if writer.status == .failed, let err = writer.error {
                    recordFailure(RecordingError.writerFailed(err.localizedDescription))
                }
                finishAudioIfNeeded()
                return
            }
        }
    }

    private func recordFailure(_ error: Error) {
        lock.withLock { state in
            if state.firstError == nil {
                state.firstError = error
            }
        }
        // 某一条轨道失败时立即停止另一条，防止卡等
        audioReader?.cancelReading()
        videoQueue.async { [weak self] in self?.finishVideoIfNeeded() }
        audioQueue.async { [weak self] in self?.finishAudioIfNeeded() }
    }

    private func finishVideoIfNeeded() {
        let shouldLeave = lock.withLock { state -> Bool in
            guard !state.videoCompleted else { return false }
            state.videoCompleted = true
            return true
        }
        guard shouldLeave else { return }
        videoInput.markAsFinished()
        group.leave()
    }

    private func finishAudioIfNeeded() {
        let shouldLeave = lock.withLock { state -> Bool in
            guard !state.audioCompleted else { return false }
            state.audioCompleted = true
            return true
        }
        guard shouldLeave else { return }
        audioInput?.markAsFinished()
        group.leave()
    }
}

// MARK: - 顺序硬件低内存解码游标（NV12 + IOSurface + Metal 直通）

/// 基于 `AVAssetReader` 的单向顺序帧游标（峰值内存仅保留 2 帧硬件 NV12 `CVPixelBuffer`）。
private final class SequentialVideoFrameReader {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var currentBuffer: CVPixelBuffer?
    private var currentPTS: TimeInterval = -1
    private var nextBuffer: CVPixelBuffer?
    private var nextPTS: TimeInterval = -1
    private var reachedEOF = false

    init(asset: AVAsset, track: AVAssetTrack, timeRange: CMTimeRange? = nil) throws {
        let reader = try AVAssetReader(asset: asset)
        if let timeRange {
            reader.timeRange = timeRange
        }
        // 使用硬件解码原生 420v (NV12) + IOSurface + MetalCompatibility：
        // 内存带宽减半且免去 CPU YUV→BGRA 色彩空间转换，CoreImage GPU 直接采样。
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw RecordingError.writerFailed("无法初始化视频解码输出")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw RecordingError.writerFailed(reader.error?.localizedDescription ?? "无法读取源视频")
        }
        self.reader = reader
        self.output = output
        advance()
    }

    /// 获取最接近且不晚于 `sourceTime` 的视频帧；静止画面自然保持最近一帧。
    func pixelBuffer(at sourceTime: TimeInterval) -> CVPixelBuffer? {
        while !reachedEOF {
            if let next = nextBuffer, nextPTS <= sourceTime + 0.002 {
                currentBuffer = next
                currentPTS = nextPTS
                nextBuffer = nil
                nextPTS = -1
                advance()
            } else {
                break
            }
        }
        return currentBuffer ?? nextBuffer
    }

    func close() {
        currentBuffer = nil
        nextBuffer = nil
        reader.cancelReading()
    }

    private func advance() {
        guard !reachedEOF else { return }
        while let sample = output.copyNextSampleBuffer() {
            guard let img = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let safePTS = pts.isFinite ? pts : (currentPTS >= 0 ? currentPTS + 0.016 : 0)
            if currentBuffer == nil {
                currentBuffer = img
                currentPTS = safePTS
            } else {
                nextBuffer = img
                nextPTS = safePTS
                return
            }
        }
        reachedEOF = true
    }
}
