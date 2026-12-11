//
//  MovieWriter.swift
//  AnShotCapture
//
//  把视频样本写入影片文件（MP4 / MOV）。模块内部类型。
//
//  ── 时间轴契约（本文件最容易出错的部分）────────────────────────
//
//  写入文件的呈现时间戳**不能**直接用样本的原始 PTS，必须做两件事：
//
//  1. **减去累计暂停时长**：暂停期间没有帧写入，若直接用原始 PTS，
//     暂停的几秒会变成文件里的一段空白。契约要求「暂停不计入时长」。
//
//  2. **保留静止时长**：画面静止时 `SCStream` 只投递 `idle` 状态帧，
//     我们丢弃它们，于是相邻两帧的 PTS 之间会出现大间隔——
//     但这段间隔**必须保留**，它代表真实经过的时间（播放器会保持显示最后一帧）。
//
//  两者的区别在于「暂停有显式边界，静止没有」，因此暂停时长由录制器显式告知，
//  绝不能靠「相邻帧间隔过大」来猜——那会把静止误判成暂停。
//
//  ── 退出时的时长**：录制在画面静止时结束，最后一帧的时间戳会远早于真实结束时刻。
//  若不处理，文件时长会短于实际录制时长。故收尾时用 `endSession(atSourceTime:)`
//  把时间轴显式延长到真实结束点。
//

import AnShotCore
import AVFoundation
import CoreMedia
import Foundation

private let writerLogger = AnShotLog.recording
final class MovieWriter: RecordingSampleSink {

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    /// 系统声音轨。未启用时为 nil——不建立空轨道，否则产出的文件会带一条无声轨。
    private let audioInput: AVAssetWriterInput?

    /// 麦克风轨。与系统声音**分轨存放**（DM-2 决策，见 model.md §4.3）：
    /// 两路来自不同时钟域，混音需要重采样与漂移补偿，属独立的后续工作；
    /// 分轨不损失任何音质，且播放器可分别静音。
    private let microphoneInput: AVAssetWriterInput?
    private let outputURL: URL
    private let pixelSize: CGSize

    /// 一帧的正常时长。暂停结算时必须保留这么长，见 `settlePauseIfNeeded`。
    private let frameStep: CMTime

    private var isStarted = false
    private var isFinished = false

    // MARK: 时间轴状态

    /// 第一帧完整视频帧的原始 PTS，作为文件时间轴的原点。
    private var originPTS: CMTime?

    /// 所有已写入轨道样本在原始时钟域推进到的最大结束时刻，用于结算暂停时长。
    private var maxOriginalSampleEndPTS: CMTime?

    /// 累计暂停时长。由恢复后的第一个样本到达时按单调下界安全结算。
    private var accumulatedPause: CMTime = .zero

    /// 暂停标记：进入暂停时是否等待恢复后的首个样本结算暂停时长。
    private var awaitingPauseSettle = false

    /// 进入暂停时刻的原始时钟最大结束位置。
    private var pauseAnchorOriginalPTS: CMTime?

    /// 进入暂停时刻所有轨道在文件时间轴上的最大已写入终点，防止暂停扣除过多导致任何轨道倒退。
    private var maxFileEndBeforePause: CMTime = .zero

    /// 视频轨最近一次写入的输出时间戳。
    private var lastVideoOutputPTS: CMTime?

    private var writtenFrameCount = 0
    private var writtenAudioBufferCount = 0
    private var writtenMicrophoneBufferCount = 0

    /// 各音频轨上一块的**结束时刻**（文件时间轴）。用于检测、单调对齐并补齐空隙。
    private var lastSystemAudioEndTime: CMTime?
    private var lastMicrophoneEndTime: CMTime?
    private var filledSilenceBufferCount = 0

    /// 各音频轨的目标采样率与按需重采样器。
    ///
    /// 实测验证：将 96kHz 麦克风 PCM 直接喂给 48kHz AAC 的 `AVAssetWriterInput` 时，
    /// 系统内部 AudioConverter 实时重采样会引发 `MovieHeaderMaker` 报 `OSStatus -16341 / -17691`；
    /// 在写入前把非目标采样率的 PCM 统一重采样为目标采样率后，写入器零重采样直通 AAC，稳定率 100%。
    private let targetAudioSampleRate: Double
    private let systemAudioResampler: PCMTrackResampler
    private let microphoneResampler: PCMTrackResampler

    /// 麦克风的原始时间戳是否已验证与视频同处一个时钟域。
    ///
    /// **实测结论（2026-09-12）**：两路同处 host clock。
    /// 首个麦克风样本 `rawPTS=378379.418` 与当时的视频时间轴位置 `378379.409`
    /// 仅差 **9 毫秒**——这是样本到达的时间差，不是时钟偏移。
    ///
    /// 因此 `plan.md` §6 所担心的「不同时钟域」在本路径上**并不存在**，
    /// 麦克风与系统声音、视频共用同一换算即可（`adjustedTime(for:)`）。
    ///
    /// ⚠️ 曾实现过「首个麦克风样本锚定到当前视频时间轴位置」的相对对齐，那是**错误的**：
    /// 它依赖样本到达顺序，并且会把 9ms 当作永久偏移、
    /// 还会抹掉静止画面期间的真实时间。已移除。
    private var hasLoggedMicrophoneClock = false

    // MARK: - 构造

    init(
        url: URL,
        container: MovieContainer,
        video: VideoSettings,
        audio: AudioSettings,
        pixelSize: CGSize
    ) throws {
        // AVAssetWriter 不会覆盖已存在的文件，必须先删除
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                throw RecordingError.writerFailed("无法覆盖已存在的文件：\(error.localizedDescription)")
            }
        }

        let fileType: AVFileType = container == .mp4 ? .mp4 : .mov
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        } catch {
            throw RecordingError.writerFailed("无法创建写入器：\(error.localizedDescription)")
        }
        // 分片写入策略：
        // - `.mov` 原生稳定支持 2 秒 QuickTime 分片（`moof`），异常中断可保留已写片段；
        // - `.mp4` 在 macOS 27 `AVAssetWriter` 上启用 `movieFragmentInterval` 会触发底层
        //   `MovieHeaderMaker err=-16341`（实测 12 秒录制 80% 概率跨分片边界崩溃），
        //   且 Fragmented MP4 在 IM/浏览器中拖拽兼容性差，故 `.mp4` 必须使用标准非分片模式。
        if container == .mov {
            writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        }

        let alignedPixelSize = CGSize(
            width: CGFloat(max(2, Int(pixelSize.width.rounded()) & ~1)),
            height: CGFloat(max(2, Int(pixelSize.height.rounded()) & ~1))
        )
        outputURL = url
        self.pixelSize = alignedPixelSize
        frameStep = CMTime(value: 1, timescale: CMTimeScale(max(1, video.frameRate)))
        targetAudioSampleRate = Double(max(1, audio.sampleRate))
        systemAudioResampler = PCMTrackResampler(
            targetSampleRate: targetAudioSampleRate,
            targetChannels: max(1, audio.channelCount)
        )
        microphoneResampler = PCMTrackResampler(
            targetSampleRate: targetAudioSampleRate,
            targetChannels: 1
        )

        // 未显式指定码率时按编码器/分辨率/帧率给出屏幕清晰度自适应上限，
        // 避免 VideoToolbox 在 Retina 60fps 下飙到 23+ Mbps 导致短录屏白占近百 MB 磁盘；
        // 同时锁定 2 秒关键帧间隔，兼顾压缩率与演播室时间轴秒级 seek 响应。
        let effectiveBitRate: Int = video.averageBitRate ?? Self.recommendedBitRate(
            pixelSize: alignedPixelSize,
            fps: max(1, video.frameRate),
            codec: video.codec
        )
        var compression: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: video.frameRate,
            AVVideoAverageBitRateKey: effectiveBitRate,
            AVVideoMaxKeyFrameIntervalKey: max(30, video.frameRate * 2)
        ]
        if video.codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        var outputSettings: [String: Any] = [
            AVVideoCodecKey: video.codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(alignedPixelSize.width),
            AVVideoHeightKey: Int(alignedPixelSize.height),
            AVVideoCompressionPropertiesKey: compression
        ]
        outputSettings[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]

        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
        // 实时源：不设此标志会让写入器按「离线转码」策略缓冲，导致帧延迟落盘
        videoInput.expectsMediaDataInRealTime = true
        // 显式锁定 6000 媒体时间刻度（覆盖 24/25/30/60/120fps 且精度 0.167ms，可连录 99 小时不溢出）：
        // 若直接沿用 SCStream 首帧的 1_000_000_000（纳秒）刻度，在开启 movieFragmentInterval=2s 分片写入时，
        // 超过 2.14s / 4.0s 就会触发 MP4 32-bit 头部溢出，导致 MovieHeaderMaker 报 OSStatus -16341。
        videoInput.mediaTimeScale = 6000

        guard writer.canAdd(videoInput) else {
            throw RecordingError.writerFailed("写入器不接受视频轨道")
        }
        writer.add(videoInput)

        // 系统声音轨。采样率与声道数沿用配置，避免额外的重采样环节。
        if audio.systemAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audio.sampleRate,
                AVNumberOfChannelsKey: audio.channelCount,
                AVEncoderBitRateKey: 128_000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                throw RecordingError.writerFailed("写入器不接受音频轨道")
            }
            writer.add(input)
            audioInput = input
        } else {
            audioInput = nil
        }

        // 麦克风轨
        if audio.microphone {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audio.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 96_000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                throw RecordingError.writerFailed("写入器不接受麦克风轨道")
            }
            writer.add(input)
            microphoneInput = input
        } else {
            microphoneInput = nil
        }
    }

    /// 屏幕录制的清晰度优先自适应码率估算：兼顾 Retina 文字锐利度与克制磁盘占用。
    private static func recommendedBitRate(pixelSize: CGSize, fps: Int, codec: VideoCodec) -> Int {
        let pixelsPerSec = Double(max(2, Int(pixelSize.width)) * max(2, Int(pixelSize.height))) * Double(max(1, fps))
        if codec == .hevc {
            return min(14_000_000, max(2_200_000, Int(pixelsPerSec * 0.08)))
        }
        return min(18_000_000, max(2_800_000, Int(pixelsPerSec * 0.115)))
    }

    // MARK: - 暂停边界与轨道终点

    /// 若底层 `AVAssetWriter` 已进入失败状态，返回对应错误。
    var failureError: Error? {
        guard writer.status == .failed else { return nil }
        return writer.error ?? RecordingError.writerFailed("写入器状态异常")
    }

    /// 告知写入器「暂停开始」。
    func notePauseStarted() {
        guard isStarted else { return }
        awaitingPauseSettle = true
        pauseAnchorOriginalPTS = maxOriginalSampleEndPTS
        maxFileEndBeforePause = currentMaxWrittenEndTime()
    }

    /// 当前所有轨道在文件时间轴上的最大已写入终点。
    private func currentMaxWrittenEndTime() -> CMTime {
        var maxEnd: CMTime = .zero
        if let videoPTS = lastVideoOutputPTS {
            maxEnd = CMTimeMaximum(maxEnd, CMTimeAdd(videoPTS, frameStep))
        }
        if let audioEnd = lastSystemAudioEndTime {
            maxEnd = CMTimeMaximum(maxEnd, audioEnd)
        }
        if let micEnd = lastMicrophoneEndTime {
            maxEnd = CMTimeMaximum(maxEnd, micEnd)
        }
        return maxEnd
    }

    /// 暂停时长在恢复后的第一个样本到达时结算，并保证不超越任何已写入轨道的时间轴终点。
    private func settlePauseIfNeeded(currentPTS: CMTime) {
        guard awaitingPauseSettle else { return }
        awaitingPauseSettle = false

        guard let anchor = pauseAnchorOriginalPTS,
              let origin = originPTS else {
            pauseAnchorOriginalPTS = nil
            return
        }
        pauseAnchorOriginalPTS = nil

        let gap = CMTimeSubtract(currentPTS, anchor)
        let candidatePause = CMTimeSubtract(gap, frameStep)
        guard candidatePause.isValid, candidatePause.seconds > 0 else { return }

        // 单调下界约束：扣除暂停后，恢复后的当前样本时间戳不得落到暂停前任何轨道已写入终点之前。
        let projectedWithoutNewPause = CMTimeSubtract(CMTimeSubtract(currentPTS, origin), accumulatedPause)
        let maxSafePause = CMTimeSubtract(projectedWithoutNewPause, maxFileEndBeforePause)
        let pauseLength = CMTimeMinimum(candidatePause, maxSafePause)
        guard pauseLength.isValid, pauseLength.seconds > 0 else { return }

        accumulatedPause = CMTimeAdd(accumulatedPause, pauseLength)
        writerLogger.notice("""
            暂停结算：本段 \(String(format: "%.2f", pauseLength.seconds), privacy: .public)s，\
            累计 \(String(format: "%.2f", self.accumulatedPause.seconds), privacy: .public)s
            """)
    }

    // MARK: - RecordingSampleSink

    func consumeVideo(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard !isFinished, writer.status != .failed else { return false }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return false }

        // 仅由首帧完整视频帧初始化会话时间轴原点。
        if !isStarted {
            guard startIfNeeded(originPTS: pts) else { return false }
        }

        settlePauseIfNeeded(currentPTS: pts)

        guard videoInput.isReadyForMoreMediaData else {
            // 写入器跟不上（磁盘或编码器瓶颈）：如实报告未消费，由录制器计入丢弃
            return false
        }

        var outputPTS = CMTimeConvertScale(
            adjustedTime(for: pts),
            timescale: 6000,
            method: .roundHalfAwayFromZero
        )
        if CMTimeCompare(outputPTS, .zero) < 0 {
            outputPTS = CMTime(value: 0, timescale: 6000)
        }
        if let lastVideo = lastVideoOutputPTS, CMTimeCompare(outputPTS, lastVideo) <= 0 {
            outputPTS = CMTimeAdd(lastVideo, CMTime(value: 1, timescale: 6000))
        }

        guard let adjusted = Self.retimed(sampleBuffer, to: outputPTS) else {
            return false
        }
        guard videoInput.append(adjusted) else {
            writerLogger.error("""
                视频帧写入失败：\(Self.diagnose(sampleBuffer), privacy: .public) \
                \(String(describing: self.writer.error), privacy: .public)
                """)
            return false
        }

        lastVideoOutputPTS = outputPTS
        recordOriginalSampleEnd(CMTimeAdd(pts, frameStep))
        writtenFrameCount += 1
        return true
    }

    func consumeSystemAudio(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let audioInput else { return false }
        var endTime = lastSystemAudioEndTime
        let accepted = consumeAudioSample(
            sampleBuffer,
            into: audioInput,
            resampler: systemAudioResampler,
            lastEndTime: &endTime,
            trackLabel: "音频"
        )
        lastSystemAudioEndTime = endTime
        if accepted {
            writtenAudioBufferCount += 1
            logFormatsIfNeeded(systemBuffer: sampleBuffer)
        }
        return accepted
    }

    func consumeMicrophone(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let microphoneInput else { return false }
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if rawPTS.isValid, !hasLoggedMicrophoneClock, let origin = originPTS {
            hasLoggedMicrophoneClock = true
            writerLogger.notice("""
                麦克风时钟校验：rawPTS=\(String(format: "%.3f", rawPTS.seconds), privacy: .public) \
                时间轴原点=\(String(format: "%.3f", origin.seconds), privacy: .public) \
                差=\(String(format: "%.3f", CMTimeSubtract(rawPTS, origin).seconds), privacy: .public)s
                """)
        }

        var endTime = lastMicrophoneEndTime
        let accepted = consumeAudioSample(
            sampleBuffer,
            into: microphoneInput,
            resampler: microphoneResampler,
            lastEndTime: &endTime,
            trackLabel: "麦克风"
        )
        lastMicrophoneEndTime = endTime
        if accepted {
            writtenMicrophoneBufferCount += 1
            logFormatsIfNeeded(microphoneBuffer: sampleBuffer)
        }
        return accepted
    }

    /// 音频样本通用写入流程：
    /// 1. 会话必须已由视频首帧确立时间轴原点，原点前极早期音频直接丢弃；
    /// 2. 首块到达时以 `lastEndTime ?? .zero` 自动补齐 `[.zero, outputPTS)` 起始静音；
    /// 3. 按当前轨独立 `lastEndTime` 做单调下界裁剪/对齐，彻底防止跨轨 PTS 倒退。
    private func consumeAudioSample(
        _ sampleBuffer: CMSampleBuffer,
        into input: AVAssetWriterInput,
        resampler: PCMTrackResampler,
        lastEndTime: inout CMTime?,
        trackLabel: String
    ) -> Bool {
        guard !isFinished, isStarted, originPTS != nil, writer.status != .failed else {
            return false
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return false }

        settlePauseIfNeeded(currentPTS: pts)

        let rawOutputPTS = adjustedTime(for: pts)
        // 原点前到达的极早期音频直接丢弃，避免向会话传入负时间戳。
        guard CMTimeCompare(rawOutputPTS, .zero) >= 0 else {
            return false
        }

        guard input.isReadyForMoreMediaData else {
            return false
        }

        // 若输入采样率/声道与输出 AAC 轨道不一致（例如 MacBook Air 96kHz 麦克风 → 48kHz AAC），
        // 在送入写入器前先重采样为目标格式，避免 AVAssetWriter 内部重采样触发 -16341 / -17691。
        guard let normalizedBuffer = resampler.normalizeIfNeeded(sampleBuffer) else {
            return false
        }

        let expectedStart = lastEndTime ?? .zero
        var workingBuffer = normalizedBuffer
        var effectiveOutputPTS = rawOutputPTS

        if CMTimeCompare(rawOutputPTS, expectedStart) < 0 {
            let candidateEnd = Self.sampleEndTime(of: normalizedBuffer, startingAt: rawOutputPTS)
            guard CMTimeCompare(candidateEnd, expectedStart) > 0 else {
                // 整块已落在本轨已写时间轴之前，直接丢弃以免倒退报错。
                return false
            }
            let overlap = CMTimeSubtract(expectedStart, rawOutputPTS)
            // 小于 15ms 的负向微抖动直接无缝紧贴 expectedStart 续写，避免非交错 PCM 裁剪失败或产生奇数帧碎片。
            if overlap.isValid, overlap.seconds >= 0.015,
               let trimmed = Self.trimHead(of: normalizedBuffer, by: overlap) {
                workingBuffer = trimmed
            }
            effectiveOutputPTS = expectedStart
        }

        // 仅当空隙真正超过 15ms（如麦克风晚启动、暂停或编码器背压丢包）时才补静音；
        // 对 <15ms 的硬件时钟微秒抖动，直接无缝紧贴上一块尾部写入，既消除咔嗒声与
        // 1-sample 畸形静音碎片，也杜绝跨刻度舍入与静音终点错位引发 OSStatus -16341 / -17691。
        let gap = CMTimeSubtract(effectiveOutputPTS, expectedStart)
        if gap.isValid && gap.seconds >= 0.015 {
            guard fillSilence(
                into: input,
                like: workingBuffer,
                from: expectedStart,
                to: effectiveOutputPTS,
                updatedEnd: &lastEndTime
            ) else {
                return false
            }
            if let filledEnd = lastEndTime {
                // 填完偶数对齐静音后紧贴 filledEnd 续写，消除 1-sample 奇数微缝。
                effectiveOutputPTS = filledEnd
            }
        } else if CMTimeCompare(effectiveOutputPTS, expectedStart) > 0 {
            effectiveOutputPTS = expectedStart
        }

        // 将有效时间戳精确规整到采样率整数刻度（如 96000 / 48000）：
        // 绝不把纳秒 timescale（1_000_000_000）的音频样本喂给 96kHz→48kHz AAC 分片写入器，
        // 否则 LCM(10^9, 96000) > Int32.max 引发舍入抖动并触发 AVAssetWriter -16341 / -17691。
        if let format = CMSampleBufferGetFormatDescription(workingBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
           asbd.mSampleRate > 0 {
            let rateScale = CMTimeScale(asbd.mSampleRate)
            let snapped = CMTimeConvertScale(effectiveOutputPTS, timescale: rateScale, method: .roundHalfAwayFromZero)
            if let last = lastEndTime {
                let lastSnapped = CMTimeConvertScale(last, timescale: rateScale, method: .roundHalfAwayFromZero)
                effectiveOutputPTS = CMTimeMaximum(snapped, lastSnapped)
            } else {
                effectiveOutputPTS = snapped
            }
        }

        guard let adjusted = Self.retimed(workingBuffer, to: effectiveOutputPTS) else {
            return false
        }
        guard input.append(adjusted) else {
            writerLogger.error("""
                \(trackLabel, privacy: .public)样本写入失败：\(Self.diagnose(workingBuffer), privacy: .public) \
                \(String(describing: self.writer.error), privacy: .public)
                """)
            return false
        }

        lastEndTime = Self.sampleEndTime(of: workingBuffer, startingAt: effectiveOutputPTS)
        let originalDuration = CMSampleBufferGetDuration(sampleBuffer)
        let originalEnd = (originalDuration.isValid && originalDuration.seconds > 0)
            ? CMTimeAdd(pts, originalDuration)
            : pts
        recordOriginalSampleEnd(originalEnd)
        return true
    }

    private func recordOriginalSampleEnd(_ candidate: CMTime) {
        guard candidate.isValid else { return }
        if let existing = maxOriginalSampleEndPTS {
            maxOriginalSampleEndPTS = CMTimeMaximum(existing, candidate)
        } else {
            maxOriginalSampleEndPTS = candidate
        }
    }

    // MARK: - 收尾

    /// 收尾并返回结果。
    ///
    /// - Parameter duration: 会话的真实时长（不含暂停）。用于把时间轴延长到真实结束点，
    ///   否则在画面静止时结束的录制会得到一个明显偏短的文件。
    func finish(duration: TimeInterval) async throws -> RecordingResult {
        guard !isFinished else {
            throw RecordingError.writerFailed("写入器已收尾")
        }
        isFinished = true

        // 从未收到任何帧：没有任何可写内容，删除空文件并如实报错
        guard isStarted else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            throw RecordingError.writerFailed("未收到任何视频帧")
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        microphoneInput?.markAsFinished()

        // 把时间轴延长到真实结束点：静止结束时最后一帧的时间戳会早于结束时刻。
        //
        // ⚠️ 必须取**所有轨**的最大结束时间，而不只是视频最后一帧：
        // 音频轨（尤其经静音填充后）可能延伸到视频末帧之后，
        // 若 endSession 的终点早于某轨的末尾，该轨会被截断并使收尾失败
        // （实测表现为 finishWriting 报「The operation could not be completed」）。
        let requestedEnd = CMTime(seconds: max(duration, 0), preferredTimescale: 6000)
        let videoEnd = lastVideoOutputPTS ?? .zero
        var endTime = CMTimeMaximum(requestedEnd, videoEnd)
        if let audioEnd = lastSystemAudioEndTime {
            endTime = CMTimeMaximum(endTime, audioEnd)
        }
        if let microphoneEnd = lastMicrophoneEndTime {
            endTime = CMTimeMaximum(endTime, microphoneEnd)
        }
        endTime = CMTimeConvertScale(endTime, timescale: 6000, method: .roundHalfAwayFromZero)
        writerLogger.notice("""
            时间轴终点：requested=\(String(format: "%.3f", requestedEnd.seconds), privacy: .public) \
            video=\(String(format: "%.3f", videoEnd.seconds), privacy: .public) \
            sysAudio=\(self.lastSystemAudioEndTime.map { String(format: "%.3f", $0.seconds) } ?? "-", privacy: .public) \
            mic=\(self.lastMicrophoneEndTime.map { String(format: "%.3f", $0.seconds) } ?? "-", privacy: .public) \
            → 采用=\(String(format: "%.3f", endTime.seconds), privacy: .public)
            """)
        writer.endSession(atSourceTime: endTime)

        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }

        guard writer.status == .completed else {
            // 带上 underlying error：仅凭 localizedDescription（常为
            // 「The operation could not be completed」）无法判断真因。
            let detail: String
            if let error = writer.error as NSError? {
                let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
                detail = "status=\(writer.status.rawValue) \(error.domain)#\(error.code) "
                    + "\(error.localizedDescription)"
                    + (underlying.map { " ← \($0.domain)#\($0.code) \($0.localizedDescription)" } ?? "")
            } else {
                detail = "status=\(writer.status.rawValue) 未知原因"
            }
            // 保留已写入的部分文件，由上层决定是否留存（契约 model.md §5）
            throw RecordingError.writerFailed(detail)
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? 0
        let duration = endTime.seconds
        let frameRate = duration > 0.01 ? Double(writtenFrameCount) / duration : 0

        writerLogger.notice("""
            影片收尾：frames=\(self.writtenFrameCount, privacy: .public) \
            audioBuffers=\(self.writtenAudioBufferCount, privacy: .public) \
            micBuffers=\(self.writtenMicrophoneBufferCount, privacy: .public) \
            silenceFills=\(self.filledSilenceBufferCount, privacy: .public) \
            duration=\(String(format: "%.2f", duration), privacy: .public)s \
            size=\(fileSize, privacy: .public)B
            """)

        return RecordingResult(
            url: outputURL,
            duration: duration,
            pixelSize: pixelSize,
            frameRate: frameRate,
            hasSystemAudio: audioInput != nil && writtenAudioBufferCount > 0,
            hasMicrophone: microphoneInput != nil && writtenMicrophoneBufferCount > 0,
            fileSize: fileSize
        )
    }

    // MARK: - 静音填充

    /// 样本在文件时间轴上的结束时刻。
    ///
    /// 对 Linear PCM 音频优先使用精确的「采样数 / 采样率」计算时长，
    /// 避免把上游纳秒刻度 duration 与采样率刻度 pts 相加导致跨刻度溢出降级回纳秒。
    private static func sampleEndTime(of sampleBuffer: CMSampleBuffer, startingAt pts: CMTime) -> CMTime {
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
           asbd.mFormatID == kAudioFormatLinearPCM,
           asbd.mSampleRate > 0 {
            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            if numSamples > 0 {
                let rateScale = CMTimeScale(asbd.mSampleRate)
                let base = CMTimeConvertScale(pts, timescale: rateScale, method: .roundHalfAwayFromZero)
                return CMTimeAdd(base, CMTime(value: CMTimeValue(numSamples), timescale: rateScale))
            }
        }
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        if duration.isValid, duration.seconds > 0 {
            return CMTimeAdd(pts, duration)
        }
        return pts
    }

    /// 向指定轨写入 `[start, end)` 区间的零值 PCM，补齐空隙。
    ///
    /// **为何必须做**：某轨在没有样本的时间段内不会自行延长，其时长会短于视频，
    /// 播放时表现为音画错位或末尾缺失。麦克风启动晚于视频时（实测差 108ms）
    /// 首块之前必然存在这样的空隙。
    ///
    /// - Returns: 是否完整填充（写入器未就绪时返回 false，由调用方计入丢弃）。
    private func fillSilence(
        into input: AVAssetWriterInput,
        like reference: CMSampleBuffer,
        from start: CMTime,
        to end: CMTime,
        updatedEnd: inout CMTime?
    ) -> Bool {
        guard start.isValid, end.isValid, CMTimeCompare(start, end) < 0,
              let format = CMSampleBufferGetFormatDescription(reference),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mSampleRate > 0 else {
            return true
        }

        // 按参考样本的块大小切块：一次性构造整个空隙会产生一个超大 buffer，
        // 既占内存也让写入器难以按实时节奏消化。
        let chunkFrames = max(2, CMSampleBufferGetNumSamples(reference) & ~1)
        let sampleRate = CMTimeScale(asbd.mSampleRate)
        var cursor = CMTimeConvertScale(start, timescale: sampleRate, method: .roundHalfAwayFromZero)
        let targetEnd = CMTimeConvertScale(end, timescale: sampleRate, method: .roundHalfAwayFromZero)

        while CMTimeCompare(cursor, targetEnd) < 0 {
            let remaining = CMTimeSubtract(targetEnd, cursor)
            // 使用向下取整 + 偶数对齐：绝不越过 targetEnd，且避免 1-sample 奇数块冲击 96k→48k 重采样器。
            let rawRemaining = Int((remaining.seconds * Double(sampleRate)).rounded(.down))
            let remainingFrames = rawRemaining & ~1
            guard remainingFrames >= 2 else { break }
            let frames = min(chunkFrames, remainingFrames)

            guard input.isReadyForMoreMediaData else { return false }
            guard let silent = Self.makeSilence(
                formatDescription: format,
                asbd: asbd,
                at: cursor,
                frameCount: frames
            ) else {
                writerLogger.error("""
                    静音填充构造失败：start=\(cursor.seconds, privacy: .public) \
                    frames=\(frames, privacy: .public)
                    """)
                return false
            }
            guard input.append(silent) else {
                writerLogger.error("""
                    静音填充写入失败：\(Self.diagnose(silent), privacy: .public) \
                    \(String(describing: self.writer.error), privacy: .public)
                    """)
                return false
            }

            filledSilenceBufferCount += 1
            cursor = CMTimeAdd(cursor, CMTime(value: CMTimeValue(frames), timescale: sampleRate))
            updatedEnd = cursor
        }
        return true
    }

    /// 构造一段零值 PCM 样本。
    ///
    /// **非交错音频的数据长度与样本尺寸约定**（本函数曾是 -12704 的根因）：
    /// 非交错格式的 `mBytesPerFrame` 只描述**一个声道**的一帧，
    /// 缓冲里却是 `声道数` 个连续平面；同时 CoreMedia 要求这类样本的
    /// per-sample 尺寸数组必须为 NULL（样本在缓冲内不连续）。
    /// 若按单声道长度构造并声明 `sampleSize = bytesPerFrame`，
    /// AVAssetWriter 在追加静音填充时会以
    /// `kCMBlockBufferBadLengthParameterErr(-12704)` 失败并终止整条录制。
    static func makeSilence(
        formatDescription: CMAudioFormatDescription,
        asbd: AudioStreamBasicDescription,
        at pts: CMTime,
        frameCount: Int
    ) -> CMSampleBuffer? {
        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channelCount = max(1, Int(asbd.mChannelsPerFrame))
        let length = bytesPerFrame * frameCount * (isNonInterleaved ? channelCount : 1)
        guard bytesPerFrame > 0, length > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        guard CMBlockBufferFillDataBytes(
            with: 0,
            blockBuffer: blockBuffer,
            offsetIntoDestination: 0,
            dataLength: length
        ) == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleSize = bytesPerFrame
        var sampleBuffer: CMSampleBuffer?
        let status: OSStatus = isNonInterleaved
            ? CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: formatDescription,
                sampleCount: frameCount,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sampleBuffer
            )
            : CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: formatDescription,
                sampleCount: frameCount,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer
            )
        guard status == noErr else { return nil }
        return sampleBuffer
    }

    // MARK: - 内部

    /// 诊断：记录两路音频的实际格式。
    ///
    /// 混音必须在**相同的采样率、位深、声道布局**下做样本级求和，
    /// 因此实现前必须先确认两路的真实格式，而不是假设它们一致。
    private var loggedSystemFormat = false
    private var loggedMicrophoneFormat = false

    private func logFormatsIfNeeded(systemBuffer: CMSampleBuffer? = nil, microphoneBuffer: CMSampleBuffer? = nil) {
        if let systemBuffer, !loggedSystemFormat {
            loggedSystemFormat = true
            writerLogger.notice("系统声音格式：\(Self.formatDescription(of: systemBuffer), privacy: .public)")
        }
        if let microphoneBuffer, !loggedMicrophoneFormat {
            loggedMicrophoneFormat = true
            writerLogger.notice("麦克风格式：\(Self.formatDescription(of: microphoneBuffer), privacy: .public)")
        }
    }

    /// 诊断取样失败时的样本事实：长度、采样数、格式与时间戳。
    private static func diagnose(_ sampleBuffer: CMSampleBuffer) -> String {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let dataLength = CMSampleBufferGetDataBuffer(sampleBuffer)
            .map { CMBlockBufferGetDataLength($0) } ?? -1
        var format = "非音频"
        if let description = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
            let nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            format = "rate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame) "
                + "bpf=\(asbd.mBytesPerFrame) nonInterleaved=\(nonInterleaved)"
        }
        return "pts=\(String(format: "%.4f", pts.seconds)) "
            + "dur=\(String(format: "%.6f", duration.seconds)) "
            + "n=\(CMSampleBufferGetNumSamples(sampleBuffer)) "
            + "blockLen=\(dataLength) \(format)"
    }

    private static func formatDescription(of sampleBuffer: CMSampleBuffer) -> String {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) else {
            return "未知"
        }
        let pointer = UnsafeRawPointer(asbd).assumingMemoryBound(to: AudioStreamBasicDescription.self)
        let description = pointer.pointee
        let isFloat = (description.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (description.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        return """
            rate=\(description.mSampleRate) ch=\(description.mChannelsPerFrame) \
            bits=\(description.mBitsPerChannel) float=\(isFloat) \
            nonInterleaved=\(isNonInterleaved) bytesPerFrame=\(description.mBytesPerFrame) \
            每缓冲帧数=\(CMSampleBufferGetNumSamples(sampleBuffer))
            """
    }

    /// 把原始 PTS 换算为文件时间轴上的位置。
    ///
    /// 视频与音频走同一换算：两者的时间基准相同（同一时钟域），
    /// 若各用一套偏移，轨间同步会随时间漂移。
    private func adjustedTime(for pts: CMTime) -> CMTime {
        CMTimeSubtract(CMTimeSubtract(pts, originPTS ?? pts), accumulatedPause)
    }

    private func startIfNeeded(originPTS: CMTime) -> Bool {
        guard writer.startWriting() else {
            writerLogger.error("startWriting 失败：\(String(describing: self.writer.error), privacy: .public)")
            return false
        }
        writer.startSession(atSourceTime: .zero)
        self.originPTS = originPTS
        self.maxOriginalSampleEndPTS = originPTS
        isStarted = true
        return true
    }

    /// 裁剪音频缓冲头部的重叠采样，保证恢复后单轨时间戳严格不倒退。
    static func trimHead(of sampleBuffer: CMSampleBuffer, by overlap: CMTime) -> CMSampleBuffer? {
        guard overlap.isValid, overlap.seconds > 0,
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate > 0 else {
            return nil
        }

        let totalSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        let samplesToDrop = Int((overlap.seconds * asbd.mSampleRate).rounded(.up))
        guard samplesToDrop > 0, samplesToDrop < totalSamples else {
            return nil
        }

        var trimmed: CMSampleBuffer?
        let range = CFRange(location: samplesToDrop, length: totalSamples - samplesToDrop)
        let status = CMSampleBufferCopySampleBufferForRange(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleRange: range,
            sampleBufferOut: &trimmed
        )
        guard status == noErr else { return nil }
        return trimmed
    }

    #if DEBUG
    /// 测试专用状态快照，用于验证起始静音填充与暂停恢复时间轴对齐。
    var timelineSnapshotForTesting: (
        isStarted: Bool,
        originPTS: CMTime?,
        lastVideoOutputPTS: CMTime?,
        lastSystemAudioEndTime: CMTime?,
        lastMicrophoneEndTime: CMTime?,
        filledSilenceBufferCount: Int,
        accumulatedPause: CMTime,
        movieFragmentInterval: CMTime
    ) {
        (
            isStarted,
            originPTS,
            lastVideoOutputPTS,
            lastSystemAudioEndTime,
            lastMicrophoneEndTime,
            filledSilenceBufferCount,
            accumulatedPause,
            writer.movieFragmentInterval
        )
    }
    #endif

    /// 用新的呈现时间戳复制一份样本缓冲。
    ///
    /// 不能直接改原样本的时间戳：`CMSampleBuffer` 是不可变的，
    /// 且原始缓冲可能仍被上游持有。
    ///
    /// **逐条平移原有的计时表**，而不是新造一条：音频缓冲通常是「一条计时项描述
    /// N 个采样」，那一项里的 duration 是**单个采样**的时长。若拿整块缓冲的总时长
    /// （`CMSampleBufferGetDuration`）去填这唯一一项，每个采样都会被声明成整块那么长，
    /// 缓冲的总时长随之放大 N 倍。平移原表则保留了原本的时长语义，只改起点。
    static func retimed(_ sampleBuffer: CMSampleBuffer, to pts: CMTime) -> CMSampleBuffer? {
        var entryCount: CMItemCount = 0
        let countStatus = CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &entryCount
        )

        var timings: [CMSampleTimingInfo]
        if countStatus == noErr, entryCount > 0 {
            timings = Array(repeating: CMSampleTimingInfo(), count: entryCount)
            guard CMSampleBufferGetSampleTimingInfoArray(
                sampleBuffer,
                entryCount: entryCount,
                arrayToFill: &timings,
                entriesNeededOut: &entryCount
            ) == noErr else { return nil }

            if timings.count == 1 {
                // 单条计时项（所有实时视频帧与 PCM 音频缓冲均属此类）直接赋目标 PTS，
                // 避免 `original + (pts - original)` 因纳秒与 96kHz 跨 timescale 溢出 Int32.max
                // 把已规整好的采样率整数刻度重新污染回带舍入误差的纳秒刻度。
                timings[0].presentationTimeStamp = pts
                timings[0].decodeTimeStamp = .invalid
            } else {
                let baseOriginal = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                for index in timings.indices {
                    let original = timings[index].presentationTimeStamp
                    if index == 0 || !original.isValid || !baseOriginal.isValid {
                        timings[index].presentationTimeStamp = pts
                    } else {
                        let delta = CMTimeSubtract(original, baseOriginal)
                        let convertedDelta = CMTimeConvertScale(delta, timescale: pts.timescale, method: .roundHalfAwayFromZero)
                        timings[index].presentationTimeStamp = CMTimeAdd(pts, convertedDelta)
                    }
                    timings[index].decodeTimeStamp = .invalid
                }
            }
        } else {
            // 没有计时表（例如不带时间信息的缓冲）：退回单项，只给起点。
            timings = [CMSampleTimingInfo(
                duration: .invalid,
                presentationTimeStamp: pts,
                decodeTimeStamp: .invalid
            )]
        }

        var newBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: timings.count,
            sampleTimingArray: &timings,
            sampleBufferOut: &newBuffer
        )
        guard status == noErr else { return nil }
        return newBuffer
    }
}

/// 轨道级 PCM 重采样器：当上游采样率或声道数与 `AVAssetWriterInput` AAC 目标格式不匹配时，
/// 提前使用 `AVAudioConverter` 转换为标准 Float32 非交错目标采样率 PCM。
/// 采样率与声道数已匹配时直接零拷贝原样透传。
private final class PCMTrackResampler {

    private let targetSampleRate: Double
    private let targetChannels: Int
    private let targetFormat: AVAudioFormat
    private let targetFormatDescription: CMAudioFormatDescription?

    private var cachedSourceRate: Double = 0
    private var cachedSourceChannels: UInt32 = 0
    private var cachedSourceFormatFlags: UInt32 = 0
    private var cachedSourceBits: UInt32 = 0
    private var sourceFormat: AVAudioFormat?
    private var converter: AVAudioConverter?

    init(targetSampleRate: Double, targetChannels: Int) {
        self.targetSampleRate = targetSampleRate
        self.targetChannels = max(1, targetChannels)
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: AVAudioChannelCount(self.targetChannels),
            interleaved: false
        )!

        var asbd = self.targetFormat.streamDescription.pointee
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = self.targetChannels == 1
            ? kAudioChannelLayoutTag_Mono
            : kAudioChannelLayoutTag_Stereo
        var desc: CMAudioFormatDescription?
        let st = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        self.targetFormatDescription = (st == noErr) ? desc : nil
    }

    func normalizeIfNeeded(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else {
            return sampleBuffer
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate > 0 else {
            return sampleBuffer
        }
        // 已与目标采样率及声道数一致时直接零拷贝透传
        if abs(asbd.mSampleRate - targetSampleRate) < 1.0,
           Int(asbd.mChannelsPerFrame) == targetChannels {
            return sampleBuffer
        }
        guard let targetFormatDescription else { return sampleBuffer }

        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0 else { return nil }

        // 按需建或重建 AVAudioConverter
        if converter == nil
            || cachedSourceRate != asbd.mSampleRate
            || cachedSourceChannels != asbd.mChannelsPerFrame
            || cachedSourceFormatFlags != asbd.mFormatFlags
            || cachedSourceBits != asbd.mBitsPerChannel {
            var mutableASBD = asbd
            guard let srcFmt = AVAudioFormat(streamDescription: &mutableASBD),
                  let conv = AVAudioConverter(from: srcFmt, to: targetFormat) else {
                return sampleBuffer
            }
            conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            self.sourceFormat = srcFmt
            self.converter = conv
            self.cachedSourceRate = asbd.mSampleRate
            self.cachedSourceChannels = asbd.mChannelsPerFrame
            self.cachedSourceFormatFlags = asbd.mFormatFlags
            self.cachedSourceBits = asbd.mBitsPerChannel
        }

        guard let sourceFormat, let converter,
              let inputPCM = AVAudioPCMBuffer(
                  pcmFormat: sourceFormat,
                  frameCapacity: AVAudioFrameCount(numSamples)
              ) else {
            return nil
        }
        inputPCM.frameLength = AVAudioFrameCount(numSamples)

        // 将 CMSampleBuffer 原始字节拷入 inputPCM 的 AudioBufferList
        var blockBuffer: CMBlockBuffer?
        let ablSize = MemoryLayout<AudioBufferList>.size + max(0, Int(asbd.mChannelsPerFrame) - 1) * MemoryLayout<AudioBuffer>.size
        let rawABL = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawABL.deallocate() }
        let srcABLPtr = rawABL.assumingMemoryBound(to: AudioBufferList.self)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: srcABLPtr,
            bufferListSize: ablSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        ) == noErr else {
            return nil
        }

        let srcBuffers = UnsafeMutableAudioBufferListPointer(srcABLPtr)
        let dstBuffers = UnsafeMutableAudioBufferListPointer(inputPCM.mutableAudioBufferList)
        let copyCount = min(srcBuffers.count, dstBuffers.count)
        for idx in 0..<copyCount {
            if let srcData = srcBuffers[idx].mData, let dstData = dstBuffers[idx].mData {
                let bytes = min(Int(srcBuffers[idx].mDataByteSize), Int(dstBuffers[idx].mDataByteSize))
                if bytes > 0 {
                    memcpy(dstData, srcData, bytes)
                }
            }
        }

        let ratio = targetSampleRate / asbd.mSampleRate
        let expectedOutFrames = max(2, Int((Double(numSamples) * ratio).rounded(.up)) + 16)
        guard let outputPCM = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: AVAudioFrameCount(expectedOutFrames)
        ) else {
            return nil
        }

        let oneShot = OneShotAudioPCMInput(buffer: inputPCM)
        var convertError: NSError?
        let status = converter.convert(to: outputPCM, error: &convertError) { _, outStatus in
            if let buffer = oneShot.takeOnce() {
                outStatus.pointee = .haveData
                return buffer
            }
            outStatus.pointee = .noDataNow
            return nil
        }
        guard status != .error, convertError == nil else {
            return nil
        }

        let outFrames = Int(outputPCM.frameLength)
        guard outFrames > 0 else { return nil }

        // 将重采样后的 Float32 非交错平面紧凑写入 CMBlockBuffer，生成 48kHz CMSampleBuffer
        let bytesPerChannel = outFrames * MemoryLayout<Float>.size
        let totalLength = bytesPerChannel * targetChannels
        var outBlock: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLength,
            flags: 0,
            blockBufferOut: &outBlock
        ) == kCMBlockBufferNoErr, let outBlock else {
            return nil
        }

        if let floatChannels = outputPCM.floatChannelData {
            for ch in 0..<targetChannels {
                guard CMBlockBufferReplaceDataBytes(
                    with: floatChannels[ch],
                    blockBuffer: outBlock,
                    offsetIntoDestination: ch * bytesPerChannel,
                    dataLength: bytesPerChannel
                ) == kCMBlockBufferNoErr else {
                    return nil
                }
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(targetSampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var outSample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: outBlock,
            formatDescription: targetFormatDescription,
            sampleCount: outFrames,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &outSample
        ) == noErr else {
            return nil
        }
        return outSample
    }
}

/// 供 `AVAudioConverter.convert(to:error:withInputFrom:)` 单次同步回调消费的音频缓冲盒。
///
/// 仅在当前线程同步重采样调用期内访问，封装为 `@unchecked Sendable` 以满足新版 SDK 的 `@Sendable` 回调签名。
private final class OneShotAudioPCMInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func takeOnce() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}
