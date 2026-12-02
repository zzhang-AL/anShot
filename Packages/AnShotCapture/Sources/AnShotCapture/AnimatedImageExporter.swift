//
//  AnimatedImageExporter.swift
//  AnShotCapture
//
//  纯 Swift 动画 WebP / APNG 多帧动图导出引擎（P2）。
//
//  ── 为什么不是「一条 ImageIO 走到黑」 ──────────────────────────
//
//  ImageIO 在 macOS 上确实能把多张 `CGImage` 写成 APNG，但它有两个**静默失败**：
//    1. 只给一帧时退回普通 PNG，文件里根本没有 `acTL`——扩展名是 .png，
//       播放器却只看到一张静止图，调用方无从察觉；
//    2. 帧尺寸不一致时**直接丢弃**后续帧，既不报错也不降级，文件悄悄少几帧。
//  动画 WebP 更彻底：ImageIO 只读不写。
//
//  因此本编码器把 ImageIO 当作**快路径**，写完后逐 chunk 验收
//  （`acTL` / `fcTL` / `fdAT` 数量与 `CGImageSourceGetCount` 双重校验），
//  验收不过就按 W3C APNG 规范自行拼装；WebP 则完全自行组装 RIFF 容器。
//  宁可多写一条兜底路径，也不让「导出成功」的文件其实是静止图。
//
//  ── 动画 WebP 的 chunk 组成（Google WebP Container Specification） ──
//
//      RIFF <size> WEBP
//      VP8X  (10B)  flags = Animation(0x02) | Alpha(0x10)
//      ANIM  (6B)   BGRA 背景色 + 16-bit 循环次数（0 = 无限）
//      ANMF  (16B 帧头 + 内嵌 VP8L chunk) × N
//
//  每帧直接复用仓库自带的纯 Swift 无损 `WebPEncoder`，只剥出其中的 `VP8L`
//  chunk 原样嵌入——不重新压缩、不引入第二套色度处理，视觉上与单帧无损导出
//  逐像素一致。ANMF 帧头 16 字节、每帧整幅画布，无额外补位（VP8L 自身已按
//  RIFF 规则补齐偶数长度）。
//

import AnShotCore
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import os

private let animatedImageLogger = AnShotLog.recording

// MARK: - 公开模型

/// 动图输出格式。
public enum AnimatedImageFormat: String, Codable, Equatable, Sendable, CaseIterable {

    /// 传统 GIF（委托既有 `GIFExporter`，保留其时间轴守恒与重复帧合并逻辑）。
    case gif

    /// 动画 PNG（APNG）。
    case apng

    /// 动画 WebP（无损 VP8L 帧序列）。
    case animatedWebP

    /// 建议的文件扩展名。APNG 使用 `.png` 以兼容所有看图与预览工具。
    public var fileExtension: String {
        switch self {
        case .gif:          return "gif"
        case .apng:         return "png"
        case .animatedWebP: return "webp"
        }
    }

    /// 对应的 ImageIO 类型标识。
    public var utType: UTType {
        switch self {
        case .gif:          return .gif
        case .apng:         return .png
        case .animatedWebP: return .webP
        }
    }
}

/// 动图导出配置。
///
/// 与 `GIFSettings` 刻意分开：`GIFSettings` 是**录制期**的产品档位
/// （时长上限会触发自动停止），这里的配置只描述**导出期**的编码参数，
/// 不参与录制生命周期。
public struct AnimatedImageExportOptions: Equatable, Sendable {

    /// 默认帧率。12 fps 在体积与流畅度之间最稳，和 GIF 导出保持一致。
    public static let defaultFrameRate = 12

    /// 默认最大边长（像素）。
    public static let defaultMaximumPixelDimension = 800

    /// 默认循环次数（0 表示无限循环）。
    public static let defaultLoopCount = 0

    /// 输出格式。
    public var format: AnimatedImageFormat

    /// 帧率（采样格数/秒）。
    public var frameRate: Int

    /// 最大边长（像素），超过则等比缩小。
    public var maximumPixelDimension: Int

    /// 循环次数，`0` 表示无限循环。
    public var loopCount: Int

    public init(
        format: AnimatedImageFormat = .animatedWebP,
        frameRate: Int = AnimatedImageExportOptions.defaultFrameRate,
        maximumPixelDimension: Int = AnimatedImageExportOptions.defaultMaximumPixelDimension,
        loopCount: Int = AnimatedImageExportOptions.defaultLoopCount
    ) {
        self.format = format
        self.frameRate = frameRate
        self.maximumPixelDimension = maximumPixelDimension
        self.loopCount = loopCount
    }

    /// 把调用方可能传入的越界值收敛到编码器真正支持的范围。
    ///
    /// 帧率上限取 60：再高的采样对屏幕录制没有视觉收益，只会让体积线性膨胀；
    /// 边长上限取 VP8L 的 14-bit 规格（16384px），APNG/GIF 同样不必更大。
    var normalized: AnimatedImageExportOptions {
        AnimatedImageExportOptions(
            format: format,
            frameRate: min(60, max(1, frameRate)),
            maximumPixelDimension: min(WebPEncoder.maximumDimension, max(1, maximumPixelDimension)),
            loopCount: max(0, loopCount)
        )
    }
}

/// 动图的一帧：位图 + 该帧在时间轴上的停留时长（秒）。
///
/// `CGImage` 没有标记 `Sendable`，但它是 CoreGraphics 的不可变位图，
/// 跨线程只读访问是安全的；这里用 `@unchecked Sendable` 明确这一契约，
/// 好让帧数组可以安全地交给后台编码任务。
public struct AnimatedImageFrame: @unchecked Sendable {

    /// 帧位图（通常已按画布尺寸归一化）。
    public let image: CGImage

    /// 帧停留时长（秒）。
    public let duration: TimeInterval

    public init(image: CGImage, duration: TimeInterval) {
        self.image = image
        self.duration = duration
    }

    /// 编码器使用的安全时长：NaN / 负数 / 0 一律压到 1ms，
    /// 避免生成「零延迟帧」导致播放器闪烁或整段动画瞬间播完。
    var sanitizedDuration: TimeInterval {
        guard duration.isFinite, duration > 0 else { return 0.001 }
        return max(0.001, duration)
    }
}

/// 动图导出结果。
public struct AnimatedImageExportResult: Equatable, Sendable {

    /// 实际落盘的 URL。
    public let url: URL

    /// 实际产出格式。
    public let format: AnimatedImageFormat

    /// 画布像素尺寸。
    public let pixelSize: CGSize

    /// 写入的帧数。
    public let frameCount: Int

    public init(url: URL, format: AnimatedImageFormat, pixelSize: CGSize, frameCount: Int) {
        self.url = url
        self.format = format
        self.pixelSize = pixelSize
        self.frameCount = frameCount
    }
}

/// 动图导出错误。
public enum AnimatedImageExportingError: Error, LocalizedError, Sendable, Equatable {

    /// 没有任何帧。
    case emptyFrames

    /// 帧尺寸非法（宽或高不为正）。
    case invalidDimensions(width: Int, height: Int)

    /// 单帧编码或画布归一化失败。
    case frameEncodingFailed(String)

    /// 多个帧的画布尺寸无法统一。
    case inconsistentFrameSize

    /// 容器总长度超出 RIFF 32-bit 上限。
    case containerOverflow

    /// 源影片无法读取。
    case videoUnreadable(String)

    /// 影片里没有任何可解码的帧。
    case noDecodableFrames

    /// 落盘失败。
    case outputWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyFrames:
            return "没有可导出的帧"
        case .invalidDimensions(let width, let height):
            return "帧尺寸无效（\(width)×\(height)）"
        case .frameEncodingFailed(let detail):
            return "帧编码失败：\(detail)"
        case .inconsistentFrameSize:
            return "帧画布尺寸不一致，无法拼装动图"
        case .containerOverflow:
            return "动图体积超出 WebP 容器 4GB 上限"
        case .videoUnreadable(let detail):
            return "无法读取待转码影片：\(detail)"
        case .noDecodableFrames:
            return "影片中没有可解码的帧"
        case .outputWriteFailed(let detail):
            return "动图写入失败：\(detail)"
        }
    }
}

// MARK: - 导出引擎

/// 纯原生 APNG / 动画 WebP / GIF 多帧导出器。
public enum AnimatedImageExporter {

    /// PNG 文件签名。
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    // MARK: APNG

    /// 把多帧位图编码为 APNG。
    ///
    /// 先让 ImageIO 写，再按「chunk 结构 + 可解码帧数」双重验收；
    /// 若 ImageIO 退化成静态 PNG（单帧场景的已知行为）或丢帧，
    /// 自动改用按 APNG 规范手工拼装的路径。
    ///
    /// - Parameters:
    ///   - frames: 帧序列，至少一帧；尺寸不一致时按首帧画布等比居中归一化。
    ///   - loopCount: 循环次数，`0` 表示无限循环。
    /// - Returns: 合法的 APNG 二进制数据。
    public static func encodeAPNG(frames: [AnimatedImageFrame], loopCount: Int) throws -> Data {
        let normalized = try normalizedFrames(frames, maximumDimension: nil)
        let plays = UInt32(clamping: max(0, loopCount))

        if let data = imageIOAPNG(normalized, loopCount: plays),
           isValidAPNG(data, frameCount: normalized.count, loopCount: plays) {
            return data
        }

        // ImageIO 没有给出合规 APNG：按规范自行拼装，保证「成功」就是真的多帧动图。
        animatedImageLogger.notice(
            "ImageIO 未产出合规 APNG（frames=\(normalized.count, privacy: .public)），改用规范拼装兜底"
        )
        return try assembleAPNG(normalized, loopCount: plays)
    }

    /// ImageIO 快路径：设置顶层循环次数与逐帧延迟后写出 PNG 容器。
    private static func imageIOAPNG(_ frames: [AnimatedImageFrame], loopCount: UInt32) -> Data? {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            buffer,
            UTType.png.identifier as CFString,
            frames.count,
            nil
        ) else {
            return nil
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyAPNGLoopCount: Int(loopCount)
            ]
        ]
        CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

        for frame in frames {
            let delay = frame.sanitizedDuration
            let frameProperties: [CFString: Any] = [
                kCGImagePropertyPNGDictionary: [
                    kCGImagePropertyAPNGUnclampedDelayTime: delay,
                    kCGImagePropertyAPNGDelayTime: delay
                ]
            ]
            CGImageDestinationAddImage(destination, frame.image, frameProperties as CFDictionary)
        }

        guard CGImageDestinationFinalize(destination) else { return nil }
        return buffer as Data
    }

    /// 验收 ImageIO 产物：真的含动画控制块、循环次数正确，且解码帧数与输入一致。
    private static func isValidAPNG(_ data: Data, frameCount: Int, loopCount: UInt32) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == frameCount else {
            return false
        }
        guard let chunks = pngChunks(in: data) else { return false }
        var hasAnimationControl = false
        var animationFrameCount: UInt32 = 0
        var animationPlayCount: UInt32 = 0
        var frameControlCount = 0
        var frameDataCount = 0
        for chunk in chunks {
            switch chunk.type {
            case "acTL":
                hasAnimationControl = true
                let payload = Array(data[chunk.payloadRange])
                animationFrameCount = readBigEndian32(payload, at: 0)
                animationPlayCount = readBigEndian32(payload, at: 4)
            case "fcTL":
                frameControlCount += 1
            case "fdAT":
                frameDataCount += 1
            default:
                break
            }
        }
        guard hasAnimationControl,
              Int(animationFrameCount) == frameCount,
              animationPlayCount == loopCount,
              frameControlCount == frameCount else {
            return false
        }
        return frameCount == 1 || frameDataCount == frameCount - 1
    }

    /// 按 APNG 规范手工拼装：每帧先编码为普通 PNG，再抽取 IHDR / IDAT，重写 chunk 序列。
    ///
    /// chunk 顺序（规范要求）：
    ///   `IHDR` → 附加块 → `acTL` → `fcTL` → `IDAT`（首帧）
    ///   → (`fcTL` → `fdAT`) × (N-1) → `IEND`
    /// `fcTL` 与 `fdAT` 共享一个从 0 递增的序列号。
    static func assembleAPNG(_ frames: [AnimatedImageFrame], loopCount: UInt32) throws -> Data {
        guard let firstFrame = frames.first else { throw AnimatedImageExportingError.emptyFrames }
        let canvas = CGSize(width: firstFrame.image.width, height: firstFrame.image.height)
        guard canvas.width > 0, canvas.height > 0 else {
            throw AnimatedImageExportingError.invalidDimensions(
                width: Int(canvas.width),
                height: Int(canvas.height)
            )
        }

        // APNG 只有一份 IHDR：所有帧的 IDAT 必须按同一颜色类型 / 位深解释。
        // 用户传入的 CGImage 可能来自不同色彩模型（灰度、带 Alpha、不同色彩空间），
        // 直接拼接会得到「结构像 PNG、解码却花屏」的文件，所以统一重绘为同一种 RGBA 格式。
        var parsed: [(ihdr: [UInt8], idat: [UInt8], ancillary: [(type: String, payload: [UInt8])])] = []
        parsed.reserveCapacity(frames.count)

        for (index, frame) in frames.enumerated() {
            guard let canonical = renderImage(frame.image, fitting: canvas),
                  let png = encodeStandalonePNG(canonical),
                  let chunks = pngChunks(in: png) else {
                throw AnimatedImageExportingError.frameEncodingFailed("第 \(index + 1) 帧 PNG 编码失败")
            }
            var ihdr: [UInt8]?
            var idat: [UInt8] = []
            var ancillary: [(type: String, payload: [UInt8])] = []
            for chunk in chunks {
                switch chunk.type {
                case "IHDR":
                    ihdr = Array(png[chunk.payloadRange])
                case "IDAT":
                    idat.append(contentsOf: png[chunk.payloadRange])
                case "IEND", "acTL", "fcTL", "fdAT":
                    break
                case "PLTE":
                    ancillary.append((chunk.type, Array(png[chunk.payloadRange])))
                default:
                    // PNG 规范：首字母小写的 chunk 为「辅助块」，可安全保留（sRGB / pHYs / eXIf 等）。
                    if let first = chunk.type.utf8.first, (97...122).contains(first) {
                        ancillary.append((chunk.type, Array(png[chunk.payloadRange])))
                    }
                }
            }
            guard let ihdr, ihdr.count == 13, !idat.isEmpty else {
                throw AnimatedImageExportingError.frameEncodingFailed("第 \(index + 1) 帧缺少 IHDR 或 IDAT")
            }
            parsed.append((ihdr, idat, ancillary))
        }

        guard let first = parsed.first else { throw AnimatedImageExportingError.emptyFrames }
        let canvasWidth = UInt32(canvas.width)
        let canvasHeight = UInt32(canvas.height)
        guard readBigEndian32(first.ihdr, at: 0) == canvasWidth,
              readBigEndian32(first.ihdr, at: 4) == canvasHeight else {
            throw AnimatedImageExportingError.frameEncodingFailed("归一化画布与首帧 IHDR 不一致")
        }
        // 完整 IHDR 一致才能保证各帧 IDAT 的颜色类型 / 位深解释相同。
        for entry in parsed where entry.ihdr != first.ihdr {
            throw AnimatedImageExportingError.inconsistentFrameSize
        }

        var output = Data(pngSignature)
        appendPNGChunk(type: "IHDR", payload: first.ihdr, to: &output)
        for ancillary in first.ancillary {
            appendPNGChunk(type: ancillary.type, payload: ancillary.payload, to: &output)
        }
        var animationControl: [UInt8] = []
        animationControl += bigEndian32(UInt32(frames.count))
        animationControl += bigEndian32(loopCount)
        appendPNGChunk(type: "acTL", payload: animationControl, to: &output)

        var sequence: UInt32 = 0
        func appendFrameControl(for frameIndex: Int, to data: inout Data) {
            let delay = apngDelay(for: frames[frameIndex].sanitizedDuration)
            var payload: [UInt8] = []
            payload.reserveCapacity(26)
            payload += bigEndian32(sequence)
            sequence += 1
            payload += bigEndian32(canvasWidth)
            payload += bigEndian32(canvasHeight)
            payload += bigEndian32(0) // x_offset
            payload += bigEndian32(0) // y_offset
            payload += bigEndian16(delay.numerator)
            payload += bigEndian16(delay.denominator)
            payload += [0, 0] // dispose_op = NONE，blend_op = SOURCE
            appendPNGChunk(type: "fcTL", payload: payload, to: &data)
        }

        appendFrameControl(for: 0, to: &output)
        appendPNGChunk(type: "IDAT", payload: first.idat, to: &output)

        for index in 1..<parsed.count {
            appendFrameControl(for: index, to: &output)
            var frameData: [UInt8] = []
            frameData.reserveCapacity(4 + parsed[index].idat.count)
            frameData += bigEndian32(sequence)
            sequence += 1
            frameData += parsed[index].idat
            appendPNGChunk(type: "fdAT", payload: frameData, to: &output)
        }

        appendPNGChunk(type: "IEND", payload: [], to: &output)
        return output
    }

    /// 把单个 `CGImage` 编码为普通 PNG（APNG 兜底路径的原料）。
    private static func encodeStandalonePNG(_ image: CGImage) -> Data? {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            buffer,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return buffer as Data
    }

    /// APNG 延迟：`delay_num / delay_den` 为 16-bit。
    ///
    /// 优先千分之一秒精度；超长帧（>65.535s）逐级降低分母，保证信息不丢失。
    static func apngDelay(for duration: TimeInterval) -> (numerator: UInt16, denominator: UInt16) {
        let seconds = duration.isFinite ? max(0.001, duration) : 0.001
        var numerator = (seconds * 1000).rounded()
        var denominator: UInt16 = 1000
        if numerator > 65_535 {
            numerator = (seconds * 100).rounded()
            denominator = 100
        }
        if numerator > 65_535 {
            numerator = min(65_535, seconds.rounded())
            denominator = 1
        }
        return (UInt16(max(1, numerator)), denominator)
    }

    // MARK: 动画 WebP

    /// 把多帧位图编码为动画 WebP（逐帧无损 VP8L）。
    ///
    /// - Parameters:
    ///   - frames: 帧序列；尺寸不一致时按首帧画布等比居中归一化。
    ///   - loopCount: 循环次数，`0` 表示无限循环（16-bit 容器字段）。
    /// - Returns: 合法的 RIFF/WEBP 动画容器。
    public static func encodeAnimatedWebP(frames: [AnimatedImageFrame], loopCount: Int) throws -> Data {
        // 画布上限直接取 VP8L 的 14-bit 规格：超限帧会等比缩到 16384 以内。
        let normalized = try normalizedFrames(frames, maximumDimension: WebPEncoder.maximumDimension)
        guard let canvas = normalized.first?.image else {
            throw AnimatedImageExportingError.emptyFrames
        }

        var vp8lChunks: [Data] = []
        vp8lChunks.reserveCapacity(normalized.count)
        var hasAlpha = false
        for (index, frame) in normalized.enumerated() {
            // backingScale = 1.0：这里只要 VP8L 像素数据，72 DPI 的 EXIF 会被剥掉。
            let webp = try WebPEncoder.encodeLossless(frame.image, backingScale: 1.0)
            guard let chunk = extractVP8LChunk(from: webp) else {
                throw AnimatedImageExportingError.frameEncodingFailed("第 \(index + 1) 帧缺少 VP8L chunk")
            }
            hasAlpha = hasAlpha || vp8lDeclaresAlpha(chunk)
            vp8lChunks.append(chunk)
        }

        return try buildAnimatedWebPContainer(
            vp8lChunks: vp8lChunks,
            canvasWidth: canvas.width,
            canvasHeight: canvas.height,
            durations: normalized.map(\.sanitizedDuration),
            loopCount: loopCount,
            hasAlpha: hasAlpha
        )
    }

    /// 从单帧无损 WebP 中精确剥出 `VP8L` chunk（含 chunk 头、payload 与奇偶补齐字节）。
    static func extractVP8LChunk(from webp: Data) -> Data? {
        guard webp.count >= 12 else { return nil }
        let base = webp.startIndex
        guard webp[base] == 0x52, webp[base + 1] == 0x49, webp[base + 2] == 0x46, webp[base + 3] == 0x46,
              webp[base + 8] == 0x57, webp[base + 9] == 0x45, webp[base + 10] == 0x42, webp[base + 11] == 0x50 else {
            return nil
        }

        var offset = 12
        while offset + 8 <= webp.count {
            let sizeOffset = base + offset + 4
            let size = Int(webp[sizeOffset])
                | Int(webp[sizeOffset + 1]) << 8
                | Int(webp[sizeOffset + 2]) << 16
                | Int(webp[sizeOffset + 3]) << 24
            let paddedSize = size + (size & 1) // RIFF chunk 载荷按偶数长度补齐
            let chunkEnd = offset + 8 + paddedSize
            guard chunkEnd <= webp.count else { return nil }

            let typeOffset = base + offset
            if webp[typeOffset] == 0x56, webp[typeOffset + 1] == 0x50,
               webp[typeOffset + 2] == 0x38, webp[typeOffset + 3] == 0x4C { // "VP8L"
                return Data(webp[(base + offset)..<(base + chunkEnd)])
            }
            offset = chunkEnd
        }
        return nil
    }

    /// 读取 VP8L 头部的 alpha 位（签名 8 bit + 宽 14 + 高 14 之后的第 37 个比特）。
    private static func vp8lDeclaresAlpha(_ chunk: Data) -> Bool {
        guard chunk.count >= 13 else { return false }
        let base = chunk.startIndex
        guard chunk[base + 8] == 0x2F else { return false }
        return (chunk[base + 12] & 0x10) != 0
    }

    /// 按 Google WebP Container Specification 组装动画容器。
    private static func buildAnimatedWebPContainer(
        vp8lChunks: [Data],
        canvasWidth: Int,
        canvasHeight: Int,
        durations: [TimeInterval],
        loopCount: Int,
        hasAlpha: Bool
    ) throws -> Data {
        guard vp8lChunks.count == durations.count,
              canvasWidth > 0, canvasHeight > 0 else {
            throw AnimatedImageExportingError.invalidDimensions(width: canvasWidth, height: canvasHeight)
        }
        guard canvasWidth <= WebPEncoder.maximumDimension,
              canvasHeight <= WebPEncoder.maximumDimension else {
            throw AnimatedImageExportingError.invalidDimensions(width: canvasWidth, height: canvasHeight)
        }

        var body = Data()
        body.append(contentsOf: "WEBP".utf8)

        // VP8X：flags 字节低 8 位。bit1 = 动画，bit4 = Alpha（libwebp mux 的同名常量）。
        var flags: UInt8 = 0x02
        if hasAlpha { flags |= 0x10 }
        var vp8xPayload: [UInt8] = [flags, 0, 0, 0]
        vp8xPayload += littleEndian24(UInt32(canvasWidth - 1))
        vp8xPayload += littleEndian24(UInt32(canvasHeight - 1))
        appendRIFFChunk(type: "VP8X", payload: vp8xPayload, to: &body)

        // ANIM：BGRA 背景色（全透明黑）+ 16-bit 循环次数。
        var animPayload: [UInt8] = [0, 0, 0, 0]
        animPayload += littleEndian16(UInt16(clamping: max(0, loopCount)))
        appendRIFFChunk(type: "ANIM", payload: animPayload, to: &body)

        for (index, chunk) in vp8lChunks.enumerated() {
            let milliseconds = webPDurationMilliseconds(durations[index])
            var frameHeader: [UInt8] = []
            frameHeader.reserveCapacity(16)
            frameHeader += littleEndian24(0) // Frame X
            frameHeader += littleEndian24(0) // Frame Y
            frameHeader += littleEndian24(UInt32(canvasWidth - 1))
            frameHeader += littleEndian24(UInt32(canvasHeight - 1))
            frameHeader += littleEndian24(milliseconds)
            // 0x02 = 处置方式 dispose-to-background（bit1），混合位 bit0 = 0。
            // 每帧都是整幅画布：先清底再整幅覆盖，与「直接替换」视觉等价，
            // 同时保证带 Alpha 的帧不会把上一帧残影混进来。
            frameHeader += [0x02]

            var anmfPayload = Data(frameHeader)
            anmfPayload.append(chunk) // VP8L chunk 已自带四字节长度与偶数字节补齐
            appendRIFFChunk(type: "ANMF", payload: Array(anmfPayload), to: &body)
        }

        // RIFF 长度字段不含前 8 字节（"RIFF" + size 本身）。
        guard body.count <= Int(UInt32.max) - 4 else {
            throw AnimatedImageExportingError.containerOverflow
        }
        var output = Data()
        output.reserveCapacity(8 + body.count)
        output.append(contentsOf: "RIFF".utf8)
        output.append(contentsOf: littleEndian32(UInt32(body.count)))
        output.append(body)
        return output
    }

    /// WebP 帧时长：24-bit 毫秒，0 会被部分播放器视为「立即跳过」，因此至少 1ms。
    private static func webPDurationMilliseconds(_ duration: TimeInterval) -> UInt32 {
        let seconds = duration.isFinite ? max(0.001, duration) : 0.001
        let milliseconds = (seconds * 1000).rounded()
        return UInt32(min(0xFF_FFFF, max(1, milliseconds)))
    }

    /// 追加一个 RIFF chunk（四字节 type + 32-bit length + payload + 奇数补齐）。
    private static func appendRIFFChunk(type: String, payload: [UInt8], to data: inout Data) {
        data.append(contentsOf: type.utf8)
        data.append(contentsOf: littleEndian32(UInt32(payload.count)))
        data.append(contentsOf: payload)
        if payload.count & 1 != 0 { data.append(0) }
    }

    // MARK: 从录屏影片转码

    /// 把录屏影片转码为动图：按等距时间轴抽帧后交给对应格式编码器。
    ///
    /// GIF 分支直接委托 `GIFExporter`（复用其重复帧合并与总时长守恒逻辑）；
    /// APNG / WebP 分支需要逐帧保留，帧数据在内存中聚合后再一次性编码。
    ///
    /// - Parameters:
    ///   - videoURL: 源影片（录制阶段的临时 MP4/MOV）。
    ///   - outputURL: 目标动图路径。
    ///   - options: 输出格式与采样参数。
    ///   - progress: 进度回调（0…1），可能在任意线程调用。
    /// - Returns: 实际写入结果。
    public static func export(
        fromVideoURL videoURL: URL,
        to outputURL: URL,
        options: AnimatedImageExportOptions,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> AnimatedImageExportResult {
        let settings = options.normalized
        let asset = AVURLAsset(url: videoURL)
        let duration: TimeInterval
        do {
            duration = try await asset.load(.duration).seconds
        } catch {
            throw AnimatedImageExportingError.videoUnreadable(error.localizedDescription)
        }
        guard duration.isFinite, duration > 0 else {
            throw AnimatedImageExportingError.videoUnreadable("影片时长为零")
        }

        if settings.format == .gif {
            return try await exportGIF(
                fromVideoURL: videoURL,
                to: outputURL,
                options: settings,
                duration: duration,
                progress: progress
            )
        }

        let frameRate = settings.frameRate
        let slotDuration = 1.0 / Double(frameRate)
        let slotCount = max(1, Int((duration / slotDuration).rounded(.down)))

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // 允许半帧误差：精确解码每帧会让导出时间成倍增长，而视觉上无可感知差异。
        let tolerance = CMTime(value: 1, timescale: CMTimeScale(frameRate * 2))
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let maximumDimension = CGFloat(settings.maximumPixelDimension)
        generator.maximumSize = CGSize(width: maximumDimension, height: maximumDimension)

        var imagesBySlot = [CGImage?](repeating: nil, count: slotCount)
        let times = (0..<slotCount).map { index in
            CMTime(seconds: Double(index) * slotDuration, preferredTimescale: 600)
        }
        var processed = 0
        var lastReportedPercent = -1

        for await result in generator.images(for: times) {
            try Task.checkCancellation()
            // 以请求时间换回格序号，不依赖结果到达顺序。
            let index = min(
                slotCount - 1,
                max(0, Int((result.requestedTime.seconds / slotDuration).rounded()))
            )
            processed += 1
            if let image = try? result.image, imagesBySlot[index] == nil {
                imagesBySlot[index] = image
            }

            let percent = min(100, processed * 100 / slotCount)
            if percent != lastReportedPercent {
                lastReportedPercent = percent
                progress?(Double(percent) / 100)
            }
        }
        try Task.checkCancellation()

        let acceptedSlots = imagesBySlot.indices.filter { imagesBySlot[$0] != nil }
        guard !acceptedSlots.isEmpty else {
            throw AnimatedImageExportingError.noDecodableFrames
        }

        // 取帧失败的格并入前一帧，保证动图总时长与影片一致（与 GIFExporter 同一契约）。
        var frames: [AnimatedImageFrame] = []
        frames.reserveCapacity(acceptedSlots.count)
        for (position, slot) in acceptedSlots.enumerated() {
            guard let image = imagesBySlot[slot] else { continue }
            let start = Double(slot) * slotDuration
            let end = position + 1 < acceptedSlots.count
                ? min(duration, Double(acceptedSlots[position + 1]) * slotDuration)
                : duration
            frames.append(
                AnimatedImageFrame(image: image, duration: max(0.001, end - start))
            )
        }
        imagesBySlot.removeAll()

        let encoded: Data
        switch settings.format {
        case .apng:
            encoded = try encodeAPNG(frames: frames, loopCount: settings.loopCount)
        case .animatedWebP:
            encoded = try encodeAnimatedWebP(frames: frames, loopCount: settings.loopCount)
        case .gif:
            // 上面已分流；这里保留分支让编译器穷尽检查。
            throw AnimatedImageExportingError.frameEncodingFailed("GIF 分支未处理")
        }

        do {
            try encoded.write(to: outputURL, options: .atomic)
        } catch {
            throw AnimatedImageExportingError.outputWriteFailed(error.localizedDescription)
        }

        if lastReportedPercent != 100 {
            progress?(1.0)
        }

        let pixelSize = CGSize(width: frames[0].image.width, height: frames[0].image.height)
        animatedImageLogger.notice("""
            动图导出完成：format=\(settings.format.rawValue, privacy: .public) \
            frames=\(frames.count, privacy: .public) \
            pixel=\(Int(pixelSize.width), privacy: .public)x\(Int(pixelSize.height), privacy: .public) \
            bytes=\(encoded.count, privacy: .public) \
            duration=\(String(format: "%.2f", duration), privacy: .public)s
            """)
        return AnimatedImageExportResult(
            url: outputURL,
            format: settings.format,
            pixelSize: pixelSize,
            frameCount: frames.count
        )
    }

    /// GIF 分支：委托既有导出器，再原子安装到目标路径。
    private static func exportGIF(
        fromVideoURL videoURL: URL,
        to outputURL: URL,
        options: AnimatedImageExportOptions,
        duration: TimeInterval,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> AnimatedImageExportResult {
        let settings = GIFSettings(
            frameRate: options.frameRate,
            maximumDuration: max(0.1, duration),
            maximumPixelDimension: options.maximumPixelDimension,
            loopCount: options.loopCount
        )
        // 先写到同目录的唯一临时文件：成功后才替换目标，避免留下残缺 GIF。
        let temporaryURL = outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".anshot-gif-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        let result = try await GIFExporter.export(
            movieURL: videoURL,
            to: temporaryURL,
            settings: settings,
            progress: progress
        )
        try installAtomically(temporaryURL, at: outputURL)
        return AnimatedImageExportResult(
            url: outputURL,
            format: .gif,
            pixelSize: result.pixelSize,
            frameCount: result.frameCount
        )
    }

    /// 同卷原子安装：目标已存在走 `replaceItemAt`，否则直接 move。
    private static func installAtomically(_ temporaryURL: URL, at destinationURL: URL) throws {
        let fileManager = FileManager.default
        do {
            if fileManager.fileExists(atPath: destinationURL.path) {
                _ = try fileManager.replaceItemAt(destinationURL, withItemAt: temporaryURL)
            } else {
                try fileManager.moveItem(at: temporaryURL, to: destinationURL)
            }
        } catch {
            throw AnimatedImageExportingError.outputWriteFailed(error.localizedDescription)
        }
    }

    // MARK: 画布归一化

    /// 统一帧尺寸：以首帧为画布；必要时等比缩放并透明居中。
    ///
    /// APNG 与动画 WebP 都要求所有帧共享同一画布。与其在编码器里静默丢帧
    /// （ImageIO 的做法），不如在这里显式归一化——缩放失败会抛错而不是产出坏文件。
    private static func normalizedFrames(
        _ frames: [AnimatedImageFrame],
        maximumDimension: Int?
    ) throws -> [AnimatedImageFrame] {
        guard !frames.isEmpty else { throw AnimatedImageExportingError.emptyFrames }
        for frame in frames {
            // CGImage 正常无法构造出零尺寸位图；这里是防御性校验，
            // 避免上游未来用自定义 provider 造出非法图像时把坏数据写进容器。
            guard frame.image.width > 0, frame.image.height > 0 else {
                throw AnimatedImageExportingError.invalidDimensions(
                    width: frame.image.width,
                    height: frame.image.height
                )
            }
        }
        guard let first = frames.first else { throw AnimatedImageExportingError.emptyFrames }

        var canvasWidth = first.image.width
        var canvasHeight = first.image.height
        if let maximumDimension, maximumDimension > 0,
           max(canvasWidth, canvasHeight) > maximumDimension {
            let scale = Double(maximumDimension) / Double(max(canvasWidth, canvasHeight))
            canvasWidth = max(1, Int((Double(canvasWidth) * scale).rounded()))
            canvasHeight = max(1, Int((Double(canvasHeight) * scale).rounded()))
        }
        let canvas = CGSize(width: canvasWidth, height: canvasHeight)

        return try frames.enumerated().map { index, frame in
            if frame.image.width == canvasWidth, frame.image.height == canvasHeight {
                return frame
            }
            guard let scaled = renderImage(frame.image, fitting: canvas) else {
                throw AnimatedImageExportingError.frameEncodingFailed("第 \(index + 1) 帧画布归一化失败")
            }
            return AnimatedImageFrame(image: scaled, duration: frame.duration)
        }
    }

    /// 在透明画布上等比居中绘制单帧。
    private static func renderImage(_ image: CGImage, fitting canvas: CGSize) -> CGImage? {
        let width = Int(canvas.width)
        let height = Int(canvas.height)
        guard width > 0, height > 0 else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let scale = min(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let drawWidth = CGFloat(image.width) * scale
        let drawHeight = CGFloat(image.height) * scale
        let rect = CGRect(
            x: (CGFloat(width) - drawWidth) / 2,
            y: (CGFloat(height) - drawHeight) / 2,
            width: drawWidth,
            height: drawHeight
        )
        context.draw(image, in: rect)
        return context.makeImage()
    }

    // MARK: PNG / RIFF 字节工具

    /// 扫描 PNG chunk，返回类型与 payload 在 `Data` 中的绝对下标区间。
    private static func pngChunks(in data: Data) -> [(type: String, payloadRange: Range<Data.Index>)]? {
        guard data.count >= pngSignature.count else { return nil }
        let start = data.startIndex
        for (offset, byte) in pngSignature.enumerated() where data[start + offset] != byte {
            return nil
        }

        var chunks: [(type: String, payloadRange: Range<Data.Index>)] = []
        var offset = pngSignature.count
        while offset + 12 <= data.count {
            let chunkStart = start + offset
            let length = Int(data[chunkStart]) << 24
                | Int(data[chunkStart + 1]) << 16
                | Int(data[chunkStart + 2]) << 8
                | Int(data[chunkStart + 3])
            let payloadStart = chunkStart + 8
            let payloadEnd = payloadStart + length
            guard length >= 0, payloadEnd + 4 <= start + data.count else { return nil }
            let type = String(decoding: data[(chunkStart + 4)..<(chunkStart + 8)], as: UTF8.self)
            chunks.append((type, payloadStart..<payloadEnd))
            offset += 12 + length
        }
        return offset == data.count ? chunks : nil
    }

    /// 追加 PNG chunk：length(BE32) + type + payload + CRC32(type + payload)。
    private static func appendPNGChunk(type: String, payload: [UInt8], to data: inout Data) {
        let typeBytes = Array(type.utf8)
        var chunk = Data()
        chunk.reserveCapacity(12 + payload.count)
        chunk.append(contentsOf: bigEndian32(UInt32(payload.count)))
        chunk.append(contentsOf: typeBytes)
        chunk.append(contentsOf: payload)
        chunk.append(contentsOf: bigEndian32(crc32(typeBytes + payload)))
        data.append(chunk)
    }

    /// 标准 PNG CRC-32（多项式 0xEDB88320）。
    private static let crc32Table: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) != 0 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
        }
        return value
    }

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func readBigEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset]) << 24
            | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
    }

    private static func bigEndian16(_ value: UInt16) -> [UInt8] {
        [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    private static func bigEndian32(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
    }

    private static func littleEndian16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    private static func littleEndian24(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF)]
    }

    private static func littleEndian32(_ value: UInt32) -> [UInt8] {
        [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF)
        ]
    }
}
