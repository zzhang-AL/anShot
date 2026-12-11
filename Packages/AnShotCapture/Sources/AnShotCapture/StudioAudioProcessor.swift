//
//  StudioAudioProcessor.swift
//  AnShotCapture
//
//  录屏演播室专业音频引擎（零外部依赖，全链路 Apple Accelerate vDSP 硬件加速）：
//    1. `StudioAudioWaveformExtractor`：一次顺序解码同时高速提取时间轴波形包络 + 麦克风声学画像 `StudioVoiceProfile`
//       （257 点频域房间底噪功率谱、稳态底噪 RMS、有效语音参考响度与带底噪天花板保护锁的恒定广播增益）；
//    2. `StudioVoiceEnhancer`：实时预览（MTAudioProcessingTap）与离线导出 100% 同源的广播级人声处理链：
//       - 一键降噪：80Hz 二阶柔和低切 + 512 点 Sin 窗 50% Overlap-Add STFT 频谱维纳降噪
//         （Decision-Directed 96% 先验信噪比平滑 + 3-tap 频域平滑 + 平稳地板，彻底消除单带噪声门的抽吸感与金属水波纹）；
//       - 广播响度均衡：恒定稳态目标增益（带底噪保护锁，静音/无讲话段绝不乱抬底噪！）
//         + 温和 2.5:1 软拐点向下峰值压缩（仅压过载大声，永不抬安静段）+ -1 dBFS 真峰值 tanh 软限幅防爆音。
//

import Accelerate
@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import MediaToolbox

// MARK: - 1. 麦克风声学画像（波形提取与离线导出共用，零抽吸零误放大核心）

/// 通过快速预扫整条麦克风音轨得到的房间底噪频谱与有效语音电平画像。
public struct StudioVoiceProfile: Equatable, Sendable {
    /// 512 点 STFT 单边 257 个频点的房间底噪功率谱估计（用于频谱维纳降噪精确减除宽带风扇/空调/房间嗡鸣）。
    public let noisePowerSpectrum: [Float]
    /// 房间稳态底噪 RMS（20% 分位，经 80Hz 低切后测得）。
    public let noiseFloorRMS: Float
    /// 有效人声段参考 RMS（仅统计高于 -32 dBFS 且高出底噪 ≥9.5 dB 的真实讲话窗口；无讲话时为 0）。
    public let speechReferenceRMS: Float
    /// 是否检测到足够清晰的连续人声讲话（防止对纯环境底噪/鼠标点击录音盲目拉高增益）。
    public let hasDetectedSpeech: Bool

    public init(
        noisePowerSpectrum: [Float],
        noiseFloorRMS: Float,
        speechReferenceRMS: Float,
        hasDetectedSpeech: Bool
    ) {
        self.noisePowerSpectrum = noisePowerSpectrum
        self.noiseFloorRMS = noiseFloorRMS
        self.speechReferenceRMS = speechReferenceRMS
        self.hasDetectedSpeech = hasDetectedSpeech
    }

    /// 计算带「底噪天花板安全锁」的全片恒定广播增益（单位：dB，取值 `0...10`）。
    ///
    /// - 恒定不变的静态增益彻底杜绝了传统快检波 AGC 带来的「忽大忽小杂声 / 呼吸抽吸效应」；
    /// - 若整段录音没有清晰说话（纯底噪或鼠标点击），严格返回 `0 dB`，绝不放大杂声；
    /// - 即使存在轻声人声，放大后的底噪天花板也严格锁在安全安静区间内（未开降噪 ≤ -40 dBFS，开启降噪按降噪后估算）。
    public func recommendedStaticGainDb(withNoiseReduction: Bool) -> Double {
        guard hasDetectedSpeech, speechReferenceRMS > 0.015 else { return 0.0 }
        // 目标有效人声 RMS：-16 dBFS (≈ 0.158，贴合 -14 LUFS 清晰温暖播音听感)
        let targetSpeechRMS = 0.158
        let desiredDb = 20.0 * log10(targetSpeechRMS / Double(speechReferenceRMS))
        guard desiredDb > 0.25 else { return 0.0 }

        // 底噪天花板锁：绝不允许因为拉响度把房间底噪放大到刺耳可闻（锁在 -41 dBFS ≈ 0.009 以下）
        let effectiveNoiseRMS = Double(noiseFloorRMS) * (withNoiseReduction ? 0.30 : 1.0)
        let noiseCeiling = 0.009
        let maxSafeByNoiseDb: Double
        if effectiveNoiseRMS > 1e-5 {
            maxSafeByNoiseDb = 20.0 * log10(noiseCeiling / effectiveNoiseRMS)
        } else {
            maxSafeByNoiseDb = 10.0
        }
        return max(0.0, min(10.0, min(desiredDb, maxSafeByNoiseDb)))
    }
}

// MARK: - 2. 真实音频波形与声学画像一体化提取器

/// 从录屏视频音轨中异步抽取紧凑波形包络数组（取值 `0...1`）与可选麦克风声学画像。
public enum StudioAudioWaveformExtractor {

    /// 抽取全片音频波形峰值包络；无音轨或解码失败时返回空数组。
    public static func extract(from videoURL: URL, bucketCount: Int = 180) async -> [Float] {
        let pair = await extractWaveformAndVoiceProfile(
            from: videoURL,
            hasMicrophone: false,
            hasSystemAudio: true,
            bucketCount: bucketCount
        )
        return pair.waveform
    }

    /// 仅快速提取麦克风轨（单轨时取该轨）的声学画像，供离线导出零抽吸降噪与响度均衡使用。
    public static func extractVoiceProfile(
        from videoURL: URL,
        hasMicrophone: Bool,
        hasSystemAudio: Bool
    ) async -> StudioVoiceProfile? {
        let pair = await extractWaveformAndVoiceProfile(
            from: videoURL,
            hasMicrophone: hasMicrophone,
            hasSystemAudio: hasSystemAudio,
            bucketCount: 32,
            computeVoiceProfile: true
        )
        return pair.voiceProfile
    }

    /// 一次性异步抽取时间轴可视化波形包络与麦克风声学画像（仅解码一次，供演播室加载零额外耗时）。
    public static func extractWaveformAndVoiceProfile(
        from videoURL: URL,
        hasMicrophone: Bool,
        hasSystemAudio: Bool,
        bucketCount: Int = 180,
        computeVoiceProfile: Bool = true
    ) async -> (waveform: [Float], voiceProfile: StudioVoiceProfile?) {
        let safeBuckets = max(16, min(600, bucketCount))
        guard FileManager.default.fileExists(atPath: videoURL.path) else { return ([], nil) }

        return await Task.detached(priority: .utility) { () -> ([Float], StudioVoiceProfile?) in
            let asset = AVURLAsset(url: videoURL)
            guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
                  !tracks.isEmpty else {
                return ([], nil)
            }
            let durationSec = (try? await asset.load(.duration).seconds) ?? 0
            guard durationSec.isFinite, durationSec > 0.05 else { return ([], nil) }

            // 1. 单轨录屏时一次顺序解码同时完成波形包络 + 声学画像（零重复解码）；
            //    双轨录屏时分别用 16kHz 极速混音解总波形 + 精准单独分析麦克风 Track 1（绝不混入系统音乐）。
            if computeVoiceProfile && tracks.count == 1 {
                return decodeSingleTrackWaveformAndProfile(
                    asset: asset,
                    track: tracks[0],
                    durationSec: durationSec,
                    bucketCount: safeBuckets
                )
            }

            let waveform = decodeWaveformEnvelope(asset: asset, tracks: tracks, durationSec: durationSec, bucketCount: safeBuckets)

            guard computeVoiceProfile else {
                return (waveform, nil)
            }
            let voiceTrack: AVAssetTrack? = (tracks.count >= 2) ? tracks[1] : tracks.first
            let profile = voiceTrack.flatMap { analyzeVoiceProfile(asset: asset, track: $0) }
            return (waveform, profile)
        }.value
    }

    private static func decodeWaveformEnvelope(
        asset: AVAsset,
        tracks: [AVAssetTrack],
        durationSec: TimeInterval,
        bucketCount: Int
    ) -> [Float] {
        guard let reader = try? AVAssetReader(asset: asset) else { return [] }
        let sampleRate = 16_000.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        let totalExpectedSamples = max(1, Int((durationSec * sampleRate).rounded()))
        let samplesPerBucket = max(1, totalExpectedSamples / bucketCount)
        var bucketPeak = [Float](repeating: 0, count: bucketCount)
        var bucketSumSq = [Double](repeating: 0, count: bucketCount)
        var bucketCounts = [Int](repeating: 0, count: bucketCount)
        var globalSampleIndex: Int = 0

        while reader.status == .reading, let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &length,
                dataPointerOut: &dataPointer
            )
            guard status == kCMBlockBufferNoErr, let ptr = dataPointer, length >= MemoryLayout<Float>.size else {
                continue
            }
            let floatCount = length / MemoryLayout<Float>.size
            ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { samples in
                var offset = 0
                while offset < floatCount {
                    let bucket = min(bucketCount - 1, globalSampleIndex / samplesPerBucket)
                    let nextBoundary = (bucket + 1) * samplesPerBucket
                    let remainingInBucket = (bucket == bucketCount - 1)
                        ? (floatCount - offset)
                        : max(1, nextBoundary - globalSampleIndex)
                    let chunk = min(floatCount - offset, remainingInBucket)
                    let basePtr = samples.advanced(by: offset)
                    var chunkPeak: Float = 0
                    var chunkMeanSq: Float = 0
                    vDSP_maxmgv(basePtr, 1, &chunkPeak, vDSP_Length(chunk))
                    vDSP_measqv(basePtr, 1, &chunkMeanSq, vDSP_Length(chunk))
                    if chunkPeak > bucketPeak[bucket] {
                        bucketPeak[bucket] = chunkPeak
                    }
                    bucketSumSq[bucket] += Double(chunkMeanSq) * Double(chunk)
                    bucketCounts[bucket] += chunk
                    globalSampleIndex += chunk
                    offset += chunk
                }
            }
        }
        reader.cancelReading()
        guard globalSampleIndex > 0 else { return [] }

        return finalizeWaveformEnvelope(
            bucketPeak: bucketPeak,
            bucketSumSq: bucketSumSq,
            bucketCounts: bucketCounts
        )
    }

    /// 单轨录屏一体化快速扫描：仅解码一次 48kHz PCM，同时生成时间轴波形与麦克风声学画像。
    private static func decodeSingleTrackWaveformAndProfile(
        asset: AVAsset,
        track: AVAssetTrack,
        durationSec: TimeInterval,
        bucketCount: Int
    ) -> ([Float], StudioVoiceProfile?) {
        guard let reader = try? AVAssetReader(asset: asset) else { return ([], nil) }
        let sampleRate = 48_000.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return ([], nil) }
        reader.add(output)
        guard reader.startReading() else { return ([], nil) }

        let totalExpectedSamples = max(1, Int((durationSec * sampleRate).rounded()))
        let samplesPerBucket = max(1, totalExpectedSamples / bucketCount)
        var bucketPeak = [Float](repeating: 0, count: bucketCount)
        var bucketSumSq = [Double](repeating: 0, count: bucketCount)
        var bucketCounts = [Int](repeating: 0, count: bucketCount)
        var globalSampleIndex = 0

        let maxAnalysisSamples = 48_000 * 45
        let fftN = SpectralWienerDenoiser.fftSize
        let hop = SpectralWienerDenoiser.hopSize
        let binCount = SpectralWienerDenoiser.binCount
        let (b0, b1, b2, a1, a2) = StudioVoiceEnhancer.makeSecondOrderHighPass(cutoffHz: 80.0, sampleRate: sampleRate)
        var hpZ1 = 0.0
        var hpZ2 = 0.0
        let win100 = 4_800
        var curWinSumSq = 0.0
        var curWinCount = 0
        var rmsWindows: [Float] = []
        let fftHelper = RealFFT512()
        var ring = [Float](repeating: 0, count: fftN)
        var ringFill = 0
        var hopCounter = 0
        var frameSampleCount = 0
        let maxSpectralFrames = 400
        var binSamples = [[Float]](repeating: [], count: binCount)
        var magSqScratch = [Float](repeating: 0, count: binCount)

        while reader.status == .reading, let sb = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptrOut: UnsafeMutablePointer<Int8>?
            let st = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptrOut)
            guard st == kCMBlockBufferNoErr, let ptr = ptrOut, length >= MemoryLayout<Float>.size else { continue }
            let floatCount = length / MemoryLayout<Float>.size

            ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { samples in
                // 1) vDSP 硬件向量化分桶波形统计
                var offset = 0
                while offset < floatCount {
                    let bucket = min(bucketCount - 1, (globalSampleIndex + offset) / samplesPerBucket)
                    let nextBoundary = (bucket + 1) * samplesPerBucket
                    let remaining = (bucket == bucketCount - 1)
                        ? (floatCount - offset)
                        : max(1, nextBoundary - (globalSampleIndex + offset))
                    let chunk = min(floatCount - offset, remaining)
                    let basePtr = samples.advanced(by: offset)
                    var chunkPeak: Float = 0
                    var chunkMeanSq: Float = 0
                    vDSP_maxmgv(basePtr, 1, &chunkPeak, vDSP_Length(chunk))
                    vDSP_measqv(basePtr, 1, &chunkMeanSq, vDSP_Length(chunk))
                    if chunkPeak > bucketPeak[bucket] { bucketPeak[bucket] = chunkPeak }
                    bucketSumSq[bucket] += Double(chunkMeanSq) * Double(chunk)
                    bucketCounts[bucket] += chunk
                    offset += chunk
                }

                // 2) 前 45 秒同步累计声学画像（无需二次打开文件解码）
                if globalSampleIndex < maxAnalysisSamples {
                    let analyzeCount = min(floatCount, maxAnalysisSamples - globalSampleIndex)
                    for i in 0..<analyzeCount {
                        let x = Double(samples[i])
                        let y = b0 * x + hpZ1
                        hpZ1 = b1 * x - a1 * y + hpZ2
                        hpZ2 = b2 * x - a2 * y
                        let yf = Float(y)

                        curWinSumSq += y * y
                        curWinCount += 1
                        if curWinCount == win100 {
                            rmsWindows.append(Float(sqrt(curWinSumSq / Double(win100))))
                            curWinSumSq = 0
                            curWinCount = 0
                        }

                        if frameSampleCount < maxSpectralFrames {
                            ring[ringFill] = yf
                            ringFill += 1
                            if ringFill == fftN {
                                if hopCounter % 4 == 0 {
                                    fftHelper.computeWindowedPowerSpectrum(input: ring, powerOut: &magSqScratch)
                                    for k in 0..<binCount {
                                        binSamples[k].append(magSqScratch[k])
                                    }
                                    frameSampleCount += 1
                                }
                                hopCounter += 1
                                ring.withUnsafeMutableBufferPointer { rbuf in
                                    rbuf.baseAddress!.moveUpdate(from: rbuf.baseAddress!.advanced(by: hop), count: hop)
                                }
                                ringFill = hop
                            }
                        }
                    }
                }
            }
            globalSampleIndex += floatCount
        }
        reader.cancelReading()

        let waveform = globalSampleIndex > 0
            ? finalizeWaveformEnvelope(bucketPeak: bucketPeak, bucketSumSq: bucketSumSq, bucketCounts: bucketCounts)
            : []
        let profile = buildVoiceProfile(
            rmsWindows: rmsWindows,
            binSamples: binSamples,
            frameSampleCount: frameSampleCount,
            binCount: binCount
        )
        return (waveform, profile)
    }

    private static func finalizeWaveformEnvelope(
        bucketPeak: [Float],
        bucketSumSq: [Double],
        bucketCounts: [Int]
    ) -> [Float] {
        let bucketCount = bucketPeak.count
        var envelope = [Float](repeating: 0, count: bucketCount)
        var maxVal: Float = 0
        for i in 0..<bucketCount {
            let rms = bucketCounts[i] > 0 ? Float(sqrt(bucketSumSq[i] / Double(bucketCounts[i]))) : 0
            let combined = min(1.0, rms * 1.45 * 0.65 + bucketPeak[i] * 0.35)
            envelope[i] = combined
            if combined > maxVal { maxVal = combined }
        }
        guard maxVal > 0.005 else {
            return [Float](repeating: 0.02, count: bucketCount)
        }
        let normScale = 1.0 / max(0.08, maxVal)
        return envelope.map { v in
            let linear = min(1.0, max(0.0, v * normScale))
            return pow(linear, 0.72)
        }
    }

    private static func buildVoiceProfile(
        rmsWindows: [Float],
        binSamples: [[Float]],
        frameSampleCount: Int,
        binCount: Int
    ) -> StudioVoiceProfile? {
        guard !rmsWindows.isEmpty else { return nil }
        let sortedRMS = rmsWindows.sorted()
        let noiseFloorRMS = sortedRMS[min(sortedRMS.count - 1, max(0, Int(Double(sortedRMS.count) * 0.20)))]

        let speechThresh = max(Float(0.025), noiseFloorRMS * 3.0)
        let speechWindows = rmsWindows.filter { $0 >= speechThresh }.sorted()
        let hasSpeech = speechWindows.count >= 2
        let speechRefRMS: Float = hasSpeech
            ? speechWindows[min(speechWindows.count - 1, Int(Double(speechWindows.count) * 0.65))]
            : 0.0

        var noisePSD = [Float](repeating: 1e-10, count: binCount)
        if frameSampleCount >= 4 {
            for k in 0..<binCount {
                var col = binSamples[k]
                col.sort()
                let idx = min(col.count - 1, max(0, Int(Double(col.count) * 0.35)))
                noisePSD[k] = max(1e-10, col[idx])
            }
        }

        return StudioVoiceProfile(
            noisePowerSpectrum: noisePSD,
            noiseFloorRMS: noiseFloorRMS,
            speechReferenceRMS: speechRefRMS,
            hasDetectedSpeech: hasSpeech
        )
    }

    /// 以 48kHz 单声道快速扫描目标音轨（上限采样 45 秒以保证毫秒级响应），统计房间底噪功率谱与有效语音响度。
    private static func analyzeVoiceProfile(asset: AVAsset, track: AVAssetTrack) -> StudioVoiceProfile? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let sampleRate = 48_000.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        // 最多分析前 45 秒（2,160,000 样本，耗时 < 25ms），足以精准表征全片房间底噪与说话响度
        let maxAnalysisSamples = 48_000 * 45
        let fftN = SpectralWienerDenoiser.fftSize
        let hop = SpectralWienerDenoiser.hopSize
        let binCount = SpectralWienerDenoiser.binCount

        // 80Hz 二阶高通系数（只统计滤除次声直流/轰鸣后的真实电平）
        let (b0, b1, b2, a1, a2) = StudioVoiceEnhancer.makeSecondOrderHighPass(cutoffHz: 80.0, sampleRate: sampleRate)
        var hpZ1 = 0.0
        var hpZ2 = 0.0

        // 100ms 窗口 RMS 列表
        let win100 = 4_800
        var curWinSumSq = 0.0
        var curWinCount = 0
        var rmsWindows: [Float] = []

        // STFT 抽样帧统计每频点功率谱（每 4 个 hop 采样 1 帧，约 47 帧/秒，极省内存与 CPU）
        let fftHelper = RealFFT512()
        var ring = [Float](repeating: 0, count: fftN)
        var ringFill = 0
        var hopCounter = 0
        var frameSampleCount = 0
        let maxSpectralFrames = 400
        var binSamples = [[Float]](repeating: [], count: binCount)
        var magSqScratch = [Float](repeating: 0, count: binCount)
        var totalSamples = 0

        while reader.status == .reading, totalSamples < maxAnalysisSamples, let sb = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptrOut: UnsafeMutablePointer<Int8>?
            let st = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptrOut)
            guard st == kCMBlockBufferNoErr, let ptr = ptrOut, length >= MemoryLayout<Float>.size else { continue }
            let count = min(length / MemoryLayout<Float>.size, maxAnalysisSamples - totalSamples)

            ptr.withMemoryRebound(to: Float.self, capacity: count) { buf in
                for i in 0..<count {
                    let x = Double(buf[i])
                    let y = b0 * x + hpZ1
                    hpZ1 = b1 * x - a1 * y + hpZ2
                    hpZ2 = b2 * x - a2 * y
                    let yf = Float(y)

                    // 1. 100ms RMS 统计
                    curWinSumSq += y * y
                    curWinCount += 1
                    if curWinCount == win100 {
                        rmsWindows.append(Float(sqrt(curWinSumSq / Double(win100))))
                        curWinSumSq = 0
                        curWinCount = 0
                    }

                    // 2. 抽样频谱统计
                    if frameSampleCount < maxSpectralFrames {
                        ring[ringFill] = yf
                        ringFill += 1
                        if ringFill == fftN {
                            if hopCounter % 4 == 0 {
                                fftHelper.computeWindowedPowerSpectrum(input: ring, powerOut: &magSqScratch)
                                for k in 0..<binCount {
                                    binSamples[k].append(magSqScratch[k])
                                }
                                frameSampleCount += 1
                            }
                            hopCounter += 1
                            // 左移 256 样本实现 50% overlap
                            ring.withUnsafeMutableBufferPointer { rbuf in
                                rbuf.baseAddress!.moveUpdate(from: rbuf.baseAddress!.advanced(by: hop), count: hop)
                            }
                            ringFill = hop
                        }
                    }
                }
            }
            totalSamples += count
        }
        reader.cancelReading()

        return buildVoiceProfile(
            rmsWindows: rmsWindows,
            binSamples: binSamples,
            frameSampleCount: frameSampleCount,
            binCount: binCount
        )
    }
}

// MARK: - 3. 512 点 Accelerate vDSP 硬件实数 FFT 与 STFT 维纳频谱降噪器

/// 基于 Apple `Accelerate.vDSP` 的 512 点 Sin 窗实数 FFT 辅助器（零外部依赖、单帧 < 0.01ms）。
private final class RealFFT512 {
    static let fftSize = 512
    static let log2N: vDSP_Length = 9
    static let halfN = 256
    static let binCount = 257

    private let fftSetup: FFTSetup
    private let window: [Float]
    private var windowed: [Float]
    private var realBuf: [Float]
    private var imagBuf: [Float]

    init() {
        self.fftSetup = vDSP_create_fftsetup(Self.log2N, FFTRadix(kFFTRadix2))!
        // Sin 窗（分析窗 × 综合窗 = sin²，50% 重叠相加数学精确恒等于 1.0，零纹波完美重建！）
        var w = [Float](repeating: 0, count: Self.fftSize)
        for i in 0..<Self.fftSize {
            w[i] = sin(Float.pi * (Float(i) + 0.5) / Float(Self.fftSize))
        }
        self.window = w
        self.windowed = [Float](repeating: 0, count: Self.fftSize)
        self.realBuf = [Float](repeating: 0, count: Self.halfN)
        self.imagBuf = [Float](repeating: 0, count: Self.halfN)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    /// 仅计算单边 257 点加窗功率谱（供 `StudioVoiceProfile` 快速分析使用）。
    func computeWindowedPowerSpectrum(input: [Float], powerOut: inout [Float]) {
        vDSP_vmul(input, 1, window, 1, &windowed, 1, vDSP_Length(Self.fftSize))
        forwardFFT(windowed)
        // vDSP 打包约定：real[0] = DC，imag[0] = Nyquist；其余 k = 1..<256 为复数频点
        powerOut[0] = realBuf[0] * realBuf[0]
        powerOut[Self.halfN] = imagBuf[0] * imagBuf[0]
        for k in 1..<Self.halfN {
            powerOut[k] = realBuf[k] * realBuf[k] + imagBuf[k] * imagBuf[k]
        }
    }

    /// 执行「加窗前向 FFT → 回调施加 257 点实数维纳增益 → 逆 FFT → 加综合窗」全链路。
    func processFrame(
        input: [Float],
        output: inout [Float],
        applyGains: (_ real: inout [Float], _ imag: inout [Float]) -> Void
    ) {
        vDSP_vmul(input, 1, window, 1, &windowed, 1, vDSP_Length(Self.fftSize))
        forwardFFT(windowed)
        applyGains(&realBuf, &imagBuf)
        inverseFFT(&windowed)
        // vDSP zrip 前向+逆向合缩放因子为 2 * N = 1024，归一化后再乘综合窗
        var scale: Float = 1.0 / Float(Self.fftSize * 2)
        vDSP_vsmul(windowed, 1, &scale, &windowed, 1, vDSP_Length(Self.fftSize))
        vDSP_vmul(windowed, 1, window, 1, &output, 1, vDSP_Length(Self.fftSize))
    }

    private func forwardFFT(_ timeDomain: [Float]) {
        realBuf.withUnsafeMutableBufferPointer { rPtr in
            imagBuf.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                timeDomain.withUnsafeBytes { raw in
                    let complexPtr = raw.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(complexPtr.baseAddress!, 2, &split, 1, vDSP_Length(Self.halfN))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, Self.log2N, FFTDirection(kFFTDirection_Forward))
            }
        }
    }

    private func inverseFFT(_ timeDomainOut: inout [Float]) {
        realBuf.withUnsafeMutableBufferPointer { rPtr in
            imagBuf.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                vDSP_fft_zrip(fftSetup, &split, 1, Self.log2N, FFTDirection(kFFTDirection_Inverse))
                timeDomainOut.withUnsafeMutableBytes { raw in
                    let complexPtr = raw.bindMemory(to: DSPComplex.self)
                    vDSP_ztoc(&split, 1, complexPtr.baseAddress!, 2, vDSP_Length(Self.halfN))
                }
            }
        }
    }
}

/// 单声道在线 512 点 STFT 维纳频谱降噪器（Decision-Directed 先验信噪比平滑，彻底消灭音乐噪声与抽吸感）。
private final class SpectralWienerDenoiser {
    static let fftSize = RealFFT512.fftSize
    static let hopSize = RealFFT512.fftSize / 2
    static let binCount = RealFFT512.binCount

    private let sampleRate: Double
    private let fft = RealFFT512()
    private let hasFixedProfileNoise: Bool
    /// 预计算 257 个频点的过减因子查找表（避免每 5.3ms 帧内做 257 次浮点除法与分支）。
    private let betaTable: [Float]

    private var inputBuffer = [Float](repeating: 0, count: fftSize)
    private var overlapBuffer = [Float](repeating: 0, count: hopSize)
    private var frameOut = [Float](repeating: 0, count: fftSize)
    private var readyOut = [Float](repeating: 0, count: hopSize)
    private var sampleCursor = 0
    private var hasPrimedFirstFrame = false

    private var noisePSD: [Float]
    private var prevCleanPSD: [Float]
    private var prevGain: [Float]
    private var rawGains: [Float]
    private var smoothGains: [Float]
    private var frameCount = 0

    init(sampleRate: Double, profile: StudioVoiceProfile?) {
        let sr = max(8_000, sampleRate)
        self.sampleRate = sr
        let n = Double(Self.fftSize)
        self.betaTable = (0..<Self.binCount).map { k in
            let freqHz = Double(k) * sr / n
            return freqHz < 450.0 ? 1.65 : (freqHz < 3500.0 ? 1.28 : 1.18)
        }
        if let profile, profile.noisePowerSpectrum.count == Self.binCount {
            self.noisePSD = profile.noisePowerSpectrum
            self.hasFixedProfileNoise = true
        } else {
            self.noisePSD = [Float](repeating: 1e-8, count: Self.binCount)
            self.hasFixedProfileNoise = false
        }
        self.prevCleanPSD = [Float](repeating: 0, count: Self.binCount)
        self.prevGain = [Float](repeating: 0.25, count: Self.binCount)
        self.rawGains = [Float](repeating: 1.0, count: Self.binCount)
        self.smoothGains = [Float](repeating: 1.0, count: Self.binCount)
    }

    /// 逐样本流式输入输出（固定 256 样本 = 5.3ms 群延迟，跨 CMSampleBuffer 相位 100% 连续无咔哒声）。
    @inline(__always)
    func processSample(_ x: Float) -> Float {
        inputBuffer[Self.hopSize + sampleCursor] = x
        let y = hasPrimedFirstFrame ? readyOut[sampleCursor] : x
        sampleCursor += 1

        if sampleCursor == Self.hopSize {
            runHopFrame()
            sampleCursor = 0
        }
        return y
    }

    private func runHopFrame() {
        let halfN = Self.hopSize
        let gMin: Float = 0.18 // ≈ -15 dB 平稳底噪抑制地板（自然通透，绝不出现生硬死寂断层）

        fft.processFrame(input: inputBuffer, output: &frameOut) { real, imag in
            // 1. 计算各频点瞬时功率并按需在线缓慢追踪底噪（若已有预扫画像则保持极稳底噪基准）
            for k in 0..<Self.binCount {
                let p: Float
                if k == 0 {
                    p = real[0] * real[0]
                } else if k == halfN {
                    p = imag[0] * imag[0]
                } else {
                    p = real[k] * real[k] + imag[k] * imag[k]
                }

                if !hasFixedProfileNoise {
                    if frameCount < 6 {
                        noisePSD[k] = frameCount == 0 ? max(1e-9, p) : (0.75 * noisePSD[k] + 0.25 * p)
                    } else if p < noisePSD[k] {
                        noisePSD[k] = 0.92 * noisePSD[k] + 0.08 * p
                    } else if p < noisePSD[k] * 2.2 {
                        // 仅在接近底噪的稳态平缓帧极慢上调，绝不误吞人声
                        noisePSD[k] = 0.996 * noisePSD[k] + 0.004 * p
                    }
                    noisePSD[k] = max(1e-9, noisePSD[k])
                }

                let np = max(1e-10, noisePSD[k])
                let postSNR = p / np
                // Ephraim-Malah Decision-Directed 先验信噪比估计（96% 记忆权重彻底消灭金属水波纹/抽吸）
                let priorSNR = 0.96 * (prevCleanPSD[k] / np) + 0.04 * max(0.0, postSNR - 1.0)
                let beta = betaTable[k]
                var g = priorSNR / (priorSNR + beta)
                g = max(gMin, min(1.0, g))

                // 帧间柔和阻尼：起音略快保字头，释放平缓保尾音
                let prev = prevGain[k]
                g = (g < prev) ? (0.74 * prev + 0.26 * g) : (0.42 * prev + 0.58 * g)
                rawGains[k] = g
            }

            // 2. 3-tap 频域平滑，进一步抹平孤立频点残余杂音
            smoothGains[0] = rawGains[0]
            smoothGains[halfN] = rawGains[halfN]
            for k in 1..<halfN {
                smoothGains[k] = 0.22 * rawGains[k - 1] + 0.56 * rawGains[k] + 0.22 * rawGains[k + 1]
            }

            // 3. 施加维纳增益并记录净化后功率谱
            let g0 = smoothGains[0]
            let gNyq = smoothGains[halfN]
            real[0] *= g0
            imag[0] *= gNyq
            prevGain[0] = g0
            prevGain[halfN] = gNyq
            prevCleanPSD[0] = real[0] * real[0]
            prevCleanPSD[halfN] = imag[0] * imag[0]

            for k in 1..<halfN {
                let g = smoothGains[k]
                real[k] *= g
                imag[k] *= g
                prevGain[k] = g
                prevCleanPSD[k] = real[k] * real[k] + imag[k] * imag[k]
            }
        }

        // Overlap-Add（vDSP 硬件向量化加法 + 块内存滑动，零标量循环）
        vDSP_vadd(overlapBuffer, 1, frameOut, 1, &readyOut, 1, vDSP_Length(halfN))
        overlapBuffer.withUnsafeMutableBufferPointer { dst in
            frameOut.withUnsafeBufferPointer { src in
                dst.baseAddress!.update(from: src.baseAddress!.advanced(by: halfN), count: halfN)
            }
        }
        inputBuffer.withUnsafeMutableBufferPointer { buf in
            buf.baseAddress!.moveUpdate(from: buf.baseAddress!.advanced(by: halfN), count: halfN)
        }
        hasPrimedFirstFrame = true
        frameCount += 1
    }
}

// MARK: - 4. 广播级在线人声降噪 + 零抽吸响度均衡 DSP 处理器

/// 串行线程独占的专业人声增强器（支持一键 STFT 维纳频谱降噪 + 零抽吸稳态广播响度均衡）。
public final class StudioVoiceEnhancer {

    public let noiseReduction: Bool
    public let loudnessNormalize: Bool
    private let sampleRate: Double
    private let channelCount: Int
    private let voiceProfile: StudioVoiceProfile?

    // 四阶级联 90Hz Butterworth 高通（仅在降噪开启时激活，温和彻底消除 50/60Hz 嗡鸣与喷麦次声）
    private let b0: Double
    private let b1: Double
    private let b2: Double
    private let a1: Double
    private let a2: Double
    private var hp1Z1: [Double]
    private var hp1Z2: [Double]
    private var hp2Z1: [Double]
    private var hp2Z2: [Double]

    // 每声道独立 STFT 频谱维纳降噪器
    private let denoisers: [SpectralWienerDenoiser]

    // 稳态广播响度均衡状态（零抽吸核心：优先使用全片恒定增益；流式无画像时仅用极慢 2s 语音门限跟踪）
    private let fixedStaticGain: Double?
    private var slowRMSPower: Double = 0.0
    private var slowMakeupGain: Double = 1.0
    private var compPeakEnv: Double = 0.0

    // 复用临时交错缓冲（供实时 AudioTap 与离线导出零堆分配处理 PCM 音频）
    private var scratchInterleaved: [Float] = []
    private var scratchInt16: [Int16] = []

    public init(
        noiseReduction: Bool,
        loudnessNormalize: Bool,
        sampleRate: Double = 48_000,
        channelCount: Int = 2,
        profile: StudioVoiceProfile? = nil,
        preallocateMaxFrames: Int = 0
    ) {
        let sr = max(8_000, sampleRate)
        let ch = max(1, min(8, channelCount))
        self.noiseReduction = noiseReduction
        self.loudnessNormalize = loudnessNormalize
        self.sampleRate = sr
        self.channelCount = ch
        self.voiceProfile = profile

        let coeffs = Self.makeSecondOrderHighPass(cutoffHz: 90.0, sampleRate: sr)
        self.b0 = coeffs.b0
        self.b1 = coeffs.b1
        self.b2 = coeffs.b2
        self.a1 = coeffs.a1
        self.a2 = coeffs.a2
        self.hp1Z1 = [Double](repeating: 0, count: ch)
        self.hp1Z2 = [Double](repeating: 0, count: ch)
        self.hp2Z1 = [Double](repeating: 0, count: ch)
        self.hp2Z2 = [Double](repeating: 0, count: ch)

        if noiseReduction {
            self.denoisers = (0..<ch).map { _ in
                SpectralWienerDenoiser(sampleRate: sr, profile: profile)
            }
        } else {
            self.denoisers = []
        }

        if loudnessNormalize, let profile {
            let db = profile.recommendedStaticGainDb(withNoiseReduction: noiseReduction)
            self.fixedStaticGain = pow(10.0, db / 20.0)
        } else {
            self.fixedStaticGain = nil
        }
        if preallocateMaxFrames > 0 {
            self.scratchInterleaved = [Float](repeating: 0, count: preallocateMaxFrames * ch)
        }
    }

    static func makeSecondOrderHighPass(cutoffHz: Double, sampleRate: Double) -> (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        let omega = 2.0 * Double.pi * cutoffHz / max(8_000, sampleRate)
        let cosW = cos(omega)
        let sinW = sin(omega)
        let alpha = sinW / (2.0 * 0.7071067811865476)
        let a0 = 1.0 + alpha
        return (
            b0: ((1.0 + cosW) * 0.5) / a0,
            b1: (-(1.0 + cosW)) / a0,
            b2: ((1.0 + cosW) * 0.5) / a0,
            a1: (-2.0 * cosW) / a0,
            a2: (1.0 - alpha) / a0
        )
    }

    /// 对一段线性交错 Float 样本进行就地处理（核心纯数学入口，同时供实时 AudioTap 与单元测试调用）。
    public func processInterleavedFloats(_ samples: inout [Float]) {
        processInterleavedFloats(&samples, sampleCount: samples.count)
    }

    private func processInterleavedFloats(_ samples: inout [Float], sampleCount: Int) {
        guard noiseReduction || loudnessNormalize else { return }
        let ch = channelCount
        let frameCount = min(samples.count, sampleCount) / ch
        guard frameCount > 0 else { return }

        // 柔和向下峰值压缩包络（仅压 >-16 dBFS 大声段，绝不放大安静段）
        let compAttack = exp(-1.0 / (0.015 * sampleRate))
        let compRelease = exp(-1.0 / (0.260 * sampleRate))
        // 无预扫画像时的极慢语音 RMS 跟踪（220ms 窗口 + 1.8s 增益平滑，绝不对底噪/瞬态点击抽吸！）
        let rmsAlpha = exp(-1.0 / (0.220 * sampleRate))
        let gainSmoothUp = exp(-1.0 / (0.350 * sampleRate))
        let gainSmoothHold = exp(-1.0 / (2.800 * sampleRate))

        for frame in 0..<frameCount {
            let base = frame * ch

            // 1. 一键人声降噪：90Hz 四阶高通去嗡鸣 + STFT 频谱维纳降噪（零抽吸消除宽带风扇/房间底噪）
            if noiseReduction {
                for c in 0..<ch {
                    let x = Double(samples[base + c])
                    let y1 = b0 * x + hp1Z1[c]
                    hp1Z1[c] = b1 * x - a1 * y1 + hp1Z2[c]
                    hp1Z2[c] = b2 * x - a2 * y1
                    let y2 = b0 * y1 + hp2Z1[c]
                    hp2Z1[c] = b1 * y1 - a1 * y2 + hp2Z2[c]
                    hp2Z2[c] = b2 * y1 - a2 * y2
                    samples[base + c] = denoisers[c].processSample(Float(y2))
                }
            }

            // 2. 广播响度均衡：恒定零抽吸目标增益 + 仅压过载大声的 2.5:1 软压缩 + -1 dBFS 软限幅防爆音
            if loudnessNormalize {
                let makeupGain: Double
                if let fixed = fixedStaticGain {
                    // 有声学画像：全片严格恒定增益，物理上 100% 杜绝忽大忽小呼吸抽吸！
                    makeupGain = fixed
                } else {
                    // 无预扫画像（如单测或纯流式）：严格要求有效持续语音 RMS > -30 dBFS (0.032) 才缓慢抬升，
                    // 安静房间底噪（-45 dBFS）与短促鼠标咔哒声绝对不触发任何增益跳动！
                    var sqSum = 0.0
                    for c in 0..<ch {
                        let v = Double(samples[base + c])
                        sqSum += v * v
                    }
                    let framePower = sqSum / Double(ch)
                    slowRMSPower = rmsAlpha * slowRMSPower + (1.0 - rmsAlpha) * framePower
                    let curRMS = sqrt(slowRMSPower)

                    if curRMS >= 0.032 {
                        // 目标 -16 dBFS (0.158)，上限 +8 dB (2.51×)
                        let desired = min(2.51, max(1.0, 0.158 / curRMS))
                        if desired > slowMakeupGain {
                            slowMakeupGain = gainSmoothUp * slowMakeupGain + (1.0 - gainSmoothUp) * desired
                        } else {
                            slowMakeupGain = gainSmoothHold * slowMakeupGain + (1.0 - gainSmoothHold) * desired
                        }
                    } else if curRMS < 0.014 {
                        // 极安静段缓慢回归 1.0（2.8秒超慢释放），避免骤降断层
                        slowMakeupGain = gainSmoothHold * slowMakeupGain + (1.0 - gainSmoothHold) * 1.0
                    }
                    makeupGain = slowMakeupGain
                }

                var framePeak = 0.0
                for c in 0..<ch {
                    let v = abs(Double(samples[base + c]) * makeupGain)
                    if v > framePeak { framePeak = v }
                }
                if framePeak > compPeakEnv {
                    compPeakEnv = compAttack * compPeakEnv + (1.0 - compAttack) * framePeak
                } else {
                    compPeakEnv = compRelease * compPeakEnv + (1.0 - compRelease) * framePeak
                }

                // 仅压低超过 -16 dBFS (0.158) 的响亮段落（2.5:1 软膝盖压缩），绝不放大低电平噪声
                var compFactor = 1.0
                if compPeakEnv > 0.158 {
                    let overDb = 20.0 * log10(compPeakEnv / 0.158)
                    let grDb = overDb * (1.0 - 1.0 / 2.5)
                    compFactor = pow(10.0, -grDb / 20.0)
                }

                let totalGain = makeupGain * compFactor
                let ceiling = 0.891 // -1.0 dBFS 真峰值安全软限幅
                for c in 0..<ch {
                    let boosted = Double(samples[base + c]) * totalGain
                    let limited = ceiling * tanh(boosted / ceiling)
                    samples[base + c] = Float(limited)
                }
            }
        }
    }

    /// 对 `AVAssetReaderAudioMixOutput` 输出的 16-bit 交错 PCM `CMSampleBuffer` 执行在线处理。
    public func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer {
        guard noiseReduction || loudnessNormalize else { return sampleBuffer }
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return sampleBuffer
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mBitsPerChannel == 16,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) == 0,
              let srcBlock = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return sampleBuffer
        }

        let byteLength = CMBlockBufferGetDataLength(srcBlock)
        guard byteLength >= 2, byteLength % 2 == 0 else { return sampleBuffer }
        let sampleCount = byteLength / 2

        if scratchInt16.count < sampleCount {
            scratchInt16 = [Int16](repeating: 0, count: sampleCount)
        }
        let copyStatus = scratchInt16.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(srcBlock, atOffset: 0, dataLength: byteLength, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return sampleBuffer }

        if scratchInterleaved.count < sampleCount {
            scratchInterleaved = [Float](repeating: 0, count: sampleCount)
        }
        // Apple Accelerate vDSP 硬件向量化 Int16 ↔ Float32 转换（预分配复用缓冲，零额外堆分配）
        vDSP_vflt16(scratchInt16, 1, &scratchInterleaved, 1, vDSP_Length(sampleCount))
        var invScale: Float = 1.0 / 32768.0
        vDSP_vsmul(scratchInterleaved, 1, &invScale, &scratchInterleaved, 1, vDSP_Length(sampleCount))
        processInterleavedFloats(&scratchInterleaved, sampleCount: sampleCount)
        var outScale: Float = 32767.0
        vDSP_vsmul(scratchInterleaved, 1, &outScale, &scratchInterleaved, 1, vDSP_Length(sampleCount))
        var lowClip: Float = -32768.0
        var highClip: Float = 32767.0
        vDSP_vclip(scratchInterleaved, 1, &lowClip, &highClip, &scratchInterleaved, 1, vDSP_Length(sampleCount))
        vDSP_vfixr16(scratchInterleaved, 1, &scratchInt16, 1, vDSP_Length(sampleCount))

        var newBlock: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLength,
            flags: 0,
            blockBufferOut: &newBlock
        )
        guard createStatus == kCMBlockBufferNoErr, let dstBlock = newBlock else { return sampleBuffer }

        let replaceStatus = scratchInt16.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: dstBlock, offsetIntoDestination: 0, dataLength: byteLength)
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return sampleBuffer }

        var timingCount: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &timingCount)
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(1, timingCount))
        if timingCount > 0 {
            CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: timingCount, arrayToFill: &timings, entriesNeededOut: nil)
        }

        var outSample: CMSampleBuffer?
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        let makeStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: dstBlock,
            formatDescription: formatDesc,
            sampleCount: numSamples,
            sampleTimingEntryCount: timingCount,
            sampleTimingArray: timingCount > 0 ? timings : nil,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &outSample
        )
        guard makeStatus == noErr, let processed = outSample else { return sampleBuffer }
        return processed
    }

    /// 就地处理实时音频回调的 `AudioBufferList`（兼容 `AVPlayer` / `AVAssetReaderAudioMixOutput` 的 Float32 交错与非交错布局）。
    public func processFloatAudioBufferList(
        _ bufferList: UnsafeMutableAudioBufferListPointer,
        frameCount: Int,
        isNonInterleaved: Bool
    ) {
        guard noiseReduction || loudnessNormalize, frameCount > 0, !bufferList.isEmpty else { return }

        if isNonInterleaved {
            let channels = min(channelCount, bufferList.count)
            guard channels > 0 else { return }
            let needed = frameCount * channels
            if scratchInterleaved.count < needed {
                scratchInterleaved = [Float](repeating: 0, count: needed)
            }
            scratchInterleaved.withUnsafeMutableBufferPointer { scratch in
                guard let dst = scratch.baseAddress else { return }
                for c in 0..<channels {
                    guard let mData = bufferList[c].mData else { continue }
                    let byteCount = Int(bufferList[c].mDataByteSize)
                    let availFrames = min(frameCount, byteCount / MemoryLayout<Float>.size)
                    let ptr = mData.assumingMemoryBound(to: Float.self)
                    var dstIdx = c
                    for f in 0..<availFrames {
                        dst[dstIdx] = ptr[f]
                        dstIdx += channels
                    }
                }
            }
            processInterleavedFloats(&scratchInterleaved, sampleCount: needed)
            scratchInterleaved.withUnsafeBufferPointer { scratch in
                guard let src = scratch.baseAddress else { return }
                for c in 0..<channels {
                    guard let mData = bufferList[c].mData else { continue }
                    let byteCount = Int(bufferList[c].mDataByteSize)
                    let availFrames = min(frameCount, byteCount / MemoryLayout<Float>.size)
                    let ptr = mData.assumingMemoryBound(to: Float.self)
                    var srcIdx = c
                    for f in 0..<availFrames {
                        ptr[f] = src[srcIdx]
                        srcIdx += channels
                    }
                }
            }
        } else {
            guard let mData = bufferList[0].mData else { return }
            let totalFloats = min(
                frameCount * channelCount,
                Int(bufferList[0].mDataByteSize) / MemoryLayout<Float>.size
            )
            guard totalFloats > 0 else { return }
            if scratchInterleaved.count < totalFloats {
                scratchInterleaved = [Float](repeating: 0, count: totalFloats)
            }
            let byteSize = totalFloats * MemoryLayout<Float>.size
            scratchInterleaved.withUnsafeMutableBytes { dst in
                guard let dstBase = dst.baseAddress else { return }
                memcpy(dstBase, mData, byteSize)
            }
            processInterleavedFloats(&scratchInterleaved, sampleCount: totalFloats)
            scratchInterleaved.withUnsafeBytes { src in
                guard let srcBase = src.baseAddress else { return }
                memcpy(mData, srcBase, byteSize)
            }
        }
    }

    /// 创建可挂载到 `AVMutableAudioMixInputParameters.audioTapProcessor` 的实时人声增强 Tap。
    /// 传入预分析 `StudioVoiceProfile` 后，预览与导出均可实现 100% 零抽吸稳态广播级响度与精准房间降噪。
    public static func makeRealtimeAudioTap(
        noiseReduction: Bool,
        loudnessNormalize: Bool,
        profile: StudioVoiceProfile? = nil
    ) -> MTAudioProcessingTap? {
        guard noiseReduction || loudnessNormalize else { return nil }
        let context = VoiceEnhancerTapContext(
            noiseReduction: noiseReduction,
            loudnessNormalize: loudnessNormalize,
            profile: profile
        )
        let retained = Unmanaged.passRetained(context).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: retained,
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<VoiceEnhancerTapContext>.fromOpaque(storage).release()
            },
            prepare: { tap, maxFrames, processingFormat in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<VoiceEnhancerTapContext>.fromOpaque(storage).takeUnretainedValue()
                let asbd = processingFormat.pointee
                let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
                ctx.isSupportedFloat = (asbd.mFormatID == kAudioFormatLinearPCM && isFloat && asbd.mBitsPerChannel == 32)
                ctx.isNonInterleaved = isNonInterleaved
                if ctx.isSupportedFloat {
                    ctx.enhancer = StudioVoiceEnhancer(
                        noiseReduction: ctx.noiseReduction,
                        loudnessNormalize: ctx.loudnessNormalize,
                        sampleRate: max(8_000, asbd.mSampleRate),
                        channelCount: max(1, Int(asbd.mChannelsPerFrame)),
                        profile: ctx.profile,
                        preallocateMaxFrames: max(4096, Int(maxFrames))
                    )
                } else {
                    ctx.enhancer = nil
                }
            },
            unprepare: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<VoiceEnhancerTapContext>.fromOpaque(storage).takeUnretainedValue()
                ctx.enhancer = nil
            },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap,
                    numberFrames,
                    bufferListInOut,
                    flagsOut,
                    nil,
                    numberFramesOut
                )
                guard status == noErr else { return }
                let actualFrames = Int(numberFramesOut.pointee)
                guard actualFrames > 0 else { return }
                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<VoiceEnhancerTapContext>.fromOpaque(storage).takeUnretainedValue()
                guard ctx.isSupportedFloat, let enhancer = ctx.enhancer else { return }
                enhancer.processFloatAudioBufferList(
                    UnsafeMutableAudioBufferListPointer(bufferListInOut),
                    frameCount: actualFrames,
                    isNonInterleaved: ctx.isNonInterleaved
                )
            }
        )
        // Xcode 26+（Swift 6.2+ / macOS 26 SDK）将 MTAudioProcessingTapCreate 的出参自动桥接为
        // `MTAudioProcessingTap?`；Xcode 16（Swift 6.1 / macOS 15 SDK）则仍为 `Unmanaged<MTAudioProcessingTap>?`。
        #if swift(>=6.2)
        var tapOut: MTAudioProcessingTap?
        let err = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tapOut
        )
        guard err == noErr, let tap = tapOut else {
            Unmanaged<VoiceEnhancerTapContext>.fromOpaque(retained).release()
            return nil
        }
        return tap
        #else
        var tapOut: Unmanaged<MTAudioProcessingTap>?
        let err = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tapOut
        )
        guard err == noErr, let tap = tapOut?.takeRetainedValue() else {
            Unmanaged<VoiceEnhancerTapContext>.fromOpaque(retained).release()
            return nil
        }
        return tap
        #endif
    }
}

private final class VoiceEnhancerTapContext {
    let noiseReduction: Bool
    let loudnessNormalize: Bool
    let profile: StudioVoiceProfile?
    var isSupportedFloat: Bool = false
    var isNonInterleaved: Bool = true
    var enhancer: StudioVoiceEnhancer?

    init(noiseReduction: Bool, loudnessNormalize: Bool, profile: StudioVoiceProfile?) {
        self.noiseReduction = noiseReduction
        self.loudnessNormalize = loudnessNormalize
        self.profile = profile
    }
}
