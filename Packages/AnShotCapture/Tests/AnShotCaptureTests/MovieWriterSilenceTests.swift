//
//  MovieWriterSilenceTests.swift
//  AnShotCaptureTests
//
//  静音填充缓冲必须满足 CoreMedia 对**非交错音频**的声明约定：
//  数据按声道平面存放，且不得提供 per-sample 尺寸（样本在缓冲内不连续）。
//  违反时 AVAssetWriter 的 append 会以 OSStatus -12704
//  （kCMBlockBufferBadLengthParameterErr）失败，并让整条录制报废。
//

import AnShotCore
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing

@testable import AnShotCapture

@Suite("MovieWriter 静音填充")
struct MovieWriterSilenceTests {

    private func makeNonInterleavedFormat(
        rate: Double,
        channels: UInt32
    ) throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat
                | kAudioFormatFlagIsPacked
                | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1
            ? kAudioChannelLayoutTag_Mono
            : kAudioChannelLayoutTag_Stereo

        var format: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &format
        )
        #expect(status == noErr)
        return try #require(format)
    }

    /// 逐块追加 1.5 秒静音后收尾；返回数据长度供断言。
    private func assertSilenceIsWritable(
        format: CMAudioFormatDescription,
        rate: Double,
        channels: Int,
        framesPerBuffer: Int
    ) async throws -> Int {
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        let first = try #require(MovieWriter.makeSilence(
            formatDescription: format,
            asbd: asbd,
            at: .zero,
            frameCount: framesPerBuffer
        ))
        #expect(CMSampleBufferGetNumSamples(first) == framesPerBuffer)

        let block = try #require(CMSampleBufferGetDataBuffer(first))
        let dataLength = CMBlockBufferGetDataLength(block)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-silence-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 128_000
        ])
        input.expectsMediaDataInRealTime = true
        #expect(writer.canAdd(input))
        writer.add(input)

        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let bufferCount = Int(rate * 1.5) / framesPerBuffer
        for index in 0..<bufferCount {
            let buffer = try #require(MovieWriter.makeSilence(
                formatDescription: format,
                asbd: asbd,
                at: CMTime(value: CMTimeValue(index * framesPerBuffer), timescale: CMTimeScale(rate)),
                frameCount: framesPerBuffer
            ))
            guard input.append(buffer) else {
                Issue.record("append #\(index) failed: \(String(describing: writer.error))")
                break
            }
        }
        input.markAsFinished()

        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        #expect(writer.status == .completed)
        return dataLength
    }

    @Test("非交错立体声静音缓冲按双声道字节数构造，并可由写入器收尾")
    func nonInterleavedStereoIsWritable() async throws {
        let format = try makeNonInterleavedFormat(rate: 48_000, channels: 2)
        let dataLength = try await assertSilenceIsWritable(
            format: format,
            rate: 48_000,
            channels: 2,
            framesPerBuffer: 960
        )
        #expect(dataLength == 960 * 4 * 2)
    }

    @Test("非交错单声道（麦克风）静音缓冲可写入")
    func nonInterleavedMonoIsWritable() async throws {
        let format = try makeNonInterleavedFormat(rate: 96_000, channels: 1)
        let dataLength = try await assertSilenceIsWritable(
            format: format,
            rate: 96_000,
            channels: 1,
            framesPerBuffer: 512
        )
        #expect(dataLength == 512 * 4)
    }

    @Test("96kHz 麦克风在微秒时钟抖动与 2 秒分片写入下连续 5 秒不触发 -16341")
    func highRateMicrophoneWithMicrosecondJitterWritesCleanly() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-mic-jitter-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try MovieWriter(
            url: url,
            container: .mp4,
            video: VideoSettings(frameRate: 60, codec: .h264),
            audio: AudioSettings(systemAudio: false, microphone: true, sampleRate: 48_000, channelCount: 2),
            pixelSize: CGSize(width: 320, height: 180)
        )

        // 先喂一帧视频锚定时间轴原点（纳秒 timescale，还原真实 SCStream 行为）
        let originSec: Double = 600_144.559
        let firstVideo = try Self.makeSyntheticVideoSample(
            width: 320,
            height: 180,
            pts: CMTime(seconds: originSec, preferredTimescale: 1_000_000_000)
        )
        #expect(writer.consumeVideo(firstVideo))

        let micFormat = try makeNonInterleavedFormat(rate: 96_000, channels: 1)
        let micASBD = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(micFormat)).pointee
        let blockFrames = 512
        let blockSec = Double(blockFrames) / 96_000.0

        // 模拟真实 MacBook Air 麦克风：晚 164ms 启动，随后连续 5 秒（含 2s/4s 分片边界），
        // 且每块携带 ±8 微秒硬件时钟抖动（正是此前触发 fillSilence 向上取整越界报 -16341 的现场）。
        let totalBlocks = Int(5.0 / blockSec)
        for idx in 0..<totalBlocks {
            let jitter = (idx % 3 == 0 ? 0.000_008 : (idx % 3 == 1 ? -0.000_005 : 0.000_002))
            let rawSec = originSec + 0.164 + Double(idx) * blockSec + jitter
            let pts = CMTime(seconds: rawSec, preferredTimescale: 1_000_000_000)
            let buf = try #require(MovieWriter.makeSilence(
                formatDescription: micFormat,
                asbd: micASBD,
                at: pts,
                frameCount: blockFrames
            ))
            #expect(writer.consumeMicrophone(buf), "第 \(idx) 块麦克风样本写入失败：\(String(describing: writer.failureError))")
            #expect(writer.failureError == nil)

            if idx % 3 == 0 {
                let videoPTS = CMTime(seconds: originSec + Double(idx) * blockSec, preferredTimescale: 1_000_000_000)
                if let vf = try? Self.makeSyntheticVideoSample(width: 320, height: 180, pts: videoPTS) {
                    _ = writer.consumeVideo(vf)
                }
            }
        }

        let result = try await writer.finish(duration: 5.2)
        #expect(result.hasMicrophone)
        #expect(result.fileSize > 1000)
    }

    @Test("retimed 对纳秒源样本赋值 96kHz 刻度时严格保留目标 timescale 不发生跨刻度降级")
    func retimedPreservesTargetAudioTimescaleWithoutNanosecondDrift() throws {
        let micFormat = try makeNonInterleavedFormat(rate: 96_000, channels: 1)
        let micASBD = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(micFormat)).pointee
        let rawNanoPTS = CMTime(seconds: 600_144.723_008, preferredTimescale: 1_000_000_000)
        let buf = try #require(MovieWriter.makeSilence(
            formatDescription: micFormat,
            asbd: micASBD,
            at: rawNanoPTS,
            frameCount: 512
        ))
        let exactTarget = CMTime(value: 15_744, timescale: 96_000)
        let retimed = try #require(MovieWriter.retimed(buf, to: exactTarget))
        let outPTS = CMSampleBufferGetPresentationTimeStamp(retimed)
        #expect(outPTS.timescale == 96_000)
        #expect(outPTS.value == 15_744)
    }

    @Test("演播室双路并发（96kHz 麦克风重采样 48kHz + 48kHz 系统音 + 2 秒分片）连续 6.5 秒跨 3 个分片零报错")
    func dualTrackHighRateWriterSurvivesMultipleFragmentsCleanly() async throws {
        let micFormat = try makeNonInterleavedFormat(rate: 96_000, channels: 1)
        let micASBD = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(micFormat)).pointee
        let sysFormat = try makeNonInterleavedFormat(rate: 48_000, channels: 2)
        let sysASBD = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(sysFormat)).pointee

        // 模拟真实演播室录屏场景：主屏（视频 + 48kHz 系统音 + 96kHz 麦克风）与摄像头旁路双路并行，
        // 避免单进程瞬间开启 10+ 硬件 H.264 会话触发 Apple Silicon VTEncoderXPCService 并发槽位限流。
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<2 {
                group.addTask {
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("anshot-studio-pair-\(worker)-\(UUID().uuidString).mp4")
                    defer { try? FileManager.default.removeItem(at: url) }

                    let writer = try MovieWriter(
                        url: url,
                        container: .mp4,
                        video: VideoSettings(frameRate: 60, codec: .h264),
                        audio: AudioSettings(systemAudio: worker == 0, microphone: worker == 0, sampleRate: 48_000, channelCount: 2),
                        pixelSize: CGSize(width: 640, height: 360)
                    )
                    let originSec: Double = 600_144.559 + Double(worker) * 10.0
                    let firstVideo = try Self.makeSyntheticVideoSample(
                        width: 640,
                        height: 360,
                        pts: CMTime(seconds: originSec, preferredTimescale: 1_000_000_000)
                    )
                    #expect(writer.consumeVideo(firstVideo))

                    let micStep = 512.0 / 96_000.0
                    let sysStep = 960.0 / 48_000.0
                    let micTotal = Int(6.5 / micStep)
                    var nextSysIdx = 0

                    for idx in 0..<micTotal {
                        let t = Double(idx) * micStep
                        if worker == 0 {
                            let jitter = (idx % 2 == 0 ? 0.000_007 : -0.000_006)
                            let micPTS = CMTime(seconds: originSec + 0.164 + t + jitter, preferredTimescale: 1_000_000_000)
                            if let micBuf = MovieWriter.makeSilence(
                                formatDescription: micFormat,
                                asbd: micASBD,
                                at: micPTS,
                                frameCount: 512
                            ) {
                                _ = writer.consumeMicrophone(micBuf)
                            }
                            while Double(nextSysIdx) * sysStep <= t {
                                let sysPTS = CMTime(
                                    seconds: originSec + Double(nextSysIdx) * sysStep + 0.000_004,
                                    preferredTimescale: 1_000_000_000
                                )
                                if let sysBuf = MovieWriter.makeSilence(
                                    formatDescription: sysFormat,
                                    asbd: sysASBD,
                                    at: sysPTS,
                                    frameCount: 960
                                ) {
                                    _ = writer.consumeSystemAudio(sysBuf)
                                }
                                nextSysIdx += 1
                            }
                        }
                        if idx % 6 == 0,
                           let vf = try? Self.makeSyntheticVideoSample(
                               width: 640,
                               height: 360,
                               pts: CMTime(seconds: originSec + t + 0.002, preferredTimescale: 1_000_000_000)
                           ) {
                            _ = writer.consumeVideo(vf)
                        }
                        #expect(writer.failureError == nil, "worker \(worker) 第 \(idx) 块触发底层写入错误：\(String(describing: writer.failureError))")
                    }

                    let result = try await writer.finish(duration: 6.7)
                    #expect(result.fileSize > 1000)
                    if worker == 0 {
                        #expect(result.hasMicrophone)
                        #expect(result.hasSystemAudio)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    private static func makeSyntheticVideoSample(width: Int, height: Int, pts: CMTime) throws -> CMSampleBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pb
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pb)
        var desc: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescriptionOut: &desc
        ) == noErr)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        #expect(CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: try #require(desc),
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr)
        return try #require(sample)
    }
}
